require "time"
require "hive/babysitter/comment_card"
require "hive/babysitter/events"
require "hive/babysitter/gh_ops"
require "hive/babysitter/state_correlator"
require "hive/config"
require "hive/gh"
require "hive/secret_patterns"

module Hive
  module Babysitter
    # Enforces all 9 mandatory auto-close gates re-verified live before calling
    # `GhOps.close_pr`:
    #   (1) Double opt-in (`sweep.enabled && !sweep.dry_run && auto_close.enabled && !cli_dry_run`)
    #   (2) Verdict in `auto_close.allowed_verdicts` (`UNSAFE_DEP` never auto-closed)
    #   (3) Deterministic git/archive proof when `require_deterministic_proof: true`
    #   (4) Two-phase proposal wait (default 24h; `headRefOid` & verdict unchanged)
    #   (5) Human-activity cooldown (default 72h; any non-bot commit/comment/review cancels proposal)
    #   (6) Label/author exemptions (`labels_ignore`, `keep-open`, `babysitter/keep-open`, `never_close_authors`)
    #   (7) `.hive-state/` & `borrowed_pr?` protection (active task, borrowed PR, or unreadable metadata aborts)
    #   (8) NEVER passes `--delete-branch`
    #   (9) Updates single status card in place to `⚫ Closed (<VERDICT>)` with commit proof + emits `sweep-close`
    class SweepCloseGuard
      PERMANENT_KEEP_OPEN_LABELS = %w[keep-open babysitter/keep-open].freeze
      VALID_PROOF_KINDS = %w[git_ancestor git_cherry git_merge_tree hive_archive].freeze
      GIT_PROOF_KINDS = %w[git_ancestor git_cherry git_merge_tree].freeze
      SECONDS_PER_HOUR = 3600

      Decision = Struct.new(
        :status,
        :reason,
        :proposal,
        :snapshot,
        :closed_card_body,
        :card_action,
        :error,
        keyword_init: true
      ) do
        def closed?
          status == :closed
        end

        def proposed?
          status == :proposed
        end
      end

      def initialize(project_entry:, cfg:, cli_dry_run: false, observe_only: false,
                     identity: nil, viewer_cache: nil, now: Time.now.utc, logger: nil)
        @project_entry = project_entry
        @repo_root = project_entry.fetch("path")
        @event_project = @project_entry.merge("hive_state_path" => hive_state_path)
        @cfg = cfg || {}
        @sweep_cfg = Hive::Config.deep_merge(
          Hive::Config.deep_dup(Hive::Config::DEFAULTS.dig("babysitter", "sweep")),
          @cfg.dig("babysitter", "sweep") || {}
        )
        @auto_close_cfg = @sweep_cfg.fetch("auto_close")
        @cli_dry_run = cli_dry_run == true
        @observe_only = observe_only == true
        @identity = identity
        @viewer_cache = viewer_cache || {}
        @now = now.utc
        @logger = logger
      end

      def double_opt_in_enabled?
        !@observe_only &&
          !@cli_dry_run &&
          @cfg.dig("babysitter", "dry_run") != true &&
          @sweep_cfg["enabled"] == true &&
          @sweep_cfg["dry_run"] == false &&
          @auto_close_cfg["enabled"] == true
      end

      def evaluate(pr:, result:, existing_proposal: nil, card_renderer: nil)
        pr_number = pr.fetch("number").to_i

        # Gate 1: strict double opt-in
        unless double_opt_in_enabled?
          retained = @auto_close_cfg["enabled"] == true ? existing_proposal : nil
          return Decision.new(status: :disabled, reason: disabled_reason, proposal: retained)
        end

        verdict = result.verdict.to_s

        # Gate 2: verdict in allowed_verdicts (`UNSAFE_DEP` never auto-closed)
        unless verdict_allowed?(verdict)
          reason = verdict == "UNSAFE_DEP" ? "unsafe_dep_never_closed" : "verdict_not_allowed"
          emit_close_blocked(pr_number, verdict: verdict, head_sha: result.signals[:head_sha], reason: reason) if existing_proposal
          return Decision.new(status: :blocked, reason: reason, proposal: nil)
        end

        # Gate 3 (pre-check): deterministic git/archive proof when required
        if require_deterministic_proof? && !valid_proof_shape?(result.deterministic_proof)
          emit_close_blocked(pr_number, verdict: verdict, head_sha: result.signals[:head_sha], reason: "missing_deterministic_proof")
          return Decision.new(status: :blocked, reason: "missing_deterministic_proof", proposal: nil)
        end

        # Live GitHub re-verification before proposal or close
        snapshot = fetch_live_snapshot(pr_number)
        if snapshot[:error]
          emit_close_gh_error(pr_number, verdict: verdict, message: snapshot[:error])
          return Decision.new(status: :blocked, reason: "gh_error", proposal: existing_proposal, error: snapshot[:error])
        end

        live_head = snapshot.fetch(:head_sha)
        live_base = snapshot[:base_ref].to_s.strip
        unless snapshot[:state] == "OPEN"
          return cancel_and_block(pr_number, verdict: verdict, head_sha: live_head, reason: "pr_not_open", snapshot: snapshot)
        end

        if live_head != result.signals[:head_sha].to_s
          return cancel_and_block(pr_number, verdict: verdict, head_sha: live_head, reason: "head_sha_changed", snapshot: snapshot)
        end

        if live_base.empty? || live_base != result.signals[:base_ref].to_s
          return cancel_and_block(pr_number, verdict: verdict, head_sha: live_head, reason: "base_ref_changed", snapshot: snapshot)
        end

        # Gate 3 (live head re-check)
        if require_deterministic_proof? && !proof_matches_live_head?(result.deterministic_proof, live_head)
          return cancel_and_block(pr_number, verdict: verdict, head_sha: live_head, reason: "proof_head_mismatch", snapshot: snapshot)
        end

        # Gate 6: live label & author exemptions
        if (exempt_reason = exemption_reason(snapshot))
          return cancel_and_block(pr_number, verdict: verdict, head_sha: live_head, reason: exempt_reason, snapshot: snapshot)
        end

        # Gate 7: fresh `.hive-state/` & `borrowed_pr?` protection
        live_pr = {
          "number" => pr_number,
          "url" => snapshot[:url].to_s.empty? ? pr["url"].to_s : snapshot[:url],
          "headRefName" => snapshot[:head_ref].to_s.empty? ? pr["headRefName"].to_s : snapshot[:head_ref],
          "isCrossRepository" => snapshot[:is_cross_repository]
        }
        state_audit = StateCorrelator.new(
          @project_entry,
          stale_days: @sweep_cfg["stale_days"],
          now: @now
        ).close_safety_audit(live_pr)
        unless state_audit[:safe]
          return cancel_and_block(pr_number, verdict: verdict, head_sha: live_head, reason: state_audit[:reason], snapshot: snapshot)
        end

        if require_deterministic_proof? && result.deterministic_proof[:kind].to_s == "hive_archive" &&
           !state_audit[:correlation]&.archived_superseded?
          return cancel_and_block(pr_number, verdict: verdict, head_sha: live_head, reason: "archive_proof_invalid", snapshot: snapshot)
        end

        # Gate 5: 72h human-activity cooldown + any non-bot commit/comment/review cancels proposal
        matched_proposal, mismatch_reason = inspect_existing_proposal(
          existing_proposal, live_head: live_head, live_base: live_base, verdict: verdict
        )
        if (activity_reason = human_activity_reason(snapshot, matched_proposal: matched_proposal))
          return cancel_and_block(pr_number, verdict: verdict, head_sha: live_head, reason: activity_reason, snapshot: snapshot)
        end

        # Gate 4: two-phase proposal wait (default 24h; headRefOid, baseRefName & verdict unchanged)
        wait_sec = proposal_wait_sec
        unless matched_proposal
          if mismatch_reason
            emit_close_blocked(pr_number, verdict: verdict, head_sha: live_head, reason: mismatch_reason)
          end
          return propose_close(
            pr_number: pr_number,
            verdict: verdict,
            live_head: live_head,
            live_base: live_base,
            proof: result.deterministic_proof,
            wait_sec: wait_sec,
            snapshot: snapshot,
            card_renderer: card_renderer
          )
        end

        if (@now - matched_proposal[:proposed_at]) < wait_sec
          return Decision.new(
            status: :proposal_pending,
            reason: "proposal_wait_pending",
            proposal: existing_proposal,
            snapshot: snapshot
          )
        end

        # Gates 8 & 9: non-destructive close (NEVER --delete-branch) + in-place card + sweep-close event
        execute_close(
          pr: pr,
          pr_number: pr_number,
          verdict: verdict,
          live_head: live_head,
          proof: result.deterministic_proof,
          existing_proposal: existing_proposal,
          snapshot: snapshot
        )
      end

      private

      def hive_state_path
        path = @project_entry["hive_state_path"].to_s
        path.empty? ? File.join(@repo_root, ".hive-state") : path
      end

      def disabled_reason
        return "observe_only" if @observe_only
        return "cli_dry_run" if @cli_dry_run
        return "babysitter_dry_run" if @cfg.dig("babysitter", "dry_run") == true
        return "sweep_disabled" unless @sweep_cfg["enabled"] == true
        return "sweep_dry_run" unless @sweep_cfg["dry_run"] == false

        "auto_close_disabled"
      end

      def verdict_allowed?(verdict)
        return false if verdict == "UNSAFE_DEP"
        return false unless Hive::Config::BABYSITTER_SWEEP_CLOSEABLE_VERDICTS.include?(verdict)

        Array(@auto_close_cfg["allowed_verdicts"]).include?(verdict)
      end

      def require_deterministic_proof?
        @auto_close_cfg["require_deterministic_proof"] != false
      end

      def valid_proof_shape?(proof)
        proof.is_a?(Hash) && VALID_PROOF_KINDS.include?(proof[:kind].to_s)
      end

      def proof_matches_live_head?(proof, live_head)
        return true unless GIT_PROOF_KINDS.include?(proof[:kind].to_s)

        proof[:head_commit].to_s.casecmp?(live_head.to_s)
      end

      def fetch_live_snapshot(pr_number)
        GhOps.pr_live_close_snapshot(
          repo_root: @repo_root,
          pr_number: pr_number,
          cfg: @cfg,
          identity: @identity,
          viewer_cache: @viewer_cache,
          now: @now
        )
      rescue Hive::GhError => e
        { error: e.message }
      end

      def exemption_reason(snapshot)
        protected_labels = (
          PERMANENT_KEEP_OPEN_LABELS + Array(@cfg.dig("babysitter", "labels_ignore"))
        ).map { |label| label.to_s.strip.downcase }.reject(&:empty?)

        live_labels = Array(snapshot[:labels]).map { |label| label.to_s.strip.downcase }
        return "label_exempt" if (live_labels & protected_labels).any?

        author = snapshot[:author].to_s.strip.downcase
        exempt_authors = Array(@auto_close_cfg["never_close_authors"]).map { |a| a.to_s.strip.downcase }.reject(&:empty?)
        return "author_exempt" if !author.empty? && exempt_authors.include?(author)

        nil
      end

      def human_activity_reason(snapshot, matched_proposal:)
        return "commits_truncated" if snapshot[:commits_truncated]

        last_human_at = snapshot[:last_human_activity_at]
        return nil unless last_human_at

        cooldown_sec = @auto_close_cfg["human_cooldown_hours"].to_i * SECONDS_PER_HOUR
        return "human_activity_cooldown" if (@now - last_human_at) < cooldown_sec
        return "human_activity_since_proposal" if matched_proposal && last_human_at > matched_proposal[:proposed_at]

        nil
      end

      def inspect_existing_proposal(existing_proposal, live_head:, live_base:, verdict:)
        return [ nil, nil ] unless existing_proposal.is_a?(Hash)
        return [ nil, "proposal_head_changed" ] if existing_proposal["head_sha"].to_s != live_head
        return [ nil, "proposal_base_changed" ] if existing_proposal["base_ref"].to_s != live_base
        return [ nil, "proposal_verdict_changed" ] if existing_proposal["verdict"].to_s != verdict

        proposed_at = Time.parse(existing_proposal["proposed_at"].to_s).utc
        return [ nil, "proposal_invalid" ] if proposed_at > @now

        [ { proposed_at: proposed_at, raw: existing_proposal }, nil ]
      rescue ArgumentError
        [ nil, "proposal_invalid" ]
      end

      def proposal_wait_sec
        @auto_close_cfg["proposal_wait_hours"].to_i * SECONDS_PER_HOUR
      end

      def propose_close(pr_number:, verdict:, live_head:, live_base:, proof:, wait_sec:, snapshot:, card_renderer:)
        eligible_at = (@now + wait_sec).iso8601
        proposal = {
          "head_sha" => live_head,
          "base_ref" => live_base,
          "verdict" => verdict,
          "proposed_at" => @now.iso8601,
          "eligible_at" => eligible_at,
          "proof_kind" => proof&.dig(:kind)
        }.compact

        card_action = nil
        if card_renderer
          card_body = card_renderer.call(proposal)
          card_result = GhOps.upsert_pr_comment(
            repo_root: @repo_root,
            pr_number: pr_number,
            body: card_body,
            cfg: @cfg,
            dry_run: false,
            identity: @identity,
            viewer_cache: @viewer_cache,
            existing_comment: snapshot[:existing_status_comment]
          )
          unless card_result.success?
            err = first_present(card_result.stderr, card_result.stdout)
            Events.emit(
              project: @event_project,
              pr: pr_number,
              action: "sweep-close-propose",
              outcome: "failure",
              verdict: verdict,
              head_sha: live_head,
              message: bounded_message(err)
            )
            return Decision.new(
              status: :blocked,
              reason: "proposal_card_failed",
              proposal: nil,
              snapshot: snapshot,
              error: err
            )
          end
          card_action = card_result.action
        end

        Events.emit(
          project: @event_project,
          pr: pr_number,
          action: "sweep-close-propose",
          outcome: "success",
          verdict: verdict,
          head_sha: live_head,
          eligible_at: eligible_at,
          proof_kind: proof&.dig(:kind)
        )
        Decision.new(status: :proposed, proposal: proposal, snapshot: snapshot, card_action: card_action)
      end

      def execute_close(pr:, pr_number:, verdict:, live_head:, proof:, existing_proposal:, snapshot:)
        # Gate 8: NEVER passes `--delete-branch`
        close_result = GhOps.close_pr(
          repo_root: @repo_root,
          pr_number: pr_number,
          cfg: @cfg,
          dry_run: false
        )
        unless close_result.success?
          err = first_present(close_result.stderr, close_result.stdout) || "gh pr close failed"
          Events.emit(
            project: @event_project,
            pr: pr_number,
            action: "sweep-close",
            outcome: "failure",
            verdict: verdict,
            head_sha: live_head,
            message: bounded_message(err)
          )
          return Decision.new(
            status: :close_failed,
            reason: "close_command_failed",
            proposal: existing_proposal,
            snapshot: snapshot,
            error: err
          )
        end

        # Gate 9: update single status card in place to `⚫ Closed (<VERDICT>)` + emit `sweep-close`
        closed_card = CommentCard.render_closed(
          pr: pr,
          verdict: verdict,
          head_sha: live_head,
          proof: proof,
          proposed_at: existing_proposal["proposed_at"],
          proposal_wait_hours: @auto_close_cfg["proposal_wait_hours"].to_i,
          now: @now
        )
        card_result = GhOps.upsert_pr_comment(
          repo_root: @repo_root,
          pr_number: pr_number,
          body: closed_card,
          cfg: @cfg,
          dry_run: false,
          identity: @identity,
          viewer_cache: @viewer_cache,
          existing_comment: snapshot[:existing_status_comment]
        )
        Events.emit(
          project: @event_project,
          pr: pr_number,
          action: "sweep-close",
          outcome: "success",
          verdict: verdict,
          head_sha: live_head,
          proof_kind: proof&.dig(:kind),
          branch_deleted: false,
          card_updated: card_result.success?
        )
        Decision.new(
          status: :closed,
          proposal: nil,
          snapshot: snapshot,
          closed_card_body: closed_card,
          card_action: card_result.action
        )
      end

      def cancel_and_block(pr_number, verdict:, head_sha:, reason:, snapshot:)
        emit_close_blocked(pr_number, verdict: verdict, head_sha: head_sha, reason: reason)
        Decision.new(status: :blocked, reason: reason, proposal: nil, snapshot: snapshot)
      end

      def emit_close_blocked(pr_number, verdict:, head_sha:, reason:)
        Events.emit(
          project: @event_project,
          pr: pr_number,
          action: "sweep-close",
          outcome: "close_blocked",
          verdict: verdict,
          head_sha: head_sha,
          reason: reason
        )
      end

      def emit_close_gh_error(pr_number, verdict:, message:)
        Events.emit(
          project: @event_project,
          pr: pr_number,
          action: "sweep-close",
          outcome: "gh-error",
          verdict: verdict,
          message: bounded_message(message)
        )
        @logger&.event(:fatal, project: @project_entry["name"], pr: pr_number, message: "sweep auto-close snapshot failed: #{message}")
      end

      def first_present(*values)
        values.map { |v| v.to_s.strip }.find { |v| !v.empty? }
      end

      def bounded_message(text)
        text && Hive::SecretPatterns.redact(text.to_s).byteslice(0, 500).to_s.scrub("")
      end
    end
  end
end
