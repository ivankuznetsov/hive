require "hive/verify/opt_out"
require "digest"
require "fileutils"
require "json"
require "shellwords"
require "time"
require "tmpdir"
require "hive/agent_limit"
require "hive/atomic_file"
require "hive/canonical_json"
require "hive/lock"
require "hive/plan_dependency_adoption"
require "hive/plan_review/approval_policy"
require "hive/plan_review/adapters/base"
require "hive/plan_review/adapters/ce_doc_review"
require "hive/plan_review/clearance"
require "hive/plan_review/decline_recovery"
require "hive/plan_review/decision_triage"
require "hive/plan_review/decision"
require "hive/plan_review/identity"
require "hive/plan_review/planner_revision"
require "hive/plan_review/planner_identity"
require "hive/plan_review/plan_signals"
require "hive/plan_review/policy"
require "hive/plan_review/projection"
require "hive/plan_review/route_resolver"
require "hive/plan_review/store"
require "hive/task_meta"

module Hive
  module PlanReview
    class Orchestrator
      TRANSIENT_OUTCOMES = Adapters::Base::TRANSIENT_OUTCOMES
      SUCCESS_OUTCOMES = Adapters::Base::SUCCESS_OUTCOMES
      TERMINAL_OUTCOMES = (Adapters::Base::OUTCOMES - TRANSIENT_OUTCOMES).freeze
      PROVIDER_LIMIT_OUTCOME = "provider_limit"
      MAX_VERIFICATION_REVISION_ROUNDS = 3
      # One extra planner round reserved for integrating operator decisions.
      # Safe fixes can spend the whole budget before an operator approves a
      # gated finding or answers a manual one; without this round every late
      # decision forced a new linked plan whose fresh review restarted the
      # cycle. The ceiling stays fixed, so the loop remains bounded. Revision
      # waits until no gated or manual finding is open, so this one round
      # integrates every decision the operator made, not just the first.
      OPERATOR_DECISION_ROUNDS = 1
      CAPABILITY_STABLE_PROBE_LIMIT = 3
      CAPABILITY_RETRY_COOLDOWN_SEC = 5 * 60
      TRANSIENT_SERIES_RETRY_BASE_SEC = 5 * 60
      TRANSIENT_SERIES_RETRY_CAP_SEC = 24 * 60 * 60
      # Identical parser rejections of one reviewer role after which Hive stops
      # paying for another attempt and hands the review to the operator. It
      # matches Attempts::Dispatcher::REPEATED_FAILURE_LIMIT, the same-input
      # failure limit for owner commands.
      REJECTED_OUTPUT_LIMIT = 3
      # Route flags Hive itself sets on resets it schedules. A reset without
      # one came from an operator retry or request-review.
      AUTOMATIC_RESET_KEYS = %w[
        transient_series_recovery verification_followup incomplete_attestation_retry
      ].freeze

      class << self
        def run!(task:, cfg:, planner_identity:, **options)
          new(task:, cfg:, planner_identity:, **options).advance!
        end
      end

      def initialize(task:, cfg:, planner_identity:, adapter: nil, route_resolver: nil,
                     planner_revision: nil, clock: -> { Time.now.utc }, task_observation: nil,
                     decline_replacement: nil)
        @decline_replacement = decline_replacement
        @task = task
        @cfg = cfg
        @planner_identity = stringify(planner_identity)
        @store = Store.new(task_folder: task.folder)
        @adapter = adapter || Adapters::CeDocReview.new(
          runner: Adapters::CeDocReview::HiveRunner.new(task:, cfg:)
        )
        @route_resolver = route_resolver || lambda do |**arguments|
          RouteResolver.resolve(**arguments, cfg: @cfg)
        end
        @planner_revision = planner_revision || PlannerRevision.new(task:, cfg:)
        @clock = clock
        @task_observation = task_observation
      end

      def advance!
        supplied_observation = @task_observation
        Hive::TaskMeta.with_observation(@task.folder, supplied_observation) do |observation|
          raise InvalidRecord, "plan review task is stale or missing" unless observation

          @task_observation = observation
          Hive::Lock.with_task_lock(
            @task.folder, slug: @task.slug, op: "plan-review",
            create: false, observation: observation,
            acquire_under_commit_lock: task_hive_state_path
          ) do
            @store.with_orchestration_lock(observation: observation) { advance_unlocked! }
          end
        end
      rescue Hive::TaskMeta::StaleTask => error
        raise InvalidRecord, "plan review task is stale: #{error.message}"
      rescue Hive::TaskMeta::InvalidMetadata => error
        raise InvalidRecord, "plan review task metadata is invalid: #{error.message}"
      ensure
        @task_observation = supplied_observation
      end

      private

      def task_hive_state_path
        return @task.hive_state_path if @task.respond_to?(:hive_state_path)

        File.dirname(File.dirname(File.dirname(@task.folder)))
      end

      def advance_unlocked!
        plan_path = File.join(@task.folder, "plan.md")
        canonical_digest = safe_plan_digest(plan_path)
        return nil unless canonical_digest
        current = @store.current_validated(optional: true)
        replacing_conflict = current&.decline_conflict && authorized_replacement?(current)
        return Projection.new(current) if current&.decline_conflict && !replacing_conflict

        ensure_review_requirement!
        if current && !replacing_conflict && current["candidate_plan_digest"] == canonical_digest &&
           Identity.task_generation_current?(@task, current.task_generation) &&
           policy_configuration_fresh?(current)
          return Projection.new(current) if current.execution_allowed?

          return resume_review(current, plan_text(plan_path))
        end

        signals = PlanSignals.analyze(
          plan_path:, task_folder: @task.folder,
          max_bytes: @cfg.dig("plan_review", "skip", "max_bytes"),
          max_files: @cfg.dig("plan_review", "skip", "max_files"),
          protected_paths: @cfg.dig("plan_review", "protected_paths")
        )
        return nil unless signals.valid?

        policy = Policy.evaluate(
          workflow_id: @task.workflow.id, signals:, config: @cfg,
          run_level: persisted_run_level
        )
        return nil unless policy.applicable?

        generation = task_generation
        if current && !replacing_conflict && Identity.task_generation_current?(@task, current.task_generation) &&
           current.plan_digest == signals.plan_digest &&
           policy_identity_current?(current, policy, signals) && !restart_requested?(current)
          return Projection.new(current) if current.execution_allowed?

          return resume_review(current, plan_text(plan_path))
        end

        review_id = Identity.logical(
          task_id: task_id,
          plan_generation: "#{generation}:#{signals.plan_digest}",
          policy_fingerprint: policy.policy_fingerprint,
          prior_review_id: current&.review_id
        )
        record = begin_review(current, policy, signals, generation, review_id)
        return terminal(record, state: "skipped", outcome: "skipped") if
          record.effective_level == "skip"

        resume_review(record, plan_text(plan_path))
      rescue StaleObservation
        Projection.load(task_folder: @task.folder)
      end

      def authorized_replacement?(record)
        feedback = @decline_replacement
        finding = record["findings"].find { |row| row["fingerprint"] == record.decline_conflict["finding_fingerprint"] }
        feedback.is_a?(Hash) && finding && feedback["prior_review_id"] == record.review_id &&
          feedback["decision_id"] == finding["decision_id"] && feedback["source"] == "plan.md" &&
          feedback["feedback_plan_digest"].to_s.match?(Record::DIGEST) &&
          feedback["replacement"].is_a?(String) && !feedback["replacement"].strip.empty?
      end

      # An operator `restart` on a stale review always supersedes it, even
      # when only configuration drift (not the identity compared above) made
      # it stale; resuming the same record would leave it stale forever.
      def restart_requested?(record)
        record["decisions"].last&.fetch("action", nil) == "restart"
      end

      # plan.md is a UTF-8 document, but binread hands back ASCII-8BIT. The
      # bytes flow into reviewer prompt construction, so the first plan
      # containing any non-ASCII character — an em dash, an arrow, a curly
      # quote — blew up the whole plan-review stage with
      # `Encoding::CompatibilityError: incompatible character encodings:
      # UTF-8 and BINARY`. PlanSignals.analyze already reads the same file
      # the right way; this matches it so both agree on what plan.md says.
      def plan_text(path)
        File.binread(path).force_encoding(Encoding::UTF_8)
      end

      def resume_review(record, original_plan_bytes)
        return Projection.new(record) if record.decline_conflict
        return terminal(record, state: "skipped", outcome: "skipped") if
          record.effective_level == "skip"

        record, capability_pending = refresh_capability_probes(record)
        return Projection.new(record) if capability_pending

        initial_roles(record).each do |role|
          record, pending = ensure_leg(record, role, original_plan_bytes)
          return Projection.new(record) if pending
        end

        outcomes = latest_initial_outcomes(record)
        initial_coverage = CoverageEvaluator.evaluate(
          level: record.effective_level, coverage: record["coverage"],
          adapter_outcomes: outcomes
        )
        if record.effective_level == "mandatory" && initial_coverage.blocked?
          capability_recovery = handle_capability_block(record)
          return capability_recovery if capability_recovery

          return terminal(
            record, state: "blocked", outcome: "blocked",
            blockers: initial_coverage.blockers,
            required_action: "waive named coverage or restore required reviewer capability"
          )
        end
        candidate_bytes = candidate_bytes(record)
        record, triage_pending = ensure_decision_triage(record, candidate_bytes || original_plan_bytes)
        return Projection.new(record) if triage_pending
        record = consume_approval_policies(record)

        pending = pending_decision_findings(record)
        accepted = accepted_findings(record)
        if !pending.empty? && accepted.empty? &&
           verification_targets(record).all? { |finding| finding.declined? && finding.verified_on?(record["candidate_plan_digest"]) }
          return await_operator_decision(record, pending)
        end
        if record.effective_level == "standard" && initial_coverage.degraded? &&
           initial_coverage.degradation_reason != "partial_coverage" &&
           accepted.empty? && pending.empty? && verification_targets(record).empty?
          return terminal(
            record, state: "degraded_cleared", outcome: "degraded_cleared",
            degradation_reason: initial_coverage.degradation_reason
          )
        end

        unless accepted.empty?
          # The follow-up limit must fence external re-entry as well as the
          # automatic continuation below. A capped terminal record otherwise
          # retained enough accepted evidence to launch revision N+1 on every
          # later advance! call.
          capped = revision_round_limit_block(record, accepted, pending:)
          return capped if capped
          # One planner round integrates every operator decision. Revising
          # for the findings accepted so far while another gated or manual
          # finding is still open spent a round per decision, so a second
          # approval could hit the cap after the operator had answered
          # everything (todero, 2026-11-16).
          return await_operator_decision(record, pending) unless pending.empty?

          verification_route = latest_route(record, "verification")
          if candidate_bytes && verification_route &&
             TERMINAL_OUTCOMES.include?(verification_route["outcome"])
            reset = Hive::PlanReview.recovery_reset_route(
              verification_route,
              "verification_followup" => true,
              "diagnostic" => "candidate requires verification after another revision"
            )
            record = publish(record, "routes" => record["routes"] + [ reset ])
          end
          planner_route = latest_route(record, "planner_revision")
          unless record.state == "retry_scheduled" && planner_route &&
                 TRANSIENT_OUTCOMES.include?(planner_route["outcome"])
            record = publish_transition(
              record, state: "revising",
              required_action: "revise plan with accepted findings"
            )
          end
          revision_input = candidate_bytes || original_plan_bytes
          record, revision, pending = ensure_planner_revision(record, revision_input, accepted)
          return Projection.new(record) if pending
          unless revision.success?
            return terminal(
              record, state: "blocked", outcome: "blocked",
              blockers: [ { "owner" => "planner", "reason" => "planner_revision_#{revision.outcome}" } ],
              required_action: "repair the planner route and start a linked plan generation"
            )
          end
          candidate_bytes = Hive::SecretPatterns.redact(revision.candidate_bytes)
          candidate_digest = Digest::SHA256.hexdigest(candidate_bytes.b)
          candidate_ref = @store.write_review_artifact!(
            review_id: record.review_id,
            basename: "candidate-plan-#{candidate_digest}.md",
            content: candidate_bytes
          )
          candidate_bytes = @store.read_reference(candidate_ref)
          incorporated = incorporate_findings(record["findings"], accepted, candidate_digest)
          record = publish_transition(
            record, state: "verifying",
            required_action: "run disposition verification",
            candidate_plan_digest: candidate_digest,
            findings: incorporated,
            artifacts: record["artifacts"].merge("candidate_plan" => candidate_ref)
          )
        end

        candidate_bytes ||= original_plan_bytes
        record = publish_transition(
          record, state: "verifying",
          required_action: "run disposition verification"
        ) unless record.state == "verifying"

        dispositions = standing_declines(record).to_h { |row| [ row.fetch("fingerprint"), row ] }
        targets = verification_targets(record).map { |finding| dispositions.fetch(finding.fingerprint, finding.to_h) }
        record, pending = ensure_leg(
          record, "verification", candidate_bytes,
          requested: [ { "name" => "verification", "required" => true } ],
          merge_coverage: false, merge_findings: false,
          verification_findings: targets
        )
        return Projection.new(record) if pending

        verification_route = latest_route(record, "verification")
        verification_outcome = verification_route.fetch("outcome")
        persisted_verification = persisted_result(record, "verification")
        verification_findings = Array(persisted_verification["findings"]).reject { |row| dispositions.key?(row["fingerprint"]) }
        verification_evidence = Array(persisted_verification["residual_evidence"])
        findings, verification_blockers = apply_verification(
          record, verification_findings, verification_outcome, verification_evidence
        )
        corrections = findings.count { |row| row["lifecycle"] == "declined" && !row["incorporated_at"] }
        if corrections.zero? && retry_incomplete_verification?(
          record, verification_outcome, verification_findings, verification_blockers
        )
          return reset_incomplete_verification(
            record, findings:, blockers: verification_blockers
          )
        end
        record, findings, followup = prepare_verification_followup(
          record, findings, verification_findings, verification_outcome, corrections:, plan_bytes: candidate_bytes
        )
        return followup if followup
        resolved_ids = findings.filter_map do |entry|
          finding = Finding.new(entry)
          finding.fingerprint if finding.resolved?
        end
        verification_blockers.reject! { |blocker| resolved_ids.include?(blocker["finding_fingerprint"]) }
        if record["candidate_plan_digest"] && !SUCCESS_OUTCOMES.include?(verification_outcome)
          verification_blockers << {
            "owner" => "reviewer", "reason" => "candidate_verification_#{verification_outcome}"
          }
        end
        if verification_blockers.any? { |blocker| blocker["reason"] != "verification_finding" }
          return terminal(
            record, state: "blocked", outcome: "blocked", findings:,
            blockers: verification_blockers,
            required_action: verification_blocked_action(verification_blockers)
          )
        end
        clearance = Clearance.evaluate(
          level: record.effective_level, coverage: record["coverage"], findings:,
          adapter_outcomes: outcomes, verification_outcome:,
          revision_required: !accepted.empty?,
          revision_complete: accepted.empty? || !record["candidate_plan_digest"].nil?,
          verification_complete: true, verification_blockers:, candidate_plan_digest: record["candidate_plan_digest"]
        )
        terminal_args = {
          state: clearance.state, outcome: clearance.outcome,
          findings:, blockers: clearance.blockers,
          required_action: clearance.required_action,
          degradation_reason: clearance.degradation_reason
        }
        if clearance.execution_allowed && record["candidate_plan_digest"]
          with_task_mutation_lock do
            promote_candidate!(record, candidate_bytes)
            # The revision can add a prerequisite the initial plan lacked;
            # without this meta.yml never learns it and admission parks the
            # task on plan_dependency_missing/mismatch after clearance.
            Hive::PlanDependencyAdoption.adopt!(@task, observation: @task_observation)
            terminal(record, **terminal_args)
          end
        else
          terminal(record, **terminal_args)
        end
      end

      def begin_review(current, policy, signals, generation, review_id)
        carried = carried_findings(current)
        ids = carried.filter_map { |row| row["decision_id"] }
        effective_level = policy.effective_level
        effective_level = "standard" if !carried.empty? && effective_level == "skip"
        created_at = timestamp
        manifest = Record.new(
          "schema" => SCHEMA, "schema_version" => SCHEMA_VERSION, "kind" => "manifest",
          "review_id" => review_id, "prior_review_id" => current&.review_id,
          "task_id" => task_id, "task_generation" => generation,
          "plan_digest" => signals.plan_digest,
          "policy_fingerprint" => policy.policy_fingerprint,
          "computed_level" => policy.computed_level,
          "effective_level" => effective_level,
          "created_at" => created_at
        )
        manifest = @store.create_review!(manifest)
        policy_ref = @store.write_review_artifact!(
          review_id:, basename: "policy-#{policy.policy_fingerprint}.json",
          content: policy.to_h.merge(
            "signals" => signals.to_h,
            "configuration_fingerprint" => Policy.configuration_fingerprint(@cfg),
            "reviewer_routing" => Policy.reviewer_routing(@cfg)
          ), json: true
        )
        artifacts = { "policy" => policy_ref }
        ids.each do |id|
          %W[decision_#{id} decline_baseline_#{id}].each do |key|
            artifacts[key] = current["artifacts"].fetch(key)
          end
        end
        if current&.decline_conflict && authorized_replacement?(current)
          artifacts["decline_replacement"] = @store.write_review_artifact!(
            review_id:, basename: "decline-replacement.json", content: @decline_replacement, json: true
          )
        end
        version = current ? current.version + 1 : 1
        projection = Record.new(
          manifest.to_h.merge(
            "kind" => "projection", "version" => version,
            "candidate_plan_digest" => nil, "state" => "uninitialized", "outcome" => nil,
            "attempt_ids" => [], "current_attempt_id" => nil,
            "coverage" => requested_coverage(review_id, policy.policy_fingerprint,
                                             level: effective_level),
            "findings" => carried, "decisions" => Array(current&.[]("decisions")).select { |row| ids.include?(row["decision_id"]) },
            "routes" => [ planner_route(@planner_identity) ],
            "artifacts" => artifacts, "blockers" => [],
            "required_action" => effective_level == "skip" ? nil : "start plan review",
            "degradation_reason" => nil, "execution_allowed" => false,
            "policy_reasons" => policy.matched_reasons,
            "level_sources" => policy.level_sources, "retry_at" => nil,
            "updated_at" => timestamp
          )
        )
        @store.publish_current!(projection, expected_version: current&.version)
      end

      def carried_findings(prior)
        return [] unless prior
        replacing_id = @decline_replacement&.fetch("decision_id") if prior.decline_conflict
        prior["findings"].filter_map do |row|
          if row["lifecycle"] == "declined" && row["decision_id"] != replacing_id
            row.except("incorporated_at", "verified_at", "verified_candidate_digest")
          elsif prior.decline_conflict && Finding.new(row).blocking?
            row
          end
        end
      end

      # "unsupported" means the reviewer could not be launched at all — no
      # skill, no route, a provider hive would not run. That is a statement
      # about our tooling, not a judgment about the plan, and it changes the
      # moment a skill is installed, a route is corrected, or a gem ships.
      #
      # Terminalising it cached a capability gap as if it were a verdict. The
      # review is keyed by (task_generation, plan_digest, policy_fingerprint),
      # and reviewer routes are in none of those, so fixing the reviewer left
      # the stale `blocked` replaying forever and the task parked on "waive
      # named coverage or restore required reviewer capability" — with no way
      # to act on the second half of that sentence.
      # A successful leg is durable evidence and must not be thrown away just
      # because a different required reviewer was unavailable. Recover every
      # unsupported initial leg independently, then evaluate any remaining
      # non-capability blockers after that reviewer returns.
      def unsupported_initial_routes(record)
        initial_roles(record).filter_map do |role|
          route = latest_route(record, role)
          route if route && route["outcome"] == "unsupported"
        end
      end

      # Capability retries are cheap probes, not repeated reviewer launches.
      # Probe unchanged failures immediately three times, then continue on a
      # five-minute schedule. This bounds record growth and daemon churn while
      # retaining automatic recovery when a binary, skill, or route appears.
      # Timeout/transport exhaustion is deliberately excluded: those are
      # expensive attempts and must not masquerade as capability.
      def handle_capability_block(record)
        unsupported_routes = unsupported_initial_routes(record)
        return if unsupported_routes.empty?

        probes = unsupported_routes.map do |route|
          previous = latest_capability_probe(record, route.fetch("role"))
          capability_probe_route(route, previous:)
        end
        Projection.new(publish_capability_wait(
          record, routes: record["routes"] + probes, probes:
        ))
      end

      # Re-probe only launcher/skill availability while a capability reset is
      # current. Repeated unchanged misses replace that one rolling route row;
      # they do not copy plan.md or create immutable attempt directories. Once
      # every missing capability is present, the normal attempt path resumes.
      def refresh_capability_probes(record)
        routes = record["routes"].dup
        entries = initial_roles(record).filter_map do |role|
          index = routes.rindex { |route| route["role"] == role }
          route = routes.fetch(index) if index
          [ role, index, route ] if route && route["capability_probe_fingerprint"]
        end
        return [ record, false ] if entries.empty?

        due = entries.reject { |_role, _index, route| retry_in_future?(route["retry_at"]) }
        return [ record, true ] if due.empty?

        due.each do |role, index, previous|
          available, observation = probe_reviewer_capability(record, role)
          routes[index] = if available
            Hive::PlanReview.recovery_reset_route(
              observation, "diagnostic" => "reviewer capability restored"
            )
          else
            capability_probe_route(observation, previous:)
          end
        end

        probes = initial_roles(record).filter_map do |role|
          route = routes.reverse.find { |entry| entry["role"] == role }
          route if route && route["capability_probe_fingerprint"]
        end
        if probes.any?
          return [ publish_capability_wait(record, routes:, probes:), true ]
        end

        resumed = publish_transition(
          record, state: "reviewing",
          required_action: "run restored reviewer capability",
          routes:, retry_at: nil
        )
        [ resumed, false ]
      end

      # Decision triage runs on `plan_review.routes.decision_triage` when the
      # project configures one, and on the verification route otherwise.
      def route_role(role)
        return role unless role == "decision_triage"

        @cfg.is_a?(Hash) && @cfg.dig("plan_review", "routes", "decision_triage") ? role : "verification"
      end

      def probe_reviewer_capability(record, role)
        resolution = @route_resolver.call(role: route_role(role), planner_identity: planner_identity(record))
        unless resolution.resolved?
          return [ false, stringify(resolution.receipt).merge(
            "outcome" => "unsupported",
            "diagnostic" => "review route is unavailable"
          ) ]
        end

        capability = if @adapter.respond_to?(:probe_capability)
          stringify(@adapter.probe_capability(
            kind: role, reviewer: resolution.candidate,
            project_root: @task.project_root
          ))
        else
          { "status" => "present" }
        end
        status = capability["status"].to_s
        status = "unsupported" if status.empty?
        observation = stringify(resolution.receipt).merge(
          "capability_result" => status
        )
        return [ true, observation ] if status == "present"

        [ false, observation.merge(
          "outcome" => "unsupported",
          "diagnostic" => capability["diagnostic"] || "reviewer capability is unavailable"
        ) ]
      end

      def capability_probe_route(observation, previous:)
        fingerprint = capability_probe_fingerprint(observation)
        count = if previous && previous["capability_probe_fingerprint"] == fingerprint
          Integer(previous["capability_probe_count"]) + 1
        else
          1
        end
        retry_at = if count >= CAPABILITY_STABLE_PROBE_LIMIT
          (@clock.call + CAPABILITY_RETRY_COOLDOWN_SEC).utc.iso8601(6)
        end
        attributes = {
          "capability_probe_fingerprint" => fingerprint,
          "capability_probe_count" => count,
          "retry_at" => retry_at,
          "diagnostic" => observation["diagnostic"]
        }
        attributes["attempts"] = observation["attempts"] if observation["attempts"]
        Hive::PlanReview.recovery_reset_route(observation, attributes)
      end

      def publish_capability_wait(record, routes:, probes:)
        immediate = probes.any? { |route| route["retry_at"].nil? }
        retry_at = immediate ? nil : probes.filter_map { |route| route["retry_at"] }.min
        publish_transition(
          record, state: retry_at ? "retry_scheduled" : "reviewing",
          required_action: retry_at ?
            "restore reviewer capability; the review retries after #{retry_at}" :
            "restore reviewer capability; the review retries on its own",
          routes:, retry_at:
        )
      end

      def latest_capability_probe(record, role)
        record["routes"].reverse.find do |route|
          route["role"] == role && route["capability_probe_fingerprint"]
        end
      end

      def capability_probe_fingerprint(route)
        row = route.slice(
          "role", "requested", "actual", "capability_result", "outcome",
          "independence_reason", "diagnostic", "attempts"
        )
        Hive::CanonicalJSON.digest(row)
      end

      # A verifier can return a valid success result with no contrary finding
      # while accidentally omitting one or more fingerprint-bound evidence
      # rows. That is an incomplete attempt, not a verdict that the candidate
      # failed. Preserve every attestation it did provide and retry only the
      # still-incorporated dispositions under the normal transient bound.
      def retry_incomplete_verification?(record, outcome, observed, blockers)
        return false unless SUCCESS_OUTCOMES.include?(outcome)
        return false unless Array(observed).empty?

        missing = Array(blockers)
        return false if missing.empty? || missing.any? do |blocker|
          blocker["reason"] != "disposition_verification_missing"
        end

        incomplete_attestation_retries(record) <
          Integer(@cfg.dig("plan_review", "attempts", "max_transient"))
      end

      def reset_incomplete_verification(record, findings:, blockers:)
        route = latest_route(record, "verification")
        reset = Hive::PlanReview.recovery_reset_route(
          route,
          "incomplete_attestation_retry" => true,
          "diagnostic" => "verification omitted #{blockers.length} disposition attestation(s)"
        )
        Projection.new(publish_transition(
          record, state: "verifying",
          required_action: "retry incomplete disposition verification automatically",
          findings: findings, routes: record["routes"] + [ reset ]
        ))
      end

      def incomplete_attestation_retries(record)
        record["routes"].count do |route|
          route["role"] == "verification" && route["incomplete_attestation_retry"] == true
        end
      end

      def ensure_decision_triage(record, plan_bytes)
        entries = DecisionTriage.pending(record)
        return [ record, false ] if entries.empty?

        previous = latest_route(record, "decision_triage")
        input_ids = entries.map { |entry| entry.fetch("fingerprint") }.sort
        if previous && (previous["triage_version"] == DecisionTriage::VERSION ||
           SUCCESS_OUTCOMES.include?(previous["outcome"]) && previous["triage_input_fingerprints"] != input_ids)
          reset = Hive::PlanReview.recovery_reset_route(previous)
          record = publish(record, "routes" => record["routes"] + [ reset ])
        end
        record, pending = ensure_leg(
          record, "decision_triage", plan_bytes,
          requested: [ { "name" => "decision_triage", "required" => true } ],
          merge_coverage: false, merge_findings: false, pending_findings: entries
        )
        return [ record, true ] if pending

        route = latest_route(record, "decision_triage")
        unless SUCCESS_OUTCOMES.include?(route["outcome"])
          if TRANSIENT_OUTCOMES.include?(route["outcome"])
            route = route.merge("outcome" => "terminal_failure", "triage_output_exhausted" => true)
            record = publish(record, "routes" => record["routes"] + [ route ])
          end
          terminal(
            record, state: "blocked", outcome: "blocked",
            blockers: [ { "owner" => "reviewer", "reason" => "decision_triage_#{route['outcome']}" } ],
            required_action: "restore decision triage reviewer and request review"
          )
          return [ @store.current_validated, true ]
        end
        rows = persisted_result(record, "decision_triage").fetch("decision_assessments", [])
        reconciled = DecisionTriage.apply(entries, rows, display_order: record["findings"].map { |entry| entry.fetch("display_order") }.max.to_i)
        ids = entries.map { |entry| entry.fetch("fingerprint") }
        retained = record["findings"].reject { |entry| ids.include?(entry["fingerprint"]) }
        findings = merge_findings(retained, reconciled)
        receipt = route.merge(
          "triage_version" => DecisionTriage::VERSION,
          "assessed_fingerprints" => reconciled.map { |entry| entry.fetch("fingerprint") }
        )
        reference = @store.write_review_artifact!(
          review_id: record.review_id, basename: "decision-triage-#{route.fetch('attempt_id')}.json",
          content: JSON.generate(receipt)
        )
        updated = publish_transition(
          record, state: "reviewing", required_action: nil, findings:,
          routes: record["routes"] + [ receipt ],
          artifacts: record["artifacts"].merge("decision_triage_applied_#{route.fetch('attempt_id')}" => reference)
        )
        [ updated, false ]
      end

      def ensure_leg(record, role, plan_bytes, requested: nil, merge_coverage: true,
                     merge_findings: true, verification_findings: [], pending_findings: [])
        max_attempts = 1 + Integer(@cfg.dig("plan_review", "attempts", "max_transient"))
        loop do
          route = latest_route(record, role)
          return [ record, false ] if route && TERMINAL_OUTCOMES.include?(route["outcome"])

          if route
            rejection = repeated_output_rejection(record, role)
            return [ block_repeated_output_rejection(record, role, rejection), true ] if rejection

            attempts = attempts_in_current_run(record, role)
            if attempts >= max_attempts
              unless automatic_transient_series_recovery?(record, role, route)
                return [ record, false ]
              end

              record, pending = schedule_transient_series_recovery(record, role, route)
              return [ record, true ] if pending
              next
            end
            if retry_in_future?(route["retry_at"])
              scheduled = publish(
                record, "state" => "retry_scheduled", "outcome" => nil,
                "required_action" => "retry plan review after #{route.fetch('retry_at')}",
                "retry_at" => route.fetch("retry_at"), "execution_allowed" => false
              )
              return [ scheduled, true ]
            end
          end

          record, = dispatch_attempt(
            record, role, plan_bytes,
            requested || coverage_for(role, record.review_id, record.policy_fingerprint),
            merge_coverage:, merge_findings:, verification_findings:, pending_findings:
          )
        end
      end

      # The newest REJECTED_OUTPUT_LIMIT attempts of one role whose output the
      # result parser refused with the same error. A model that keeps
      # emitting the same malformed field is deterministic: retrying it only
      # spends paid attempts. Automatic series resets do not break the run;
      # an operator retry or request-review (a plain reset) does.
      def repeated_output_rejection(record, role)
        streak = []
        record["routes"].reverse_each do |entry|
          next unless entry["role"] == role

          if entry["attempt_id"].to_s.empty?
            next if AUTOMATIC_RESET_KEYS.any? { |key| entry[key] }

            break
          end
          break unless output_rejected?(entry) &&
                       (streak.empty? || entry["diagnostic"] == streak.first["diagnostic"])

          streak << entry
          return streak.first if streak.length >= REJECTED_OUTPUT_LIMIT
        end
        nil
      end

      def output_rejected?(route)
        route["diagnostic_source"] == "parser" && route["outcome"] == "retryable_failure"
      end

      def block_repeated_output_rejection(record, role, rejection)
        blocker = rejected_output_blocker(record, role, rejection)
        return record if record.state == "blocked" && record["blockers"] == [ blocker ]

        terminal(
          record, state: "blocked", outcome: "blocked", blockers: [ blocker ],
          required_action: "repair the #{role} reviewer output contract (#{rejection['diagnostic']}), " \
                           "then retry the plan review"
        ).record
      end

      def rejected_output_blocker(record, role, rejection)
        attempt_id = rejection.fetch("attempt_id")
        reference = record["artifacts"]["#{role}_rejected_output_#{attempt_id}"]
        location = reference ? "#{Store::ROOT_BASENAME}/#{reference.fetch('path')}" : "not captured"
        {
          "owner" => "operator", "reason" => "reviewer_output_rejected",
          "diagnostic" => "#{role} output was rejected #{REJECTED_OUTPUT_LIMIT} times in a row: " \
                          "#{rejection['diagnostic']}; latest attempt #{attempt_id}; raw output: #{location}"
        }
      end

      def dispatch_attempt(record, role, plan_bytes, requested, merge_coverage: true,
                           merge_findings: true, verification_findings: [], pending_findings: [])
        resolution = @route_resolver.call(
          role: route_role(role), planner_identity: planner_identity(record)
        )
        attempt_id = Identity.attempt(record.review_id)
        if resolution.resolved?
          adapter_result = Dir.mktmpdir("hive-plan-review-#{attempt_id}-") do |attempt_dir|
            input_path = File.join(attempt_dir, "controller-input.md")
            File.binwrite(input_path, plan_bytes)
            File.chmod(0o400, input_path)
            request = Adapters::Base::Request.new(
              plan_path: input_path, plan_digest: Digest::SHA256.hexdigest(plan_bytes.b),
              document_type: "executable_plan", level: record.effective_level,
              required_coverage: requested.map { |entry| entry.fetch("name") },
              policy_fingerprint: record.policy_fingerprint,
              planner_identity: planner_identity(record), reviewer: resolution.candidate,
              output_directory: attempt_dir,
              timeout_sec: @cfg.dig("plan_review", "attempts", "timeout_sec"),
              attempt_id:, kind: role, project_root: @task.project_root,
              verification_findings:,
              standing_declines: role == "decision_triage" ? [] : standing_declines(record),
              pending_findings: role == "verification" ? pending_decision_findings(record).map(&:to_h) : pending_findings
            )
            result = @adapter.call(request)
            admit_decline_result(result, request, plan_bytes)
          end
        else
          adapter_result = Adapters::Base::Result.new(
            outcome: "unsupported", diagnostic: "review route is unavailable",
            route_receipt: resolution.receipt
          )
        end
        coverage = CoverageEvaluator.merge(
          requested:, observed: adapter_result.coverage, outcome: adapter_result.outcome
        )
        retry_at = adapter_result.retry_at
        if adapter_result.outcome == PROVIDER_LIMIT_OUTCOME
          # Provider quota walls retry on Hive's fixed cadence, never the
          # provider-announced reset (a weekly limit can be days away).
          retry_at = (@clock.call + Hive::AgentLimit.retry_cooldown_sec).utc.iso8601(6)
        elsif TRANSIENT_OUTCOMES.include?(adapter_result.outcome) && retry_at.nil?
          retry_at = default_retry_at(record, role, attempt_id)
        end
        route = merge_route_receipts(
          resolution.receipt, adapter_result.route_receipt,
          role:, attempt_id:, outcome: adapter_result.outcome,
          retry_at:, diagnostic: adapter_result.diagnostic
        )
        if role == "decision_triage"
          route["triage_input_fingerprints"] = pending_findings.map { |entry| entry.fetch("fingerprint") }.sort
        end
        coverage = reject_unverified_adversarial_coverage(coverage, role:, route:)
        refs = @store.write_attempt!(
          review_id: record.review_id, attempt_id:, plan_bytes:,
          result: adapter_result.to_h, coverage:, route_receipt: route,
          rejected_output: adapter_result.rejected_output
        )
        artifacts = record["artifacts"].merge(
          "#{role}_input" => refs.fetch("input_plan"),
          "#{role}_result" => refs.fetch("result"),
          "#{role}_coverage" => refs.fetch("coverage"),
          "#{role}_route" => refs.fetch("route_receipt")
        )
        artifacts["#{role}_rejected_output_#{attempt_id}"] = refs["rejected_output"] if refs["rejected_output"]
        findings = merge_findings ? merge_findings(record["findings"], adapter_result.findings) :
          record["findings"]
        combined_coverage = merge_coverage ? CoverageEvaluator.combine(record["coverage"], coverage) :
          record["coverage"]
        state = TRANSIENT_OUTCOMES.include?(adapter_result.outcome) ? "retry_scheduled" :
          (role == "verification" ? "verifying" : "reviewing")
        updated = publish(
          record,
          "state" => state, "outcome" => nil,
          "attempt_ids" => record["attempt_ids"] + [ attempt_id ],
          "current_attempt_id" => attempt_id,
          "coverage" => combined_coverage, "findings" => findings,
          "routes" => record["routes"] + [ route ], "artifacts" => artifacts,
          "blockers" => [], "required_action" => nil,
          "retry_at" => retry_at, "execution_allowed" => false
        )
        [ updated, adapter_result ]
      end

      # Adapter injection and provider output share the same admission rules.
      # The provider adapter performs this check inside its output-repair boundary.
      def admit_decline_result(result, request, plan_bytes)
        return result unless result.successful? && !request.standing_declines.empty?

        findings = ResultParser.reconcile_findings(result.findings, request.standing_declines, Hive::SecretPatterns.redact(plan_bytes))
        ResultParser.validate_residual_evidence!(
          result.residual_evidence, standing_declines: request.standing_declines, kind: request.kind
        )
        result.with(findings: findings)
      rescue InvalidRecord => error
        Adapters::Base::Result.new(
          outcome: "retryable_failure", diagnostic: error.message,
          rejected_output: JSON.generate(result.to_h),
          route_receipt: result.route_receipt.merge("diagnostic_source" => "parser")
        )
      end

      def ensure_planner_revision(record, plan_bytes, findings)
        role = "planner_revision"
        max_attempts = 1 + Integer(@cfg.dig("plan_review", "attempts", "max_transient"))
        loop do
          route = latest_route(record, role)
          if route && TRANSIENT_OUTCOMES.include?(route["outcome"])
            if attempts_in_current_run(record, role) >= max_attempts
              record, pending = schedule_transient_series_recovery(record, role, route)
              return [ record, nil, true ] if pending

              next
            end
            return [ record, nil, true ] if retry_in_future?(route["retry_at"])
          end

          attempt_id = Identity.attempt(record.review_id)
          revision_identity, fallback = planner_revision_identity(record)
          declines = standing_declines(record)
          decline_by_id = declines.to_h { |row| [ row.fetch("fingerprint"), row ] }
          work = findings.map { |finding| decline_by_id.fetch(finding.fingerprint, finding) }
          revision = @planner_revision.call(
            review_id: record.review_id, plan_bytes:, findings: work, standing_declines: declines,
            planner_identity: revision_identity,
            planner_authority: planner_identity(record),
            pending_findings: pending_decision_findings(record).map(&:to_h),
            timeout_sec: @cfg.dig("plan_review", "attempts", "timeout_sec")
          )
          retry_at = if TRANSIENT_OUTCOMES.include?(revision.outcome)
            default_retry_at(record, role, attempt_id)
          end
          route = planner_revision_route(
            revision, record, requested: revision_identity, fallback:,
            attempt_id:, retry_at:
          )
          refs = @store.write_attempt!(
            review_id: record.review_id, attempt_id:, plan_bytes:,
            result: revision.to_h, coverage: [], route_receipt: route
          )
          artifacts = record["artifacts"].merge(
            "planner_revision_input" => refs.fetch("input_plan"),
            "planner_revision_result" => refs.fetch("result"),
            "planner_revision_coverage" => refs.fetch("coverage"),
            "planner_revision_route" => refs.fetch("route_receipt")
          )
          attempts = attempts_in_current_run(record, role) + 1
          pending = TRANSIENT_OUTCOMES.include?(revision.outcome) && attempts < max_attempts
          state = pending ? "retry_scheduled" : "revising"
          attributes = {
            "state" => state, "outcome" => nil,
            "attempt_ids" => record["attempt_ids"] + [ attempt_id ],
            "current_attempt_id" => attempt_id,
            "routes" => record["routes"] + [ route ], "artifacts" => artifacts,
            "blockers" => [],
            "required_action" => pending ? "retry planner revision after #{retry_at}" : nil,
            "retry_at" => pending ? retry_at : nil, "execution_allowed" => false
          }
          if revision.outcome == "decline_alternative_conflict"
            conflict = revision.conflict
            target = conflict.fetch("finding_fingerprint")
            decision_id = decline_by_id.fetch(target).fetch("decision_id")
            blocker = { "owner" => "operator", "reason" => revision.outcome, "finding_fingerprint" => target,
                        "diagnostic" => "#{conflict.fetch('requirement')} — #{conflict.fetch('explanation')}" }
            stopped = terminal(
              Record.new(record.to_h.merge(attributes)), state: "blocked", outcome: "blocked", blockers: [ blocker ],
              required_action: DeclineRecovery.required_action(decision_id, linked_plan_command)
            )
            return [ stopped.record, revision, true ]
          end
          record = publish(record, attributes)
          if TRANSIENT_OUTCOMES.include?(revision.outcome) && !pending
            record, pending = schedule_transient_series_recovery(record, role, route)
            return [ record, nil, true ] if pending

            next
          end

          return [ record, revision, pending ]
        end
      end

      def terminal(record, state:, outcome:, findings: record["findings"], blockers: [],
                   required_action: nil, degradation_reason: nil)
        next_version = record.version + 1
        resolution = {
          "review_id" => record.review_id, "version" => next_version,
          "state" => state, "outcome" => outcome,
          "plan_digest" => record.plan_digest,
          "candidate_plan_digest" => record["candidate_plan_digest"],
          "policy_fingerprint" => record.policy_fingerprint,
          "computed_level" => record.computed_level,
          "effective_level" => record.effective_level,
          "coverage" => record["coverage"], "findings" => findings,
          "decisions" => record["decisions"], "routes" => record["routes"],
          "blockers" => blockers, "required_action" => required_action,
          "degradation_reason" => degradation_reason,
          "execution_allowed" => %w[skipped cleared degraded_cleared].include?(state),
          "resolved_at" => record["updated_at"]
        }
        reference = @store.write_review_artifact!(
          review_id: record.review_id, basename: "resolution-v#{next_version}.json",
          content: resolution, json: true
        )
        Projection.new(publish(
          record,
          "state" => state, "outcome" => outcome, "findings" => findings,
          "blockers" => blockers, "required_action" => required_action,
          "degradation_reason" => degradation_reason,
          "artifacts" => record["artifacts"].merge("resolution" => reference),
          "retry_at" => nil,
          "execution_allowed" => %w[skipped cleared degraded_cleared].include?(state)
        ))
      end

      def publish(record, attributes)
        data = record.to_h.merge(stringify(attributes))
        data["version"] = record.version + 1
        data["updated_at"] = timestamp
        @store.publish_current!(Record.new(data), expected_version: record.version)
      end

      def publish_transition(record, state:, required_action:, **attributes)
        publish(
          record,
          {
            "state" => state, "outcome" => nil, "blockers" => [],
            "required_action" => required_action, "execution_allowed" => false
          }.merge(stringify(attributes))
        )
      end

      def requested_coverage(review_id, policy_fingerprint, level: nil)
        required = Array(@cfg.dig("plan_review", "coverage", "required"))
        optional = Array(@cfg.dig("plan_review", "coverage", "optional"))
        unless level.nil? || adversarial_lens?(level)
          required -= [ "adversarial" ]
          optional -= [ "adversarial" ]
        end
        (required.map { |name| [ name, true ] } + optional.map { |name| [ name, false ] })
          .uniq { |name, _required| name }
          .map do |name, required_value|
            {
              "name" => name, "required" => required_value, "status" => "requested",
              "fingerprint" => Identity.coverage(
                review_id:, name:, policy_fingerprint:
              )
            }.freeze
          end.freeze
      end

      def coverage_for(role, review_id, policy_fingerprint)
        rows = requested_coverage(review_id, policy_fingerprint)
        if role == "adversarial"
          row = rows.find { |entry| entry.fetch("name") == "adversarial" }
          [ row || coverage_row(review_id, policy_fingerprint, "adversarial", required: true) ]
        else
          selected = rows.reject { |entry| entry.fetch("name") == "adversarial" }
          selected.empty? ?
            [ coverage_row(review_id, policy_fingerprint, "whole_document", required: true) ] :
            selected
        end
      end

      def coverage_row(review_id, policy_fingerprint, name, required:)
        {
          "name" => name, "required" => required, "status" => "requested",
          "fingerprint" => Identity.coverage(
            review_id:, name:, policy_fingerprint:
          )
        }.freeze
      end

      def consume_approval_policies(record)
        findings = record["findings"].map { |entry| Finding.new(entry) }
        decisions = record["decisions"].dup
        artifacts = record["artifacts"].dup
        changed = false
        findings.map! do |finding|
          unless finding.classification == "gated_auto" && finding.lifecycle == "open"
            next finding
          end
          match = ApprovalPolicy.match(
            finding:, policies: @cfg.dig("plan_review", "approval_policies"),
            review_id: record.review_id, policy_fingerprint: record.policy_fingerprint,
            now: @clock.call
          )
          next finding unless match

          decision = Decision.new(
            "schema" => Decision::SCHEMA, "schema_version" => Decision::SCHEMA_VERSION,
            "review_id" => record.review_id,
            "task_generation" => record.task_generation.to_s,
            "policy_fingerprint" => record.policy_fingerprint,
            "expected_artifact_digest" => Projection.new(record).observation_digest,
            "target_fingerprint" => finding.fingerprint,
            "action" => "approve_finding", "value" => {}, "reason" => nil,
            "origin" => "policy", "operator" => "policy:#{match.receipt.fetch('policy_id')}",
            "policy_receipt" => match.receipt, "decided_at" => timestamp
          )
          reference = @store.write_decision!(
            review_id: record.review_id, target_fingerprint: finding.fingerprint,
            decision_id: decision.decision_id, data: decision.to_h
          )
          decisions << decision.to_h
          artifacts["decision_#{decision.decision_id}"] = reference
          changed = true
          Finding.new(finding.to_h.merge(
            "lifecycle" => "approved", "decision_id" => decision.decision_id
          ))
        end
        return record unless changed

        publish_transition(
          record, state: "reviewing", required_action: nil,
          findings: findings.map(&:to_h), decisions: decisions, artifacts: artifacts
        )
      end

      def pending_decision_findings(record)
        record["findings"].map { |entry| Finding.new(entry) }.select(&:blocking?)
      end

      def accepted_findings(record)
        record["findings"].map { |entry| Finding.new(entry) }.select do |finding|
          finding.classification == "safe_auto" && finding.lifecycle == "open" ||
            %w[approved answered].include?(finding.lifecycle) ||
            finding.declined? && !finding["incorporated_at"]
        end
      end

      def standing_declines(record)
        declines = record["findings"].select { |row| row["lifecycle"] == "declined" }
        return [] if declines.empty?
        decisions = record["decisions"].to_h { |row| [ row.fetch("decision_id"), row ] }
        evidence = Array(persisted_result(record, "verification")["residual_evidence"])
        declines.map do |finding|
          id = finding.fetch("decision_id")
          baseline = record["artifacts"].fetch("decline_baseline_#{id}")
          row = finding.merge(
            "decision" => decisions.fetch(id), "receipt" => record["artifacts"].fetch("decision_#{id}"),
            "baseline" => baseline.merge("text" => @store.read_reference(baseline).force_encoding(Encoding::UTF_8))
          )
          correction = evidence.find { |item| item["finding_fingerprint"] == finding["fingerprint"] && item["status"] == "not_followed" }
          row["residual_evidence"] = correction if correction
          row
        end
      end

      def incorporate_findings(entries, accepted, candidate_digest)
        accepted_ids = accepted.map(&:fingerprint)
        entries.map do |entry|
          finding = Finding.new(entry)
          if finding.declined?
            row = finding.to_h
            row = row.except("verified_at", "verified_candidate_digest") unless finding.verified_on?(candidate_digest)
            row["incorporated_at"] ||= timestamp if accepted_ids.include?(finding.fingerprint)
            next row
          end
          next finding.to_h unless accepted_ids.include?(finding.fingerprint)

          finding.to_h.merge("lifecycle" => "incorporated", "incorporated_at" => timestamp)
        end
      end

      def apply_verification(record, observed, outcome, evidence)
        existing = record["findings"].map { |entry| Finding.new(entry) }
        verification = Array(observed).map { |entry| entry.is_a?(Finding) ? entry : Finding.new(entry) }
        verification_by_id = verification.to_h { |finding| [ finding.fingerprint, finding ] }
        decisions = record["decisions"].to_h { |decision| [ decision.fetch("decision_id"), decision ] }
        verdicts = Array(evidence).each_with_object({}) do |row, by_id|
          next unless row.is_a?(Hash) && row["evidence"].is_a?(String) && !row["evidence"].strip.empty?

          by_id[row["finding_fingerprint"]] = row["status"]
        end
        success = SUCCESS_OUTCOMES.include?(outcome)
        digest = record["candidate_plan_digest"]
        updated = existing.map do |finding|
          next finding.to_h unless success

          verdict = verdicts[finding.fingerprint]
          observed_finding = verification_by_id[finding.fingerprint]
          if finding.declined?
            verify_decline(finding, verdict, digest)
          elsif observed_finding && finding.classification != "fyi" && finding.lifecycle != "waived"
            reopen_verification_finding(finding, observed_finding, decisions[finding["decision_id"]])
          elsif %w[incorporated approved answered].include?(finding.lifecycle) && verdict == "verified"
            finding.to_h.merge("lifecycle" => "verified", "verified_at" => timestamp)
          else
            finding.to_h
          end
        end
        known = updated.to_h { |entry| [ entry.fetch("fingerprint"), true ] }
        verification.each do |finding|
          updated << finding.to_h unless known[finding.fingerprint]
        end
        return [ updated, [] ] unless success

        blockers = verification.reject { |finding| finding.classification == "fyi" || finding.resolved? }.map do |finding|
          { "owner" => "operator", "reason" => "verification_finding", "finding_fingerprint" => finding.fingerprint }
        end
        updated.each do |entry|
          pending_decline = entry["lifecycle"] == "declined" && entry["incorporated_at"] && !entry["verified_at"]
          next unless pending_decline || %w[incorporated approved answered].include?(entry["lifecycle"])

          blockers << { "owner" => "reviewer", "reason" => "disposition_verification_missing",
                        "finding_fingerprint" => entry.fetch("fingerprint") }
        end
        [ updated, blockers ]
      end

      def verify_decline(finding, verdict, digest)
        row = finding.to_h.except("verified_at", "verified_candidate_digest")
        return row.except("incorporated_at") if verdict == "not_followed"
        return row unless verdict == "verified" && digest && finding["incorporated_at"]

        row.merge("verified_at" => timestamp, "verified_candidate_digest" => digest)
      end

      # A successful verifier can discover either a new defect or that an
      # accepted disposition is still present. Both are inputs to another
      # planner pass, not terminal review evidence. Preserve the prior
      # decision when the same fingerprint recurs, consume any matching
      # approval policy immediately, and hand the daemon a runnable `revising`
      # state instead of parking on an operator-owned `awaiting_decision` row.
      # Only a gated or manual finding the operator has not decided yet parks
      # the review: the next round then integrates that decision together
      # with the residuals accepted here.
      def prepare_verification_followup(record, findings, observed, outcome, corrections:, plan_bytes:)
        actionable = Array(observed).map do |entry|
          entry.is_a?(Finding) ? entry : Finding.new(entry)
        end.reject { |finding| finding.classification == "fyi" || finding.resolved? }
        return [ record, findings, nil ] unless SUCCESS_OUTCOMES.include?(outcome)
        return [ record, findings, nil ] if actionable.empty? && corrections.zero?

        record = publish_transition(
          record, state: "reviewing", required_action: nil, findings: findings
        )
        record, pending = ensure_decision_triage(record, plan_bytes)
        return [ record, record["findings"], Projection.new(record) ] if pending

        record = consume_approval_policies(record)
        findings = record["findings"]
        accepted = accepted_findings(record)
        return [ record, findings, nil ] if accepted.empty?
        pending = pending_decision_findings(record)
        stopped = revision_round_limit_block(record, accepted, pending:)
        stopped ||= await_operator_decision(record, pending) unless pending.empty?
        return [ stopped.record, stopped.record["findings"], stopped ] if stopped

        reset = Hive::PlanReview.recovery_reset_route(
          latest_route(record, "verification"),
          "verification_followup" => true,
          "diagnostic" => "verification found #{actionable.length + corrections} actionable residual(s)"
        )
        record = publish_transition(
          record, state: "revising",
          required_action: "revise plan with verification findings",
          routes: record["routes"] + [ reset ]
        )
        [ record, record["findings"], Projection.new(record) ]
      end

      def reopen_verification_finding(existing, observed, decision)
        lifecycle = if existing.classification == "fyi"
          existing.lifecycle
        else
          case decision&.fetch("action")
          when "approve_finding" then "approved"
          when "answer_finding" then "answered"
          else "open"
          end
        end
        existing.to_h.merge(
          "title" => observed["title"],
          "description" => observed["description"],
          "evidence" => observed["evidence"],
          "lifecycle" => lifecycle,
          "verified_at" => nil
        )
      end

      # Whether the next planner round would exceed the budget. `pending` are
      # the gated and manual findings still awaiting the operator; the round
      # waits for them and can only run once each is approved or answered, so
      # they count toward the operator-decision round already.
      def revision_round_limit_reached?(record, accepted, pending: [])
        rounds = verification_revision_rounds(record)
        limit = max_revision_rounds(record)
        return false if rounds < limit
        return true if rounds >= limit + OPERATOR_DECISION_ROUNDS

        pending.empty? && accepted.none? { |finding| operator_decision?(finding) }
      end

      # Terminal for a review whose next round would exceed the budget, and a
      # no-op on re-entry once it is blocked. One fence for both the resume
      # path and the verification follow-up.
      def revision_round_limit_block(record, accepted, pending: [])
        return nil unless revision_round_limit_reached?(record, accepted, pending:)
        return Projection.new(record) if record.state == "blocked"

        terminal(
          record, state: "blocked", outcome: "blocked",
          blockers: [ { "owner" => "planner", "reason" => "revision_round_limit" } ],
          required_action: replan_action
        )
      end

      # A capped review cannot run another round, so the way forward is the
      # plan stage itself: the new planner run receives every operator
      # approval and answer from this review (Stages::Plan#carried_decisions_text)
      # and its review links to this one.
      def linked_plan_command
        project = @task.respond_to?(:project_name) ? @task.project_name : File.basename(@task.project_root.to_s)
        Shellwords.join([ "hive", "run", @task.slug.to_s, "--project", project.to_s ])
      end

      def replan_action
        "start a new linked plan: #{linked_plan_command} (operator decisions carry forward)"
      end

      # Parks the review on the first open gated or manual finding. Accepted
      # findings stay accepted until the operator decides the rest.
      def await_operator_decision(record, pending)
        first = pending.first
        action = Clearance.action_for(first)
        Projection.new(publish_transition(
          record, state: "awaiting_decision", required_action: action,
          blockers: pending.map { |finding| Clearance.send(:finding_blocker, finding) }
        ))
      end

      # Planner revision rounds allowed for the record's effective level. A
      # review whose level has no configured value keeps the historical cap.
      def max_revision_rounds(record)
        value = @cfg.dig("plan_review", "max_revision_rounds", record["effective_level"].to_s)
        value.is_a?(Integer) && value.positive? ? value : MAX_VERIFICATION_REVISION_ROUNDS
      end

      # Initial review legs. The adversarial leg runs only when the record
      # requested adversarial coverage, so a review created before the
      # adversarial lens became level-gated keeps the coverage it asked for.
      # The legs come from the record's own coverage, so a review keeps the
      # adversarial leg it requested. Two operator authority actions end it:
      # a waiver of that coverage, and a downgrade below adversarial_min_level.
      # Otherwise an unavailable adversarial family (e.g. Grok missing from a
      # container) keeps the review in a capability wait neither can end.
      def initial_roles(record)
        adversarial = record["coverage"].find { |entry| entry.fetch("name") == "adversarial" }
        if adversarial && adversarial["status"] != "waived" && !downgraded_below_adversarial_lens?(record)
          %w[primary adversarial]
        else
          %w[primary]
        end
      end

      def downgraded_below_adversarial_lens?(record)
        Array(record["decisions"]).any? { |decision| decision["action"] == "downgrade_level" } &&
          !adversarial_lens?(record.effective_level)
      end

      # "off" disables the adversarial leg at every level for projects whose
      # plans are always mandatory but do not want the extra lens.
      def adversarial_lens?(level)
        minimum = @cfg.dig("plan_review", "adversarial_min_level") || "mandatory"
        return false if minimum == "off"

        Hive::PlanReview.higher_level(level, minimum) == level
      end

      def operator_decision?(finding)
        %w[gated_auto manual].include?(finding.classification) &&
          %w[approved answered declined].include?(finding.lifecycle)
      end

      def verification_revision_rounds(record)
        record["routes"].count do |route|
          route["role"] == "planner_revision" && SUCCESS_OUTCOMES.include?(route["outcome"])
        end
      end

      def merge_findings(existing, observed)
        by_id = existing.to_h do |entry|
          finding = Finding.new(entry)
          [ finding.fingerprint, finding.to_h ]
        end
        Array(observed).each do |entry|
          finding = entry.is_a?(Finding) ? entry : Finding.new(entry)
          by_id[finding.fingerprint] ||= finding.to_h
        end
        by_id.values.sort_by { |entry| [ entry.fetch("display_order"), entry.fetch("fingerprint") ] }
      end

      def candidate_bytes(record)
        reference = record["artifacts"]["candidate_plan"]
        reference && @store.read_reference(reference)
      end

      def persisted_result(record, role)
        reference = record["artifacts"]["#{role}_result"]
        return {} unless reference

        JSON.parse(@store.read_reference(reference))
      rescue JSON::ParserError
        raise InvalidRecord, "persisted #{role} result is invalid JSON"
      end

      def verification_targets(record)
        record["findings"].map { |entry| Finding.new(entry) }.select do |finding|
          finding.declined? || %w[incorporated approved answered].include?(finding.lifecycle)
        end
      end

      def attempts_in_current_run(record, role)
        routes = record["routes"].select { |entry| entry["role"] == role }
        reset = routes.rindex { |entry| entry["recovery_reset"] == true }
        routes = routes.drop(reset + 1) if reset
        # A provider quota wall is not a failed attempt of the review: it
        # never exhausts the transient budget, so the leg keeps retrying on
        # the hourly provider cadence instead of parking.
        routes.count { |entry| entry["attempt_id"] && entry["outcome"] != PROVIDER_LIMIT_OUTCOME }
      end

      # Mandatory initial coverage is a liveness requirement, not an operator
      # waiver prompt. The per-series max still bounds one invocation, while a
      # persisted recovery reset lets later daemon ticks try again after a
      # widening cooldown. Standard reviews retain their degraded fallback;
      # verification retries and successful planner-revision rounds retain
      # their separate caps.
      # A provider quota is the only blocker: the plan itself is fine and the
      # operator `retry` action resumes verification once the quota resets.
      # "New linked plan" sent operators to a needless replan.
      def verification_blocked_action(blockers)
        quota_only = blockers.reject { |blocker| blocker["reason"] == "verification_finding" }
                             .all? { |blocker| blocker["reason"] == "candidate_verification_provider_limit" }
        return "retry plan review after the provider limit resets (plan-review retry)" if quota_only

        "resolve verification blockers with a new linked plan"
      end

      def automatic_transient_series_recovery?(record, role, route)
        return false if role == "decision_triage" && route["diagnostic_source"] == "parser"

        (role == "decision_triage" ||
          record.effective_level == "mandatory" && %w[primary adversarial].include?(role)) &&
          TRANSIENT_OUTCOMES.include?(route["outcome"]) &&
          !route["attempt_id"].to_s.empty?
      end

      def schedule_transient_series_recovery(record, role, route)
        role_routes = record["routes"].select { |entry| entry["role"] == role }
        last_success = role_routes.rindex { |entry| SUCCESS_OUTCOMES.include?(entry["outcome"]) }
        role_routes = role_routes.drop(last_success + 1) if last_success
        series = role_routes.count do |entry|
          entry["transient_series_recovery"] == true
        end + 1
        retry_at = transient_series_retry_at(record, role, route, series)
        pending = retry_in_future?(retry_at)
        diagnostic = if role == "planner_revision"
          "transient planner revision attempt series exhausted; retrying automatically"
        else
          "transient reviewer attempt series exhausted; retrying automatically"
        end
        attributes = {
          "transient_series_recovery" => true,
          "transient_series" => series,
          "retry_at" => retry_at,
          "diagnostic" => diagnostic
        }
        if role == "planner_revision"
          attributes["planner_revision_contract_version"] =
            PlannerRevision::RESULT_CONTRACT_VERSION
        end
        reset = Hive::PlanReview.recovery_reset_route(
          route, attributes
        )
        state = pending ? "retry_scheduled" :
          (role == "planner_revision" ? "revising" : "reviewing")
        label = role == "planner_revision" ? "planner revision" : "#{role} review"
        required_action = pending ?
          "retry #{label} automatically after #{retry_at}" :
          "retry #{label} automatically"
        resumed = publish_transition(
          record, state:, required_action:,
          routes: record["routes"] + [ reset ], retry_at: pending ? retry_at : nil
        )
        [ resumed, pending ]
      end

      def transient_series_retry_at(record, role, route, series)
        exponent = [ series - 1, 9 ].min
        delay = [ TRANSIENT_SERIES_RETRY_BASE_SEC * (2**exponent),
                  TRANSIENT_SERIES_RETRY_CAP_SEC ].min
        jitter_window = [ delay / 5, 5 * 60 ].min
        jitter_seed = Digest::SHA256.hexdigest("#{record.review_id}:#{role}:#{series}")[0, 8]
        jitter = jitter_seed.to_i(16) % (jitter_window + 1)
        anchor = Time.iso8601(route["retry_at"].to_s)
        (anchor + delay + jitter).utc.iso8601(6)
      rescue ArgumentError
        (@clock.call + delay + jitter).utc.iso8601(6)
      end

      def default_retry_at(record, role, attempt_id)
        ordinal = attempts_in_current_run(record, role) + 1
        base = [ 5 * (2**(ordinal - 1)), 60 ].min
        jitter = Digest::SHA256.hexdigest(attempt_id)[0, 4].to_i(16) % (base + 1)
        (@clock.call + base + jitter).utc.iso8601(6)
      end

      def latest_initial_outcomes(record)
        initial_roles(record).map { |role| latest_route(record, role)&.fetch("outcome") }
      end

      def latest_route(record, role)
        record["routes"].reverse.find { |entry| entry["role"] == role }
      end

      def merge_route_receipts(base, adapter, role:, attempt_id:, outcome:, retry_at:,
                               diagnostic: nil)
        base = stringify(base)
        adapter = stringify(adapter)
        {
          "role" => role,
          "requested" => base["requested"] || adapter["requested"] || {},
          "actual" => adapter["actual"] || base["actual"] || {},
          "capability_result" => adapter["capability_result"] || base["capability_result"],
          "independence_verified" => adapter.fetch(
            "independence_verified", base.fetch("independence_verified", false)
          ),
          "independence_reason" => adapter["independence_reason"] || base["independence_reason"],
          "attempt_id" => attempt_id, "outcome" => outcome, "retry_at" => retry_at,
          "attempts" => base["attempts"] || adapter["attempts"],
          "usage" => adapter["usage"],
          "diagnostic_source" => adapter["diagnostic_source"] || base["diagnostic_source"],
          "diagnostic" => diagnostic
        }.compact
      end

      def reject_unverified_adversarial_coverage(coverage, role:, route:)
        return coverage unless role == "adversarial" && !route["independence_verified"]

        coverage.map do |entry|
          next entry unless entry.fetch("name") == "adversarial"

          entry.merge(
            "status" => "failed",
            "reason" => route["independence_reason"] || "independence_unverified"
          ).freeze
        end.freeze
      end

      def planner_route(identity)
        {
          "role" => "planner", "requested" => identity, "actual" => identity,
          "capability_result" => "captured", "independence_verified" => false,
          "independence_reason" => "authority_source",
          "planner_identity_contract_version" => PlannerIdentity::CONTRACT_VERSION
        }
      end

      def planner_revision_route(revision, record, requested:, fallback:,
                                 attempt_id: nil, retry_at: nil)
        actual = revision.route_receipt.empty? ? requested : revision.route_receipt
        route = {
          "role" => "planner_revision", "requested" => requested,
          "actual" => actual, "capability_result" => "present",
          "independence_verified" => false, "independence_reason" => "same_plan_authority",
          "outcome" => revision.outcome, "attempt_id" => attempt_id,
          "retry_at" => retry_at,
          "diagnostic" => revision.diagnostic,
          "planner_revision_contract_version" => PlannerRevision::RESULT_CONTRACT_VERSION
        }.compact
        return route unless fallback

        route.merge(
          "planner_revision_fallback" => true,
          "planner_authority" => planner_identity(record),
          "fallback_reason" => "captured_planner_transient_failure"
        )
      end

      def planner_revision_identity(record)
        authority = planner_identity(record)
        row = @cfg.dig("plan_review", "routes", "planner_revision_fallback")
        return [ authority, false ] unless row.is_a?(Hash)

        fallback = {
          "provider" => row.fetch("agent"), "model" => row.fetch("model"),
          "family" => row.fetch("family"), "effort" => row.fetch("effort"),
          "route" => row.fetch("route")
        }
        previous = latest_route(record, "planner_revision")
        return [ authority, false ] unless previous

        fallback_used = previous["planner_revision_fallback"] == true ||
          identity_matches?(previous["requested"], fallback)
        fallback_due = TRANSIENT_OUTCOMES.include?(previous["outcome"])
        (fallback_used || fallback_due) ? [ fallback, true ] : [ authority, false ]
      end

      def identity_matches?(observed, expected)
        observed.is_a?(Hash) && expected.all? do |key, value|
          observed[key].to_s == value.to_s
        end
      end

      def planner_identity(record)
        route = latest_route(record, "planner")
        stringify(route&.fetch("actual", nil) || @planner_identity)
      end

      def promote_candidate!(record, candidate_bytes)
        path = File.join(@task.folder, "plan.md")
        observed = safe_plan_digest(path)
        allowed = [ record.plan_digest, record["candidate_plan_digest"] ].compact
        unless allowed.include?(observed)
          raise StaleObservation, "canonical plan changed before candidate promotion"
        end
        unless Digest::SHA256.hexdigest(candidate_bytes.b) == record["candidate_plan_digest"]
          raise InvalidRecord, "candidate digest changed before promotion"
        end
        unless Hive::Verify::OptOut.read_file(path) == Hive::Verify::OptOut.read_content(candidate_bytes)
          raise InvalidRecord, "candidate changed operator verify_opt_out before promotion"
        end
        mode = File.stat(path).mode & 0o777
        Hive::AtomicFile.write(path, candidate_bytes, mode:)
        File.chmod(mode, path)
      end

      def with_task_mutation_lock
        raise Hive::TaskMeta::StaleTask, "plan review task is missing" unless @task_observation
        Hive::TaskMeta.validate_observation!(@task.folder, @task_observation)
        unless Hive::Lock.task_lock_held?(@task.folder)
          raise Hive::ConcurrentRunError,
                "plan review task mutation requires lifecycle custody"
        end
        yield
      end

      def persisted_run_level
        path = File.join(@store.root, "level.json")
        return nil unless File.file?(path) && !File.symlink?(path)

        JSON.parse(File.binread(path))["level"]
      rescue JSON::ParserError, SystemCallError, IOError
        nil
      end

      def task_generation = Identity.task_generation(@task)

      def task_id = (@task.id || @task.slug).to_s

      def ensure_review_requirement!
        with_task_mutation_lock do
          Hive::TaskMeta.validate_observation!(@task.folder, @task_observation)
          next if Hive::TaskMeta.plan_review_required?(@task.folder)

          result = Hive::TaskMeta.rewrite(
            @task.folder, { plan_review_required: true },
            observation: @task_observation
          )
          if result.stale?
            raise Hive::TaskMeta::StaleTask,
                  "plan review requirement lost task custody"
          end
        end
      rescue Hive::TaskMeta::StaleTask, Errno::ENOENT, Errno::ENOTDIR => error
        raise InvalidRecord, "plan review requirement rejected stale task: #{error.message}"
      rescue Hive::TaskMeta::InvalidMetadata => error
        raise InvalidRecord, "plan review requirement could not be persisted: #{error.message}"
      end

      def policy_configuration_fresh?(record)
        artifact = policy_artifact(record)
        return false unless artifact

        Policy.configuration_current?(@cfg, artifact:, record:) &&
          record["level_sources"]&.dig("run") == persisted_run_level
      rescue JSON::ParserError, KeyError, TypeError
        false
      end

      # The review's own policy identity still holds. A resolved review whose
      # reviewer routing alone moved keeps its verdict: re-derive its policy
      # fingerprint from today's plan signals and verdict-relevant settings
      # with the routing it ran under (see Policy.configuration_current?).
      def policy_identity_current?(record, policy, signals)
        return true if record.policy_fingerprint == policy.policy_fingerprint
        return false unless record.execution_allowed?

        artifact = policy_artifact(record)
        return false unless artifact

        Policy.evaluate(
          workflow_id: @task.workflow.id, signals:,
          config: Policy.resolved_review_config(@cfg, artifact:, record:),
          run_level: persisted_run_level
        ).policy_fingerprint == record.policy_fingerprint
      rescue JSON::ParserError, KeyError, TypeError
        false
      end

      def policy_artifact(record)
        reference = record["artifacts"]["policy"]
        return nil unless reference

        artifact = JSON.parse(@store.read_reference(reference))
        artifact.is_a?(Hash) ? artifact : nil
      end

      def retry_in_future?(value)
        value && Time.iso8601(value) > @clock.call
      rescue ArgumentError
        false
      end

      def safe_plan_digest(path)
        stat = File.lstat(path)
        return nil if stat.symlink? || !stat.file?

        Digest::SHA256.file(path).hexdigest
      rescue SystemCallError, IOError
        nil
      end

      def timestamp = @clock.call.utc.iso8601(6)

      def stringify(value)
        case value
        when Hash then value.to_h { |key, child| [ key.to_s, stringify(child) ] }
        when Array then value.map { |child| stringify(child) }
        when Symbol then value.to_s
        else value
        end
      end
    end
  end
end
