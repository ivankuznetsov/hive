require "hive/artifacts/capture_toolkit"
require "hive/verify/doctor"
require "hive/verify/setup_author"

module Hive
  module Verify
    class SetupProof
      Proof = Hive::Artifacts::OutcomeEvidence::Proof

      def self.call(checkout:, config:, descriptor:, manifest_path:)
        new(checkout, config, descriptor, manifest_path).call
      end

      def initialize(checkout, config, descriptor, manifest_path)
        @checkout, @descriptor, @manifest_path = checkout, descriptor, manifest_path
        @config = Hive::Config.with_explicit_verify_path(
          config.merge("project_root" => checkout.root,
                       "verify" => config.fetch("verify", {}).merge("mode" => "required")),
          descriptor.fetch("verify_path")
        )
        @sha = descriptor.fetch("source_sha")
      end

      def call
        check_manifest!
        cache_parent = File.dirname(@manifest_path)
        Dir.mktmpdir("verify-cache-", cache_parent) do |cache|
          runner = Runner.new(source_root: @checkout.root, config: @config, source_sha: @sha,
                              self_proof_manifest: @manifest_path, cache_root: cache)
          report = Doctor.new(source_root: @checkout.root, config: @config, runner:).call
          unless report.fetch("ok")
            failures = report.fetch("checks").reject { |row| row.fetch("ok") }
            raise AdapterDefectError, failures.map { |row| row.fetch("message") }.join(". ")
          end
          adapter = @descriptor.fetch("verify_path")
          @docs = Contract.read_verify_docs(@checkout.root, File.dirname(adapter))
          StubDetector.check!(Contract.adapter!(@checkout.root, adapter), contract_docs)
          surfaces = report.fetch("surfaces")
          runner.negative_doctor_probe!(surfaces:)
          profile = Doctor.producer!(@config)
          journeys = @descriptor.fetch("new_journeys")
          journeys = [ @descriptor.fetch("journeys").fetch(0) ] if journeys.empty?
          journeys.each do |journey|
            drive!(runner, profile, surfaces, journey)
            check_manifest!
          end
        end
        true
      end

      private

      def check_manifest!
        unless File.realpath(@manifest_path) == @manifest_path && !@manifest_path.start_with?(@checkout.root + "/") &&
               @checkout.head == @sha
          raise AdapterDefectError, "invalid self-proof source or manifest"
        end
        expected = JSON.generate(@descriptor)
        File.open(@manifest_path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |io|
          unless io.stat.file? && io.stat.size == expected.bytesize && io.read(expected.bytesize + 1) == expected
            raise AdapterDefectError, "verification self-proof manifest changed"
          end
        end
        @descriptor.fetch("files").each do |path, record|
          image = @checkout.image(path)
          actual = if image
            { "mode" => image.fetch("mode"), "sha256" => Digest::SHA256.hexdigest(Base64.strict_decode64(image.fetch("bytes"))) }
          end
          raise AdapterDefectError, "verification self-proof file differs: #{path}" unless actual == record
        end
      rescue SystemCallError
        raise AdapterDefectError, "invalid self-proof manifest"
      end

      def contract_docs
        directory = File.dirname(@descriptor.fetch("verify_path"))
        @docs.select do |path, _|
          file = directory == "." ? path : File.join(directory, path)
          @descriptor.fetch("files")[file]
        end
      end

      def drive!(runner, profile, surfaces, journey)
        kinds = []
        kinds.concat(%w[screenshot video]) if surfaces.include?("web")
        kinds << "terminal" if surfaces.intersect?(%w[cli api worker])
        Dir.mktmpdir("hive-verify-proof-", "/tmp") do |root|
          toolkit = Hive::Artifacts::CaptureToolkit.new
          write_root = File.join(root, "capture")
          snapshots = {}
          begin
            tools = toolkit.prepare!(kinds:, task_root: root, source_root: @checkout.root, source_sha: @sha,
                                     writable_root: write_root, producer_profile: profile, verify_runner: runner)
            doc = @docs.fetch("features/#{File.basename(journey)}")
            evidence = produce!(toolkit, profile, tools, write_root, journey, doc)
            toolkit.drain_mailbox!
            toolkit.verify_session_health!(evidence)
            validate_evidence!(evidence, kinds, journey)
            toolkit.verify_captures!(evidence)
            evidence.each_with_index do |entry, index|
              retained = Proof.materialize_producer!(entry, task_folder: root, expected_head: @sha,
                                                     destination_root: "retained-#{index}")
              retained.fetch("representations").each do |representation|
                snapshots[File.join(root, representation.fetch("path"))] = representation.values_at("bytes", "sha256")
              end
            end
          ensure
            toolkit.close(proof_snapshots: snapshots)
          end
        end
      end

      def validate_evidence!(evidence, kinds, journey)
        unless evidence.is_a?(Array) && evidence.length.between?(1, 8)
          raise AdapterDefectError, "expected managed runtime proof for #{journey}"
        end
        evidence.each do |entry|
          unless entry.is_a?(Hash) && kinds.include?(entry["kind"]) && entry["claims"] == [ "journey" ] && !entry.key?("source")
            raise AdapterDefectError, "unexpected proof kind, claim, or source for #{journey}"
          end
          rows = entry["representations"]
          unless rows.is_a?(Array) && rows.all? { |row| row.is_a?(Hash) && row["path"].to_s.start_with?("capture/") }
            raise AdapterDefectError, "expected representations inside the capture directory"
          end
        end
      end

      def produce!(toolkit, profile, tools, write_root, journey, document)
        requirement = { "claims" => [ { "id" => "journey", "statement" => "Perform #{journey} and capture its observable result." } ] }
        prompt = Hive::Stages::Base.render("artifacts_producer_prompt.md.erb", Hive::Stages::Base::TemplateBindings.new(
          worktree_path: @checkout.root, writable_root: write_root, writable_relative_root: "capture",
          requirement_json: JSON.generate(requirement), prior_evidence_json: "[]", revision_json: "{}",
          verify_metadata_json: JSON.generate({ "SKILL.md" => @docs.fetch("SKILL.md"), journey => document }),
          capture_tools_json: JSON.generate(tools), user_supplied_tag: Hive::Stages::Base.user_supplied_tag
        ))
        policy = toolkit.producer_runtime_policy
        routing = @config.dig("artifacts", "evidence", "producer")
        request = Hive::AgentRuntime::Request.new(
          profile:, prompt:, permission_arguments: toolkit.producer_permission_arguments || policy&.permission_flags,
          command_prefix: policy&.command_prefix || [], executable: policy&.executable,
          trusted_cli_arguments: policy&.cli_flags || [],
          add_dirs: policy ? policy.agent_add_dirs : [ write_root, *toolkit.producer_add_dirs ],
          **Hive::Stages::Base.model_launch_arguments(@config, "artifacts", profile, current: routing),
          max_budget_usd: @config.dig("budget_usd", "artifacts")
        )
        env = policy&.environment || ENV.to_h.slice(*Hive::Agent::ISOLATED_CHILD_ENV_KEYS)
        run_producer = lambda do |mcp_launch = nil|
          SetupAgent.run(request, cwd: write_root, timeout: @config.dig("timeout_sec", "artifacts") || 3600,
                         environment: env.merge(toolkit.launch_environment), mcp_launch:)
        end
        output = if policy&.mcp_isolated
          run_producer.call
        else
          Hive::Mcp.with_launch(profile:, cfg: @config, scope: "artifacts", cwd: write_root, &run_producer)
        end
        messages = Hive::Agent::MessageExtractor::Accumulator.new(
          max_bytes: 64 * 1024, structured_output_protocol: Hive::AgentSupport.for(profile)
        )
        output.each_line do |line|
          messages.observe(Hive::Agent::MessageExtractor.parse_json_line(line), raw_line: line)
        end
        unless messages.source == :structured && !messages.truncated?
          raise AdapterDefectError, "producer did not return a complete proof descriptor"
        end
        value = JSON.parse(messages.value, allow_duplicate_key: false)
        unless value.is_a?(Hash) && value.keys == [ "evidence" ]
          raise AdapterDefectError, "producer must return only evidence"
        end
        value.fetch("evidence")
      rescue JSON::ParserError
        raise AdapterDefectError, "invalid JSON proof descriptor"
      end
    end
  end
end
