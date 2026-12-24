require "hive/stages/base"
require "hive/artifact_firewall"
require "hive/verify/opt_out"
require "hive/claude_launcher"
require "hive/plan_review/marker_sync"
require "hive/plan_review/decline_recovery"
require "hive/plan_review/orchestrator"
require "hive/plan_review/projection"
require "hive/plan_review/transition_guard"
require "hive/plan_review/disposable_worktree"
require "hive/plan_review/planner_identity"
require "hive/plan_dependency_adoption"
require "hive/plan_frontmatter"
require "hive/dependencies"
require "hive/dependency_snapshot"
require "hive/task_meta"

module Hive
  module Stages
    module Plan
      DURABLE_CHECKPOINT = <<~MARKDOWN.freeze
        # Plan checkpoint

        > Hive created this non-terminal checkpoint before starting the planner.
        > Replace the placeholders with the researched plan as work progresses.

        ## Overview

        _Planner checkpoint: pending._

        ## Requirements Trace

        _Planner checkpoint: pending._

        ## Scope Boundaries

        _Planner checkpoint: pending._

        ## Implementation Units

        _Planner checkpoint: pending._

        ## Risks

        _Planner checkpoint: pending._
      MARKDOWN

      module_function

      def run!(task, cfg)
        observation = Hive::DependencySnapshot.observe_for_admission!(
          task, missing_message: "plan task is missing before execution"
        )

        if cleared_plan_ready?(task, cfg)
          return { commit: action_for(:complete), status: :complete, plan_review: nil }
        end

        with_source_checkout(task) do |source|
          run_with_source!(task, cfg, source, observation: observation)
        end
      ensure
        observation&.close
      end

      # A complete plan whose review cleared and is still current is ready to
      # develop. Re-running the planner here edited plan.md, staled the cleared
      # review and opened a fresh review cycle, discarding the convergence the
      # operator had just reached. Leave it untouched; `hive develop` moves it on.
      def cleared_plan_ready?(task, cfg)
        return false unless Hive::Markers.current(task.state_file).name == :complete

        projection = Hive::PlanReview::Projection.load(task_folder: task.folder)
        return false unless projection.record.execution_allowed?

        Hive::PlanReview::TransitionGuard.freshness(
          task: task, projection: projection, config: cfg
        ).fetch("status") == "current"
      rescue Hive::PlanReview::InvalidRecord, Hive::PlanReview::InvalidPlan, SystemCallError, IOError
        false
      end

      # The planner must inspect the revision execution will start from.
      # Reading the project checkout directly can show an unrelated branch far
      # behind the default (plans then cite code that main has removed), so
      # give it a disposable detached checkout of the execution base. Planning
      # still proceeds without one if the checkout cannot be created.
      def with_source_checkout(task)
        Hive::PlanReview::DisposableWorktree.open(
          project_root: task.project_root, prefix: "hive-plan-source-"
        ) { |path| yield path }
      rescue Hive::PlanReview::InvalidRecord => e
        warn "[hive] plan: source checkout unavailable (#{e.message}); planning against the project checkout"
        yield nil
      end

      def run_with_source!(task, cfg, source_checkout, observation:)
        prior = blocked_review(task)
        conflict = prior&.decline_conflict
        if conflict
          replacement = Hive::PlanReview::DeclineRecovery.replacement(
            prior, conflict, task.state_file,
            max_bytes: cfg.dig("plan_review", "skip", "max_bytes") || Hive::PlanReview::PlanSignals::DEFAULT_MAX_BYTES
          )
          unless replacement
            Hive::Markers.set(task.state_file, :waiting, at_end: true)
            warn "[hive] #{conflict.fetch('diagnostic')}. #{prior.required_action}"
            return { commit: action_for(:waiting), status: :waiting, plan_review: Hive::PlanReview::Projection.new(prior).summary }
          end
        end
        brainstorm_path = File.join(task.folder, "brainstorm.md")
        brainstorm_text = File.exist?(brainstorm_path) ? File.read(brainstorm_path) : ""
        profile = Hive::Stages::Base.stage_profile(cfg, "plan")
        skill = Hive::Config.stage_skill(cfg, "plan")
        verify_dir = Hive::Verify::Policy.resolve(
          config: cfg || {},
          task_folder: task.folder,
          source_root: source_checkout || task.project_root
        ).directory!
        prompt = Hive::Stages::Base.render(
          "plan_prompt.md.erb",
          Hive::Stages::Base::TemplateBindings.new(
            project_name: File.basename(task.project_root),
            task_folder: task.folder,
            brainstorm_text: brainstorm_text,
            carried_decisions_text: carried_decisions_text(task, prior:, conflict:, replacement:),
            source_checkout: source_checkout,
            verify_dir: verify_dir,
            user_supplied_tag: Hive::Stages::Base.user_supplied_tag,
            skill_invocation: Hive::Stages::Base.format_verified_skill_invocation(
              profile, skill, project_root: task.project_root
            )
          )
        )
        # See brainstorm.rb: add-dir narrowed to the task folder so a
        # prompt-injected brainstorm.md cannot reach the project source.
        result = guarded_planner_spawn(task) do
          ensure_durable_checkpoint!(task)
          spawn_plan_agent(task, cfg, prompt, profile, source_checkout: source_checkout)
        end
        return { commit: "error", status: :error, plan_review: nil } if result == :tampered

        marker = Hive::Markers.current(task.state_file)
        adopt_plan_dependency!(task, marker, observation: observation)
        review = start_plan_review(
          task, cfg, profile, result, marker, observation:, decline_replacement: replacement
        )
        Hive::PlanReview::MarkerSync.hold_until_cleared!(task:, projection: review)
        marker = Hive::Markers.current(task.state_file)
        {
          commit: action_for(marker.name), status: marker.name,
          plan_review: review&.summary
        }
      end

      def guarded_planner_spawn(task)
        # plan.md is the planner's output. Only its operator-owned waiver
        # must survive verbatim. Recover the whole preimage on a violation.
        plan = Hive::ArtifactFirewall::Manifest.new(root: task.folder, protected_anchors: %w[plan.md])
        before = Hive::ArtifactFirewall.capture(plan)
        expected = Hive::Verify::OptOut.read_file(task.state_file)
        idea = Hive::ArtifactFirewall::AgentCustody.new(
          Hive::ArtifactFirewall::Manifest.new(root: task.folder, protected_anchors: %w[idea.md])
        )
        begin
          result = idea.call { yield }
        ensure
          changed = Hive::Verify::OptOut.read_file(task.state_file) != expected
          if changed || idea.report&.tampered?
            restored = Hive::ArtifactFirewall.validate_and_restore(plan, before)
            unless restored.valid? || restored.restored?
              raise Hive::ArtifactFirewall::Error, restored.diagnostic
            end
            ensure_durable_checkpoint!(task)
            reason = changed ? "plan_opt_out_tampered" : "plan_tampered"
            Hive::Markers.set(task.state_file, :error, reason: reason)
          end
        end
        changed || idea.report.tampered? ? :tampered : result
      end

      CARRIED_DESCRIPTION_BYTES = 2_000
      CARRIED_ANSWER_BYTES = 4_000
      CARRIED_ACTIONS = %w[approve_finding answer_finding decline_finding].freeze

      def blocked_review(task)
        record = Hive::PlanReview::Projection.load(task_folder: task.folder).record
        record if record.state == "blocked"
      rescue Hive::PlanReview::InvalidRecord
        # A new task has no review. Existing corrupt authority must remain visible.
        raise if File.exist?(Hive::PlanReview::Store.new(task_folder: task.folder).current_path)
        nil
      end

      def carried_decisions_text(task, prior: blocked_review(task),
                                 conflict: prior&.decline_conflict, replacement: nil)
        return "" unless prior

        findings = prior["findings"].to_h { |finding| [ finding["fingerprint"], finding ] }
        decisions = prior["decisions"].select { |decision| CARRIED_ACTIONS.include?(decision["action"]) }
        entries = decisions.filter_map do |decision|
          finding = findings[decision["target_fingerprint"]]
          next unless finding

          [ finding, decision ]
        end
        return "" if entries.empty?

        descriptions = entries.sort_by { |finding, _| finding["display_order"].to_i }.map do |finding, decision|
          outcome = if decision["action"] == "answer_finding"
            answer = decision["value"].is_a?(Hash) ? decision["value"]["answer"] : decision["value"]
            "Operator answer (follow exactly): #{answer.to_s.byteslice(0, CARRIED_ANSWER_BYTES).scrub}"
          elsif decision["action"] == "decline_finding"
            carried_decline(finding, decision, conflict, replacement)
          else
            "Operator decision: approved; apply the reviewer's recommendation."
          end
          <<~ENTRY
            - #{finding['title']} (#{finding['classification']}, #{finding['risk']} risk; #{finding['fingerprint']})
              Reviewer finding: #{finding['description'].to_s.byteslice(0, CARRIED_DESCRIPTION_BYTES).scrub}
              #{outcome}
          ENTRY
        end
        if conflict
          prior["findings"].each do |finding|
            next unless Hive::PlanReview::Finding.blocking?(classification: finding["classification"], lifecycle: finding["lifecycle"])

            descriptions << "Still awaiting operator decision: #{finding['title']} (#{finding['fingerprint']})"
          end
        end
        descriptions.join("\n")
      end

      def carried_decline(finding, decision, conflict, replacement)
        id = decision.fetch("decision_id")
        instruction = decision.fetch("value")["alternative"]
        lines = [ "Operator declined (#{id}). Reason: #{decision.fetch('reason')}" ]
        if conflict && conflict["finding_fingerprint"] == finding["fingerprint"]
          lines << "Unresolved choice. Prior incompatible alternative (do not apply): #{instruction}"
          lines << "Conflicting explicit requirement and explanation: #{conflict.fetch('diagnostic')}"
          if replacement
            lines << "Replacement from operator feedback in plan.md for #{id} (takes precedence for this linked plan): #{replacement.fetch('replacement')}"
          end
        elsif instruction
          lines << "Operator alternative (follow exactly): #{instruction}"
        else
          lines << "Preserve the prior approach. No alternative was supplied."
        end
        lines.join("\n  ")
      end

      # Seed before Agent.run! appends AGENT_WORKING. Provider errors then
      # replace only that trailing marker, so the next autonomous attempt sees
      # a structured artifact instead of another empty file. Existing plan or
      # feedback bytes always win; this helper is deliberately idempotent.
      def ensure_durable_checkpoint!(task)
        Hive::Markers.seed_body_if_empty(task.state_file, DURABLE_CHECKPOINT)
      end

      # Adopt the plan's frontmatter `depends_on` into meta.yml after the
      # initial planner run, for a complete plan only. The rule (absence or a
      # strict superset is adopted; anything that would drop or replace an
      # existing meta dependency is left for `plan_dependency_mismatch`) lives
      # in Hive::PlanDependencyAdoption, which plan-review candidate promotion
      # reuses.
      def adopt_plan_dependency!(task, marker, observation:)
        return unless marker.name == :complete

        Hive::PlanDependencyAdoption.adopt!(task, observation: observation)
      end

      def spawn_plan_agent(task, cfg, prompt, profile, source_checkout: nil)
        scope = Hive::Stages::Base.stage_permission_scope_or_mark!(
          cfg, "plan", task, profile,
          default_allowed_tools: Hive::ClaudeLauncher::PLANNER_ALLOWED_TOOLS
        )
        kwargs = {
          prompt: prompt,
          add_dirs: (scope.fetch(:add_dirs) + [ source_checkout ].compact).uniq,
          cwd: task.folder,
          max_budget_usd: Hive::Stages::Base.stage_budget_usd(cfg, "plan", profile),
          timeout_sec: cfg.dig("timeout_sec", "plan"),
          log_label: "plan",
          profile: profile,
          **Hive::Stages::Base.model_launch_arguments(
            cfg, "plan", profile,
            current: Hive::Stages::Base.model_routing_current(cfg["plan"])
          ),
          **Hive::Stages::Base.tool_scope_kwargs(scope),
          status_mode: :state_file_marker
        }
        if Hive::AgentSupport.supports?(profile, :Launch)
          Hive::Stages::Base.spawn_claude_with_failure_marker!(task, cfg, **kwargs)
        else
          Hive::Stages::Base.spawn_agent(task, **kwargs)
        end
      end

      def action_for(marker_name)
        case marker_name
        when :waiting then "draft_updated"
        when :complete then "complete"
        when :error then "error"
        else marker_name.to_s
        end
      end

      def start_plan_review(task, cfg, profile, result, marker, observation:, decline_replacement: nil)
        return nil unless %i[waiting complete].include?(marker.name)
        return nil unless task.respond_to?(:workflow) && task.respond_to?(:meta_yml_path)

        Hive::PlanReview::Orchestrator.run!(
          task:, cfg:, planner_identity: planner_identity(profile, cfg, result),
          task_observation: observation, **(decline_replacement ? { decline_replacement: } : {})
        )
      end

      def planner_identity(profile, cfg, result)
        Hive::PlanReview::PlannerIdentity.capture(
          profile:, cfg:,
          observed_model: result&.fetch(:model) { result.dig(:usage, :model) }
        )
      end
    end
  end
end
