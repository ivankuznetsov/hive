require "fileutils"
require "json"
require "pathname"
require "securerandom"
require "hive/claude_launcher"
require "hive/agent_limit"
require "hive/artifact_firewall"
require "hive/artifacts/capture_toolkit"
require "hive/artifacts/outcome_evidence/contract"
require "hive/artifacts/outcome_evidence/identity"
require "hive/artifacts/outcome_evidence/rework"
require "hive/artifacts/outcome_evidence/store"
require "hive/atomic_file"
require "hive/implementation_limit_fallback"
require "hive/markers"
require "hive/terminal_outcome"
require "hive/verify"
require "hive/paths"
require "hive/stages/base"

module Hive
  module Stages
    module Artifacts
      module_function

      EVIDENCE_ROLES = %w[inference producer reviewer].freeze
      MAX_INFERENCE_ATTEMPTS = 2
      MAX_PRODUCER_ATTEMPTS = 2
      MAX_REVIEWER_ATTEMPTS = 2
      class RoleOutputError < Hive::Artifacts::OutcomeEvidence::StoreError; end
      class IntegrityError < Hive::Artifacts::OutcomeEvidence::StoreError; end
      class RoleAgentError < StandardError
        attr_reader :role, :profile, :result, :fallback_attrs

        # `fallback_attrs` names an implementation.limit_fallback evaluation
        # that left this role's limit standing (primary_agent /
        # fallback_agent / fallback_outcome); empty otherwise.
        def initialize(role:, profile:, result:, fallback_attrs: {})
          @role = role.to_s
          @profile = profile
          @result = result
          @fallback_attrs = fallback_attrs
          super("#{@role} agent did not return a successful durable output")
        end
      end
      DEFAULT_REVIEW_CAPABILITIES = {
        "proof_kinds" => Hive::Artifacts::OutcomeEvidence::Proof::KINDS,
        "temporal_video" => true
      }.freeze

      def run!(task, cfg)
        source_root = task.worktree_path || task.project_root
        policy = Hive::Verify::Policy.resolve(config: cfg || {}, task_folder: task.folder, source_root: source_root)
        marker = Hive::Markers.current(task.state_file)
        return { commit: nil, status: :complete } if
          !policy.enforced? && marker.name == :complete && marker.attrs["evidence_status"] == "unavailable"

        result = collect!(task, cfg)
        return result if policy.enforced? || result[:status] != :error

        marker = Hive::Markers.current(task.state_file)
        return result if %w[outcome_evidence_integrity_invalid outcome_evidence_reworks_exhausted].include?(marker.attrs["reason"]) ||
                         Hive::TerminalOutcome.outcome_evidence_rework?(marker.attrs) ||
                         (marker.attrs["reason"] == "outcome_evidence_invalid" && reviewer_rework_on_record?(task))

        Hive::Markers.set(
          task.state_file, :complete,
          marker.attrs.merge(
            "reason" => "evidence_best_effort", "evidence_status" => "unavailable",
            "warning_reason" => marker.attrs["reason"]
          )
        )
        warn "hive: evidence collection unavailable; continuing without accepted evidence (#{marker.attrs['reason']})"
        { commit: "artifacts_best_effort", status: :complete }
      end

      # Best effort keeps evidence infrastructure failures (quota, a blocked
      # capture capability, exhausted recaptures) from blocking delivery, and
      # still does after a rework. What it must not do once a reviewer has sent
      # the task back for implementation rework is admit a malformed package
      # (outcome_evidence_invalid): that would let the task skip the gate that
      # had just caught real gaps. That error stays retryable, and
      # `hive evidence recover` remains the operator escape.
      def reviewer_rework_on_record?(task)
        Dir.glob(File.join(task.folder, "outcome-evidence", "reworks", "rework-*.json")).any?
      end

      def collect!(task, cfg)
        FileUtils.touch(task.state_file) unless File.exist?(task.state_file)
        run_outcome_evidence!(task, cfg || {})
      rescue RoleAgentError => e
        publish_role_agent_error!(task, e)
      rescue Hive::Artifacts::OutcomeEvidence::Error, Hive::ArtifactFirewall::Error,
             Hive::Artifacts::BrowserGateway::GatewayError,
             Hive::Artifacts::CaptureMailbox::MailboxError,
             Hive::AgentError, Hive::ConfigError, KeyError => e
        Hive::Markers.set(
          task.state_file, :error,
          reason: e.is_a?(IntegrityError) || e.is_a?(Hive::Artifacts::OutcomeEvidence::ResolutionError) ||
            e.is_a?(Hive::ArtifactFirewall::Error) ? "outcome_evidence_integrity_invalid" : "outcome_evidence_invalid",
          diagnostic: e.message.to_s.byteslice(0, 200).to_s.scrub
        )
        { commit: "error", status: :error }
      end

      # Agent#run already classified provider stream failures. Preserve that
      # trusted envelope at the stage boundary instead of collapsing every
      # failed role into outcome_evidence_invalid. In particular, a 402/429
      # must publish limits_reached so the daemon applies the provider cooldown
      # rather than immediately spending another large prompt on the same wall.
      def publish_role_agent_error!(task, error)
        result = error.result || {}
        provider_error = result[:provider_error] || {}
        provider = provider_error[:provider] || error.profile&.name
        message = result[:error_message].to_s
        message = error.message if message.empty?

        if role_agent_limit?(result)
          limit_text = result[:limit_text].to_s
          limit_text = message if limit_text.empty?
          Hive::Markers.set(
            task.state_file, :error,
            reason: "limits_reached",
            provider: provider,
            message: message.byteslice(0, 200).to_s.scrub,
            retry_after: result[:retry_at] || Hive::AgentLimit.retry_after(text: limit_text),
            **error.fallback_attrs
          )
          return { commit: "limits_reached", status: :error }
        end

        Hive::Markers.set(
          task.state_file, :error,
          {
            reason: result[:error_reason] || "outcome_evidence_agent_failed",
            provider: provider,
            status: result[:status],
            status_code: provider_error[:status_code],
            message: message.byteslice(0, 200).to_s.scrub
          }.compact
        )
        { commit: "error", status: :error }
      end

      def role_agent_limit?(result)
        result[:error_reason].to_s == "limits_reached"
      end

      def run_outcome_evidence!(task, cfg, identity_resolver: nil, store: nil,
                                capture_toolkit: nil, rework_tracker: nil)
        project = File.basename(task.project_root)
        identity_resolver ||= Hive::Artifacts::OutcomeEvidence::Identity.new(
          task: task, project: project
        )
        identity = identity_resolver.resolve
        source_root = task.worktree_path || task.project_root
        policy = Hive::Verify::Policy.resolve(config: cfg, task_folder: task.folder, source_root: source_root)
        guard = frozen_identity_guard(identity_resolver, identity)
        custody_root = verification_custody_root(task)
        store ||= Hive::Artifacts::OutcomeEvidence::Store.new(task: task, project: project, policy_binding: policy.binding)
        recovery_error = begin
          Hive::Verify::Runner.reconcile_interrupted_runtimes!(
            custody_root: custody_root, source_root: source_root, config: cfg, identity_guard: guard
          )
          nil
        rescue Hive::Verify::AdapterDefectError, Hive::ConfigError => error
          guard.call(error.message)
          error
        end
        rework_tracker ||= Hive::Artifacts::OutcomeEvidence::Rework.new(
          task: task, project: project
        )
        capture_toolkit ||= Hive::Artifacts::CaptureToolkit.new
        if !recovery_error && store.accepted_for_identity?(identity)
          publish_complete_marker!(task, store.current)
          return { commit: action_for(:complete), status: :complete }
        end
        if store.blocked_for_identity?(identity)
          blocked = store.current
          unless blocked&.fetch("reason", nil) == "capability_blocked"
            publish_blocked_marker!(task, blocked)
            return { commit: "error", status: :error }
          end
        end
        if store.respond_to?(:rework_for_identity?) && store.rework_for_identity?(identity)
          pointer = store.current
          publish_blocked_marker!(task, pointer)
          return { commit: "error", status: :error }
        end

        requirement = store.requirement_for_identity(identity)
        review_context = if requirement && store.respond_to?(:review_context_for_identity)
          store.review_context_for_identity(identity) || {}
        else
          {}
        end
        inspection = if recovery_error
          { status: recovery_error.is_a?(Hive::ConfigError) ? :capability_blocked : :adapter_defect,
            error: recovery_error.message, metadata: {} }
        elsif policy.enforced?
          inspect_verify_context(task, cfg, policy, identity, guard)
        else
          { status: :absent, metadata: {} }
        end
        unless requirement
          review_context = store.materialize_review_context!(
            identity: identity,
            source_root: task.worktree_path || task.project_root
          ) if store.respond_to?(:materialize_review_context!)
          requirement = infer_requirement!(
            task: task, cfg: cfg, identity: identity, store: store,
            review_context: review_context, verify_metadata: inspection[:metadata]
          )
        end
        generation = requirement.fetch("generation")
        history = store.attempts(generation: generation).dup
        kinds = requirement.fetch("claims").map { |claim| claim.fetch("proof_kind") }
        requires_runtime = policy.enforced? && (policy.mode == "required" || kinds.any? { |kind| kind != "document" })
        runner = inspection[:runner] if requires_runtime
        if requires_runtime || recovery_error || policy.ambiguous?
          diagnostic = inspection[:error]
          case inspection[:status]
          when :absent
            diagnostic = "Missing project verification adapter at #{policy.path}"
          when :valid
            missing = Hive::Verify::Contract.proof_kinds_missing_surfaces(kinds, runner.info.fetch("surfaces"))
            diagnostic = "Verification adapter lacks surface coverage for #{missing.join(', ')}" unless missing.empty?
          end
          if diagnostic
            guard.call(diagnostic)
            return verification_failure!(task, store, requirement, history, rework_tracker,
                                         diagnostic, capability: inspection[:status] == :capability_blocked)
          end
        end
        store.purge_unfinalized_candidates!(generation: generation) if store.respond_to?(:purge_unfinalized_candidates!)
        if store.accepted?(generation: generation)
          publish_complete_marker!(task, store.current)
          return { commit: action_for(:complete), status: :complete }
        end

        producer_profile = nil
        begin
          preflight_reviewer!(cfg, requirement.fetch("claims"))
          producer_profile = preflight_producer!(cfg, requirement.fetch("claims"))
        rescue Hive::ConfigError => e
          pointer = store.publish_blocked!(
            generation: generation, reason: "capability_blocked",
            failed_targets: requirement.fetch("claims").map { |claim| claim.fetch("id") },
            reviewer_reasons: [ e.message ], attempt_ids: history.map { |item| item.fetch("attempt_id") }
          )
          publish_blocked_marker!(task, pointer)
          return { commit: "error", status: :error }
        end

        accepted = history.find { |attempt| attempt.fetch("status") == "accepted" }
        if accepted
          pointer = store.publish_current!(
            generation: generation, attempt_id: accepted.fetch("attempt_id")
          )
          publish_complete_marker!(task, pointer)
          return { commit: action_for(:complete), status: :complete }
        end

        max_recaptures = cfg.dig("artifacts", "evidence", "max_recaptures")
        max_recaptures = Hive::Config::DEFAULTS.dig(
          "artifacts", "evidence", "max_recaptures"
        ) if max_recaptures.nil?
        max_attempts = 1 + Integer(max_recaptures)

        loop do
          prior = history.last
          if prior&.fetch("status") == "rework"
            return rework_from_review!(
              task, store, requirement, history, prior, rework_tracker
            )
          end
          if prior&.fetch("status") == "blocked"
            return block_from_review!(task, store, requirement, history, prior)
          end
          if prior&.fetch("status") == "revise" &&
             unrecapturable_revision?(requirement, prior)
            return block_from_review!(task, store, requirement, history, prior)
          end
          if prior&.fetch("status") == "revise" && history.length >= max_attempts
            return block_from_review!(
              task, store, requirement, history, prior,
              reason: "recaptures_exhausted"
            )
          end

          revision = revision_guidance(requirement, prior)
          pending = store.pending_candidate(generation: generation) if
            store.respond_to?(:pending_candidate)
          if pending
            attempt_id = pending.fetch("attempt_id")
            producer = { actor: pending.fetch("producer") }
            replacements = pending.fetch("evidence")
          else
            attempt_number = history.length + 1
            attempt_id = format("attempt-%02d-%s", attempt_number, SecureRandom.hex(8))
            writable_root = File.join(
              task.folder, "outcome-evidence", "work", generation, attempt_id
            )
            writable_relative_root = Pathname.new(writable_root)
              .relative_path_from(Pathname.new(task.folder)).to_s
            snapshots = {}
            begin
              capture_tools = capture_toolkit.prepare!(
                kinds: kinds, task_root: task.folder, source_root: source_root,
                source_sha: identity.fetch("implementation_head"), writable_root: writable_root,
                producer_profile: producer_profile, verify_runner: runner
              )
              producer, retained = run_producer!(
                task: task, cfg: cfg, identity: identity,
                prompt_values: {
                  requirement_json: JSON.pretty_generate(requirement),
                  prior_evidence_json: JSON.pretty_generate(
                    prior ? prior.fetch("evidence") : []
                  ),
                  revision_json: JSON.pretty_generate(revision),
                  capture_tools_json: JSON.pretty_generate(capture_tools),
                  verify_metadata_json: JSON.pretty_generate(inspection[:metadata]),
                  writable_root: writable_root,
                  writable_relative_root: writable_relative_root
                },
                writable_root: writable_root,
                launch_environment: capture_toolkit.launch_environment,
                producer_add_dirs: capture_toolkit.producer_add_dirs,
                producer_permission_arguments: capture_toolkit.producer_permission_arguments,
                producer_runtime_policy: capture_toolkit.producer_runtime_policy
              ) do |candidate, _actor|
                validate_producer_candidate!(requirement, prior, revision, candidate)
                capture_toolkit.drain_mailbox!
                capture_toolkit.verify_session_health!(candidate)
                capture_toolkit.verify_captures!(candidate)
                ensure_producer_paths!(task, writable_root, candidate)
                guard.call
                store.retain_candidate!(generation: generation, attempt_id: attempt_id,
                                        evidence: candidate, producer: nil)
              end
              if runner
                retained.each do |entry|
                  entry.fetch("representations").each do |representation|
                    path = File.join(task.folder, representation.fetch("path"))
                    snapshots[path] = representation.values_at("bytes", "sha256")
                  end
                end
              end
            ensure
              begin
                capture_toolkit.close(proof_snapshots: snapshots)
              ensure
                remove_producer_work!(task, writable_root)
                guard.call($!&.message)
              end
            end
            store.record_candidate!(generation: generation, attempt_id: attempt_id,
                                    evidence: retained, producer: producer.fetch(:actor))
            replacements = retained
          end
          evidence = merge_candidate_evidence!(prior, replacements, revision)

          reviewer = run_reviewer!(
            task: task, cfg: cfg, identity: identity, requirement: requirement,
            evidence: evidence, review_context: review_context
          )
          reviewer_output = reviewer.fetch(:output)
          canonical_review = Hive::Artifacts::OutcomeEvidence::Contract.review!(
            requirement: requirement,
            evidence: evidence,
            producer: producer.fetch(:actor),
            reviewer: reviewer.fetch(:actor),
            output: {
              "review_scope_hashes" => representation_hashes(evidence),
              "verdicts" => reviewer_output.fetch("verdicts")
            }
          )
          review = canonical_review.slice("reviewer", "review_scope_hashes", "verdicts")
          status = semantic_review_status!(review.fetch("verdicts"))
          diagnostic = if status == "accepted"
            nil
          else
            Array(review.fetch("verdicts")).filter_map do |verdict|
              verdict.fetch("reason") unless verdict.fetch("verdict") == "accepted"
            end.join("; ").byteslice(0, 16_384).to_s.scrub
          end
          attempt = store.append_attempt!(
            generation: generation, attempt_id: attempt_id,
            status: status, evidence: evidence,
            producer: producer.fetch(:actor), review: review,
            diagnostic: diagnostic
          )
          history << attempt

          if status == "accepted"
            pointer = store.publish_current!(generation: generation, attempt_id: attempt_id)
            publish_complete_marker!(task, pointer)
            return { commit: action_for(:complete), status: :complete }
          end
          if status == "blocked"
            return block_from_review!(task, store, requirement, history, attempt)
          end
          if status == "rework"
            return rework_from_review!(
              task, store, requirement, history, attempt, rework_tracker
            )
          end
        end
      rescue Hive::Verify::AdapterDefectError, Hive::ConfigError => e
        raise unless requirement && history
        guard.call(e.message)
        verification_failure!(task, store, requirement, history, rework_tracker, e.message,
                              capability: e.is_a?(Hive::ConfigError))
      end

      def verification_custody_root(task)
        key = Digest::SHA256.hexdigest([ File.expand_path(task.project_root), task.slug ].join("\0"))
        File.join(Hive::Paths.state_home, "verification", key)
      end

      def frozen_identity_guard(resolver, expected)
        failure = nil
        lambda do |diagnostic = nil|
          begin
            verify_frozen_identity!(resolver, expected, diagnostic)
          rescue IntegrityError => e
            failure ||= e
          end
          raise failure if failure
        end
      end

      def verify_frozen_identity!(resolver, expected, diagnostic = nil)
        return if resolver.resolve == expected
        raise Hive::Artifacts::OutcomeEvidence::ResolutionError, "frozen implementation identity changed"
      rescue Hive::Artifacts::OutcomeEvidence::ResolutionError => e
        raise IntegrityError, [ e.message, diagnostic && Hive::SecretPatterns.redact(diagnostic) ].compact.join(". ")
      end

      def inspect_verify_context(task, cfg, _policy, identity, guard)
        root = task.worktree_path || task.project_root
        resolution = Hive::Verify::PathResolver.resolve!(source_root: root, config: cfg)
        return { status: :absent, metadata: {} } if resolution.unconfigured?

        runner = Hive::Verify::Runner.new(
          source_root: root, config: cfg, source_sha: identity.fetch("implementation_head"),
          custody_root: verification_custody_root(task), identity_guard: guard
        )
        info = runner.info!
        docs = Hive::Verify::Contract.read_verify_docs(root, resolution.directory)
        { status: :valid, runner: runner, metadata: { "adapter" => info, "documents" => docs } }
      rescue Hive::Verify::AdapterDefectError, Hive::ConfigError => e
        guard.call(e.message)
        { status: e.is_a?(Hive::ConfigError) ? :capability_blocked : :adapter_defect,
          error: Hive::SecretPatterns.redact(e.message), metadata: {} }
      end

      def verification_failure!(task, store, requirement, history, tracker, diagnostic, capability:)
        arguments = {
          generation: requirement.fetch("generation"),
          failed_targets: requirement.fetch("claims").map { |claim| claim.fetch("id") },
          reviewer_reasons: [ Hive::SecretPatterns.redact(diagnostic).byteslice(0, 1024).scrub ],
          attempt_ids: history.map { |item| item.fetch("attempt_id") }
        }
        pointer = if capability
          store.publish_blocked!(**arguments, reason: "capability_blocked")
        elsif tracker.records.length >= Hive::Artifacts::OutcomeEvidence::Rework::MAX_REWORKS
          store.publish_blocked!(**arguments, source: :controller, reason: "reworks_exhausted")
        else
          store.publish_rework!(**arguments, source: :controller)
        end
        publish_blocked_marker!(task, pointer)
        { commit: "error", status: :error }
      end

      # Capture may succeed while the producer's final descriptor contains a
      # mechanical field owned by the controller, malformed JSON structure, or
      # another correctable admission error. Inference and review already get
      # one bounded fresh-context repair; without the same channel here, Hive
      # discards useful private captures and turns a format typo into a whole
      # daemon retry. The admission block remains the authority and must pass
      # before anything reaches the independent reviewer.
      def run_producer!(task:, cfg:, identity:, prompt_values:, writable_root:,
                        launch_environment:, producer_add_dirs:,
                        producer_permission_arguments:, producer_runtime_policy:)
        repair = nil
        MAX_PRODUCER_ATTEMPTS.times do |index|
          producer_prompt = render_role_prompt(
            "artifacts_producer_prompt.md.erb", task,
            **prompt_values, repair_json: JSON.pretty_generate(repair || {})
          )
          producer = nil
          begin
            producer = run_role!(
              role: "producer", task: task, cfg: cfg, prompt: producer_prompt,
              identity: identity, writable_root: writable_root,
              launch_environment: launch_environment,
              producer_add_dirs: producer_add_dirs,
              producer_permission_arguments: producer_permission_arguments,
              producer_runtime_policy: producer_runtime_policy
            )
            output = producer.fetch(:output)
            unless output.keys == [ "evidence" ]
              raise RoleOutputError, "producer output must contain only evidence"
            end
            candidate = Array(output.fetch("evidence"))
            return [ producer, yield(candidate, producer.fetch(:actor)) ]
          rescue RoleOutputError, Hive::Artifacts::OutcomeEvidence::StoreError, KeyError => e
            # Store errors raised before run_role! returns describe a failed
            # or unsafe launch, not a repairable descriptor. Once the role
            # returned, however, store validation is exactly what this bounded
            # repair turn exists to correct.
            raise if e.is_a?(IntegrityError)
            raise if e.is_a?(Hive::Artifacts::OutcomeEvidence::StoreError) &&
              !e.is_a?(RoleOutputError) && !producer
            raise if index + 1 >= MAX_PRODUCER_ATTEMPTS

            repair = {
              "validation_error" => e.message.to_s.byteslice(0, 1024).to_s.scrub,
              "previous_output" => producer&.fetch(:output, nil),
              "instruction" =>
                "Reuse successful controller-issued captures when possible and return corrected JSON immediately."
            }
          end
        end
      end

      def infer_requirement!(task:, cfg:, identity:, store:, review_context:, verify_metadata: {})
        repair = nil
        MAX_INFERENCE_ATTEMPTS.times do |index|
          prompt = render_role_prompt(
            "artifacts_inference_prompt.md.erb", task,
            identity_json: JSON.pretty_generate(identity),
            verify_metadata_json: JSON.pretty_generate(verify_metadata),
            review_context_json: JSON.pretty_generate(review_context),
            repair_json: JSON.pretty_generate(repair || {})
          )
          begin
            inference = run_role!(
              role: "inference", task: task, cfg: cfg, prompt: prompt,
              identity: identity
            )
          rescue RoleOutputError => e
            raise if index + 1 >= MAX_INFERENCE_ATTEMPTS

            repair = {
              "validation_error" => e.message.to_s.byteslice(0, 1024).to_s.scrub,
              "previous_output" => nil
            }
            next
          end
          proposal = inference.fetch(:output)
          begin
            Hive::Artifacts::OutcomeEvidence::Contract.requirement!(
              implementation: identity, claims: proposal.fetch("claims"),
              exclusions: proposal.fetch("exclusions"),
              inference: inference.fetch(:actor)
            )
          rescue Hive::Artifacts::OutcomeEvidence::StoreError, KeyError => e
            raise if index + 1 >= MAX_INFERENCE_ATTEMPTS

            repair = {
              "validation_error" => e.message.to_s.byteslice(0, 1024).to_s.scrub,
              "previous_output" => proposal
            }
            next
          end

          return store.open_generation!(
            identity: identity,
            claims: proposal.fetch("claims"), exclusions: proposal.fetch("exclusions"),
            inference: inference.fetch(:actor),
            reviewer_capabilities: reviewer_capabilities(cfg)
          )
        end
      end

      def run_reviewer!(task:, cfg:, identity:, requirement:, evidence:, review_context:)
        repair = nil
        MAX_REVIEWER_ATTEMPTS.times do |index|
          reviewer_prompt = render_role_prompt(
            "artifacts_reviewer_prompt.md.erb", task,
            requirement_json: JSON.pretty_generate(requirement),
            evidence_json: JSON.pretty_generate(evidence),
            review_context_json: JSON.pretty_generate(review_context),
            repair_json: JSON.pretty_generate(repair || {})
          )
          begin
            reviewer = run_role!(
              role: "reviewer", task: task, cfg: cfg, prompt: reviewer_prompt,
              identity: identity
            )
            unless reviewer.fetch(:output).keys == [ "verdicts" ]
              raise RoleOutputError, "reviewer output must contain only verdicts"
            end
            # Check the verdict contract here as well as during the append.
            # append_attempt! runs after this loop returns, so a violation it
            # raises escapes the repair channel entirely and ends the stage —
            # yet an over-long or vague reason is exactly what one more
            # reviewer turn fixes. Validation only; nothing is persisted.
            begin
              Hive::Artifacts::OutcomeEvidence::Contract.verdicts!(reviewer.fetch(:output))
            rescue Hive::Artifacts::OutcomeEvidence::StoreError => e
              raise RoleOutputError, e.message
            end

            return reviewer
          rescue RoleOutputError => e
            raise if index + 1 >= MAX_REVIEWER_ATTEMPTS

            repair = {
              "validation_error" => e.message.to_s.byteslice(0, 1024).to_s.scrub,
              "instruction" => "Inspect the same retained evidence and return the verdict JSON immediately."
            }
          end
        end
      end

      def run_role!(role:, task:, cfg:, prompt:, identity:, writable_root: nil,
                    launch_environment: nil, producer_add_dirs: [],
                    producer_permission_arguments: nil, producer_runtime_policy: nil,
                    limit_fallback: nil)
        role = role.to_s
        raise Hive::ConfigError, "unknown outcome-evidence role #{role.inspect}" unless EVIDENCE_ROLES.include?(role)

        role_prompt = prompt
        actor_cfg = evidence_role_config(cfg, role)
        profile = if limit_fallback
          Hive::AgentProfiles.lookup(limit_fallback.fallback, cfg: cfg)
        else
          Hive::Stages::Base.stage_profile(
            cfg, "artifacts", explicit_agent: actor_cfg["agent"] || cfg.dig("artifacts", "agent")
          )
        end
        context_id = "#{role}-#{SecureRandom.hex(12)}"
        prompt = "Context identity: #{context_id}\n\n#{prompt}"
        FileUtils.mkdir_p(writable_root, mode: 0o700) if writable_root
        manifest = role_firewall_manifest(task, writable_root)
        agent_custody = Hive::ArtifactFirewall::AgentCustody.new(manifest)
        security = role_security_kwargs(
          role, task: task, cfg: cfg, profile: profile, actor_cfg: actor_cfg,
          writable_root: writable_root, producer_runtime_policy: producer_runtime_policy
        )
        launch_cfg, model_cfg = if limit_fallback
          fallback_role_launch_config(cfg, profile)
        else
          [ evidence_role_launch_config(cfg, actor_cfg), cfg ]
        end
        context = Hive::Attempts::Context.current
        launch_arguments = if context&.explicit_routing?
          { routing_arguments: nil }
        else
          Hive::Stages::Base.model_launch_arguments(
            model_cfg, "artifacts", profile,
            current: Hive::Stages::Base.model_routing_current(launch_cfg)
          )
        end
        routing = launch_arguments[:routing_arguments]
        launch_dirs = if role == "producer" && profile.workspace_write_supported?
          [ writable_root, *producer_add_dirs ].compact.uniq
        else
          [ task.folder, task.worktree_path ].compact.uniq
        end
        result = nil
        permission_arguments = producer_permission_arguments if role == "producer"
        begin
          result = Hive::Stages::Base.spawn_agent(
            task,
            prompt: prompt,
            add_dirs: launch_dirs,
            cwd: writable_root || task.worktree_path || task.folder,
            max_budget_usd: Hive::Stages::Base.stage_budget_usd(
              cfg, "artifacts", profile, default: Hive::Config::DEFAULTS.dig("budget_usd", "artifacts")
            ),
            timeout_sec: cfg.dig("timeout_sec", "artifacts") || Hive::Config::DEFAULTS.dig("timeout_sec", "artifacts"),
            log_label: limit_fallback ? limit_fallback.log_label("artifacts-#{role}-#{context_id}") :
              "artifacts-#{role}-#{context_id}",
            profile: profile,
            status_mode: :exit_code_only, cfg: cfg, mcp_scope: "artifacts",
            **launch_arguments,
            permission_arguments: permission_arguments,
            isolate_environment: true,
            launch_environment: launch_environment,
            agent_custody: agent_custody,
            # CaptureToolkit owns the Pi evidence policy for the whole
            # producer attempt. A bounded JSON-repair turn must reuse its
            # still-live runtime home and capture mailbox; Base otherwise
            # cleans a runtime policy after one spawn.
            cleanup_runtime_policy: producer_runtime_policy.nil?,
            final_message_max_bytes: Hive::Artifacts::OutcomeEvidence::Store::MAX_DOCUMENT_BYTES,
            **security
          )
        rescue Hive::AgentError => e
          report = agent_custody.report
          if report && !report.valid?
            raise IntegrityError,
                  "#{role} modified protected task state: #{report.diagnostic}"
          end

          raise Hive::Artifacts::OutcomeEvidence::StoreError,
                "#{role} agent failed before durable output: #{e.message}"
        ensure
          cleanup_producer_process_group(result) if role == "producer"
        end
        report = agent_custody.report
        if !report && result.is_a?(Hash) && result[:status] == :ok
          raise IntegrityError,
                "#{role} agent custody was not invoked"
        end
        if report && !report.valid?
          raise IntegrityError,
                "#{role} modified protected task state: #{report.diagnostic}"
        end
        unless result && result[:status] == :ok
          if !limit_fallback && result.is_a?(Hash) && role_agent_limit?(result)
            return run_role_limit_fallback!(
              role: role, task: task, cfg: cfg, prompt: role_prompt, identity: identity,
              profile: profile, launch_cfg: launch_cfg, result: result
            )
          end

          raise RoleAgentError.new(role: role, profile: profile, result: result)
        end
        if result[:final_message_truncated] == true
          raise Hive::Artifacts::OutcomeEvidence::StoreError,
                "#{role} output was truncated and cannot establish durable evidence"
        end
        resolved = Hive::Artifacts::OutcomeEvidence::Identity.new(
          task: task, project: File.basename(task.project_root)
        ).resolve
        unless resolved == identity
          raise IntegrityError,
                "#{role} changed the frozen implementation source"
        end

        {
          actor: {
            "context_id" => context_id,
            "agent" => profile.name.to_s,
            "model" => effective_actor_value(
              context, routing, launch_cfg, :model, "provider-default"
            ),
            "effort" => effective_actor_value(
              context, routing, launch_cfg, :effort, "default"
            )
          },
          output: parse_role_output!(result[:final_message], role)
        }
      end

      # implementation.limit_fallback for the read-only inference and
      # reviewer roles (see Hive::ImplementationLimitFallback). The producer
      # is excluded: its capture toolkit, permission arguments and runtime
      # policy were prepared for the producer profile before launch, so its
      # limit is annotated `fallback_outcome=unsupported` instead. An
      # approved substitute is journaled and the role re-runs once, in a
      # fresh context, on the fallback profile. A substitute that also fails
      # keeps the primary's limit, annotated with the fallback outcome.
      def run_role_limit_fallback!(role:, task:, cfg:, prompt:, identity:, profile:, launch_cfg:, result:)
        primary_error = lambda do |attrs|
          RoleAgentError.new(role: role, profile: profile, result: result, fallback_attrs: attrs)
        end
        if role == "producer"
          fallback = Hive::ImplementationLimitFallback.configured_fallback(cfg, profile.name)
          raise primary_error.call({}) unless fallback

          Hive::ImplementationLimitFallback.log(
            "artifacts producer: #{profile.name} hit a usage/credit limit; fallback #{fallback} is not " \
            "supported for the producer, whose capture toolkit is prepared for #{profile.name}"
          )
          raise primary_error.call(
            primary_agent: profile.name.to_s, fallback_agent: fallback, fallback_outcome: "unsupported"
          )
        end

        limit_text = result[:limit_text].to_s
        limit_text = result[:error_message].to_s if limit_text.empty?
        plan = Hive::ImplementationLimitFallback.plan(
          cfg: cfg, stage: "artifacts", role: "artifacts #{role}", primary: profile.name.to_s,
          limit_text: limit_text, error_message: result[:error_message]
        )
        raise primary_error.call({}) unless plan
        raise primary_error.call(plan.marker_attrs) unless plan.substitute?

        substitute_launch, = fallback_role_launch_config(
          cfg, Hive::AgentProfiles.lookup(plan.fallback, cfg: cfg)
        )
        recorded = Hive::ImplementationLimitFallback.record!(
          task: task, cfg: cfg, plan: plan,
          primary: { "provider" => profile.name.to_s, "model" => launch_cfg["model"] },
          substitute: { "provider" => plan.fallback, "model" => substitute_launch["model"] }
        )
        raise primary_error.call(plan.marker_attrs("failed")) unless recorded

        begin
          substituted = run_role!(
            role: role, task: task, cfg: cfg, prompt: prompt, identity: identity,
            limit_fallback: plan
          )
        rescue RoleAgentError => e
          outcome = Hive::ImplementationLimitFallback.finish(
            plan, ok: false, limited: e.result.is_a?(Hash) && role_agent_limit?(e.result)
          )
          raise primary_error.call(plan.marker_attrs(outcome))
        end
        Hive::ImplementationLimitFallback.finish(plan, ok: true, limited: false)
        substituted
      end

      # [launch_cfg, model_routing_cfg] for a substitute role launch:
      # artifacts.model/effort and the `models:` routes apply only when
      # artifacts.agent names the fallback; otherwise the fallback profile's
      # default model runs.
      def fallback_role_launch_config(cfg, profile)
        stage = cfg["artifacts"].is_a?(Hash) ? cfg["artifacts"] : {}
        if stage["agent"].to_s == profile.name.to_s
          [ stage.slice("model", "effort"), cfg ]
        else
          [ {}, Hive::ImplementationLimitFallback.fallback_cfg(cfg) ]
        end
      end

      def cleanup_producer_process_group(result)
        pgid = Integer(result&.fetch(:pgid, nil), exception: false)
        return unless pgid&.positive?

        Process.kill("TERM", -pgid)
        sleep 0.1
        Process.kill("KILL", -pgid)
      rescue Errno::ESRCH
        nil
      end

      def effective_actor_value(context, routing, actor_cfg, field, fallback)
        value = if context&.explicit_routing?
          context.public_send(field)
        else
          routing&.public_send(field) || actor_cfg[field.to_s]
        end
        value = value.to_s
        value.empty? ? fallback : value
      end

      def role_security_kwargs(role, task:, cfg:, profile:, actor_cfg:,
                               writable_root: nil, producer_runtime_policy: nil)
        if role == "producer"
          unless writable_root
            raise Hive::ConfigError,
                  "outcome-evidence producer requires a controller-scoped evidence-write root"
          end
          if profile.workspace_write_supported?
            return { permission_mode: Hive::AgentProfile::WORKSPACE_WRITE_PERMISSION_MODE }
          end
          if producer_runtime_policy
            return Hive::Stages::Base.tool_scope_kwargs(
              permission_mode: producer_runtime_policy.permission_mode,
              allowed_tools: producer_runtime_policy.allowed_tools,
              disallowed_tools: producer_runtime_policy.disallowed_tools,
              runtime_policy: producer_runtime_policy
            )
          end
          unless Hive::AgentSupport.supports?(profile, :Launch)
            raise Hive::ConfigError,
                  "outcome-evidence producer agent #{profile.name.inspect} cannot enforce " \
                  "controller-scoped evidence writes"
          end
          evidence_glob = File.join(File.expand_path(writable_root), "**")
          scope = Hive::Stages::Base.stage_permission_scope(
            cfg, "artifacts.evidence.producer", task, profile,
            base_add_dirs: [ task.folder, task.worktree_path ].compact,
            explicit_permission_spec: {
              "preset" => "scoped",
              "tools" => [ "Read", "LS", "Grep", "Glob", "Edit(#{evidence_glob})" ]
            }
          )
          return Hive::Stages::Base.tool_scope_kwargs(scope)
        end

        spec = actor_cfg.fetch("permissions", "read-only")
        if role != "producer" && spec.to_s != "read-only" &&
           !(spec.is_a?(Hash) && spec["preset"].to_s == "read-only")
          raise Hive::ConfigError, "artifacts.evidence.#{role} permissions cannot exceed read-only"
        end
        stage_scoped = Hive::AgentSupport.supports?(profile, :Launch) ||
          Hive::AgentSupport.supports?(profile, :LaunchPolicy)
        if role != "producer" && !stage_scoped
          if profile.read_only_supported?
            return { permission_mode: Hive::AgentProfile::READ_ONLY_PERMISSION_MODE }
          end

          require "hive/workflow_package/runtime_policy"
          source_root = task.worktree_path || task.project_root
          runtime_policy = Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            spec,
            task_folder: source_root,
            package_root: task.folder,
            profile: profile
          )
          return Hive::Stages::Base.tool_scope_kwargs(
            permission_mode: runtime_policy.permission_mode,
            allowed_tools: runtime_policy.allowed_tools,
            disallowed_tools: runtime_policy.disallowed_tools,
            runtime_policy: runtime_policy
          )
        end

        scope = Hive::Stages::Base.stage_permission_scope(
          cfg, "artifacts.evidence.#{role}", task, profile,
          base_add_dirs: [ task.folder, task.worktree_path ].compact,
          explicit_permission_spec: spec
        )
        Hive::Stages::Base.tool_scope_kwargs(scope)
      end

      def preflight_reviewer!(cfg, claims)
        capabilities = reviewer_capabilities(cfg)
        kinds = Array(capabilities["proof_kinds"]).map(&:to_s)
        required = Array(claims).map { |claim| claim.fetch("proof_kind") }.uniq
        missing = required - kinds
        unless missing.empty?
          raise Hive::ConfigError, "artifacts evidence reviewer lacks proof kinds: #{missing.join(', ')}"
        end
        if required.include?("video") && capabilities["temporal_video"] != true
          raise Hive::ConfigError,
                "artifacts evidence review must support retained temporal video and " \
                "controller-derived ordered frames"
        end
        true
      end

      def reviewer_capabilities(cfg)
        evidence_role_config(cfg, "reviewer").fetch(
          "capabilities", DEFAULT_REVIEW_CAPABILITIES
        )
      end

      def preflight_producer!(cfg, claims)
        actor_cfg = evidence_role_config(cfg, "producer")
        profile = Hive::Stages::Base.stage_profile(
          cfg, "artifacts", explicit_agent: actor_cfg["agent"] || cfg.dig("artifacts", "agent")
        )
        required = Array(claims).map { |claim| claim.fetch("proof_kind") }.uniq
        unsupported = required - [ "document" ]
        support = Hive::AgentSupport.for(profile)
        if unsupported.any? && !support&.respond_to?(:validate_capture_profile!)
          raise Hive::ConfigError,
                "artifacts evidence producer #{profile.name.inspect} cannot use the managed " \
                "agent-browser capture boundary; configure a Codex or Pi producer"
        end
        support.validate_capture_profile!(profile:, unsupported:) if unsupported.any?
        profile
      end

      def semantic_review_status!(verdicts)
        values = Array(verdicts).map { |verdict| verdict.fetch("verdict").to_s }
        unless values.any? && (values - %w[accepted revise rework blocked]).empty?
          raise Hive::Artifacts::OutcomeEvidence::StoreError,
                "semantic reviewer returned an unknown or empty verdict set"
        end
        return "rework" if values.include?("rework")
        return "blocked" if values.include?("blocked")
        return "revise" if values.include?("revise")

        "accepted"
      end

      def revision_guidance(requirement, prior)
        return [] unless prior

        claim_ids = requirement.fetch("claims").map { |claim| claim.fetch("id") }
        prior.dig("review", "verdicts").to_a.filter_map do |verdict|
          next unless verdict.fetch("verdict") == "revise"
          next unless claim_ids.include?(verdict.fetch("target_id"))

          verdict.slice("target_id", "reason")
        end
      end

      def unrecapturable_revision?(requirement, prior)
        claim_ids = requirement.fetch("claims").map { |claim| claim.fetch("id") }
        prior.dig("review", "verdicts").to_a.any? do |verdict|
          verdict.fetch("verdict") == "revise" &&
            !claim_ids.include?(verdict.fetch("target_id"))
        end
      end

      def validate_producer_candidate!(requirement, prior, revision, candidate)
        if Array(candidate).empty?
          raise Hive::Artifacts::OutcomeEvidence::StoreError,
                "producer evidence must contain at least one evidence entry"
        end

        revision_targets = prior ? Array(revision).map { |item| item.fetch("target_id") } : nil
        Hive::Artifacts::OutcomeEvidence::Contract.validate_evidence_claims!(
          requirement: requirement, evidence: candidate,
          revision_targets: revision_targets
        )
      end

      def merge_candidate_evidence!(prior, replacements, revision)
        return replacements unless prior

        target_ids = Array(revision).map { |item| item.fetch("target_id") }
        replacement_claims = Array(replacements).flat_map do |entry|
          Array(entry.fetch("claims"))
        end.uniq
        unexpected = replacement_claims - target_ids
        if replacement_claims.empty? || !unexpected.empty?
          message = "targeted recapture may replace only claims requested for revision"
          unless unexpected.empty?
            message = "#{message}: unexpected #{unexpected.map(&:inspect).join(', ')}; " \
                      "allowed revision targets: #{target_ids.map(&:inspect).join(', ')}"
          end
          raise Hive::Artifacts::OutcomeEvidence::CandidateClaimError, message
        end

        preserved = Array(prior.fetch("evidence")).filter_map do |entry|
          copy = JSON.parse(JSON.generate(entry))
          copy["claims"] = Array(copy.fetch("claims")) - replacement_claims
          copy unless copy.fetch("claims").empty?
        end
        preserved + replacements
      end

      def block_from_review!(task, store, requirement, history, attempt,
                             reason: "review_blocked")
        verdicts = attempt.dig("review", "verdicts").to_a
        failed = verdicts.reject { |verdict| verdict.fetch("verdict") == "accepted" }
        pointer = store.publish_blocked!(
          generation: requirement.fetch("generation"), reason: reason,
          failed_targets: failed.map { |verdict| verdict.fetch("target_id") },
          reviewer_reasons: failed.map { |verdict| verdict.fetch("reason") },
          attempt_ids: history.map { |item| item.fetch("attempt_id") }
        )
        publish_blocked_marker!(task, pointer)
        { commit: "error", status: :error }
      end

      def rework_from_review!(task, store, requirement, history, attempt,
                              rework_tracker)
        if rework_tracker.records.length >=
           Hive::Artifacts::OutcomeEvidence::Rework::MAX_REWORKS
          return block_from_review!(
            task, store, requirement, history, attempt,
            reason: "reworks_exhausted"
          )
        end

        verdicts = attempt.dig("review", "verdicts").to_a
        failed = verdicts.reject { |verdict| verdict.fetch("verdict") == "accepted" }
        pointer = store.publish_rework!(
          generation: requirement.fetch("generation"),
          failed_targets: failed.map { |verdict| verdict.fetch("target_id") },
          reviewer_reasons: failed.map { |verdict| verdict.fetch("reason") },
          attempt_ids: history.map { |item| item.fetch("attempt_id") }
        )
        publish_blocked_marker!(task, pointer)
        { commit: "error", status: :error }
      end

      def evidence_role_config(cfg, role)
        value = cfg.dig("artifacts", "evidence", role)
        value.is_a?(Hash) ? value : {}
      end

      def evidence_role_launch_config(cfg, actor_cfg)
        launch = actor_cfg.slice("model", "effort")
        stage_agent = cfg.dig("artifacts", "agent")
        role_agent = actor_cfg["agent"]
        if role_agent.nil? || role_agent.to_s == stage_agent.to_s
          launch["model"] ||= cfg.dig("artifacts", "model")
          launch["effort"] ||= cfg.dig("artifacts", "effort")
        end
        launch
      end

      def parse_role_output!(source, role)
        text = source.to_s
        if text.empty? || text.bytesize > Hive::Artifacts::OutcomeEvidence::Store::MAX_DOCUMENT_BYTES
          raise RoleOutputError, "#{role} output is missing or oversized"
        end
        value = parse_role_json(text)
        raise RoleOutputError, "#{role} output must be one exact JSON object" unless value.is_a?(Hash)
        value
      rescue JSON::ParserError => e
        raise RoleOutputError, "#{role} output is invalid JSON: #{e.message}"
      end

      def parse_role_json(text)
        JSON.parse(
          text, object_class: Hive::Artifacts::OutcomeEvidence::Document::StrictHash,
          allow_duplicate_key: false
        )
      rescue JSON::ParserError => original_error
        fenced = text.match(
          /\A(?<preamble>.*?)```json[ \t]*\r?\n(?<json>.*?)\r?\n```[ \t]*(?:\r?\n)?\z/m
        )
        trailing = text.match(
          /\A(?<preamble>.*?)(?:\r?\n){2,}[ \t]*(?<json>\{.*\})[ \t]*(?:\r?\n)?\z/m
        )
        candidate = fenced || trailing
        raise original_error unless candidate && !candidate[:preamble].include?("```")

        JSON.parse(
          candidate[:json], object_class: Hive::Artifacts::OutcomeEvidence::Document::StrictHash,
          allow_duplicate_key: false
        )
      end

      def ensure_producer_paths!(task, writable_root, evidence)
        relative_root = Pathname.new(writable_root).relative_path_from(Pathname.new(task.folder)).to_s
        prefix = "#{relative_root}/"
        Array(evidence).each do |entry|
          next if entry.dig("source", "type").to_s == "project_provider"

          Array(entry["representations"]).each do |representation|
            path = Hive::Artifacts::OutcomeEvidence::Identity.validate_changed_path!(representation.fetch("path"))
            unless path.start_with?(prefix)
              raise Hive::Artifacts::OutcomeEvidence::StoreError,
                    "producer evidence must remain under its controller-owned writable root"
            end
          end
        end
      end

      def representation_hashes(evidence)
        Array(evidence).flat_map do |entry|
          Array(entry.fetch("representations")).filter_map do |row|
            row["sha256"]&.to_s&.downcase
          end
        end.uniq.sort
      end

      def remove_producer_work!(task, writable_root)
        work_root = File.join(task.folder, "outcome-evidence", "work")
        path = File.expand_path(writable_root)
        prefix = "#{File.expand_path(work_root)}#{File::SEPARATOR}"
        unless path.start_with?(prefix)
          raise Hive::Artifacts::OutcomeEvidence::StoreError,
                "producer cleanup root escapes controller-owned work storage"
        end

        stat = File.lstat(path)
        if stat.symlink? || !stat.directory?
          File.unlink(path)
        else
          FileUtils.remove_entry_secure(path)
        end
      rescue Errno::ENOENT
        nil
      end

      def role_firewall_manifest(task, writable_root)
        protected = (
          Hive::ArtifactFirewall::ORCHESTRATOR_OWNED +
          %w[artifact.md capture-requirement.json pr.md]
        ).uniq
        Hive::ArtifactFirewall::Manifest.new(
          root: task.folder, protected_anchors: protected,
          permitted_writable_roots: [ writable_root || task.folder ].compact,
          required_outputs: {}
        )
      end

      def render_role_prompt(template, task, **values)
        Hive::Stages::Base.render(
          template,
          Hive::Stages::Base::TemplateBindings.new(
            {
              task_folder: task.folder, worktree_path: task.worktree_path,
              artifact_file: task.state_file,
              user_supplied_tag: Hive::Stages::Base.user_supplied_tag
            }.merge(values)
          )
        )
      end

      def publish_complete_marker!(task, pointer)
        source = <<~MARKDOWN
          Outcome evidence generation: #{pointer.fetch("generation")}
          Accepted attempt: #{pointer.fetch("attempt_id")}

          <!-- COMPLETE -->
        MARKDOWN
        Hive::AtomicFile.write(task.state_file, source, mode: 0o600)
      end

      def publish_blocked_marker!(task, pointer)
        reason = "outcome_evidence_#{pointer.fetch('reason')}"
        Hive::Markers.set(
          task.state_file, :error,
          reason: reason,
          generation: pointer.fetch("generation"),
          recovery_digest: pointer.fetch("recovery_digest"),
          attempt_count: pointer.fetch("attempt_count"),
          failed_targets: pointer.fetch("failed_targets").join(",")
        )
      end

      def action_for(marker_name)
        case marker_name
        when :complete then "artifacts_collected"
        when :error then "error"
        else marker_name.to_s
        end
      end
    end
  end
end
