require "digest"
require "fileutils"
require "json"
require "hive/agent_limit"
require "hive/model_unsupported"
require "hive/claude_launcher"
require "hive/dependencies"
require "hive/dependency_snapshot"
require "hive/artifact_firewall"
require "hive/artifacts/outcome_evidence/rework"
require "hive/artifacts/outcome_evidence/store"
require "hive/stages/base"
require "hive/worktree"
require "hive/implementation_identity/store"
require "hive/implementation_limit_fallback"
require "hive/git_ops"
require "hive/agent_git_gate"
require "hive/markers"
require "hive/plan_frontmatter"
require "hive/verify/opt_out"
require "hive/conditions/execute_boundary"
require "hive/plan_review/execute_blocked"
require "hive/plan_review/transition_guard"

module Hive
  module Stages
    # 4-execute stage runner. Implementation-only since U9 split the
    # review pass out into the new 6-review stage.
    #
    # Flow per `hive run` on a 4-execute task:
    #   1. Pre-flight: terminal markers, worktree pointer health.
    #   2. If no worktree.yml: create the feature worktree at
    #      <worktree_root>/<slug>, write the pointer.
    #   3. Spawn the implementation agent with plan.md as context. The
    #      agent edits the worktree and commits.
    #   4. Finalize: SHA-protect plan.md / worktree.yml around the spawn.
    #      On clean spawn → set EXECUTE_COMPLETE; on tamper → :error.
    #
    # User then `mv`s the task folder to .hive-state/stages/6-review/
    # to enter the autonomous review loop. There is no review pass
    # inside 4-execute anymore — the orchestrator-owned terminal
    # marker is EXECUTE_COMPLETE on success.
    module Execute
      module_function

      # The controller writes every execute marker before/after the custody
      # window. Implementers never own task.md, so protect it alongside the
      # reviewed plan and worktree pointer.
      PROTECTED_FILES = %w[
        task.md idea.md plan.md worktree.yml task-journal.jsonl
      ].freeze
      CONTROLLER_RECEIPT_DIRECTORIES = %w[context-receipts activity-operations].freeze
      COMPLETION_TRAILER = "Hive-Execute-Complete".freeze
      UNRESOLVED_IDENTITY = Object.new.freeze

      def run!(task, cfg)
        rework_context = validate_plan_review_entry!(task, cfg)
        plan_path = File.join(task.folder, "plan.md")
        unless File.exist?(plan_path)
          warn "hive: plan.md missing; this task did not pass through 3-plan"
          exit 1
        end

        case task_state(task)
        when :complete
          warn "hive: already complete; mv this folder to 5-open-pr/ to continue"
          return { commit: nil, status: :execute_complete }
        when :worktree_missing
          warn "hive: worktree pointer present but worktree missing; recover with `git -C <root> worktree prune`, delete worktree.yml, then re-run"
          exit 1
        end

        identity = capture_implementation_identity(task, cfg)
        rework_context ||= outcome_evidence_rework_context(task)
        FileUtils.mkdir_p(task.reviews_dir)

        if File.exist?(task.worktree_yml_path)
          run_continuation_pass(task, cfg, identity, rework_context: rework_context)
        else
          run_init_pass(task, cfg, identity, rework_context: rework_context)
        end
      end

      # Execute entry is the plan-review backstop for raw and backward moves.
      # An outcome-evidence rework may keep its reviewed clearance across
      # policy drift; every other refusal is operator-owned. Record it as a
      # typed ERROR (reason plan_review_blocked, carrying the guard's
      # required_action) so the daemon never replays it as a markerless
      # failure and status can name the remedy, then keep refusing by raising
      # before identity capture, worktree creation, or the stage-exit worktree
      # invariant can touch anything.
      def validate_plan_review_entry!(task, cfg)
        begin
          Hive::PlanReview::TransitionGuard.validate_execute_entry!(task:, config: cfg)
          nil
        rescue Hive::PlanReview::TransitionBlocked
          rework_context = outcome_evidence_rework_context(task, require_receipt: true)
          raise unless rework_context&.fetch("feedback")

          Hive::PlanReview::TransitionGuard.validate_execute_entry!(
            task:, config: cfg, reviewed_rework: true
          )
          rework_context
        end
      rescue Hive::PlanReview::TransitionBlocked => error
        raise mark_plan_review_blocked(task, error)
      end

      def mark_plan_review_blocked(task, error)
        stage = "#{task.stage_index}-#{task.stage_name}"
        attrs = Hive::PlanReview::ExecuteBlocked.marker_attrs(error, slug: task.slug, from_stage: stage)
        Hive::Markers.set(task.state_file, :error, attrs)
        remedy = Hive::PlanReview::ExecuteBlocked.remedy(
          slug: task.slug, from_stage: stage, blocked_reason: attrs.fetch(:blocker)
        )
        Hive::PlanReview::TransitionBlocked.new(
          "#{error.message}; next: #{remedy}",
          review_id: error.review_id, review_state: error.review_state,
          required_action: error.required_action, blockers: error.blockers,
          blocked_reason: error.blocked_reason,
          current_stage: error.current_stage, target_stage: error.target_stage
        )
      end

      # Pre-flight state. EXECUTE_STALE is no longer a state 4-execute
      # writes (the review pass moved to 6-review).
      def task_state(task)
        marker = Hive::Markers.current(task.state_file)
        return :complete if marker.name == :execute_complete

        if File.exist?(task.worktree_yml_path)
          pointer = Hive::Worktree.read_pointer(task.folder) || {}
          path = pointer["path"]
          return :worktree_missing unless path && File.directory?(path)
        end
        :ready
      end

      # Canonical worktree_root for a task — never derived from
      # agent-written pointer paths. Mirrors the path used at init time.
      def canonical_worktree_root(task, cfg)
        cfg["worktree_root"] || Hive::Worktree.default_worktree_root(File.basename(task.project_root))
      end

      # First entry into 4-execute: create the feature worktree, run
      # implementation, finalize.
      def run_init_pass(task, cfg, identity = UNRESOLVED_IDENTITY, rework_context: nil)
        identity = capture_implementation_identity(task, cfg) if identity.equal?(UNRESOLVED_IDENTITY)
        ops = Hive::GitOps.new(task.project_root)
        worktree_root = canonical_worktree_root(task, cfg)
        wt = Hive::Worktree.new(task.project_root, task.slug, worktree_root: worktree_root)
        # Consult config's `default_branch` first, falling back to the
        # detected branch — same precedence as 5-open-pr's
        # `dependency_pr_base_branch`, so both stacking call sites agree on
        # the base ref. The shared `DependencySnapshot.stacked_base`
        # resolves the prerequisite branch (or nil + a warn when a set
        # dependency doesn't resolve).
        default_branch = cfg["default_branch"] || ops.default_branch
        wt.create!(task.slug, default_branch: default_branch,
                              base_override: Hive::DependencySnapshot.stacked_base(task, default_branch))

        Hive::Worktree.validate_pointer_path(wt.path, worktree_root)
        # Freeze the controller-selected implementation base before the agent
        # can create commits. `execute_base_head` remains the execution-loop
        # baseline; `base_oid` is the durable range authority consumed later
        # by outcome evidence. They begin equal and neither is agent-authored.
        base_oid = Hive::GitOps.new(wt.path).head_sha
        # `base_branch` stays the integration (PR target) branch; `base_ref`
        # names the ref `base_oid` actually came from, so a stacked base is
        # visible instead of masquerading as the default branch.
        wt.write_pointer!(
          task.folder, task.slug,
          execute_base_head: base_oid, base_branch: default_branch,
          base_oid: base_oid, base_ref: wt.resolved_base
        )

        write_initial_task_md(task)
        run_pass(task, cfg, wt.path, identity, rework_context: rework_context)
      end

      # User re-ran `hive run` on a 4-execute task whose worktree
      # already exists — re-validate the pointer and re-run the impl
      # spawn. Idempotent at the agent level (the agent re-reads
      # plan.md and continues / refines whatever was committed last
      # time).
      def run_continuation_pass(task, cfg, identity = UNRESOLVED_IDENTITY,
                                rework_context: nil)
        identity = capture_implementation_identity(task, cfg) if identity.equal?(UNRESOLVED_IDENTITY)
        worktree_root = canonical_worktree_root(task, cfg)
        pointer = Hive::Worktree.read_owned_pointer(
          task.folder,
          project_root: task.project_root,
          slug: task.slug,
          expected_root: worktree_root
        )
        worktree_path = pointer.fetch("path")

        run_pass(task, cfg, worktree_path, identity, rework_context: rework_context)
      end

      # Spawn the implementation agent, SHA-protect plan.md /
      # worktree.yml around it, finalize EXECUTE_COMPLETE on clean
      # spawn or :error on tamper / agent failure.
      def run_pass(task, cfg, worktree_path, identity = UNRESOLVED_IDENTITY,
                   rework_context: nil)
        identity = capture_implementation_identity(task, cfg) if identity.equal?(UNRESOLVED_IDENTITY)
        rework_context ||= outcome_evidence_rework_context(task)
        worktree_git = Hive::GitOps.new(worktree_path)
        baseline_head = execute_baseline_head(task, worktree_git)
        return worktree_git_failed(task, cfg, worktree_path) unless baseline_head
        checkout_failure = validate_execution_checkout(task, cfg, worktree_path, worktree_git, baseline_head)
        return checkout_failure if checkout_failure

        implementer = run_implementer_in_custody(
          task, cfg, worktree_path, rework_context, identity: identity
        )
        return implementer.fetch(:terminal) if implementer.key?(:terminal)

        impl_result = implementer.fetch(:result)
        # task.md is protected from the implementation agent. Persist the
        # controller-owned final-message transcript only after that custody
        # window has closed, otherwise our own write is indistinguishable
        # from agent tampering and a successful run is rejected.
        append_implementation_output(task, impl_result)

        Hive::Stages::Base.record_deferred_agent_observation(
          task, cfg, "execute", impl_result
        )

        limit_fallback_attrs = {}
        if implementer_limit_failure?(impl_result)
          fallback = run_implementer_limit_fallback(
            task, cfg, worktree_path, rework_context, identity, impl_result
          )
          return fallback.fetch(:terminal) if fallback.key?(:terminal)

          impl_result = fallback.fetch(:result) if fallback.key?(:result)
          limit_fallback_attrs = fallback.fetch(:marker_attrs, {})
        end

        completion_candidate = commit_completion_candidate?(impl_result)
        if agent_failed?(impl_result) && !completion_candidate
          return mark_implementer_failure(
            task, cfg, impl_result, worktree_path, baseline_head,
            limit_fallback_attrs: limit_fallback_attrs
          )
        end

        worktree_state = inspect_worktree_state(task, worktree_git)
        return worktree_git_failed(task, cfg, worktree_path, baseline_head) unless worktree_state

        head_after = worktree_state.fetch(:head)
        current_branch = worktree_state.fetch(:branch)
        dirty_worktree = worktree_state.fetch(:dirty)
        expected_branch = expected_worktree_branch(task)
        new_commit = head_after != baseline_head
        # Headless agents may emit a :structured (JSON-stream `result`
        # event) OR a :plain (untagged stdout tail) final message. Either
        # source is acceptable proof that the agent said something
        # coherent — the source tag only matters for debugging.
        final_message_present = impl_result &&
                                %i[structured plain].include?(impl_result[:final_message_source]) &&
                                !impl_result[:final_message].to_s.strip.empty?

        unless current_branch == expected_branch
          return apply_execute_outcome(
            task, cfg, worktree_path, baseline_head,
            marker_name: :execute_waiting, attrs: { reason: "branch_mismatch" },
            commit: "execute_waiting_branch_mismatch", status: :execute_waiting,
            waiting_reason: "branch_mismatch"
          )
        end

        ancestor_ok = begin
          !new_commit || worktree_git.ancestor?(baseline_head, head_after)
        rescue Hive::GitError
          return worktree_git_failed(task, cfg, worktree_path, baseline_head)
        end

        commit_recovered = completion_candidate &&
                           current_branch == expected_branch &&
                           !dirty_worktree && new_commit && ancestor_ok &&
                           completion_attested?(worktree_git, head_after, task)
        if agent_failed?(impl_result) && !commit_recovered
          return mark_implementer_failure(
            task, cfg, impl_result, worktree_path, baseline_head,
            limit_fallback_attrs: limit_fallback_attrs
          )
        end

        if new_commit && !ancestor_ok
          return apply_execute_outcome(
            task, cfg, worktree_path, baseline_head,
            marker_name: :execute_waiting, attrs: { reason: "head_not_descendant" },
            commit: "execute_waiting_head_not_descendant", status: :execute_waiting,
            waiting_reason: "head_not_descendant"
          )
        end

        if dirty_worktree
          return apply_execute_outcome(
            task, cfg, worktree_path, baseline_head,
            marker_name: :error, attrs: { reason: "dirty_worktree" },
            commit: "execute_dirty_worktree", status: :error
          )
        end

        reviewed_head = rework_context.dig("feedback", "implementation_head")
        rework_changed = begin
          !reviewed_head || rework_implementation_changed?(
            worktree_path, reviewed_head, head_after
          )
        rescue Hive::AgentGitGate::Error
          return worktree_git_failed(task, cfg, worktree_path, baseline_head)
        end
        unless rework_changed
          return apply_execute_outcome(
            task, cfg, worktree_path, baseline_head,
            marker_name: :error,
            attrs: { reason: "outcome_evidence_rework_unchanged" },
            commit: "outcome_evidence_rework_unchanged", status: :error
          )
        end

        research_mode = research_execution?(task)

        if research_mode && !new_commit && !final_message_present
          return apply_execute_outcome(
            task, cfg, worktree_path, baseline_head,
            marker_name: :execute_waiting, attrs: { reason: "missing_research_output" },
            commit: "execute_waiting_missing_research_output", status: :execute_waiting,
            waiting_reason: "missing_research_output", research: true
          )
        end

        unless new_commit || research_mode
          return apply_execute_outcome(
            task, cfg, worktree_path, baseline_head,
            marker_name: :execute_waiting, attrs: { reason: "no_worktree_changes" },
            commit: "execute_waiting_no_worktree_changes", status: :execute_waiting,
            waiting_reason: "no_worktree_changes"
          )
        end

        attrs = research_mode ? { mode: "research" } : {}
        apply_execute_outcome(
          task, cfg, worktree_path, baseline_head,
          marker_name: :execute_complete, attrs: attrs,
          commit: "execute_complete", status: :execute_complete,
          research: research_mode, research_evidence: final_message_present
        )
      end

      # Complete a previously dirty implementation after the guarded worktree
      # recovery command has committed its residue. This is the same clean,
      # expected-branch, descendant-commit boundary enforced after a normal
      # implementation spawn, but deliberately does not buy a second model
      # turn merely to observe that the recovered commit already satisfies it.
      def recover_committed_residue!(task, cfg, worktree_path)
        unless task.stage_index == 4 && task.stage_name == "execute"
          raise Hive::WorktreeError, "committed execute recovery requires a 4-execute task"
        end

        worktree_git = Hive::GitOps.new(worktree_path)
        baseline_head = execute_baseline_head(task, worktree_git)
        raise Hive::WorktreeError, "execute recovery is missing execute_base_head" unless baseline_head

        state = inspect_worktree_state(task, worktree_git)
        raise Hive::WorktreeError, "execute recovery could not inspect the worktree" unless state
        raise Hive::WorktreeError, "execute recovery worktree is still dirty" if state.fetch(:dirty)

        head = state.fetch(:head)
        branch = state.fetch(:branch)
        expected_branch = expected_worktree_branch(task)
        unless branch == expected_branch
          raise Hive::WorktreeError,
                "execute recovery worktree is on branch #{branch.inspect}, expected #{expected_branch.inspect}"
        end
        if head == baseline_head
          raise Hive::WorktreeError, "execute recovery has no commit beyond execute_base_head"
        end
        unless worktree_git.ancestor?(baseline_head, head)
          raise Hive::WorktreeError, "execute recovery head does not descend from execute_base_head"
        end

        result = apply_execute_outcome(
          task, cfg, worktree_path, baseline_head,
          marker_name: :execute_complete, attrs: {},
          commit: "execute_complete", status: :execute_complete
        )
        unless result[:status] == :execute_complete
          raise Hive::WorktreeError,
                "execute recovery did not satisfy the execute completion boundary"
        end
        result
      rescue Hive::GitError => e
        raise Hive::WorktreeError, "execute recovery git validation failed: #{e.message}"
      end

      def execute_protected_files(task)
        paths = PROTECTED_FILES.dup
        CONTROLLER_RECEIPT_DIRECTORIES.each do |directory|
          root = File.join(task.folder, directory)
          next unless File.directory?(root)

          Dir.children(root).sort.each do |name|
            next if directory == "context-receipts" && name.end_with?(".json.next")

            reference = File.join(directory, name)
            stat = File.lstat(File.join(task.folder, reference))
            paths << reference if stat.file? && !stat.symlink?
          rescue Errno::ENOENT
            paths << reference
          end
        end
        if (context = Hive::Attempts::Context.current)
          paths << Hive::ContextProvenance.promoted_reference(context.attempt_id)
        end
        paths.uniq.freeze
      end

      # Durable context and activity receipts grow with every retry. Admit the
      # exact inventory through one manifest so one validation/restore pass
      # owns every anchor; the hard limit remains a fail-closed retention cap.
      def execute_custody_manifest(task, worktree_path, extra_protected: [])
        paths = (execute_protected_files(task) + Array(extra_protected)).uniq
        writable_roots = [ task.folder, worktree_path ].uniq
        manifest_entries = paths.length + writable_roots.length
        Hive::ArtifactFirewall::Manifest.new(
          root: task.folder,
          protected_anchors: paths,
          permitted_writable_roots: writable_roots,
          max_entries: [ manifest_entries, Hive::ArtifactFirewall::MAX_ENTRIES ].max
        )
      end

      def apply_execute_outcome(task, cfg, worktree_path, baseline_head,
                                marker_name:, attrs:, commit:, status:, waiting_reason: nil,
                                research: false, research_evidence: false)
        outcome = Hive::Conditions::ExecuteBoundary.new(
          task: task, config: cfg, worktree_path: worktree_path
        ).evaluate(
          legacy_marker_name: marker_name,
          legacy_attrs: attrs,
          legacy_commit: commit,
          legacy_status: status,
          baseline_head: baseline_head,
          waiting_reason: waiting_reason,
          research: research,
          research_evidence: research_evidence
        )
        Hive::Markers.set(task.state_file, outcome.marker_name, outcome.marker_attrs)
        { commit: outcome.commit, status: outcome.status }
      end

      def agent_failed?(result)
        return true if result.nil?

        %i[error timeout].include?(result[:status])
      end

      # A provider may accept a clean durable commit despite a missing final
      # text event. The provider package owns that protocol exception; the
      # stage still requires the plan-bound completion trailer below.
      def commit_completion_candidate?(result)
        support = result && Hive::AgentSupport.for(result[:implementation_provider])
        support&.respond_to?(:commit_completion_candidate?) &&
          support.commit_completion_candidate?(result)
      end

      def completion_attested?(worktree_git, head, task)
        expected = completion_trailer(File.binread(File.join(task.folder, "plan.md")))
        worktree_git.commit_message(head).lines.any? { |line| line.strip == expected }
      rescue Hive::GitError, SystemCallError
        false
      end

      def completion_trailer(plan_bytes)
        "#{COMPLETION_TRAILER}: #{Digest::SHA256.hexdigest(plan_bytes)}"
      end

      # Spawn one implementer under fresh single-use custody. Returns
      # `{ result: }`, or `{ terminal: }` when the agent tampered with
      # controller-owned state. Exceptions record a recoverable marker and
      # propagate exactly as before.
      def run_implementer_in_custody(task, cfg, worktree_path, rework_context,
                                     identity:, limit_fallback: nil)
        agent_custody = Hive::ArtifactFirewall::AgentCustody.new(
          execute_custody_manifest(
            task, worktree_path,
            extra_protected: rework_context.fetch("protected_paths")
          )
        )
        begin
          spawn_kwargs = {
            identity: identity, agent_custody: agent_custody,
            rework_feedback: rework_context.fetch("feedback")
          }
          spawn_kwargs[:limit_fallback] = limit_fallback if limit_fallback
          result = spawn_implementation(task, cfg, worktree_path, **spawn_kwargs)
        rescue Hive::ProviderRouteFailed
          record_implementation_exception(task, agent_custody) do
            mark_provider_route_failure(task)
          end
          raise
        rescue StandardError => e
          record_implementation_exception(task, agent_custody) do
            mark_implementer_exception(task, cfg, e)
          end
          raise
        end
        custody_report = agent_custody.report
        if custody_report&.tampered?
          return {
            terminal: record_tamper(
              task, custody_report.tampered_labels, who: "implementer",
              restored: custody_report.restored?,
              restore_error: custody_report.restore_diagnostic
            )
          }
        end

        { result: result }
      end

      # The failure mark_implementer_failure would publish as limits_reached:
      # attempt bookkeeping and refused models are classified first and never
      # fall back, exactly as they never inherit the provider cooldown.
      def implementer_limit_failure?(impl_result)
        agent_failed?(impl_result) &&
          !commit_completion_candidate?(impl_result) &&
          !Hive::Attempts::BookkeepingReason.from(impl_result) &&
          !implementer_model_unsupported?(impl_result) &&
          implementer_hit_limit?(impl_result)
      end

      # implementation.limit_fallback for the execute implementer (see
      # Hive::ImplementationLimitFallback). An approved substitute is
      # journaled, then launched once under fresh custody on the same
      # worktree; the execute pin is not rewritten. Returns `{ result: }`
      # when the substitute's result replaces the primary's, `{ terminal: }`
      # when the substitute tampered, or `{ marker_attrs: }` naming why the
      # primary's limit stands (possibly empty).
      def run_implementer_limit_fallback(task, cfg, worktree_path, rework_context, identity, impl_result)
        primary = implementation_provider(impl_result, cfg)
        plan = Hive::ImplementationLimitFallback.plan(
          cfg: cfg, stage: "execute", primary: primary,
          limit_text: implementer_limit_text(impl_result),
          error_message: impl_result[:error_message], execute_identity: identity
        )
        return {} unless plan
        return { marker_attrs: plan.marker_attrs } unless plan.substitute?

        recorded = Hive::ImplementationLimitFallback.record!(
          task: task, cfg: cfg, plan: plan, primary: identity || { "provider" => primary }
        )
        return { marker_attrs: plan.marker_attrs("failed") } unless recorded

        substitute = run_implementer_in_custody(
          task, cfg, worktree_path, rework_context,
          identity: plan.identity, limit_fallback: plan
        )
        return substitute if substitute.key?(:terminal)

        result = substitute.fetch(:result)
        append_implementation_output(task, result)
        ok = !agent_failed?(result) || commit_completion_candidate?(result)
        outcome = Hive::ImplementationLimitFallback.finish(
          plan, ok: ok, limited: implementer_hit_limit?(result)
        )
        return { result: result } if ok

        { marker_attrs: plan.marker_attrs(outcome) }
      end

      def mark_implementer_failure(task, cfg, impl_result, worktree_path, baseline_head,
                                   limit_fallback_attrs: {})
        if (reason = Hive::Attempts::BookkeepingReason.from(impl_result))
          return apply_execute_outcome(
            task, cfg, worktree_path, baseline_head,
            marker_name: :error,
            attrs: { reason: reason, status: impl_result[:status], message: impl_result[:error_message] },
            commit: reason, status: :error, waiting_reason: reason
          )
        end

        if implementer_model_unsupported?(impl_result)
          return apply_execute_outcome(
            task, cfg, worktree_path, baseline_head,
            marker_name: :error,
            attrs: {
              reason: Hive::ModelUnsupported::REASON,
              provider: implementation_provider(impl_result, cfg),
              model: Hive::ModelUnsupported.model_name(impl_result[:error_message].to_s),
              message: Hive::ModelUnsupported.operator_message(
                impl_result[:error_message].to_s, agent: implementation_provider(impl_result, cfg)
              )
            },
            commit: Hive::ModelUnsupported::REASON, status: :error,
            waiting_reason: "agent_failure"
          )
        end

        if implementer_hit_limit?(impl_result)
          return apply_execute_outcome(
            task, cfg, worktree_path, baseline_head,
            marker_name: :error,
            attrs: {
              reason: "limits_reached",
              provider: implementation_provider(impl_result, cfg),
              message: "implementer hit a usage/credit limit",
              retry_after: Hive::AgentLimit.retry_after(text: implementer_limit_text(impl_result)),
              **limit_fallback_attrs
            },
            commit: "limits_reached", status: :error,
            waiting_reason: "agent_limit"
          )
        end

        apply_execute_outcome(
          task, cfg, worktree_path, baseline_head,
          marker_name: :error,
          attrs: {
            reason: "implementer_failed",
            provider: implementation_provider(impl_result, cfg),
            status: impl_result&.fetch(:status, nil),
            message: impl_result&.fetch(:error_message, nil)
          },
          commit: "implementer_failed", status: :error,
          waiting_reason: "agent_failure"
        )
      end

      # ProviderRouteFailed must continue out to the durable supervisor so its
      # trusted evidence pipe terminalizes the attempt. Before propagating it,
      # replace Execute's orchestrator-owned AGENT_WORKING placeholder with the
      # recoverable marker consumed by RecoveryCoordinator. Markers.set adds
      # the current durable attempt/generation fence from Attempts::Context.
      def mark_provider_route_failure(task)
        route = Hive::Attempts::Context.current&.admitted_route
        attrs = { reason: "provider_route_failed" }
        if route
          attrs[:provider_account_id] = route.fetch("provider_account_id")
          attrs[:route_id] = route.fetch("route_id")
        end
        Hive::Markers.set(task.state_file, :error, attrs)
      end

      # Process-spawn and stream failures can raise before Agent returns its
      # ordinary typed result. Leaving the task markerless makes the durable
      # failed attempt visible but gives StaleAgentHealer nothing to retry.
      # Preserve the exception for the attempt receipt while also publishing
      # the same recoverable marker used by ordinary implementation failures.
      def mark_implementer_exception(task, cfg, error)
        if (reason = Hive::Attempts::BookkeepingReason.from(error))
          return Hive::Markers.set(
            task.state_file, :error, reason: reason, status: "exception",
            exception_class: error.class.name, message: AgentCliRuntime::Redactor.diagnostic(error)
          )
        end

        Hive::Markers.set(
          task.state_file, :error,
          reason: "implementer_failed",
          provider: execute_agent_name(cfg),
          status: "exception",
          exception_class: error.class.name,
          message: AgentCliRuntime::Redactor.diagnostic(error)
        )
      end

      def record_implementation_exception(task, custody)
        report = custody.report
        if report&.tampered?
          record_tamper(
            task, report.tampered_labels, who: "implementer",
            restored: report.restored?, restore_error: report.restore_diagnostic
          )
        elsif custody.safe_after?
          yield
        end
      end

      # A refused model is operator-owned configuration; it must not inherit
      # the limits_reached provider cooldown.
      def implementer_model_unsupported?(impl_result)
        return false unless impl_result

        typed_reason = impl_result[:error_reason].to_s
        return typed_reason == Hive::ModelUnsupported::REASON unless typed_reason.empty?

        Hive::ModelUnsupported.detected?(impl_result[:error_message].to_s)
      end

      def implementer_hit_limit?(impl_result)
        return false unless impl_result

        typed_reason = impl_result[:error_reason].to_s
        return typed_reason == "limits_reached" unless typed_reason.empty?

        Hive::AgentLimit.limit_reached?(impl_result[:limit_text].to_s) ||
          Hive::AgentLimit.limit_reached?(impl_result[:error_message].to_s)
      end

      def implementer_limit_text(impl_result)
        text = impl_result&.fetch(:limit_text, nil).to_s
        text.empty? ? impl_result&.fetch(:error_message, nil).to_s : text
      end

      def execute_agent_name(cfg)
        Hive::Stages::Base.stage_profile(cfg, "execute").name.to_s
      rescue StandardError
        nil
      end

      def implementation_provider(result, cfg)
        result&.fetch(:implementation_provider, nil) || execute_agent_name(cfg)
      end

      def capture_implementation_identity(task, cfg)
        return nil unless Hive::Attempts::Context.current

        Hive::ImplementationIdentity::Store.new(task: task, cfg: cfg).capture_execute!
      end

      def spawn_implementation(task, cfg, worktree_path, identity: nil,
                               agent_custody: nil, rework_feedback: nil,
                               limit_fallback: nil)
        plan_path = File.join(task.folder, "plan.md")
        plan_text = File.read(plan_path)
        verify_dir = Hive::Verify::Policy.resolve(
          config: cfg || {},
          task_folder: task.folder,
          source_root: worktree_path
        ).directory!
        prompt = Hive::Stages::Base.render(
          "execute_prompt.md.erb",
          Hive::Stages::Base::TemplateBindings.new(
            project_name: File.basename(task.project_root),
            worktree_path: worktree_path,
            task_folder: task.folder,
            plan_text: plan_text,
            rework_feedback_json: rework_feedback && JSON.pretty_generate(rework_feedback),
            completion_trailer: completion_trailer(File.binread(plan_path)),
            verify_dir: verify_dir,
            user_supplied_tag: Hive::Stages::Base.user_supplied_tag
          )
        )
        # A limit-fallback substitute launches the journaled substitute
        # identity on the fallback profile; it never captures or observes
        # the execute pin (see run_implementer_limit_fallback).
        identity ||= capture_implementation_identity(task, cfg) unless limit_fallback
        profile = if limit_fallback
          Hive::AgentProfiles.lookup(limit_fallback.fallback, cfg: cfg)
        elsif identity
          Hive::AgentProfiles.lookup(identity.provider, cfg: cfg)
        else
          Hive::Stages::Base.stage_profile(cfg, "execute")
        end
        scope = Hive::Stages::Base.stage_permission_scope_or_mark!(
          cfg, "execute", task, profile,
          default_allowed_tools: Hive::ClaudeLauncher::IMPLEMENTER_ALLOWED_TOOLS
        )
        scope = restrict_task_state_access(scope, task, profile)
        launch_arguments = Hive::Stages::Base.implementation_launch_arguments(
          identity, profile
        )
        # Direct/manual stage runs can legitimately lack an Attempts::Context,
        # so there is no durable Selection to carry models.execute_implementation
        # into the spawn. Resolve that same closed routing cell here instead of
        # leaving a route-required profile with a nil model.
        if identity.nil? && !limit_fallback
          launch_arguments.merge!(
            Hive::Stages::Base.model_launch_arguments(
              cfg, "execute_implementation", profile,
              current: Hive::Stages::Base.model_routing_current(cfg["execute"])
            )
          )
        end
        # 4-execute's lifecycle contract is "stage runner writes
        # EXECUTE_COMPLETE after a clean spawn" (see run_pass below),
        # not "the agent writes its own marker" — `templates/
        # execute_prompt.md.erb` explicitly forbids the agent from
        # touching the task.md marker. Headless runs nonetheless used
        # :state_file_marker because Hive::Agent#run! reads the marker
        # AFTER the agent exits to derive the envelope status, and the
        # rules around `Hive::Markers.current(...).name == :none` happen
        # to land :complete on a happy exit. Use :exit_code_only here so
        # the runner gets a non-error envelope on a clean exit and applies
        # its own marker-write logic. Codex's profile default is
        # :output_file_exists; this pin overrides it.
        kwargs = {
          prompt: prompt,
          add_dirs: scope.fetch(:add_dirs),
          cwd: worktree_path,
          max_budget_usd: Hive::Stages::Base.stage_budget_usd(cfg, "execute_implementation", profile),
          timeout_sec: cfg.dig("timeout_sec", "execute_implementation"),
          log_label: limit_fallback ? limit_fallback.log_label("execute-impl") : "execute-impl",
          profile: profile,
          implementation_stage: (limit_fallback ? nil : "execute"),
          agent_custody: agent_custody,
          **Hive::Stages::Base.tool_scope_kwargs(scope),
          status_mode: :exit_code_only,
          **launch_arguments
        }
        result = if Hive::AgentSupport.supports?(profile, :Launch)
          Hive::Stages::Base.spawn_claude_with_failure_marker!(task, cfg, **kwargs)
        else
          Hive::Stages::Base.spawn_agent(
            task, **kwargs, cfg: cfg,
            defer_implementation_observation: true
          )
        end
        merged = result&.merge(implementation_provider: profile.name.to_s)
        merged
      end

      def outcome_evidence_rework_context(task, require_receipt: false)
        project = File.basename(task.project_root)
        tracker = Hive::Artifacts::OutcomeEvidence::Rework.new(
          task: task, project: project
        )
        records = tracker.records
        return nil if require_receipt && records.empty?

        package = unless records.empty?
          Hive::Artifacts::OutcomeEvidence::Store.new(
            task: task, project: project
          ).package_metadata
        end
        tracker.execution_context(package: package, records: records)
      rescue Hive::Artifacts::OutcomeEvidence::StoreError => e
        raise Hive::StageError,
              "outcome-evidence implementation rework context is invalid: #{e.message}"
      end

      def rework_implementation_changed?(worktree_path, reviewed_head, head_after)
        return false if reviewed_head == head_after

        result = Hive::AgentGitGate.read(
          worktree_path, :diff,
          base_oid: reviewed_head, head_oid: head_after,
          max_stdout_bytes: 1
        )
        return true if result.overflow
        unless result.success?
          raise Hive::AgentGitGate::CommandFailed,
                "could not compare reviewed implementation with rework head"
        end

        !result.stdout.empty?
      end
      private_class_method :rework_implementation_changed?

      def restrict_task_state_access(scope, task, profile)
        support = Hive::AgentSupport.for(profile)
        return scope unless support&.const_defined?(:LaunchPolicy, false)

        policy = support.const_get(:LaunchPolicy, false)
        return scope unless policy&.respond_to?(:restrict_task_state_scope)

        policy.restrict_task_state_scope(scope:, task:)
      end
      private_class_method :restrict_task_state_access

      def record_tamper(task, tampered, who:, restored: false, restore_error: nil)
        Hive::Markers.set(task.state_file, :error,
                          reason: "#{who}_tampered",
                          files: tampered.join(","),
                          restored: restored,
                          restore_error: restore_error.to_s[0, 200])
        { commit: "#{who}_tampered", status: :error }
      end

      def write_initial_task_md(task)
        return if File.exist?(task.state_file)

        content = <<~MD
          ---
          slug: #{task.slug}
          started_at: #{Time.now.utc.iso8601}
          ---

          # #{task.slug}

          ## Implementation

          <!-- AGENT_WORKING -->
        MD
        File.write(task.state_file, content)
      end

      def execute_baseline_head(task, worktree_git)
        pointer = Hive::Worktree.read_pointer(task.folder) || {}
        pointer["execute_base_head"] || worktree_git.head_sha
      rescue Hive::GitError
        nil
      end

      def expected_worktree_branch(task)
        pointer = Hive::Worktree.read_pointer(task.folder) || {}
        pointer["branch"]
      end

      def inspect_worktree_state(_task, worktree_git)
        {
          head: worktree_git.head_sha,
          branch: worktree_git.current_branch,
          dirty: !worktree_git.status_short.strip.empty?
        }
      rescue Hive::GitError
        nil
      end

      # A stale pointer after an external history rewrite cannot be repaired by
      # implementing the plan. Check before spending an agent turn; retain the
      # post-spawn checks as the agent can still change branch or history.
      def validate_execution_checkout(task, cfg, worktree_path, worktree_git, baseline_head)
        state = inspect_worktree_state(task, worktree_git)
        return worktree_git_failed(task, cfg, worktree_path, baseline_head) unless state

        reason = if state.fetch(:branch) != expected_worktree_branch(task)
          "branch_mismatch"
        elsif !worktree_git.ancestor?(baseline_head, state.fetch(:head))
          "head_not_descendant"
        end
        return unless reason

        apply_execute_outcome(
          task, cfg, worktree_path, baseline_head,
          marker_name: :execute_waiting, attrs: { reason: reason },
          commit: "execute_waiting_#{reason}", status: :execute_waiting,
          waiting_reason: reason
        )
      rescue Hive::GitError
        worktree_git_failed(task, cfg, worktree_path, baseline_head)
      end

      def worktree_git_failed(task, cfg, worktree_path, baseline_head = nil)
        apply_execute_outcome(
          task, cfg, worktree_path, baseline_head,
          marker_name: :error, attrs: { reason: "worktree_git_failed" },
          commit: "execute_worktree_git_failed", status: :error,
          waiting_reason: "worktree_git_failed"
        )
      end

      def append_implementation_output(task, result)
        final_message = result&.fetch(:final_message, nil).to_s.strip
        return if final_message.empty?

        output = final_message.byteslice(0, 64 * 1024).scrub
        Hive::Markers.with_markers_lock(task.state_file) do
          content = File.exist?(task.state_file) ? File.read(task.state_file, encoding: "UTF-8") : ""
          insertion = "\n\n## Execute Output\n\n#{output}\n"
          marker_match = content.match(/\n<!-- [A-Z_]+(?: [^>]*)? -->\s*\z/)
          body = if marker_match
            content.sub(marker_match[0]) { "#{insertion}#{marker_match[0]}" }
          else
            "#{content.rstrip}#{insertion}"
          end
          Hive::Markers.write_atomic(task.state_file, body)
        end
      end

      def research_execution?(task)
        plan_path = File.join(task.folder, "plan.md")
        result = Hive::PlanFrontmatter.read(plan_path)
        result.valid? && result.data["execution_mode"].to_s == "research"
      end
    end
  end
end
