require "test_helper"
require "hive/commands/verify"
require "json_schemer"

class VerifyDoctorCommandTest < Minitest::Test
  include HiveTestHelper

  def run_doctor(root, **options)
    output = StringIO.new
    code = Hive::Commands::Verify.new("doctor", root, json: true, output: output, **options).call
    payload = JSON.parse(output.string)
    schema = JSONSchemer.schema(Pathname.new(Hive::Schemas.schema_path("hive-verify-doctor")))
    assert_empty schema.validate(payload).to_a
    [ code, payload ]
  end

  def test_uncommitted_adapter_and_dirty_checkout_pass_until_info_changes_the_index
    skip "Linux process custody required for info" unless RUBY_PLATFORM.include?("linux")
    with_tmp_git_repo do |root|
      dir = File.join(root, ".hive/verify")
      FileUtils.mkdir_p(File.join(dir, "features"))
      File.write(File.join(dir, "features/README.md"), "Read the saved answer.")
      File.write(File.join(dir, "SKILL.md"), "Use the project CLI.")
      File.write(File.join(root, "README.md"), "draft")
      info = { schema: "hive-verify-adapter", schema_version: 1, surfaces: [ "cli" ], capabilities: %w[launch doctor cleanup reset] }
      adapter = File.join(dir, "run")
      File.write(adapter, "#!/bin/sh\necho '#{JSON.generate(info)}'\n")
      File.chmod(0o755, adapter)

      code, result = run_doctor(root)
      assert_equal 0, code, result.inspect
      assert_equal info.fetch(:capabilities), result.fetch("capabilities")
      File.write(adapter, File.read(adapter).sub("echo", "git add README.md\necho"))
      code, result = run_doctor(root)
      assert_equal 65, code
      assert_match(/checkout changed during info/, result.fetch("checks").find { |r| r.fetch("name") == "info" }.fetch("message"))
    end
  end

  def test_configuration_and_usage_errors_use_the_static_report_error_arm
    with_tmp_dir do |root|
      FileUtils.mkdir_p(File.join(root, ".hive-state"))
      File.write(File.join(root, ".hive-state/config.yml"), "verify: {mode: unknown}")
      code, report = run_doctor(root)
      assert_equal 78, code
      assert_equal "config", report.fetch("error_kind")
      code, report = run_doctor(root, commit: true)
      assert_equal 64, code
      assert_equal "usage", report.fetch("error_kind")
    end
  end

  def test_disabled_mode_skips_the_adapter_and_human_output_explains_failures
    with_tmp_dir do |root|
      output = StringIO.new
      assert_equal 65, Hive::Commands::Verify.new("doctor", root, output: output).call
      assert_match(/FAIL\s+adapter/, output.string)
      FileUtils.mkdir_p(File.join(root, ".hive-state"))
      File.write(File.join(root, ".hive-state/config.yml"), "verify: {mode: disabled}")
      code, report = run_doctor(root)
      assert_equal 0, code
      assert_equal [], report.fetch("checks")
    end
  end

  def test_unknown_subcommand_and_missing_project_have_actionable_errors
    error = assert_raises(Hive::UsageError) { Hive::Commands::Verify.new("unknown").call }
    assert_includes error.message, "verify doctor"
    with_tmp_dir do |root|
      err = StringIO.new
      code = Hive::Commands::Verify.new("doctor", File.join(root, "missing"), error: err).call
      assert_equal 78, code
      assert_includes err.string, "project directory does not exist"
    end
  end

  def test_setup_routes_to_the_author_and_renders_the_publication_result
    require "hive/verify/setup"
    with_tmp_git_repo do |root|
      [ true, false ].each do |json|
        result = { "path" => ".hive/verify/run", "committed" => true, "files" => [ ".hive/verify/run" ] }
        request = nil
        build = lambda do |source_root:, config:, agent:, force:, commit:|
          request = [ source_root, config.dig("verify", "mode"), agent, force, commit ]
          Struct.new(:call).new(result)
        end
        out = StringIO.new
        with_replaced_singleton_method(Hive::Verify::Setup, :new, build) do
          code = Hive::Commands::Verify.new("init", root, agent: "pi", force: true, commit: true, json:, output: out).call
          assert_equal 0, code
        end
        assert_equal [ root, "auto", "pi", true, true ], request
        json ? assert_equal(result, JSON.parse(out.string)) : assert_includes(out.string, "Committed the verification files")
      end
      err, out = StringIO.new, StringIO.new
      assert_equal 78, Hive::Commands::Verify.new("init", root, error: err).call
      assert_includes err.string, "hive init"
      assert_equal 78, Hive::Commands::Verify.new("init", root, json: true, output: out).call
      payload = JSON.parse(out.string)
      assert_equal false, payload.fetch("ok")
      refute payload.key?("schema")
    end
  end

  def test_cli_usage_contract_matches_verify_doctor_only
    assert_equal({ schema: "hive-verify-doctor", error_kind: "usage" },
                 Hive::CliUsageContracts.contract(%w[verify doctor --json]))
    assert_nil Hive::CliUsageContracts.contract(%w[verify init --agent codex --json])
  end

  def test_standalone_verify_auto_discovery_and_ambiguity_disambiguation
    skip "Linux process custody required for info" unless RUBY_PLATFORM.include?("linux")
    with_tmp_git_repo do |root|
      dir = File.join(root, ".verify")
      FileUtils.mkdir_p(File.join(dir, "features"))
      File.write(File.join(dir, "SKILL.md"), "Drive the standalone CLI.")
      File.write(File.join(dir, "features/README.md"), "[Demo](demo.md)")
      File.write(File.join(dir, "features/demo.md"), "Run demo and check output.")
      info = { schema: "verify-adapter", schema_version: 1, surfaces: [ "cli" ], capabilities: %w[launch doctor cleanup restart] }
      adapter = File.join(dir, "run")
      File.write(adapter, "#!/bin/sh\necho '#{JSON.generate(info)}'\n")
      File.chmod(0o755, adapter)

      code, report = run_doctor(root)
      assert_equal 0, code, report.inspect
      assert_equal ".verify/run", report.fetch("path")
      assert_equal info.fetch(:capabilities), report.fetch("capabilities")

      # Adding .hive/verify/run triggers fail-closed ambiguity until verify.path is explicit.
      FileUtils.mkdir_p(File.join(root, ".hive/verify"))
      File.write(File.join(root, ".hive/verify/run"), "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, File.join(root, ".hive/verify/run"))
      code, report = run_doctor(root)
      assert_equal 65, code
      assert_includes report.fetch("checks").find { |r| r.fetch("name") == "adapter" }.fetch("message"), "verify.path"

      FileUtils.mkdir_p(File.join(root, ".hive-state"))
      File.write(File.join(root, ".hive-state/config.yml"), "verify:\n  path: .verify/run\n")
      code, report = run_doctor(root)
      assert_equal 0, code, report.inspect
      assert_equal ".verify/run", report.fetch("path")
    end
  end
end
