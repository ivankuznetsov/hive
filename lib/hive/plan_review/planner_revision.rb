require "hive/verify/opt_out"
require "digest"
require "erb"
require "json"
require "securerandom"
require "hive/artifact_firewall"
require "hive/markers"
require "hive/model_routing"
require "hive/plan_review/disposable_worktree"
require "hive/plan_review/plan_signals"
require "hive/plan_review/workspace_scope"
require "hive/secret_patterns"

module Hive
  module PlanReview
    class PlannerRevision
      MAX_CANDIDATE_BYTES = 1024 * 1024
      MAX_CONFLICT_BYTES = 8192
      RESULT_CONTRACT_VERSION = 3

      Result = Data.define(:outcome, :candidate_bytes, :candidate_digest, :route_receipt, :diagnostic, :conflict) do
        def initialize(conflict: nil, **attributes)
          super(conflict:, **attributes)
        end

        def success? = outcome == "success"

        def to_h
          {
            "outcome" => outcome, "candidate_digest" => candidate_digest,
            "route_receipt" => route_receipt, "diagnostic" => diagnostic
          }.tap { |data| data["conflict"] = conflict if conflict }
        end
      end

      class HiveRunner
        def initialize(task:, cfg:)
          @task = task
          @cfg = cfg
        end

        def call(prompt:, workspace:, output_path:, planner_identity:, timeout_sec:, conflict_path: nil)
          require "hive/stages/base"

          profile = Hive::AgentProfiles.lookup(planner_identity.fetch("provider"), cfg: @cfg)
          scope = Hive::PlanReview::WorkspaceScope.launch_kwargs(
            profile:, workspace:, role: "planner_revision"
          )
          protected = Hive::ArtifactFirewall::ORCHESTRATOR_OWNED.to_h do |name|
            [ name, File.join(@task.folder, name) ]
          end
          protected["meta.yml"] = @task.meta_yml_path
          protected["plan-review-current"] = File.join(@task.folder, "plan-review", "current.json")
          protected["revision-input"] = File.join(workspace, "input-plan.md")
          outputs = { "candidate-plan" => output_path }
          outputs["decline-conflict"] = conflict_path if conflict_path
          manifest = Hive::ArtifactFirewall::Manifest.new(
            root: @task.folder,
            protected_anchors: protected,
            permitted_writable_roots: [ workspace ],
            required_outputs: outputs
          )
          custody = Hive::ArtifactFirewall::AgentCustody.new(manifest)
          result = Hive::Stages::Base.spawn_agent(
            @task,
            prompt:, add_dirs: [ workspace ], cwd: workspace,
            max_budget_usd: @cfg.dig("budget_usd", "plan"),
            timeout_sec:, log_label: "plan-review-revision",
            profile:, expected_output: output_path, status_mode: :output_file_exists,
            cfg: @cfg, **launch_arguments(profile, planner_identity),
            agent_custody: custody, mcp_scope: "plan_review", **scope
          )
          report = custody.report
          unless report
            unless result[:status] == :ok
              return {
                "status" => "retryable_failure",
                "diagnostic" => result[:error_message]
              }
            end

            return {
              "status" => "terminal_failure",
              "diagnostic" => "planner revision agent custody was not invoked"
            }
          end
          if report.tampered?
            return {
              "status" => "terminal_failure",
              "diagnostic" => "planner revision modified protected artifacts: #{report.tampered_labels.join(', ')}"
            }
          end
          if conflict_path
            violation = report.required_output_violations.find { |row| row.label == "decline-conflict" }
            return { "status" => "success", "actual_route" => served_route(planner_identity, result) } unless violation
            unless %i[required_output_missing required_output_empty].include?(violation.kind)
              return { "status" => "terminal_failure", "diagnostic" => violation.diagnostic }
            end
          end
          output_valid = report.required_output_violations.none? { |row| row.label == "candidate-plan" }
          complete_candidate = output_valid && Hive::Markers.current(output_path).name == :complete
          # A complete custody-validated candidate is durable evidence even when
          # the provider's terminal status is lost. `read_candidate!` repeats
          # the marker validation before accepting the candidate.
          unless complete_candidate
            return { "status" => "retryable_failure", "diagnostic" => result[:error_message] }
          end

          diagnostic = if result[:timed_out]
                         "salvaged complete candidate after planner timeout"
          elsif result[:status] != :ok
                         "salvaged complete candidate after planner telemetry failure"
          end

          {
            "status" => "success",
            "diagnostic" => diagnostic,
            "actual_route" => served_route(planner_identity, result)
          }
        rescue Hive::ArtifactFirewall::Error => e
          { "status" => "terminal_failure", "diagnostic" => e.message }
        rescue Hive::AgentError => e
          {
            "status" => "retryable_failure", "diagnostic" => e.message,
            "actual_route" => planner_identity
          }
        end

        private

        def served_route(planner_identity, result)
          planner_identity.merge("model" => result.dig(:usage, :model).to_s).reject do |key, value|
            key == "model" && value.empty?
          end
        end

        def launch_arguments(profile, identity)
          model = normalized_control(identity["model"])
          effort = normalized_control(identity["effort"])
          provenance = {
            model: routing_provenance(model), effort: routing_provenance(effort)
          }
          resolution = Hive::ModelRouting::Resolution.new(
            stage: "plan", provider: profile.name,
            model: model || "default", effort: effort || "default", provenance:
          )
          routing = profile.routing_arguments(
            resolution, source: "captured plan-review planner identity"
          )
          routing ? { routing_arguments: routing } : { cli_flags: [] }
        end

        def normalized_control(value)
          normalized = value.to_s.strip
          return if normalized.empty? || %w[default inherit unknown].include?(normalized)

          normalized
        end

        def routing_provenance(value)
          Hive::ModelRouting::Provenance.new(
            kind: value ? :exact : :legacy, key: value ? "plan" : nil
          )
        end
      end

      def initialize(task:, cfg:, runner: HiveRunner.new(task:, cfg:))
        @task = task
        @cfg = cfg
        @runner = runner
      end

      def call(review_id:, plan_bytes:, findings:, planner_identity:, timeout_sec:,
               planner_authority: planner_identity, pending_findings: [], standing_declines: [])
        DisposableWorktree.open(
          project_root: @task.project_root,
          prefix: "hive-plan-revision-worktree-"
        ) do |workspace|
          input_path = File.join(workspace, "input-plan.md")
          output_path = File.join(workspace, "candidate-output.md")
          unless standing_declines.empty?
            # Edit-only planner profiles need an existing file to publish a report.
            conflict_path = File.join(workspace, "decline-conflict-#{SecureRandom.hex(8)}.json")
            File.open(conflict_path, "wx", 0o600) { }
          end
          expected_opt_out = Hive::Verify::OptOut.read_content(plan_bytes)
          redacted_plan = Hive::SecretPatterns.redact(plan_bytes.to_s)
          File.binwrite(input_path, redacted_plan)
          File.chmod(0o600, input_path)
          seed_candidate!(output_path, redacted_plan)
          prompt = render_prompt(
            input_path:, output_path:, findings:, review_id:, planner_identity:,
            planner_authority:, pending_findings:, standing_declines:, conflict_path:
          )
          observed = stringify(@runner.call(
            prompt:, workspace:, output_path:, planner_identity:, timeout_sec:,
            **(conflict_path ? { conflict_path: } : {})
          ) || {})
          unless observed["status"] == "success"
            return result(observed.fetch("status", "terminal_failure"), nil, observed)
          end

          if conflict_path && (conflict = read_conflict(conflict_path, standing_declines, redacted_plan))
            return result("decline_alternative_conflict", nil, observed, conflict)
          end
          bytes = read_candidate!(output_path, workspace, expected_opt_out)
          return result("success", bytes, observed)
        end
      rescue InvalidRecord, Hive::ConfigError => e
        result("terminal_failure", nil, "diagnostic" => e.message)
      end

      private

      # A planner revision is another long-form Pi workload. Starting with no
      # output recreates the ordinary plan-stage failure: the provider can
      # spend minutes reasoning, then lose the stream before its first full
      # write. Seed the candidate from the immutable input without its terminal
      # marker so the agent can make bounded edits in place. The checkpoint can
      # never be accepted or salvaged as a completed revision on its own.
      def seed_candidate!(path, plan_bytes)
        text = plan_bytes.to_s.dup.force_encoding(Encoding::UTF_8)
        raise InvalidRecord, "planner revision input is invalid UTF-8" unless text.valid_encoding?

        checkpoint = text.sub(/(?:\r?\n)?<!-- COMPLETE -->\r?\n?\z/, "\n")
        File.binwrite(path, checkpoint)
        File.chmod(0o600, path)
      end

      def render_prompt(input_path:, output_path:, findings:, review_id:, planner_identity:,
                        planner_authority:, pending_findings:, standing_declines:, conflict_path:)
        source = File.read(File.expand_path("../../../templates/plan_revision_prompt.md.erb", __dir__))
        ERB.new(source, trim_mode: "-").result_with_hash(
          nonce: SecureRandom.hex(24), input_path:, output_path:, review_id:,
          findings_json: JSON.pretty_generate(Array(findings).map do |finding|
            finding.respond_to?(:to_h) ? finding.to_h : finding
          end),
          pending_findings_json: JSON.pretty_generate(pending_findings),
          standing_declines_json: JSON.pretty_generate(standing_declines),
          conflict_path:, max_conflict_bytes: MAX_CONFLICT_BYTES,
          planner_identity_json: JSON.generate(planner_identity),
          planner_authority_json: JSON.generate(planner_authority)
        )
      end

      def read_conflict(path, declines, plan)
        bytes = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
          raise InvalidRecord, "decline conflict report must be a regular file" unless file.stat.file?

          file.read(MAX_CONFLICT_BYTES + 1).to_s
        end
        return if bytes.empty?
        raise InvalidRecord, "decline conflict report exceeds the size limit" if bytes.bytesize > MAX_CONFLICT_BYTES
        raise InvalidRecord, "decline conflict report must be UTF-8" unless bytes.force_encoding(Encoding::UTF_8).valid_encoding?
        report = JSON.parse(bytes)
        unless report.is_a?(Hash) && report.keys.sort == %w[explanation finding_fingerprint requirement] &&
               report.values.all? { |value| value.is_a?(String) && !value.strip.empty? }
          raise InvalidRecord, "decline conflict report requires a finding, requirement and explanation"
        end
        decline = declines.find { |row| row["fingerprint"] == report["finding_fingerprint"] }
        unless decline&.dig("decision", "action") == "decline_finding" && decline.dig("decision", "value", "alternative") &&
               plan.include?(report["requirement"])
          raise InvalidRecord, "decline conflict must identify a supplied alternative and quote an explicit plan requirement"
        end
        report.transform_values { |value| Hive::SecretPatterns.redact(value) }
      rescue Errno::ENOENT
        nil
      rescue JSON::ParserError, SystemCallError, IOError
        raise InvalidRecord, "invalid decline conflict report"
      end

      def read_candidate!(path, workspace, expected_opt_out)
        expanded = File.expand_path(path)
        unless expanded.start_with?("#{File.expand_path(workspace)}#{File::SEPARATOR}")
          raise InvalidRecord, "candidate plan escapes revision workspace"
        end
        stat = File.lstat(expanded)
        raise InvalidRecord, "candidate plan is a symlink" if stat.symlink?
        raise InvalidRecord, "candidate plan is not a regular file" unless stat.file?

        bytes = File.binread(expanded, MAX_CANDIDATE_BYTES + 1)
        if bytes.bytesize > MAX_CANDIDATE_BYTES
          raise InvalidRecord, "candidate plan exceeds the size limit"
        end
        text = bytes.dup.force_encoding(Encoding::UTF_8)
        raise InvalidRecord, "candidate plan is invalid UTF-8" unless text.valid_encoding?
        unless Hive::Verify::OptOut.read_content(text) == expected_opt_out
          raise InvalidRecord, "candidate changed operator verify_opt_out"
        end
        marker = Hive::Markers.current(expanded)
        unless marker.name == :complete
          raise InvalidRecord, "candidate plan must end with the COMPLETE plan marker"
        end
        text
      rescue Errno::ENOENT
        raise InvalidRecord, "planner did not publish candidate-plan.md"
      end

      def result(outcome, bytes, observed, conflict = nil)
        Result.new(
          outcome: outcome.to_s,
          candidate_bytes: bytes,
          candidate_digest: bytes && Digest::SHA256.hexdigest(bytes.b),
          route_receipt: stringify(observed["actual_route"] || {}),
          diagnostic: Hive::SecretPatterns.redact(observed["diagnostic"].to_s),
          conflict:
        ).freeze
      end

      def stringify(value)
        return {} unless value.respond_to?(:to_h)

        value.to_h { |key, child| [ key.to_s, child ] }
      end
    end
  end
end
