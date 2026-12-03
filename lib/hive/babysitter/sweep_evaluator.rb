require "date"
require "json"
require "time"
require "yaml"
require "hive/babysitter/comment_card"
require "hive/config"
require "hive/gh"

module Hive
  module Babysitter
    # Deterministic, zero-LLM 6-verdict PR sweep evaluator.
    # Precedence (highest wins):
    #   UNSAFE_DEP > SUPERSEDED > NEEDS_REDESIGN > NEEDS_POLISH > STALE_WAIT > READY_TO_MERGE
    class SweepEvaluator
      VERDICTS = %w[
        UNSAFE_DEP
        SUPERSEDED
        NEEDS_REDESIGN
        NEEDS_POLISH
        STALE_WAIT
        READY_TO_MERGE
      ].freeze

      BOT_AUTHORS = %w[
        dependabot[bot]
        app/dependabot
        renovate[bot]
        app/renovate
        github-actions[bot]
        app/github-actions
      ].freeze

      SUPPLY_CHAIN_PATHS = %w[
        .github/workflows/**
        .github/actions/**
        packaging/**
        install.sh
        Dockerfile*
        **/Dockerfile*
      ].freeze

      WORKFLOW_PATH_RE = %r{\A\.github/workflows/[^/]+\.ya?ml\z}i
      FULL_OID_RE = /\A[0-9a-f]{40,64}\z/i
      PR_TRIGGER_KEYS = %w[pull_request].freeze
      CLEAN_MERGE_STATES = %w[CLEAN HAS_HOOKS].freeze
      GLOB_FLAGS = File::FNM_PATHNAME | File::FNM_EXTGLOB | File::FNM_DOTMATCH
      SIZE_EXEMPT_LABEL = "size/accepted-large".freeze
      GIVE_UP_THRESHOLD = 3
      REDESIGN_CONFLICT_FILES = 15
      REDESIGN_BEHIND_COMMITS = 200
      EVENTS_TAIL_BYTES = 512 * 1024
      SECONDS_PER_DAY = 86_400

      Result = Struct.new(
        :verdict,
        :headline,
        :detail,
        :next_action,
        :evidence,
        :deterministic_proof,
        :sensitive_paths,
        :signals,
        :close_eligible_verdict,
        keyword_init: true
      )

      class << self
        def path_matches_glob?(pattern, path)
          pat = pattern.to_s
          target = path.to_s
          File.fnmatch?(pat, target, GLOB_FLAGS) ||
            (pat.end_with?("/**") && File.fnmatch?("#{pat}/*", target, GLOB_FLAGS))
        end

        def author_login(pr)
          author = pr["author"]
          author.is_a?(Hash) ? author["login"].to_s.strip : author.to_s.strip
        end

        def bot_author?(pr)
          BOT_AUTHORS.include?(author_login(pr).downcase)
        end

        def unsafe_dep_findings(pr:, status:, changed_files:, repo_root:, sweep_cfg:,
                                required_checks: [], cfg: nil, head_commit: nil, identity: nil)
          files = Array(changed_files).map { |path| path.to_s.strip }.reject(&:empty?).uniq
          reported_changed_files = pr["changedFiles"].to_i
          changed_files_truncated = reported_changed_files > files.size
          patterns = Array(
            sweep_cfg&.dig("sensitive_paths") ||
            Hive::Config::DEFAULTS.dig("babysitter", "sweep", "sensitive_paths")
          )

          sensitive = files.select { |path| patterns.any? { |pat| path_matches_glob?(pat, path) } }
          tag_only = files.filter_map do |path|
            next unless WORKFLOW_PATH_RE.match?(path)

            inspect_workflow_blind_spot(
              path,
              repo_root: repo_root,
              head_commit: head_commit,
              cfg: cfg,
              identity: identity
            )
          end
          bot_paths = if bot_author?(pr)
            files.select { |path| SUPPLY_CHAIN_PATHS.any? { |pat| path_matches_glob?(pat, path) } }
          else
            []
          end

          rollup = rollup_entries(status, pr)
          reported_names = rollup.filter_map { |entry| (entry["name"] || entry["context"]).to_s.strip }.reject(&:empty?)
          missing_required = Array(required_checks).reject { |name| reported_names.include?(name) }

          {
            sensitive_paths: sensitive,
            tag_only_workflows: tag_only,
            bot_supply_chain_paths: bot_paths,
            missing_required_checks: missing_required,
            changed_files_truncated: changed_files_truncated,
            all_paths: (sensitive + tag_only.map { |entry| entry[:path] } + bot_paths).uniq
          }
        end

        def auto_rebase_blocked_paths(pr:, status:, changed_files:, repo_root:, sweep_cfg:, cfg: nil, identity: nil)
          head_oid = (status && status["headRefOid"]) || pr["headRefOid"]
          head_commit = FULL_OID_RE.match?(head_oid.to_s) ? head_oid.to_s : nil
          findings = unsafe_dep_findings(
            pr: pr,
            status: status,
            changed_files: changed_files,
            repo_root: repo_root,
            sweep_cfg: sweep_cfg,
            required_checks: [],
            cfg: cfg,
            head_commit: head_commit,
            identity: identity
          )
          paths = findings.fetch(:all_paths)
          if findings[:changed_files_truncated]
            inspected = Array(changed_files).map { |path| path.to_s.strip }.reject(&:empty?).uniq.size
            reported = pr["changedFiles"].to_i
            paths = (paths + [ "(truncated file list: #{inspected}/#{reported} files)" ]).uniq
          end
          paths
        end

        def rollup_entries(status, pr = nil)
          raw = (status && status["statusCheckRollup"]) || (pr && pr["statusCheckRollup"])
          Array(raw).select { |entry| entry.is_a?(Hash) }
        end

        private

        def inspect_workflow_blind_spot(path, repo_root:, head_commit:, cfg:, identity:)
          content = read_workflow_content(
            path,
            repo_root: repo_root,
            head_commit: head_commit,
            cfg: cfg,
            identity: identity
          )
          return { path: path, triggers: [ "unreadable" ] } if content.nil?

          doc = YAML.safe_load(content, permitted_classes: [ Date, Time ], aliases: true)
          return { path: path, triggers: [ "unreadable" ] } unless doc.is_a?(Hash)

          triggers = doc.key?("on") ? doc["on"] : doc[true]
          return { path: path, triggers: [ "unreadable" ] } if triggers.nil?

          trigger_names = extract_trigger_names(triggers)
          return nil if trigger_names.any? { |name| PR_TRIGGER_KEYS.include?(name) }

          trigger_names = [ "none" ] if trigger_names.empty?
          { path: path, triggers: trigger_names }
        rescue Psych::Exception
          { path: path, triggers: [ "unreadable" ] }
        end

        def read_workflow_content(path, repo_root:, head_commit:, cfg:, identity:)
          return nil unless FULL_OID_RE.match?(head_commit.to_s)

          out, _err, status = Hive::Gh.capture3(
            "git", "show", "#{head_commit}:#{path}",
            chdir: repo_root,
            cfg: cfg
          )
          return out if status.success?

          Hive::Gh.pr_file_content(
            repo_root,
            path: path,
            ref: head_commit,
            cfg: cfg,
            identity: identity
          )
        rescue Hive::GhError
          nil
        end

        def extract_trigger_names(triggers)
          case triggers
          when String
            [ triggers.strip.downcase ]
          when Array
            triggers.map { |item| item.to_s.strip.downcase }.reject(&:empty?)
          when Hash
            triggers.flat_map { |key, value| format_trigger_hash_entry(key, value) }
          else
            []
          end
        end

        def format_trigger_hash_entry(key, value)
          name = key.to_s.strip.downcase
          if name == "push" && value.is_a?(Hash) && (value.key?("tags") || value.key?("tags-ignore"))
            [ "push.tags" ]
          else
            [ name ]
          end
        end
      end

      def initialize(project_entry:, cfg:, now: Time.now.utc, identity: nil)
        @project_entry = project_entry
        @repo_root = project_entry.fetch("path")
        @cfg = cfg || {}
        @sweep_cfg = Hive::Config.deep_merge(
          Hive::Config.deep_dup(default_sweep_cfg),
          @cfg.dig("babysitter", "sweep") || {}
        )
        @now = now.utc
        @identity = identity
      end

      def evaluate(pr:, status: nil, changed_files: [], correlation: nil, required_checks: [])
        signals = collect_signals(
          pr: pr,
          status: status,
          changed_files: changed_files,
          correlation: correlation,
          required_checks: required_checks
        )

        return build_unsafe_dep(signals) if high_precedence_unsafe_dep?(signals)
        return build_superseded(signals) if signals[:superseded_proof]
        return build_needs_redesign(signals) if redesign_reasons(signals).any?
        return build_needs_polish(signals) if polish_reasons(signals).any?
        return build_stale_wait(signals) if stale_wait_reasons(signals).any?

        build_final_readiness(signals)
      end

      private

      def default_sweep_cfg
        Hive::Config::DEFAULTS.dig("babysitter", "sweep")
      end

      def collect_signals(pr:, status:, changed_files:, correlation:, required_checks:)
        head_sha = (status && status["headRefOid"]) || pr["headRefOid"] || "unknown"
        base_ref = (status && status["baseRefName"]) || pr["baseRefName"] || "main"
        mergeable = ((status && status["mergeable"]) || pr["mergeable"]).to_s.upcase
        merge_state = ((status && status["mergeStateStatus"]) || pr["mergeStateStatus"]).to_s.upcase
        rollup = self.class.rollup_entries(status, pr)
        checks = CommentCard.summarize_checks(rollup)
        additions = pr["additions"].to_i
        deletions = pr["deletions"].to_i
        changed_lines = additions + deletions
        files_count = pr["changedFiles"].nil? ? Array(changed_files).size : pr["changedFiles"].to_i
        git_info = inspect_git(
          base_ref: base_ref,
          head_ref: pr["headRefName"].to_s,
          head_oid: head_sha,
          pr_number: pr["number"],
          changed_files_count: files_count,
          changed_lines: changed_lines
        )
        workflow_head_commit = git_info[:head_commit] || (FULL_OID_RE.match?(head_sha.to_s) ? head_sha.to_s : nil)
        unsafe = self.class.unsafe_dep_findings(
          pr: pr,
          status: status,
          changed_files: changed_files,
          repo_root: @repo_root,
          sweep_cfg: @sweep_cfg,
          required_checks: required_checks,
          cfg: @cfg,
          head_commit: workflow_head_commit,
          identity: @identity
        )
        superseded_proof = if correlation&.archived_superseded?
          {
            kind: "hive_archive",
            slug: correlation.slug,
            stage: correlation.stage,
            reason: correlation.closure_reason
          }
        else
          git_info[:superseded_proof]
        end

        labels = extract_labels(pr)

        {
          pr: pr,
          status: status,
          base_ref: base_ref,
          head_sha: head_sha,
          mergeable: mergeable,
          merge_state: merge_state,
          rollup: rollup,
          checks: checks,
          checks_failing: rollup_has_failure?(rollup),
          checks_pending: rollup_has_pending?(rollup),
          all_checks_green: rollup.any? && !rollup_has_failure?(rollup) && !rollup_has_pending?(rollup) && rollup_all_passed?(rollup),
          review_decision: (pr["reviewDecision"] || (status && status["reviewDecision"])).to_s.upcase,
          labels: labels,
          is_draft: pr["isDraft"] == true,
          is_fork: pr["isCrossRepository"] == true,
          author: self.class.author_login(pr),
          changed_files: Array(changed_files).map(&:to_s),
          changed_files_count: files_count,
          additions: additions,
          deletions: deletions,
          changed_lines: changed_lines,
          age_days: compute_age_days(pr["updatedAt"] || pr["createdAt"]),
          give_up_count: count_give_ups(pr["number"]),
          behind: git_info[:behind],
          ahead: git_info[:ahead],
          correlation: correlation,
          required_checks: Array(required_checks),
          unsafe: unsafe,
          superseded_proof: superseded_proof
        }
      end

      def high_precedence_unsafe_dep?(signals)
        unsafe = signals[:unsafe]
        unsafe[:sensitive_paths].any? ||
          unsafe[:tag_only_workflows].any? ||
          unsafe[:bot_supply_chain_paths].any? ||
          unsafe[:changed_files_truncated]
      end

      def build_unsafe_dep(signals, zero_checks_only: false, missing_required_only: false)
        unsafe = signals[:unsafe]
        evidence = []
        detail_parts = []

        if unsafe[:tag_only_workflows].any?
          wf = unsafe[:tag_only_workflows].first
          triggers = wf[:triggers].join(", ")
          detail_parts << "Modifies non-PR-triggered workflow `#{wf[:path]}` (#{triggers}); PR CI passed without exercising it."
          unsafe[:tag_only_workflows].each do |entry|
            entry_triggers = entry[:triggers].join(", ")
            evidence << "**Blind-spot workflow:** `#{entry[:path]}` triggers on `#{entry_triggers}` (omits `pull_request`)."
          end
        end

        if unsafe[:sensitive_paths].any?
          paths_str = unsafe[:sensitive_paths].first(3).map { |p| "`#{p}`" }.join(", ")
          detail_parts << "Touches sensitive path(s) #{paths_str}." if detail_parts.empty?
          unsafe[:sensitive_paths].each do |path|
            evidence << "**Sensitive path:** `#{path}` matches `babysitter.sweep.sensitive_paths`."
          end
        end

        if unsafe[:bot_supply_chain_paths].any?
          paths_str = unsafe[:bot_supply_chain_paths].first(3).map { |p| "`#{p}`" }.join(", ")
          detail_parts << "Bot author `#{signals[:author]}` modifies CI/supply-chain file(s) #{paths_str}." if detail_parts.empty?
          evidence << "**Bot supply-chain edit:** `#{signals[:author]}` modifies #{paths_str}."
        end

        if unsafe[:changed_files_truncated]
          inspected = signals[:changed_files].size
          reported = signals[:changed_files_count]
          if detail_parts.empty?
            detail_parts << "Changed-file list truncated (#{inspected}/#{reported} files inspected); failing closed."
          end
          evidence << "**Truncated file list:** Inspected #{inspected} of #{reported} changed files; " \
                      "cannot rule out sensitive or workflow paths."
        end

        if (missing_required_only || (!signals[:is_draft] && !signals[:checks_pending] && signals[:rollup].any?)) &&
           unsafe[:missing_required_checks].any?
          missing_str = unsafe[:missing_required_checks].first(5).map { |c| "`#{c}`" }.join(", ")
          detail_parts << "Missing required status check(s): #{missing_str}." if detail_parts.empty?
          evidence << "**Missing required checks:** #{missing_str} not present in `statusCheckRollup`."
        end

        if zero_checks_only
          detail_parts << "No CI checks reported (`statusCheckRollup` is empty); cannot verify merge safety."
          evidence << "**Zero CI checks:** `statusCheckRollup` reported 0 check runs."
        end

        evidence << diff_footprint_evidence(signals)
        evidence << "**Close eligibility:** Blocked (`UNSAFE_DEP` is never auto-closed)."

        build_result(
          verdict: "UNSAFE_DEP",
          headline: "Needs maintainer review",
          detail: detail_parts.join(" "),
          next_action: "Audit the modified workflow, sensitive paths, or missing CI checks manually before merging.",
          evidence: evidence,
          deterministic_proof: nil,
          sensitive_paths: unsafe[:all_paths],
          signals: signals
        )
      end

      def build_superseded(signals)
        proof = signals[:superseded_proof]
        base = signals[:base_ref]
        detail, proof_line = case proof[:kind]
        when "hive_archive"
          [
            "Correlated Hive task `#{proof[:slug]}` is already archived in `#{proof[:stage]}` (`#{proof[:reason]}`).",
            "**Hive archive proof:** `.hive-state/stages/#{proof[:stage]}/#{proof[:slug]}` closed as `#{proof[:reason]}`."
          ]
        when "git_ancestor"
          [
            "PR head `#{proof[:head_commit][0, 7]}` is already an ancestor of `#{base}` (`#{proof[:base_commit][0, 7]}`).",
            "**Git ancestry proof:** `git merge-base --is-ancestor #{proof[:head_commit][0, 7]} #{proof[:base_commit][0, 7]}` succeeded."
          ]
        when "git_cherry"
          [
            "All #{proof[:matched_commits]} PR commit patch-id(s) are already applied on `#{base}`.",
            "**Git cherry proof:** `git cherry` matched all #{proof[:matched_commits]} commit(s) as already on `#{base}` (`-`)."
          ]
        else
          [
            "Merging PR head into `#{base}` produces an empty effective diff (`#{proof[:tree_oid][0, 7]}`).",
            "**Git merge-tree proof:** `git merge-tree --write-tree` matched `#{base}^{tree}` (`#{proof[:tree_oid][0, 7]}`)."
          ]
        end

        evidence = [ proof_line, diff_footprint_evidence(signals) ]

        build_result(
          verdict: "SUPERSEDED",
          headline: "Already delivered on #{base}",
          detail: detail,
          next_action: "Verify no remaining follow-up work is needed on this branch and close the PR.",
          evidence: evidence,
          deterministic_proof: proof,
          sensitive_paths: signals[:unsafe][:all_paths],
          signals: signals
        )
      end

      def redesign_reasons(signals)
        reasons = []
        max_lines = @sweep_cfg["max_changed_lines"].to_i
        if signals[:changed_lines] > max_lines && !has_label?(signals[:labels], SIZE_EXEMPT_LABEL)
          reasons << "Diff size is #{signals[:changed_lines]} lines " \
                     "(+#{signals[:additions]}/-#{signals[:deletions]}), exceeding limit " \
                     "#{max_lines} (exempt with `#{SIZE_EXEMPT_LABEL}`)."
        end
        if signals[:give_up_count] >= GIVE_UP_THRESHOLD
          reasons << "Automated repair gave up #{signals[:give_up_count]} times across ticks (`>= #{GIVE_UP_THRESHOLD}`)."
        end
        if conflicting?(signals[:mergeable], signals[:merge_state])
          if signals[:changed_files_count] > REDESIGN_CONFLICT_FILES
            reasons << "Conflicting PR spans #{signals[:changed_files_count]} files (`> #{REDESIGN_CONFLICT_FILES}`)."
          elsif signals[:behind] && signals[:behind] > REDESIGN_BEHIND_COMMITS
            reasons << "Conflicting PR is #{signals[:behind]} commits behind `#{signals[:base_ref]}` (`> #{REDESIGN_BEHIND_COMMITS}`)."
          end
        end
        reasons
      end

      def build_needs_redesign(signals)
        reasons = redesign_reasons(signals)
        evidence = reasons.map { |reason| "**Redesign trigger:** #{reason}" }
        evidence << diff_footprint_evidence(signals)

        build_result(
          verdict: "NEEDS_REDESIGN",
          headline: "Scope or divergence needs human redesign",
          detail: reasons.first,
          next_action: "Split, rebase cleanly from a fresh branch, or apply `#{SIZE_EXEMPT_LABEL}` if the large diff is intentional.",
          evidence: evidence,
          deterministic_proof: nil,
          sensitive_paths: signals[:unsafe][:all_paths],
          signals: signals
        )
      end

      def polish_reasons(signals)
        reasons = []
        if signals[:checks_failing]
          names = signals[:checks][:failing_names].first(3).map { |n| "`#{n}`" }.join(", ")
          reasons << "Failing CI checks: #{names}."
        end
        if conflicting?(signals[:mergeable], signals[:merge_state])
          reasons << "PR has merge conflicts (`#{signals[:mergeable]}` / `#{signals[:merge_state]}`)."
        end
        if signals[:merge_state] == "BEHIND" && auto_rebase_disabled?
          reasons << "Branch is `BEHIND` `#{signals[:base_ref]}` with `babysitter.auto_rebase: false`."
        end
        if signals[:review_decision] == "CHANGES_REQUESTED"
          reasons << "Reviewer requested changes (`CHANGES_REQUESTED`)."
        end
        reasons
      end

      def build_needs_polish(signals)
        reasons = polish_reasons(signals)
        evidence = reasons.map { |reason| "**Polish item:** #{reason}" }
        evidence << diff_footprint_evidence(signals)

        build_result(
          verdict: "NEEDS_POLISH",
          headline: "Checks or review feedback need fixes",
          detail: reasons.join(" "),
          next_action: "Address failing checks, merge conflicts, or requested review changes and push an update.",
          evidence: evidence,
          deterministic_proof: nil,
          sensitive_paths: signals[:unsafe][:all_paths],
          signals: signals
        )
      end

      def stale_wait_reasons(signals)
        reasons = []
        corr = signals[:correlation]
        if corr&.stalled_review?
          marker_note = corr.marker_summary || corr.marker.to_s.upcase
          reasons << "Correlated Hive task `#{corr.slug}` is stalled in `6-review` (`#{marker_note}`); inspect with `#{corr.recovery_command}`."
        end

        age = signals[:age_days]
        if signals[:is_draft] && age && age >= draft_stale_days
          reasons << "Draft PR has been inactive for #{age}d (`>= #{draft_stale_days}d` threshold)."
        elsif !signals[:is_draft] && age && age >= stale_days
          reasons << "PR has been inactive for #{age}d (`>= #{stale_days}d` threshold)."
        end

        if signals[:is_fork] && fork_waiting_on_contributor?(signals)
          reasons << "Cross-repository fork PR is waiting on contributor update or workflow approval."
        end
        reasons
      end

      def build_stale_wait(signals, fallback_reason: nil)
        reasons = stale_wait_reasons(signals)
        reasons << fallback_reason if reasons.empty? && fallback_reason
        corr = signals[:correlation]
        next_action = if corr&.stalled_review?
          "Inspect stalled review task with `#{corr.recovery_command}` and resume or archive it."
        elsif signals[:is_fork]
          "Ping the fork contributor to update the branch or approve workflow runs."
        elsif signals[:is_draft]
          "Mark the draft PR ready for review once complete, or close it if no longer needed."
        else
          "Confirm whether this PR is still active, push an update, or close it if abandoned."
        end

        evidence = reasons.map { |reason| "**Wait signal:** #{reason}" }
        evidence << diff_footprint_evidence(signals)

        build_result(
          verdict: "STALE_WAIT",
          headline: corr&.stalled_review? ? "Stalled Hive review task" : "Waiting on activity or checks",
          detail: reasons.first,
          next_action: next_action,
          evidence: evidence,
          deterministic_proof: nil,
          sensitive_paths: signals[:unsafe][:all_paths],
          signals: signals
        )
      end

      def build_final_readiness(signals)
        return build_stale_wait(signals, fallback_reason: "Draft PR is still in progress.") if signals[:is_draft]
        return build_stale_wait(signals, fallback_reason: "CI checks are still pending.") if signals[:checks_pending]
        return build_unsafe_dep(signals, zero_checks_only: true) if signals[:rollup].empty?
        if signals[:unsafe][:missing_required_checks].any?
          return build_unsafe_dep(signals, missing_required_only: true)
        end

        if signals[:mergeable] == "MERGEABLE" &&
           CLEAN_MERGE_STATES.include?(signals[:merge_state]) &&
           signals[:all_checks_green]
          return build_result(
            verdict: "READY_TO_MERGE",
            headline: "Checks green & up to date",
            detail: "All reported checks passed on `#{CommentCard.short_head(signals[:head_sha])}`, " \
                    "cleanly mergeable onto `#{signals[:base_ref]}`, no sweep blockers detected.",
            next_action: "Ready for maintainer review and merge.",
            evidence: [ diff_footprint_evidence(signals) ],
            deterministic_proof: nil,
            sensitive_paths: [],
            signals: signals
          )
        end

        reason = if signals[:merge_state] == "BEHIND"
          "Branch is `BEHIND` `#{signals[:base_ref]}` and awaiting auto-rebase."
        else
          mergeable_label = signals[:mergeable].empty? ? "UNKNOWN" : signals[:mergeable]
          state_label = signals[:merge_state].empty? ? "UNKNOWN" : signals[:merge_state]
          "Mergeability is `#{mergeable_label}` (`#{state_label}`); waiting on branch rules or status."
        end
        build_stale_wait(signals, fallback_reason: reason)
      end

      def build_result(verdict:, headline:, detail:, next_action:, evidence:,
                       deterministic_proof:, sensitive_paths:, signals:)
        allowed = Array(@sweep_cfg.dig("auto_close", "allowed_verdicts"))
        require_proof = @sweep_cfg.dig("auto_close", "require_deterministic_proof") != false
        close_eligible = verdict != "UNSAFE_DEP" &&
                         allowed.include?(verdict) &&
                         (!require_proof || !deterministic_proof.nil?)

        Result.new(
          verdict: verdict,
          headline: headline,
          detail: detail,
          next_action: next_action,
          evidence: evidence,
          deterministic_proof: deterministic_proof,
          sensitive_paths: sensitive_paths,
          signals: signals,
          close_eligible_verdict: close_eligible
        )
      end

      def inspect_git(base_ref:, head_ref:, head_oid:, pr_number:, changed_files_count: nil, changed_lines: nil)
        empty = { base_commit: nil, head_commit: nil, behind: nil, ahead: nil, superseded_proof: nil }
        return empty unless File.directory?(@repo_root)

        base_commit = resolve_base_commit(base_ref)
        head_commit = resolve_head_commit(head_oid: head_oid, head_ref: head_ref, pr_number: pr_number)
        unless base_commit && head_commit
          return empty.merge(base_commit: base_commit, head_commit: head_commit)
        end

        behind, ahead = rev_list_counts(base_commit, head_commit)
        proof = git_superseded_proof(
          base_commit,
          head_commit,
          changed_files_count: changed_files_count,
          changed_lines: changed_lines
        )
        {
          base_commit: base_commit,
          head_commit: head_commit,
          behind: behind,
          ahead: ahead,
          superseded_proof: proof
        }
      end

      def resolve_base_commit(base_ref)
        ref = base_ref.to_s.strip
        return nil if ref.empty?

        [ "refs/remotes/origin/#{ref}", "refs/heads/#{ref}" ].each do |candidate|
          oid = git_rev_parse_commit(candidate)
          return oid if oid
        end
        nil
      end

      def resolve_head_commit(head_oid:, head_ref:, pr_number:)
        expected = head_oid.to_s.strip
        if FULL_OID_RE.match?(expected)
          return git_rev_parse_commit(expected)
        end

        candidates = []
        candidates << "refs/remotes/origin/#{head_ref}" unless head_ref.empty?
        candidates << "refs/heads/#{head_ref}" unless head_ref.empty?
        candidates << "refs/hive-babysitter/pr-#{pr_number}" if pr_number
        candidates.each do |candidate|
          oid = git_rev_parse_commit(candidate)
          return oid if oid
        end
        nil
      end

      def git_rev_parse_commit(ref)
        out, _err, status = Hive::Gh.capture3(
          "git", "rev-parse", "--verify", "--quiet", "#{ref}^{commit}",
          chdir: @repo_root,
          cfg: @cfg
        )
        return nil unless status.success?

        oid = out.to_s.strip
        FULL_OID_RE.match?(oid) ? oid : nil
      rescue Hive::GhError
        nil
      end

      def rev_list_counts(base_commit, head_commit)
        out, _err, status = Hive::Gh.capture3(
          "git", "rev-list", "--left-right", "--count", "#{base_commit}...#{head_commit}",
          chdir: @repo_root,
          cfg: @cfg
        )
        return [ nil, nil ] unless status.success?

        parts = out.to_s.strip.split(/\s+/)
        return [ nil, nil ] unless parts.size == 2

        [ parts[0].to_i, parts[1].to_i ]
      rescue Hive::GhError
        [ nil, nil ]
      end

      def git_superseded_proof(base_commit, head_commit, changed_files_count: nil, changed_lines: nil)
        _out, _err, anc_status = Hive::Gh.capture3(
          "git", "merge-base", "--is-ancestor", head_commit, base_commit,
          chdir: @repo_root,
          cfg: @cfg
        )
        if anc_status.success?
          return { kind: "git_ancestor", base_commit: base_commit, head_commit: head_commit }
        end

        # Require `git merge-tree --write-tree` to cleanly equal `base^{tree}` before
        # trusting any supersession proof. This prevents false positives when a
        # cherry-picked commit was later reverted on `base` or when a PR contains
        # a merge commit carrying unique changes that `git cherry` ignores.
        tree_out, _tree_err, tree_status = Hive::Gh.capture3(
          "git", "merge-tree", "--write-tree", base_commit, head_commit,
          chdir: @repo_root,
          cfg: @cfg
        )
        return nil unless tree_status.success?

        merged_tree = tree_out.lines.first.to_s.strip
        base_tree_out, _bt_err, bt_status = Hive::Gh.capture3(
          "git", "rev-parse", "--verify", "--quiet", "#{base_commit}^{tree}",
          chdir: @repo_root,
          cfg: @cfg
        )
        base_tree = base_tree_out.to_s.strip
        return nil unless bt_status.success? && FULL_OID_RE.match?(merged_tree) && merged_tree == base_tree

        cherry_out, _cherry_err, cherry_status = Hive::Gh.capture3(
          "git", "cherry", base_commit, head_commit,
          chdir: @repo_root,
          cfg: @cfg
        )
        if cherry_status.success?
          lines = cherry_out.lines.map(&:strip).reject(&:empty?)
          if lines.any? && lines.all? { |line| line.start_with?("- ") }
            return {
              kind: "git_cherry",
              base_commit: base_commit,
              head_commit: head_commit,
              matched_commits: lines.size,
              tree_oid: base_tree
            }
          end
        end

        # Do not mistake an empty-commit WIP PR (0 files, 0 lines changed) for a
        # superseded PR just because its merged tree equals `base^{tree}`.
        return nil if changed_files_count.to_i.zero? && changed_lines.to_i.zero?

        {
          kind: "git_merge_tree",
          base_commit: base_commit,
          head_commit: head_commit,
          tree_oid: base_tree
        }
      rescue Hive::GhError
        nil
      end

      def count_give_ups(pr_number)
        return 0 unless pr_number

        path = File.join(hive_state_path, "babysitter", "events.jsonl")
        return 0 unless File.file?(path)

        tail = File.open(path, "rb") do |file|
          file.seek([ file.size - EVENTS_TAIL_BYTES, 0 ].max)
          file.read
        end
        target = pr_number.to_i
        count = 0
        tail.each_line do |line|
          record = JSON.parse(line)
          next unless record.is_a?(Hash) && record["pr"].to_i == target &&
                      record["action"] == "give-up" && record["outcome"] != "dry_run"

          count += 1
        rescue JSON::ParserError
          next
        end
        count
      rescue SystemCallError, IOError
        0
      end

      def hive_state_path
        path = @project_entry["hive_state_path"].to_s
        path.empty? ? File.join(@repo_root, ".hive-state") : path
      end

      def rollup_has_failure?(rollup)
        rollup.any? do |entry|
          conclusion = entry["conclusion"].to_s.upcase
          status = entry["status"].to_s.upcase
          state = entry["state"].to_s.upcase
          Hive::Gh::FAILING_CHECK_CONCLUSIONS.include?(conclusion) ||
            status == "FAILURE" ||
            CommentCard::FAILING_STATUS_STATES.include?(state)
        end
      end

      def rollup_has_pending?(rollup)
        rollup.any? do |entry|
          CommentCard::PENDING_STATUSES.include?(entry["status"].to_s.upcase) ||
            CommentCard::PENDING_STATES.include?(entry["state"].to_s.upcase)
        end
      end

      def rollup_all_passed?(rollup)
        rollup.all? do |entry|
          CommentCard::PASSING_CONCLUSIONS.include?(entry["conclusion"].to_s.upcase) ||
            entry["state"].to_s.upcase == "SUCCESS"
        end
      end

      def fork_waiting_on_contributor?(signals)
        signals[:is_draft] ||
          signals[:merge_state] == "BEHIND" ||
          signals[:merge_state] == "BLOCKED" ||
          signals[:rollup].empty? ||
          has_label?(signals[:labels], "babysitter/needs-human")
      end

      def conflicting?(mergeable, merge_state)
        mergeable == "CONFLICTING" || merge_state == "DIRTY"
      end

      def auto_rebase_disabled?
        @cfg.dig("babysitter", "auto_rebase") == false
      end

      def stale_days
        @sweep_cfg["stale_days"].to_i
      end

      def draft_stale_days
        @sweep_cfg["draft_stale_days"].to_i
      end

      def extract_labels(pr)
        Array(pr["labels"]).filter_map do |entry|
          name = entry.is_a?(Hash) ? entry["name"] : entry
          str = name.to_s.strip
          str.empty? ? nil : str
        end
      end

      def has_label?(labels, target)
        labels.any? { |label| label.casecmp?(target) }
      end

      def compute_age_days(timestamp)
        raw = timestamp.to_s.strip
        return nil if raw.empty?

        elapsed = @now - Time.parse(raw).utc
        [ (elapsed / SECONDS_PER_DAY).floor, 0 ].max
      rescue ArgumentError
        nil
      end

      def diff_footprint_evidence(signals)
        "**Diff footprint:** `#{signals[:changed_files_count]} file(s) changed, " \
        "+#{signals[:additions]}/-#{signals[:deletions]} lines`."
      end
    end
  end
end
