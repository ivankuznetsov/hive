require "fileutils"
require "set"
require "json"
require "shellwords"
require "time"
require "hive/agent_limit"
require "hive/agent_profiles"
require "hive/model_unsupported"
require "hive/atomic_file"
require "hive/babysitter/comment_card"
require "hive/babysitter/context_builder"
require "hive/babysitter/dry_run_env"
require "hive/babysitter/events"
require "hive/babysitter/failure_classifier"
require "hive/babysitter/gh_ops"
require "hive/babysitter/sweep_evaluator"
require "hive/babysitter/worktree"
require "hive/reviewers/synthetic_task"
require "hive/secret_patterns"
require "hive/stages/base"

module Hive
  module Babysitter
    class PrFixer
      LIMIT_HOLD_FILE = "agent-limit-hold.json".freeze
      TRANSIENT_HOLD_COOLDOWN_SEC = 300
      COMMENT_HISTORY_TAIL_BYTES = 512 * 1024

      def self.run(pr, project, cfg, detail_sink: nil, **options)
        fixer = new(pr, project, cfg, **options)
        outcome = fixer.run
        detail_sink&.call(fixer.last_status)
        outcome
      end

      def self.observe(pr, project, cfg)
        fixer = new(
          pr, project, cfg, dry_run: true, logger: nil, inflight: Set.new
        )
        [ fixer.observe, fixer.last_status ]
      end

      attr_reader :last_status

      def initialize(pr, project, cfg, dry_run:, logger:, inflight:,
                     admission_open: -> { true }, viewer_cache: nil)
        @pr = pr
        @project = project
        @cfg = cfg
        @dry_run = dry_run
        @logger = logger
        @inflight = inflight
        @admission_open = admission_open
        @viewer_cache = viewer_cache || {}
      end

      def run
        key = nil
        return :shutdown unless admission_open?
        return :noop if @inflight.include?(inflight_key)

        key = inflight_key
        @inflight.add(key)
        started = Time.now

        # The early-green precheck runs `pr_status_rollup` against the project
        # root, not the worktree, because no PR worktree exists yet (materialize
        # happens below). gh resolves the same repo from either cwd's git
        # config, and the result is threaded into ContextBuilder so the second
        # call reuses this rollup rather than re-fetching.
        status = Hive::Gh.pr_status_rollup(@project.fetch("path"), number, cfg: @cfg)
        @last_status = status
        return :shutdown unless admission_open?
        return handle_green(status, started) if already_green?(status) && !behind?(status)

        if fork_pr?
          skip_fork_pr(status, started)
          return :fork_pr
        end

        return handle_green(status, started) if already_green?(status)
        return :shutdown unless admission_open?

        hold = active_provider_hold
        return hold_for_provider(hold, started) if hold

        worktree = Hive::Babysitter::Worktree.materialize(@project, @pr)
        context = Hive::Babysitter::ContextBuilder.build(
          worktree_path: worktree.path,
          pr: @pr,
          cfg: @cfg,
          status_rollup: status
        )
        return :shutdown unless admission_open?

        if billing_blocked_ci?(context)
          Hive::Babysitter::Events.emit(
            project: @project, pr: number, action: "noop", outcome: "ci_blocked",
            reason: "github_actions_billing", head_sha: status["headRefOid"] || @pr["headRefOid"],
            duration_ms: duration_ms(started)
          )
          return :ci_blocked
        end

        result = spawn_agent(worktree.path, context)
        return :shutdown if result == :shutdown

        classification = Hive::Babysitter::FailureClassifier.classify(result)
        outcome = outcome_for(result, worktree.path, classification: classification)
        emit_agent_event(outcome, started, classification: classification)
        record_provider_hold(result, outcome, classification: classification)
        return outcome if %i[success dry_run limits_reached provider_error].include?(outcome)

        give_up(worktree.path, result, outcome, started, status: status, context: context)
        outcome
      ensure
        @inflight.delete(key) if key
      end

      def observe
        @last_status = Hive::Gh.pr_status_rollup(@project.fetch("path"), number, cfg: @cfg)
        return :fork_pr if fork_pr?
        return :eligible if behind?(@last_status) && auto_rebase_enabled?
        return :already_green if checks_pending?(@last_status["statusCheckRollup"])
        return :already_green if already_green?(@last_status)

        :eligible
      end

      private

      # An Actions account hold needs an operator, not code changes. Only
      # withhold repair when every failed job has that explicit diagnostic;
      # independent test failures and merge conflicts remain repairable.
      def billing_blocked_ci?(context)
        return false if context.mergeable_state.to_s == "CONFLICTING"

        jobs = Array(context.failing_jobs)
        jobs.any? && jobs.all? do |job|
          job.fetch("log", "").match?(
            /The job was not started because (?:recent account payments have failed|.*?spending limit needs to be increased)/i
          )
        end
      end

      def admission_open?
        @admission_open.call == true
      rescue StandardError
        false
      end

      def number
        @pr.fetch("number")
      end

      def inflight_key
        [ @project.fetch("name"), number.to_i ]
      end

      # Fork (cross-repository) PRs cannot be repaired here: the agent's
      # rebase/force-push targets `origin`, which cannot update a
      # fork-owned head branch. Skip them gracefully — label
      # needs-human and emit a skipped event — rather than pushing to the
      # wrong target.
      def fork_pr?
        @pr["isCrossRepository"] == true
      end

      def skip_fork_pr(status, started)
        repo_root = @project.fetch("path")
        label_result = Hive::Babysitter::GhOps.add_label(
          repo_root,
          number,
          Hive::Babysitter::GhOps::GIVE_UP_LABEL,
          cfg: @cfg,
          dry_run: @dry_run
        )
        emit_label_event("label-apply", label_result)

        body = Hive::Babysitter::CommentCard.render_fork_pr(
          pr: @pr,
          status: status,
          label_applied: label_result.success?
        )
        comment_result = Hive::Babysitter::GhOps.upsert_pr_comment(
          repo_root: repo_root,
          pr_number: number,
          body: body,
          cfg: @cfg,
          dry_run: @dry_run,
          viewer_cache: @viewer_cache
        )
        emit_comment_event(comment_result, verdict: "NEEDS_POLISH")

        Hive::Babysitter::Events.emit(
          project: @project,
          pr: number,
          action: "skipped",
          outcome: "fork_pr",
          duration_ms: duration_ms(started)
        )
      end

      def already_green?(status)
        status["mergeable"].to_s == "MERGEABLE" && checks_green_or_queued?(status["statusCheckRollup"])
      end

      # A green PR is normally a noop. But strict branch protection on the
      # base requires the head to be up-to-date with it, so a green PR that
      # is BEHIND main can never merge until rebased. When auto-rebase is on
      # (default), rebase onto the base and force-push so the PR becomes
      # CLEAN/mergeable; conflicts are left for a human (no force-push).
      # When a PR is green and up-to-date, stay silent unless it carries
      # `babysitter/needs-human` or local history records an unresolved repair
      # card, in which case edit a repair-owned card to READY_TO_MERGE (never
      # clobbering `mode=sweep` cards) and clear the label.
      def handle_green(status, started)
        return auto_rebase(status, started) if behind?(status) && auto_rebase_enabled?

        resolve_recovered_pr(status) if !@dry_run && !behind?(status) && !checks_pending?(status["statusCheckRollup"])

        Hive::Babysitter::Events.emit(
          project: @project,
          pr: number,
          action: "noop",
          outcome: "already-green",
          duration_ms: duration_ms(started)
        )
        :already_green
      end

      def resolve_recovered_pr(status)
        has_label = pr_carries_needs_human_label?
        return unless has_label || unresolved_local_card_history?

        repo_root = @project.fetch("path")
        _ok, existing = lookup_existing_status_card(repo_root)
        repair_owned = existing && (existing[:legacy] || Hive::Babysitter::CommentCard.repair_card?(existing[:body]))
        return unless repair_owned || has_label

        if has_label || (repair_owned && @pr["labels"].nil? && !Hive::Babysitter::CommentCard.resolved_card?(existing[:body]))
          remove_result = Hive::Babysitter::GhOps.remove_label(
            repo_root: repo_root,
            pr_number: number,
            label: Hive::Babysitter::GhOps::GIVE_UP_LABEL,
            cfg: @cfg,
            dry_run: @dry_run
          )
          emit_label_event("label-remove", remove_result)
        end

        return unless repair_owned

        body = Hive::Babysitter::CommentCard.render_resolved(
          pr: @pr,
          status: status,
          mode: "repair"
        )
        comment_result = Hive::Babysitter::GhOps.upsert_pr_comment(
          repo_root: repo_root,
          pr_number: number,
          body: body,
          cfg: @cfg,
          dry_run: @dry_run,
          viewer_cache: @viewer_cache,
          existing_comment: existing
        )
        emit_comment_event(comment_result, verdict: "READY_TO_MERGE")
      end

      def unresolved_local_card_history?
        path = File.join(@project.fetch("hive_state_path"), "babysitter", "events.jsonl")
        return false unless File.file?(path)

        tail = File.open(path, "rb") do |file|
          file.seek([ file.size - COMMENT_HISTORY_TAIL_BYTES, 0 ].max)
          file.read
        end
        last_record = nil
        pr_id = number.to_i
        tail.each_line do |line|
          record = JSON.parse(line)
          next unless record.is_a?(Hash) && record["pr"].to_i == pr_id &&
                      record["action"] == "pr-comment" &&
                      %w[success unchanged].include?(record["outcome"])

          last_record = record
        rescue JSON::ParserError
          next
        end
        !last_record.nil? && last_record["verdict"].to_s != "READY_TO_MERGE"
      rescue SystemCallError, IOError
        false
      end

      def lookup_existing_status_card(repo_root)
        [ true, Hive::Babysitter::GhOps.find_status_comment(
          repo_root: repo_root,
          pr_number: number,
          cfg: @cfg,
          viewer_cache: @viewer_cache
        ) ]
      rescue Hive::GhError
        [ false, nil ]
      end

      def pr_carries_needs_human_label?
        Array(@pr["labels"]).any? do |entry|
          name = entry.is_a?(Hash) ? entry["name"] : entry
          name.to_s.casecmp(Hive::Babysitter::GhOps::GIVE_UP_LABEL).zero?
        end
      end

      def behind?(status)
        merge_state = status["mergeStateStatus"]
        merge_state = @pr["mergeStateStatus"] if merge_state.nil?
        merge_state.to_s.upcase == "BEHIND"
      end

      # nil (key absent) is treated as enabled; only an explicit `false`
      # opts out. Mirrors the "do not silently flip legacy projects"
      # convention used elsewhere in babysitter config.
      def auto_rebase_enabled?
        @cfg.dig("babysitter", "auto_rebase") != false
      end

      def unsafe_dep_auto_rebase_paths(repo_root, status)
        changed_files = Hive::Gh.pr_changed_files(repo_root, number, cfg: @cfg)
        Hive::Babysitter::SweepEvaluator.auto_rebase_blocked_paths(
          pr: @pr,
          status: status,
          changed_files: changed_files,
          repo_root: repo_root,
          sweep_cfg: @cfg.dig("babysitter", "sweep"),
          cfg: @cfg
        )
      end

      def auto_rebase(status, started)
        if @dry_run
          Hive::Babysitter::Events.emit(
            project: @project,
            pr: number,
            action: "rebase",
            outcome: "dry_run",
            duration_ms: duration_ms(started)
          )
          return :dry_run
        end

        return :shutdown unless admission_open?

        repo_root = @project.fetch("path")
        blocked_paths = begin
          unsafe_dep_auto_rebase_paths(repo_root, status)
        rescue Hive::GhError => e
          Hive::Babysitter::Events.emit(
            project: @project,
            pr: number,
            action: "rebase",
            outcome: "gh-error",
            message: bounded_event_message(e.message),
            duration_ms: duration_ms(started)
          )
          @logger&.event(
            :fatal,
            project: @project["name"],
            pr: number,
            message: "auto-rebase changed-files check failed: #{e.message}"
          )
          return :failure
        end
        if blocked_paths.any?
          Hive::Babysitter::Events.emit(
            project: @project,
            pr: number,
            action: "skipped",
            outcome: "unsafe_dep",
            reason: "auto_rebase_suppressed",
            paths: blocked_paths,
            duration_ms: duration_ms(started)
          )
          return :unsafe_dep
        end
        return :shutdown unless admission_open?

        head_sha = status["headRefOid"] || @pr["headRefOid"]
        lookup_ok = false
        existing = nil
        if unresolved_local_card_history?
          lookup_ok, existing = lookup_existing_status_card(repo_root)
          if existing && Hive::Babysitter::CommentCard.rebase_conflict_for_head?(existing[:body], head_sha)
            Hive::Babysitter::Events.emit(
              project: @project,
              pr: number,
              action: "rebase",
              outcome: "conflict",
              reason: "rebase_conflict_already_reported",
              duration_ms: duration_ms(started)
            )
            return :rebase_conflict
          end
          return :shutdown unless admission_open?
        end

        worktree = Hive::Babysitter::Worktree.materialize(@project, @pr)
        return :shutdown unless admission_open?

        rebase = Hive::Babysitter::GhOps.rebase_onto_base(
          worktree.path,
          @pr.fetch("baseRefName"),
          cfg: @cfg,
          dry_run: @dry_run
        )

        unless rebase.success?
          record_rebase_conflict_card(worktree.path, status, rebase, lookup_ok: lookup_ok, existing: existing) if rebase.conflict?
          Hive::Babysitter::Events.emit(
            project: @project,
            pr: number,
            action: "rebase",
            outcome: rebase.conflict? ? "conflict" : "failure",
            duration_ms: duration_ms(started)
          )
          return rebase.conflict? ? :rebase_conflict : :failure
        end
        unless admission_open?
          Hive::Babysitter::Events.emit(
            project: @project,
            pr: number,
            action: "rebase",
            outcome: "shutdown",
            duration_ms: duration_ms(started)
          )
          return :shutdown
        end

        # Push to the PR's REAL head branch (worktree.branch is the
        # babysitter's INTERNAL `hive-babysitter/pr-<n>` name and would update
        # the wrong ref). The explicit lease (PR head OID) makes the push
        # robust without a local remote-tracking ref; a nil OID falls back to
        # the bare lease form.
        push = Hive::Babysitter::GhOps.force_push_with_lease(
          worktree.path,
          @pr.fetch("headRefName"),
          cfg: @cfg,
          dry_run: @dry_run,
          expected_oid: status["headRefOid"] || @pr["headRefOid"]
        )
        Hive::Babysitter::Events.emit(
          project: @project,
          pr: number,
          action: "rebase",
          outcome: push.success? ? "success" : "failure",
          duration_ms: duration_ms(started)
        )
        push.success? ? :rebased : :failure
      end

      def record_rebase_conflict_card(worktree_path, status, rebase, lookup_ok:, existing:)
        card = Hive::Babysitter::CommentCard.render_rebase_conflict(
          pr: @pr,
          status: status,
          rebase_result: rebase
        )
        comment_result = Hive::Babysitter::GhOps.upsert_pr_comment(
          repo_root: worktree_path,
          pr_number: number,
          body: card,
          cfg: @cfg,
          dry_run: @dry_run,
          viewer_cache: @viewer_cache,
          existing_comment: lookup_ok ? existing : :lookup
        )
        emit_comment_event(comment_result, verdict: "NEEDS_POLISH")
      end

      def checks_green_or_queued?(checks)
        Array(checks).all? do |entry|
          next true unless entry.is_a?(Hash)

          conclusion = entry["conclusion"].to_s.upcase
          state = entry["state"].to_s.upcase
          status = entry["status"].to_s.upcase

          # Fail a hard-failed check out first, even when a retry is queued
          # (conclusion=FAILURE + status=QUEUED). Without this, the
          # "still progressing" branch below would read a re-queued failing
          # check as green and the repair agent would never run.
          next false if Hive::Gh::FAILING_CHECK_CONCLUSIONS.include?(conclusion)
          next false if state == "FAILURE"

          %w[SUCCESS NEUTRAL SKIPPED].include?(conclusion) ||
            %w[SUCCESS].include?(state) ||
            %w[QUEUED PENDING IN_PROGRESS].include?(status) ||
            %w[PENDING EXPECTED].include?(state)
        end
      end

      def checks_pending?(checks)
        entries = Array(checks)
        return false if entries.any? do |entry|
          next false unless entry.is_a?(Hash)

          Hive::Gh::FAILING_CHECK_CONCLUSIONS.include?(entry["conclusion"].to_s.upcase) ||
            entry["state"].to_s.upcase == "FAILURE"
        end

        entries.any? do |entry|
          next false unless entry.is_a?(Hash)

          %w[QUEUED PENDING IN_PROGRESS].include?(entry["status"].to_s.upcase) ||
            %w[PENDING EXPECTED].include?(entry["state"].to_s.upcase)
        end
      end

      def agent_profile
        @agent_profile ||= Hive::AgentProfiles.lookup(
          @cfg.dig("babysitter", "agent") || @cfg.dig("execute", "agent") || "claude",
          cfg: @cfg
        )
      end

      # A provider usage limit or transient operational/capacity error is not a
      # repair failure: nothing about the PR needs a human, and retrying
      # immediately into the same wall wastes spawns. Hold this provider's
      # spawns for the project: quota/rate limits use the hourly AgentLimit
      # cooldown, while transient provider/preflight errors use a short
      # backoff so the next poll can recover automatically.
      def limit_hold_path
        File.join(@project.fetch("hive_state_path"), "babysitter", LIMIT_HOLD_FILE)
      end

      def limit_holds
        data = JSON.parse(File.read(limit_hold_path))
        data.is_a?(Hash) ? data : {}
      rescue Errno::ENOENT, JSON::ParserError
        {}
      end

      def active_provider_hold
        hold = limit_holds[agent_profile.name.to_s]
        return nil unless hold.is_a?(Hash)

        if hold["outcome"] == "provider_error"
          return hold if Time.now.utc < Time.iso8601(hold["hold_until"].to_s)
        else
          limited_at = Time.iso8601(hold["limited_at"].to_s)
          return hold unless Hive::AgentLimit.retry_due?(limited_at: limited_at)
        end
        nil
      rescue ArgumentError
        nil
      end

      def hold_for_provider(hold, started)
        outcome = hold["outcome"] == "provider_error" ? :provider_error : :limits_reached
        Hive::Babysitter::Events.emit(
          project: @project,
          pr: number,
          action: "skipped",
          outcome: outcome.to_s,
          duration_ms: duration_ms(started),
          provider: agent_profile.name.to_s,
          reason: hold["reason"],
          retry_after: hold["retry_after"]
        )
        outcome
      end

      def record_provider_hold(result, outcome, classification:)
        return if @dry_run

        holds = limit_holds
        provider = agent_profile.name.to_s
        if outcome == :limits_reached
          holds[provider] = {
            "limited_at" => Time.now.utc.iso8601,
            "retry_after" => result[:retry_at] || Hive::AgentLimit.retry_after(text: classification.retry_after_text),
            "outcome" => "limits_reached",
            "reason" => classification.reason,
            "message" => classification.message
          }.compact
        elsif outcome == :provider_error
          now = Time.now.utc
          hold_until = (now + TRANSIENT_HOLD_COOLDOWN_SEC).iso8601
          holds[provider] = {
            "limited_at" => now.iso8601,
            "hold_until" => hold_until,
            "retry_after" => hold_until,
            "outcome" => "provider_error",
            "reason" => classification.reason,
            "message" => classification.message
          }.compact
        else
          return unless holds.delete(provider)
        end
        FileUtils.mkdir_p(File.dirname(limit_hold_path))
        Hive::AtomicFile.write(limit_hold_path, "#{JSON.pretty_generate(holds)}\n")
      end

      def spawn_agent(worktree_path, context)
        task = babysitter_task(worktree_path)
        profile = agent_profile
        prompt = render_prompt(worktree_path, context)
        spawn = lambda do
          return :shutdown unless admission_open?

          Hive::Stages::Base.spawn_agent(
            task,
            prompt: prompt,
            max_budget_usd: budget_usd,
            timeout_sec: timeout_sec,
            add_dirs: [ worktree_path ],
            cwd: worktree_path,
            log_label: "babysitter-pr-#{number}",
            profile: profile,
            cfg: @cfg,
            **Hive::Stages::Base.model_launch_arguments(
              @cfg, "babysitter", profile,
              current: Hive::Stages::Base.model_routing_current(@cfg["babysitter"])
            ),
            status_mode: :exit_code_only,
            terminate_on_parent_signal: false,
            mcp_scope: "babysitter",
            # A live fixer merges and rebases with real git, so pin rerere
            # off (Hive::GitConfigPins). A dry-run's git is the PATH stub:
            # GitPolicy refuses any GIT_CONFIG_COUNT that is not 0 and only
            # passes reads through, with global and system config disabled.
            # Pinning there would make the stub refuse every read, and
            # relaxing that check for Hive's entries would weaken it.
            pin_git_config: !@dry_run
          )
        end
        @dry_run ? Hive::Babysitter::DryRunEnv.with_env(worktree_path, &spawn) : spawn.call
      end

      def babysitter_task(_worktree_path)
        folder = File.join(@project.fetch("hive_state_path"), "babysitter", "pr-#{number}")
        FileUtils.mkdir_p(folder)
        state_file = File.join(folder, "task.md")
        File.write(state_file, "# Babysitter PR #{number}\n") unless File.exist?(state_file)
        Hive::Reviewers::SyntheticTask.new(
          folder: folder,
          state_file: state_file,
          log_dir: File.join(folder, "logs"),
          stage_name: "babysitter",
          project_root: @project.fetch("path")
        )
      end

      def render_prompt(worktree_path, context)
        head_ref = @pr.fetch("headRefName")
        base_ref = @pr.fetch("baseRefName")
        bindings = Hive::Stages::Base::TemplateBindings.new(
          pr_number: number,
          pr_url: @pr["url"],
          head_ref: head_ref,
          base_ref: base_ref,
          # Escape shell syntax and qualify refs so Git cannot parse branch
          # names as options or force refspecs. Keep raw names for display.
          head_ref_fetch_sh: Shellwords.escape("refs/heads/#{head_ref}:refs/remotes/origin/#{head_ref}"),
          head_ref_branch_sh: Shellwords.escape("refs/heads/#{head_ref}"),
          head_ref_remote_sh: Shellwords.escape("refs/remotes/origin/#{head_ref}"),
          failing_jobs: context.failing_jobs,
          mergeable_state: context.mergeable_state,
          dry_run: @dry_run,
          worktree_path: worktree_path,
          user_supplied_tag: Hive::Stages::Base.user_supplied_tag,
          budget_minutes: budget_minutes,
          budget_usd: budget_usd,
          diff_stat: context.diff_stat,
          base_sha: context.base_sha,
          merge_base: context.merge_base,
          ahead: context.ahead,
          behind: context.behind
        )
        Hive::Stages::Base.render("babysitter_pr_fix_prompt.md.erb", bindings)
      end

      def outcome_for(result, worktree_path = nil, classification: Hive::Babysitter::FailureClassifier.classify(result))
        # Never a limit hold: the configured babysitter model is refused, so
        # give up on the PR with the operator-facing fix in the comment.
        return :model_unsupported if Hive::Babysitter::FailureClassifier.model_unsupported?(result)
        return classification.outcome if classification
        return :timeout if result[:status] == :timeout || result[:timed_out]
        return :budget_exhausted if budget_exhausted?(result)
        if @dry_run && result[:status] == :ok
          return :dry_run if worktree_path && File.exist?(File.join(worktree_path, ".babysitter-dry-run-plan.md"))

          return :failure
        end
        return :success if result[:status] == :ok

        :failure
      end

      def budget_exhausted?(result)
        status = result[:status]
        reason = result[:reason].to_s
        %i[budget_exceeded budget_exhausted].include?(status) ||
          reason == "budget_exceeded" ||
          reason == "budget_exhausted" ||
          result[:failure_origin].to_s == "budget_exhausted"
      end

      def emit_agent_event(outcome, started, classification: nil)
        event_outcome = case outcome
        when :success then "success"
        when :dry_run then "dry_run"
        when :timeout then "timeout"
        when :budget_exhausted then "budget_exhausted"
        when :limits_reached then "limits_reached"
        when :provider_error then "provider_error"
        when :model_unsupported then "model_unsupported"
        else "failure"
        end
        attrs = {}
        if classification
          attrs[:provider] = agent_profile.name.to_s
          attrs[:reason] = classification.reason
          attrs[:message] = classification.message unless classification.message.empty?
        end
        Hive::Babysitter::Events.emit(
          project: @project,
          pr: number,
          action: outcome == :dry_run ? "dry_run" : "agent-fix",
          outcome: event_outcome,
          duration_ms: duration_ms(started),
          **attrs
        )
      end

      def give_up(worktree_path, result, outcome, started, status: nil, context: nil)
        label_result = Hive::Babysitter::GhOps.add_label(
          worktree_path,
          number,
          Hive::Babysitter::GhOps::GIVE_UP_LABEL,
          cfg: @cfg,
          dry_run: @dry_run
        )
        emit_label_event("label-apply", label_result)

        body = Hive::Babysitter::CommentCard.render_repair_escalation(
          outcome: outcome,
          result: result,
          pr: @pr,
          status: status,
          context: context,
          label_applied: label_result.success?,
          budget_minutes: budget_minutes
        )
        comment_result = Hive::Babysitter::GhOps.upsert_pr_comment(
          repo_root: worktree_path,
          pr_number: number,
          body: body,
          cfg: @cfg,
          dry_run: @dry_run,
          viewer_cache: @viewer_cache
        )
        emit_comment_event(comment_result, verdict: "NEEDS_POLISH")

        give_up_outcome =
          if @dry_run
            # No real-world give-up happens in dry-run; tag it dry_run so an
            # audit grep of events.jsonl for genuine give-ups stays accurate.
            "dry_run"
          else
            case outcome
            when :timeout then "timeout"
            when :budget_exhausted then "budget_exhausted"
            when :model_unsupported then "model_unsupported"
            else "failure"
            end
          end
        Hive::Babysitter::Events.emit(
          project: @project,
          pr: number,
          action: "give-up",
          outcome: give_up_outcome,
          duration_ms: duration_ms(started)
        )
      end

      def emit_label_event(action, label_result)
        label_error = [ label_result.stderr, label_result.stdout ].map { |value| value.to_s.strip }.find { |value| !value.empty? }
        Hive::Babysitter::Events.emit(
          project: @project,
          pr: number,
          action: action,
          outcome: @dry_run ? "dry_run" : (label_result.success? ? "success" : "failure"),
          message: label_result.success? ? nil : bounded_event_message(label_error)
        )
      end

      def emit_comment_event(comment_result, verdict: nil)
        outcome = if @dry_run
          "dry_run"
        elsif comment_result.respond_to?(:unchanged?) && comment_result.unchanged?
          "unchanged"
        elsif comment_result.success?
          "success"
        else
          "failure"
        end
        comment_error = [ comment_result.stderr, comment_result.stdout ].map { |value| value.to_s.strip }.find { |value| !value.empty? }
        Hive::Babysitter::Events.emit(
          project: @project,
          pr: number,
          action: "pr-comment",
          outcome: outcome,
          verdict: @dry_run || !comment_result.success? ? nil : verdict,
          message: comment_result.success? ? nil : bounded_event_message(comment_error)
        )
      end

      def bounded_event_message(error)
        error && Hive::SecretPatterns.redact(error).byteslice(0, 500).to_s.scrub("")
      end

      def budget_minutes
        @cfg.dig("babysitter", "budget_minutes").to_i
      end

      def timeout_sec
        budget_minutes * 60
      end

      def budget_usd
        @cfg.dig("babysitter", "budget_usd").to_i
      end

      def duration_ms(started)
        ((Time.now - started) * 1000).to_i
      end
    end
  end
end
