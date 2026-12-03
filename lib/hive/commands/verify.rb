require "json"
require "hive/cli_usage_contracts"
require "hive/config"
require "hive/verify"

Hive::CliUsageContracts.declare("verify") do |argv, command_index:, **|
  if Hive::CliUsageContracts.subcommand(argv, command_index, value_options: %w[--agent]) == "doctor"
    { schema: "hive-verify-doctor", error_kind: "usage" }
  end
end

module Hive
  module Commands
    class Verify
      def initialize(subcommand, project_path = nil, agent: nil, force: false, commit: false, json: false,
                     output: $stdout, error: $stderr)
        @subcommand = subcommand
        @path = File.expand_path(project_path || Dir.pwd)
        @agent = agent
        @force = force
        @commit = commit
        @json = json
        @output = output
        @error = error
      end

      def call
        case @subcommand
        when "doctor" then doctor
        when "init" then setup
        else raise Hive::UsageError, "expected hive verify doctor [PROJECT_PATH] or hive verify init [PROJECT_PATH]"
        end
      end

      private

      def config
        raise Hive::ConfigError, "project directory does not exist: #{@path}" unless File.directory?(@path)

        Hive::Config.load(@path)
      end

      def doctor
        if @agent || @force || @commit
          raise Hive::UsageError, "--agent, --force and --commit apply only to hive verify init"
        end
        report = Hive::Verify::Doctor.new(source_root: @path, config: config).call
        if @json
          emit_doctor_json(report)
        else
          @output.puts "Verification adapter #{report.fetch('path')} (#{report.fetch('mode')})"
          @output.puts "Detected surfaces: #{report.fetch('detected_surfaces').join(', ')}"
          report.fetch("checks").each do |row|
            @output.puts "  #{row.fetch('ok') ? 'pass' : 'FAIL'}  #{row.fetch('name')}  #{row.fetch('message')}"
          end
        end
        report.fetch("ok") ? 0 : 65
      rescue Hive::ConfigError, Hive::UsageError => e
        if @json
          emit_doctor_json(Hive::Schemas::ErrorEnvelope.build(schema: "hive-verify-doctor", error: e,
            error_kind: e.is_a?(Hive::UsageError) ? "usage" : "config"))
        else
          @error.puts "hive verify doctor: #{e.message}"
        end
        e.exit_code
      end

      def emit_doctor_json(report)
        require "hive/artifacts/outcome_evidence/document"
        @output.write(Hive::Artifacts::OutcomeEvidence::Document.generate(report,
          schema: "hive-verify-doctor", label: "verification report"))
      end

      def setup
        require "hive/verify/setup"
        cfg = config
        result = Hive::Verify::Setup.new(source_root: @path, config: cfg, agent: @agent, force: @force, commit: @commit).call
        if @json
          @output.puts JSON.generate(result)
        else
          @output.puts "Verified #{result.fetch('path')} in #{@path}. " \
                       "#{result.fetch('committed') ? 'Committed the verification files.' : 'Verification files are ready for review.'}"
        end
        0
      rescue Hive::Error => e
        if @json
          @output.puts JSON.generate(ok: false, message: e.message, exit_code: e.exit_code)
        else
          @error.puts "hive verify init: #{e.message}"
        end
        e.exit_code
      end
    end
  end
end
