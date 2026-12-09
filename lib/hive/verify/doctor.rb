require "hive/verify"
require "hive/agent_profiles"
require "hive/config"
require "hive/secret_patterns"

module Hive
  module Verify
    # Static project diagnostics. The only adapter verb this check executes
    # is info, with Runner checking the checkout against its starting state.
    class Doctor
      def initialize(source_root:, config:, runner: nil)
        @source_root = File.realpath(source_root)
        @config = config
        @runner = runner
        @verify = Hive::Config::DEFAULTS.fetch("verify").merge(config.fetch("verify", {}))
      end

      def call
        checks = []
        info = {}
        report_path = @verify.fetch("path")
        unless @verify.fetch("mode") == "disabled"
          resolution = resolve_path
          if resolution.ambiguous?
            report_path = PathResolver::AMBIGUOUS_PATH_LABEL
            checks << { "name" => "adapter", "ok" => false, "message" => resolution.error }
          else
            report_path = resolution.path
            adapter = check(checks, "adapter") { Contract.adapter!(@source_root, report_path) }
            if adapter
              info = check(checks, "info") { (@runner || Runner.new(source_root: @source_root, config: @config)).info! } || {}
            end
            check(checks, "documents") { Contract.read_verify_docs(@source_root, resolution.directory) }
          end
          check(checks, "producer") { self.class.producer!(@config) }
        end

        {
          "schema" => "hive-verify-doctor", "schema_version" => 1,
          "ok" => checks.all? { |row| row.fetch("ok") },
          "mode" => @verify.fetch("mode"), "path" => report_path,
          "detected_surfaces" => SurfaceDetector.detect(@source_root),
          "surfaces" => info.fetch("surfaces", []), "capabilities" => info.fetch("capabilities", []),
          "checks" => checks
        }
      end

      # The general doctor treats an absent adapter in auto mode as an
      # advisory. Ambiguous adapters, dangling symlinks, or invalid ancestors still fail.
      def unconfigured?
        resolve_path.unconfigured?
      end

      def self.producer!(config)
        name = config.dig("artifacts", "evidence", "producer", "agent") ||
               Hive::Config::DEFAULTS.dig("artifacts", "evidence", "producer", "agent")
        profile = Hive::AgentProfiles.lookup(name, cfg: config)
        support = Hive::AgentSupport.for(profile)
        unless support&.respond_to?(:validate_capture_profile!)
          raise Hive::ConfigError, "artifacts.evidence.producer.agent #{name.inspect} cannot capture runtime proof"
        end

        support.validate_capture_profile!(profile:, unsupported: %w[screenshot video terminal])
        profile
      end

      private

      def resolve_path
        PathResolver.resolve(source_root: @source_root, config: @config)
      end

      def check(checks, name)
        value = yield
        checks << { "name" => name, "ok" => true, "message" => "#{name} verified" }
        value
      rescue Hive::Error, SystemCallError, IOError => error
        checks << { "name" => name, "ok" => false, "message" => Hive::SecretPatterns.redact(error.message) }
        nil
      end
    end
  end
end
