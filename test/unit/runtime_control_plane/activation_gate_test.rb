require "test_helper"
require "hive/runtime_control_plane/activation_gate"
require "open3"

class RuntimeControlPlaneActivationGateTest < Minitest::Test
  include HiveTestHelper

  def test_default_status_policy_defers_invalid_encoding_to_cli_validation
    gate = Hive::RuntimeControlPlane::ActivationGate
    [ "bad\xFF".b, "bad\xFF".dup.force_encoding(Encoding::UTF_8) ].each do |invalid|
      refute gate.default_status_route?([ "status", "--json", invalid ])
      refute gate.default_status_route?([ "status", "--diagnose", "task", "--json", invalid ])
    end
  end

  def test_default_status_policy_respects_modes_and_boolean_spellings
    gate = Hive::RuntimeControlPlane::ActivationGate
    [ %w[status], %w[status --json], %w[--json=true status],
     %w[status --no-write], %w[status --skip-write], %w[status --write=false],
     %w[status --operational=false], %w[status --no-internal_task_graph],
     %w[status --project demo --stage 4-execute], %w[status --project=demo],
     %w[status --write false] ].each do |argv|
      assert gate.default_status_route?(argv), argv.inspect
    end
    [ %w[new project status], %w[status --diagnose task --write],
     %w[status --diagnose=true --write=true], %w[status --diagnose task --no-write],
     %w[status --skip-write --diagnose=task], %w[status --operational],
     %w[status --internal_task_graph=true], %w[status --full], %w[status --archive],
     %w[status --write], %w[status --help], %w[status --json=bogus],
     %w[status -- extra], %w[status --project], %w[status --write=invalid],
     %w[status --no-operational true --json], %w[status --skip-operational true],
     %w[status --no-write true], %w[status --skip-write false], [] ].each do |argv|
      refute gate.default_status_route?(argv), argv.inspect
    end
  end

  def test_default_status_policy_consumes_separate_json_boolean_values
    gate = Hive::RuntimeControlPlane::ActivationGate
    %w[--json --no-json --skip-json].each do |option|
      %w[true TRUE t T false FALSE f F].each do |value|
        argv = [ "status", option, value, "--project", "demo" ]
        assert gate.default_status_route?(argv), argv.inspect
      end
    end
    [ %w[status --json bogus], %w[status --json True],
      %w[status --json=true false], %w[status --json true extra],
      %w[status --json true --operational], %w[status --json true --write] ].each do |argv|
      refute gate.default_status_route?(argv), argv.inspect
    end
  end

  def test_fresh_commands_remain_available_without_creating_storage
    with_tmp_dir do |root|
      %w[setup help init].each do |route|
        assert Hive::RuntimeControlPlane::ActivationGate.check!(argv: [ route ], state_home: root)
      end
      refute_path_exists Hive::Paths.runtime_control_plane_path(root)
    end
  end

  def test_doctor_skips_startup_writes
    assert Hive::RuntimeControlPlane::ActivationGate.strict_no_write_route?(%w[doctor])
  end

  def test_observation_words_inside_another_command_do_not_bypass_activation
    refute Hive::RuntimeControlPlane::ActivationGate.strict_no_write_route?(
      %w[new project workflow validate]
    )
    refute Hive::RuntimeControlPlane::ActivationGate.strict_no_write_route?(
      %w[new project init --preview]
    )
  end

  def test_existing_invalid_database_blocks_startup_but_allows_diagnosis
    with_tmp_dir do |root|
      path = Hive::Paths.runtime_control_plane_path(root)
      File.write(path, "invalid", perm: 0o600)
      callbacks = []
      assert_raises(Hive::RuntimeControlPlane::IntegrityError) do
        Hive::RuntimeControlPlane::ActivationGate.check!(
          argv: [ "status" ], state_home: root, before_allow: -> { callbacks << :mutation }
        )
      end
      assert_empty callbacks
      [
        %w[runtime], %w[runtime --json], %w[runtime status],
        %w[runtime status --json], %w[runtime --json status], %w[--json runtime status],
        %w[runtime projects --json], %w[runtime --json payloads], %w[runtime payloads],
        %w[daemon status], %w[daemon quiesce], %w[daemon resume],
        %w[daemon --timeout 2 quiesce],
        %w[daemon quiesce --json], %w[--json daemon resume],
        %w[init --new-workflow editorial --preview --json],
        %w[init --new-workflow workflow --preview=true --json],
        %w[workflow validate coding --json], %w[workflow --json validate coding],
        %w[doctor], %w[setup], %w[--version]
      ].each do |argv|
        assert Hive::RuntimeControlPlane::ActivationGate.check!(argv: argv, state_home: root)
      end
      assert_equal "invalid", File.read(path)
      refute Hive::RuntimeControlPlane::ActivationGate.active?(root)
    end
  end

  def test_current_database_admits_startup_without_cutover_evidence
    with_tmp_dir do |root|
      Hive::RuntimeControlPlane::Installation.setup(state_home: root)
      callbacks = []
      assert Hive::RuntimeControlPlane::ActivationGate.check!(
        argv: %w[daemon start], state_home: root, before_allow: -> { callbacks << :allowed }
      )
      assert_equal [ :allowed ], callbacks
      assert Hive::RuntimeControlPlane::ActivationGate.active?(root)
    end
  end

  def test_executable_reports_corrupt_storage_as_typed_json
    with_tmp_dir do |root|
      path = Hive::Paths.runtime_control_plane_path(root)
      File.write(path, "invalid", perm: 0o600)
      output, errors, process = Open3.capture3(
        { "HIVE_HOME" => root }, RbConfig.ruby,
        File.expand_path("../../../bin/hive", __dir__), "status", "--json"
      )
      assert_equal Hive::ExitCodes::SOFTWARE, process.exitstatus
      payload = JSON.parse(output)
      assert_equal "hive-runtime-maintenance", payload.fetch("schema")
      assert_equal false, payload.fetch("ok")
      assert_equal "status", payload.fetch("action")
      assert_equal "database_corrupt", payload.fetch("runtime_code")
      assert_equal Hive::RuntimeControlPlane::Database::BACKUP_ACTION, payload.fetch("next_action")
      assert_includes errors, "hive: next action:"
      refute_includes errors, "Traceback"
      assert_equal "invalid", File.read(path)
    end
  end

  def test_executable_checks_database_before_loading_or_reconciling_the_wiki
    source = File.binread(File.expand_path("../../../bin/hive", __dir__))
    gate = source.index("ActivationGate.check!")
    assert gate < source.index('require "hive/llm_wiki_bootstrap"')
    assert gate < source.index("Scheduler.reconcile_existing!")
  end

  def test_lifecycle_observation_and_control_skip_startup_housekeeping
    source = File.binread(File.expand_path("../../../bin/hive", __dir__))

    assert_includes source, "ActivationGate.strict_no_write_route?(ARGV)"
    assert_includes source, "unless strict_no_write_route"
    assert_operator source.index("ActivationGate.strict_no_write_route?(ARGV)"), :<,
                    source.index("Scheduler.reconcile_existing!")
  end
end
