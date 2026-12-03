require "fileutils"
require "json"
require "time"
require "hive/atomic_file"
require "hive/babysitter/comment_card"
require "hive/babysitter/events"
require "hive/babysitter/gh_ops"
require "hive/babysitter/interval"
require "hive/babysitter/state_correlator"
require "hive/babysitter/sweep_evaluator"
require "hive/config"
require "hive/gh"
require "hive/secret_patterns"

module Hive
  module Babysitter
    # Low-frequency, conservative PR sweep pass. Evaluates open PRs using
    # deterministic `SweepEvaluator` + `StateCorrelator`, writes atomic durable
    # local reports and state, and (only when live + `post_comments: true`)
    # upserts a single visual status card via `CommentCard` + `GhOps`.
    #
    # PR 2 intentionally performs ZERO PR closes and ZERO LLM invocations.
    class SweepPass
      STATE_FILE = "sweep-state.json".freeze
      REPORTS_DIR = "sweep-reports".freeze
      HIGH_SEVERITY_SWEEP_VERDICTS = %w[UNSAFE_DEP SUPERSEDED NEEDS_REDESIGN].freeze
      EPOCH = Time.at(0).utc

      def self.run(project_entry, cfg, **options)
        new(project_entry, cfg, **options).run
      end

      def initialize(project_entry, cfg, dry_run: false, logger: nil, open_prs: nil,
                     viewer_cache: nil, status_by_pr: nil, admission_open: -> { true },
                     observe_only: false, force: false, now: Time.now.utc)
        @project_entry = project_entry
        @repo_root = project_entry.fetch("path")
        @event_project = @project_entry.merge("hive_state_path" => hive_state_path)
        @cfg = cfg || {}
        @sweep_cfg = Hive::Config.deep_merge(
          Hive::Config.deep_dup(default_sweep_cfg),
          @cfg.dig("babysitter", "sweep") || {}
        )
        @effective_dry_run = dry_run || (@cfg.dig("babysitter", "dry_run") == true) || (@sweep_cfg["dry_run"] != false)
        @logger = logger
        @open_prs = open_prs
        @viewer_cache = viewer_cache || {}
        @status_by_pr = status_by_pr || {}
        @admission_open = admission_open
        @observe_only = observe_only
        @force = force
        @now = now.utc
        @repo_identity_loaded = false
        @repo_identity = nil
      end

      def run
        return skipped_summary("shutdown", interrupted: true) unless admission_open?

        state = load_state
        return skipped_summary("interval_not_due") unless @force || interval_due?(state)

        prs = fetch_open_prs
        return error_summary(@list_error) if @list_error

        selected = select_sweep_prs(prs, state)
        correlator = StateCorrelator.new(
          @project_entry,
          stale_days: @sweep_cfg["stale_days"],
          now: @now
        )
        evaluator = SweepEvaluator.new(
          project_entry: @project_entry,
          cfg: @cfg,
          now: @now,
          identity: repository_identity
        )

        required_checks_cache = {}
        entries = []
        counts = Hash.new(0)
        interrupted = false

        selected.each do |pr|
          unless admission_open?
            interrupted = true
            break
          end

          entry = process_pr(
            pr,
            correlator: correlator,
            evaluator: evaluator,
            required_checks_cache: required_checks_cache,
            state: state
          )
          entries << entry
          counts[entry[:verdict]] += 1 if entry[:verdict]
        end

        evaluated = entries.count { |entry| entry[:error].nil? }
        advance_clock = !interrupted && (selected.empty? || evaluated.positive?)
        persist_state(state, open_prs: prs, advance_clock: advance_clock) unless @observe_only

        {
          ran: true,
          skipped_reason: nil,
          dry_run: @effective_dry_run,
          evaluated: evaluated,
          interrupted: interrupted,
          counts: counts,
          prs: entries,
          error: nil
        }
      end

      private

      def default_sweep_cfg
        Hive::Config::DEFAULTS.dig("babysitter", "sweep")
      end

      def hive_state_path
        path = @project_entry["hive_state_path"].to_s
        path.empty? ? File.join(@repo_root, ".hive-state") : path
      end

      def state_path
        File.join(hive_state_path, "babysitter", STATE_FILE)
      end

      def report_path(pr_number)
        File.join(hive_state_path, "babysitter", REPORTS_DIR, "pr-#{pr_number}.md")
      end

      def admission_open?
        @admission_open.call == true
      rescue StandardError
        false
      end

      def load_state
        data = JSON.parse(File.read(state_path))
        if data.is_a?(Hash)
          prs = data["prs"].is_a?(Hash) ? data["prs"] : {}
          { "last_sweep_at" => data["last_sweep_at"], "prs" => prs }
        else
          { "last_sweep_at" => nil, "prs" => {} }
        end
      rescue Errno::ENOENT, JSON::ParserError, SystemCallError, IOError
        { "last_sweep_at" => nil, "prs" => {} }
      end

      def interval_due?(state)
        raw = state["last_sweep_at"].to_s.strip
        return true if raw.empty?

        last_at = Time.parse(raw).utc
        interval_sec = Hive::Babysitter::Interval.parse(
          @sweep_cfg["interval"],
          label: "babysitter.sweep.interval"
        )
        (@now - last_at) >= interval_sec
      rescue ArgumentError
        true
      end

      def fetch_open_prs
        return @open_prs if @open_prs

        Hive::Gh.list_open_prs(@repo_root, cfg: @cfg)
      rescue Hive::GhError => e
        @list_error = e.message
        @logger&.event(:fatal, project: @project_entry["name"], message: "sweep gh pr list failed: #{e.message}")
        nil
      end

      def select_sweep_prs(prs, state)
        pr_state = state["prs"] || {}
        limit = @sweep_cfg["max_prs_per_sweep"].to_i
        ordered = Array(prs).sort_by do |pr|
          num = pr["number"].to_i
          evaluated_at = parse_time(pr_state.dig(num.to_s, "evaluated_at"))
          [ evaluated_at, parse_time(pr["updatedAt"]), num ]
        end
        ordered.first(limit)
      end

      def process_pr(pr, correlator:, evaluator:, required_checks_cache:, state:)
        started = Time.now
        num = pr.fetch("number").to_i
        status = @status_by_pr[num] || Hive::Gh.pr_status_rollup(@repo_root, num, cfg: @cfg)
        changed_files = Hive::Gh.pr_changed_files(@repo_root, num, cfg: @cfg, identity: repository_identity)
        base_ref = (status && status["baseRefName"]) || pr["baseRefName"] || "main"
        required_checks = required_checks_for(base_ref, required_checks_cache)
        correlation = correlator.correlate(pr)

        result = evaluator.evaluate(
          pr: pr,
          status: status,
          changed_files: changed_files,
          correlation: correlation,
          required_checks: required_checks
        )

        card_body = render_sweep_card(pr: pr, result: result)
        saved_report = nil
        comment_action = @effective_dry_run ? :dry_run : :skipped_comments_disabled

        unless @observe_only
          saved_report = write_report(num, pr: pr, result: result, card_body: card_body)
          Hive::Babysitter::Events.emit(
            project: @event_project,
            pr: num,
            action: "sweep-eval",
            outcome: result.verdict.downcase,
            head_sha: result.signals[:head_sha],
            dry_run: @effective_dry_run,
            close_eligible_verdict: result.close_eligible_verdict,
            duration_ms: duration_ms(started)
          )

          if !@effective_dry_run && @sweep_cfg["post_comments"] == true
            comment_action = publish_sweep_card(pr_number: num, result: result, card_body: card_body)
          end
        end

        state["prs"][num.to_s] = {
          "head_sha" => result.signals[:head_sha],
          "verdict" => result.verdict,
          "evaluated_at" => @now.iso8601,
          "close_eligible_verdict" => result.close_eligible_verdict
        }

        {
          number: num,
          title: pr["title"].to_s,
          head_ref: pr["headRefName"].to_s,
          head_sha: result.signals[:head_sha],
          url: pr["url"].to_s,
          verdict: result.verdict,
          headline: result.headline,
          detail: result.detail,
          next_action: result.next_action,
          deterministic_proof: result.deterministic_proof,
          sensitive_paths: result.sensitive_paths,
          close_eligible_verdict: result.close_eligible_verdict,
          report_path: saved_report,
          comment_action: comment_action,
          error: nil
        }
      rescue Hive::GhError => e
        unless @observe_only
          Hive::Babysitter::Events.emit(
            project: @event_project,
            pr: pr["number"],
            action: "sweep-eval",
            outcome: "gh-error",
            dry_run: @effective_dry_run,
            message: bounded_message(e.message),
            duration_ms: duration_ms(started)
          )
        end
        @logger&.event(:fatal, project: @project_entry["name"], pr: pr["number"], message: "sweep PR failed: #{e.message}")
        {
          number: pr["number"].to_i,
          title: pr["title"].to_s,
          head_ref: pr["headRefName"].to_s,
          head_sha: pr["headRefOid"].to_s,
          url: pr["url"].to_s,
          verdict: nil,
          headline: nil,
          detail: nil,
          next_action: nil,
          deterministic_proof: nil,
          sensitive_paths: [],
          close_eligible_verdict: false,
          report_path: nil,
          comment_action: :failed,
          error: e.message
        }
      end

      def required_checks_for(base_ref, cache)
        branch = base_ref.to_s.strip
        return [] if branch.empty?
        return cache[branch] if cache.key?(branch)

        identity = repository_identity
        return cache[branch] = [] unless identity

        cache[branch] = Hive::Gh.required_status_check_contexts(
          host: identity.fetch("host"),
          repository: identity.fetch("repository"),
          branch: branch,
          cfg: @cfg
        )
      rescue Hive::GhError
        cache[branch] = []
      end

      def repository_identity
        return @repo_identity if @repo_identity_loaded

        @repo_identity_loaded = true
        @repo_identity = Hive::Gh.repository_identity(@repo_root, cfg: @cfg)
      rescue Hive::GhError
        @repo_identity = nil
      end

      def publish_sweep_card(pr_number:, result:, card_body:)
        existing = lookup_existing_card(pr_number, verdict: result.verdict)
        return :failed if existing == :error

        if result.verdict == "READY_TO_MERGE" && @sweep_cfg["post_ready_cards"] != true && existing.nil?
          return :skipped_ready
        end
        return :preserved_repair if existing && preserve_repair_card?(existing, result)

        comment_result = Hive::Babysitter::GhOps.upsert_pr_comment(
          repo_root: @repo_root,
          pr_number: pr_number,
          body: card_body,
          cfg: @cfg,
          dry_run: false,
          viewer_cache: @viewer_cache,
          existing_comment: existing
        )
        emit_sweep_card_event(pr_number, result.verdict, comment_result)
        comment_result.action
      end

      def preserve_repair_card?(existing, result)
        return false if existing[:legacy] || HIGH_SEVERITY_SWEEP_VERDICTS.include?(result.verdict)

        meta = CommentCard.parse_meta(existing[:body])
        return false unless meta && meta["mode"] == "repair"

        head_sha = result.signals[:head_sha].to_s
        !head_sha.empty? && head_sha != "unknown" && meta["head"] == head_sha
      end

      def lookup_existing_card(pr_number, verdict:)
        Hive::Babysitter::GhOps.find_status_comment(
          repo_root: @repo_root,
          pr_number: pr_number,
          cfg: @cfg,
          viewer_cache: @viewer_cache
        )
      rescue Hive::GhError => e
        Hive::Babysitter::Events.emit(
          project: @event_project,
          pr: pr_number,
          action: "sweep-card",
          outcome: "failure",
          verdict: verdict,
          message: bounded_message(e.message)
        )
        :error
      end

      def emit_sweep_card_event(pr_number, verdict, comment_result)
        outcome = if comment_result.unchanged?
          "unchanged"
        elsif comment_result.success?
          "success"
        else
          "failure"
        end
        err = [ comment_result.stderr, comment_result.stdout ].map { |v| v.to_s.strip }.find { |v| !v.empty? }
        Hive::Babysitter::Events.emit(
          project: @event_project,
          pr: pr_number,
          action: "sweep-card",
          outcome: outcome,
          verdict: verdict,
          message: comment_result.success? ? nil : bounded_message(err)
        )
      end

      def render_sweep_card(pr:, result:)
        signals = result.signals
        base_ref = CommentCard.inline_code(signals[:base_ref])
        merge_detail = if !signals[:behind].nil? && !signals[:ahead].nil?
          "`#{signals[:behind]}` behind \u00b7 `#{signals[:ahead]}` ahead of `#{base_ref}`"
        else
          "Base `#{base_ref}`"
        end

        ci_detail = sweep_ci_detail(signals)
        pipeline_state, pipeline_detail = sweep_pipeline_row(signals)
        activity_state = signals[:age_days].nil? ? "Unknown" : "#{signals[:age_days]}d ago"
        head_sha = signals[:head_sha]

        rows = [
          [ "**Mergeability**", CommentCard.mergeability_state(signals[:status], pr), merge_detail ],
          [ "**CI checks**", signals[:checks][:state], ci_detail ],
          [ "**Hive pipeline**", pipeline_state, pipeline_detail ],
          [ "**Activity**", activity_state, "Head `#{CommentCard.short_head(head_sha)}`" ]
        ]

        evidence_lines = Array(result.evidence).map { |line| "- #{line}" }
        unless result.evidence.any? { |line| line.include?("Close eligibility") }
          note = if result.close_eligible_verdict
            "Eligible verdict (auto-close disabled in deterministic sweep)."
          else
            "Blocked (`#{result.verdict}` not auto-closeable)."
          end
          evidence_lines << "- **Close eligibility:** #{note}"
        end

        plural = result.evidence.size == 1 ? "" : "s"
        CommentCard.render_sweep(
          verdict: result.verdict,
          headline: result.headline,
          summary: result.detail,
          rows: rows,
          next_action: result.next_action,
          head_sha: head_sha,
          details_summary: "Evidence & deterministic checks (#{result.evidence.size} signal#{plural})",
          details_body: evidence_lines.join("\n"),
          now: @now
        )
      end

      def sweep_ci_detail(signals)
        unsafe = signals[:unsafe]
        if unsafe[:tag_only_workflows].any?
          wf = unsafe[:tag_only_workflows].first
          triggers = CommentCard.inline_code(wf[:triggers].join(", "))
          "Blind spot: `#{CommentCard.inline_code(wf[:path])}` (`#{triggers}` only)"
        elsif unsafe[:changed_files_truncated]
          "Truncated file list (#{signals[:changed_files].size}/#{signals[:changed_files_count]} inspected)"
        elsif !signals[:is_draft] && !signals[:checks_pending] && signals[:rollup].any? &&
              unsafe[:missing_required_checks].any?
          missing = unsafe[:missing_required_checks].first(3).map { |name| "`#{CommentCard.inline_code(name)}`" }.join(", ")
          "Missing required check(s): #{missing}"
        elsif unsafe[:sensitive_paths].any?
          "Sensitive path: `#{CommentCard.inline_code(unsafe[:sensitive_paths].first)}`"
        else
          signals[:checks][:detail]
        end
      end

      def sweep_pipeline_row(signals)
        corr = signals[:correlation]
        if corr&.tracked?
          marker_label = corr.marker == :none ? "NO_MARKER" : corr.marker.to_s.upcase
          if corr.borrowed_pr?
            [ "Borrowed (`#{corr.slug}`)", "Stage `#{corr.stage}` (`#{marker_label}`)" ]
          elsif corr.recovery_command
            [ "`#{corr.stage}` (`#{marker_label}`)", "Recover via `#{corr.recovery_command}`" ]
          else
            [ "`#{corr.stage}` (`#{marker_label}`)", "Task `#{corr.slug}`" ]
          end
        else
          author = signals[:author].empty? ? "unknown" : signals[:author]
          [ "External (`#{author}`)", "Not tracked in `.hive-state/`" ]
        end
      end

      def write_report(pr_number, pr:, result:, card_body:)
        path = report_path(pr_number)
        FileUtils.mkdir_p(File.dirname(path))
        project_name = sanitize_report_field(@project_entry.fetch("name"))
        pr_url = sanitize_report_field(pr["url"])
        head_ref = CommentCard.inline_code(sanitize_report_field(pr["headRefName"]))
        base_ref = CommentCard.inline_code(sanitize_report_field(result.signals[:base_ref]))
        header = [
          "# Sweep Report: PR ##{pr_number}",
          "",
          "- **Project:** #{project_name}",
          "- **URL:** #{pr_url}",
          "- **Branch:** `#{head_ref}` -> `#{base_ref}`",
          "- **Verdict:** `#{result.verdict}`",
          "- **Dry-run:** `#{@effective_dry_run}`",
          "- **Evaluated at:** #{@now.iso8601}",
          "",
          "---",
          ""
        ].join("\n")
        Hive::AtomicFile.write(path, "#{header}#{card_body}\n")
        path
      end

      def sanitize_report_field(value)
        utf8 = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub("")
        Hive::SecretPatterns.redact(utf8).gsub(/[\r\n\0]+/, " ").strip
      end

      def persist_state(state, open_prs:, advance_clock:)
        open_keys = Array(open_prs).map { |pr| pr["number"].to_i.to_s }
        pruned = (state["prs"] || {}).select { |key, _| open_keys.include?(key) }
        payload = {
          "last_sweep_at" => advance_clock ? @now.iso8601 : state["last_sweep_at"],
          "dry_run" => @effective_dry_run,
          "prs" => pruned
        }
        FileUtils.mkdir_p(File.dirname(state_path))
        Hive::AtomicFile.write(state_path, "#{JSON.pretty_generate(payload)}\n")
      end

      def skipped_summary(reason, interrupted: false)
        {
          ran: false,
          skipped_reason: reason,
          dry_run: @effective_dry_run,
          evaluated: 0,
          interrupted: interrupted,
          counts: {},
          prs: [],
          error: nil
        }
      end

      def error_summary(message)
        {
          ran: false,
          skipped_reason: nil,
          dry_run: @effective_dry_run,
          evaluated: 0,
          interrupted: false,
          counts: {},
          prs: [],
          error: { code: "github_observation_failed", message: message }
        }
      end

      def bounded_message(text)
        text && Hive::SecretPatterns.redact(text.to_s).byteslice(0, 500).to_s.scrub("")
      end

      def parse_time(value)
        raw = value.to_s.strip
        return EPOCH if raw.empty?

        Time.parse(raw).utc
      rescue ArgumentError
        EPOCH
      end

      def duration_ms(started)
        ((Time.now - started) * 1000).to_i
      end
    end
  end
end
