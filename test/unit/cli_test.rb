require "test_helper"
require "hive/cli"
require "hive/commands/init"
require "hive/commands/forget"
require "hive/commands/prune"
require "hive/commands/doctor"
require "hive/commands/update"
require "hive/commands/connect"
require "hive/commands/disconnect"
require "hive/commands/uninstall"
require "hive/commands/new"
require "hive/commands/workflow"
require "hive/commands/generate_name"
require "hive/commands/stack"
require "hive/commands/run"
require "hive/commands/rebase_status"
require "hive/commands/stage_action"
require "hive/commands/adhoc_review"
require "hive/commands/status"
require "hive/commands/worktree"
require "hive/commands/watch"
require "hive/commands/act"
require "hive/commands/approve"
require "hive/commands/findings"
require "hive/commands/finding_toggle"
require "hive/commands/plan_review"
require "hive/commands/plan_review_show"
require "hive/commands/plan_review_run"
require "hive/commands/patrol"
require "hive/commands/refactor_patrol"
require "hive/commands/pairing"
require "hive/commands/answer_digest"
require "hive/commands/answer"
require "hive/commands/markers"
require "hive/commands/daemon"
require "hive/commands/bot"
require "hive/commands/metrics"
require "hive/commands/setup"
require "hive/commands/setup_agents"
require "hive/commands/evidence"
require "hive/commands/digest"
require "hive/commands/digest_refresh"
require "hive/commands/digest_send"
require "hive/commands/digest_prune"
require "hive/commands/module"
require "hive/commands/drop"
require "hive/tui"
require "hive/commands/receipt"
require "hive/commands/mcp"

class HiveCliTest < Minitest::Test
  include HiveTestHelper

  def test_framework_context_and_operation_adapters_preserve_explicit_options
    require "hive/commands/context"
    require "hive/commands/operation"
    require "hive/remote/dispatcher"

    with_command_new_stub(Hive::Commands::Context) do |calls|
      cli = Hive::CLI.new([], { url: "https://server.example", token_stdin: true, json: true })
      cli.context("add", "server")
      assert_equal [ "add", "server" ], calls.first.fetch(:args)
      assert_equal "https://server.example", calls.first.dig(:kwargs, :url)
      assert_equal true, calls.first.dig(:kwargs, :token_stdin)
      assert_equal true, calls.first.dig(:kwargs, :json)
      assert_instance_of Hive::ConnectionContexts, calls.first.dig(:kwargs, :contexts)
    end

    with_command_new_stub(Hive::Commands::Operation) do |calls|
      Hive::CLI.new([], { project: "demo", json: true }).operation("operation-1")
      assert_equal [ "operation-1" ], calls.first.fetch(:args)
      assert_equal({ project: "demo", json: true }, calls.first.fetch(:kwargs))
    end
  end

  def test_one_shot_query_conflicts_are_rejected_before_command_construction
    [ [ Hive::Commands::Patrol, %w[patrol demo --once --list] ],
      [ Hive::Commands::RefactorPatrol, %w[refactor-patrol demo --once --list] ],
      [ Hive::Commands::Daemon, %w[daemon start --once] ] ].each do |klass, argv|
      with_command_new_stub(klass) do |calls|
        error = assert_raises(Hive::InvalidTaskPath) { Hive::CLI.start(argv) }
        assert_match(/--once/, error.message)
        assert_empty calls
      end
    end
  end

  def test_failed_one_shot_result_preserves_its_reported_exit_code
    require "hive/one_shot/result"
    result = Hive::OneShot::Result.error(
      component: :patrol, project: "demo", started_at: Time.utc(2026, 11, 7),
      finished_at: Time.utc(2026, 11, 7), code: "unavailable", message: "provider unavailable"
    )
    with_command_new_stub(Hive::Commands::Patrol, return_value: result) do
      error = assert_raises(Hive::OneShot::Result::ReportedError) do
        Hive::CLI.start(%w[patrol demo --once])
      end
      assert_equal result.exit_code, error.exit_code
      assert_equal "provider unavailable", error.message
    end
  end

  def test_daemon_lifecycle_argument_errors_keep_json_and_human_contracts
    %w[quiesce resume].each do |action|
      out, = capture_io do
        assert_raises(Hive::UsageError) do
          Hive::CLI.start([ "daemon", action, "unexpected-project", "--json" ])
        end
      end
      payload = JSON.parse(out)
      assert_equal "hive-daemon-#{action}", payload.fetch("schema")
      assert_equal "usage", payload.fetch("error_kind")
      assert_equal action, payload.fetch("action")
    end

    _out, err = capture_io do
      assert_raises(Hive::UsageError) { Hive::CLI.start(%w[daemon quiesce unexpected-project]) }
    end
    assert_match(/takes no PROJECT/, err)

    out, = capture_io do
      assert_raises(Hive::Commands::Daemon::UsageError) do
        Hive::CLI.start(%w[daemon status --timeout 1 --json])
      end
    end
    assert_equal Hive::Schemas::EnrollErrorKind::WRONG_SUBCOMMAND_FLAG,
                 JSON.parse(out).fetch("error_kind")
  end

  def test_act_parser_consumes_the_idempotency_key_value_before_positionals
    with_command_new_stub(Hive::Commands::Act) do |calls|
      Hive::CLI.start([
        "act", "--idempotency-key", "stable", "workflow.advance", "demo:task",
        "--observation", "a" * 64
      ])

      assert_equal [ "workflow.advance", "demo:task" ], calls.first.fetch(:args)
      assert_equal "stable", calls.first.dig(:kwargs, :idempotency_key)
      assert_equal :call, calls.last
    end
  end

  def test_receipt_routes_generation_fenced_enrollment_and_prune_key
    with_command_new_stub(Hive::Commands::Receipt) do |calls|
      Hive::CLI.start([
        "receipt", "enroll", "--project", "demo", "--new-identity",
        "--previous-identity", "11111111-1111-4111-8111-111111111111",
        "--expected-generation", "0", "--confirm", "--json"
      ])
      assert_equal [ "enroll", nil ], calls.first.fetch(:args)
      assert_equal true, calls.first.dig(:kwargs, :new_identity)
      assert_equal 0, calls.first.dig(:kwargs, :expected_generation)
      assert_equal true, calls.first.dig(:kwargs, :confirm)
      assert_equal :call, calls.last
    end

    with_command_new_stub(Hive::Commands::Receipt) do |calls|
      Hive::CLI.start([
        "receipt", "prune", "--project", "demo", "--idempotency-key", "weekly",
        "--limit", "100", "--json"
      ])
      assert_equal "weekly", calls.first.dig(:kwargs, :idempotency_key)
      assert_equal 100, calls.first.dig(:kwargs, :limit)
    end
  end

  def test_mcp_routes_subcommand_server_and_options
    with_command_new_stub(Hive::Commands::Mcp, return_value: 0) do |calls|
      error = assert_raises(SystemExit) do
        Hive::CLI.start([ "mcp", "login", "linear", "--agent", "codex" ])
      end
      assert_equal 0, error.status
      assert_equal [ "login", "linear" ], calls.first.fetch(:args)
      assert_equal "codex", calls.first.dig(:kwargs, :agent)

      assert_raises(SystemExit) do
        Hive::CLI.start([ "mcp", "import", "--only", "a,b", "--update", "--yes", "--dry-run", "--json" ])
      end
      kwargs = calls[2].fetch(:kwargs)
      assert_equal [ "import", nil ], calls[2].fetch(:args)
      assert_equal({ json: true, all: false, only: "a,b", dry_run: true, yes: true, update: true, agent: nil }, kwargs)
    end
  end

  def test_plan_review_run_wires_target_and_project_without_operator_authority
    with_command_new_stub(Hive::Commands::PlanReviewRun) do |calls|
      Hive::CLI.start([ "plan-review-run", "demo:task", "--project", "demo" ])

      assert_equal [ "demo:task" ], calls.first.fetch(:args)
      assert_equal({ project: "demo" }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end
  end

  def test_evidence_wires_the_exact_recovery_identity
    with_command_new_stub(Hive::Commands::Evidence) do |calls|
      Hive::CLI.start([
        "evidence", "recover", "demo:task", "--project", "demo",
        "--stage", "7-artifacts", "--generation", "a" * 64,
        "--recovery-digest", "b" * 64, "--json"
      ])

      assert_equal [ "recover", "demo:task" ], calls.first.fetch(:args)
      assert_equal(
        {
          project: "demo", stage: "7-artifacts", json: true,
          generation: "a" * 64, recovery_digest: "b" * 64
        },
        calls.first.fetch(:kwargs)
      )
      assert_equal :call, calls.last
    end
  end

  def test_daily_digest_command_is_present_without_restoring_prdigest
    assert Hive::CLI.tasks.key?("digest")
    refute defined?(Hive::Prdigest)
  end

  def test_digest_routes_reads_refresh_send_and_prune_as_separate_actions
    with_command_new_stub(Hive::Commands::Digest) do |calls|
      Hive::CLI.start([ "digest", "--date", "2026-08-30", "--project", "alpha", "--json" ])
      assert_equal [], calls.first.fetch(:args)
      assert_equal({
        date: "2026-08-30", project: "alpha", json: true, open_web: false
      }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end

    with_command_new_stub(Hive::Commands::DigestRefresh) do |calls|
      Hive::CLI.start([ "digest", "refresh", "--date", "2026-08-30", "--json" ])
      assert_equal({ date: "2026-08-30", json: true }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end

    with_command_new_stub(Hive::Commands::DigestSend) do |calls|
      Hive::CLI.start([ "digest", "send", "--date", "2026-08-30", "--retry", "--json" ])
      assert_equal({
        date: "2026-08-30", retry: true, json: true
      }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end

    with_command_new_stub(Hive::Commands::DigestPrune) do |calls|
      Hive::CLI.start([ "digest", "prune", "--before", "2026-08-30", "--dry-run", "--json" ])
      assert_equal({
        before: "2026-08-30", dry_run: true, confirm: false, json: true
      }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end
  end

  def test_unknown_digest_action_emits_the_digest_json_error_contract
    out, _err = capture_io do
      assert_raises(Hive::UsageError) do
        Hive::CLI.start([ "digest", "surprise", "--json" ])
      end
    end
    payload = JSON.parse(out)
    assert_equal "hive-digest", payload.fetch("schema")
    assert_equal false, payload.fetch("ok")
    assert_equal "usage", payload.fetch("error_kind")
  end

  def test_digest_rejects_options_that_belong_to_a_different_action
    cases = [
      [ [ "digest", "refresh", "--dry-run" ], "--dry-run" ],
      [ [ "digest", "send", "--date", "2026-08-30", "--dry-run" ], "--dry-run" ],
      [ [ "digest", "prune", "--before", "2026-08-30", "--yes", "--retry" ], "--retry" ],
      [ [ "digest", "--retry" ], "--retry" ]
    ]
    cases.each do |argv, option|
      error = assert_raises(Hive::UsageError) { Hive::CLI.start(argv) }
      assert_includes error.message, option
    end

    out, = capture_io do
      assert_raises(Hive::UsageError) do
        Hive::CLI.start([ "digest", "refresh", "--dry-run", "--json" ])
      end
    end
    payload = JSON.parse(out)
    assert_equal "hive-digest-refresh", payload.fetch("schema")
    assert_equal "usage", payload.fetch("error_kind")
  end

  def test_setup_agents_help_exposes_consent_json_and_filters
    out, _err = capture_io { Hive::CLI.start([ "help", "setup-agents" ]) }

    assert_includes out, "--yes"
    assert_includes out, "--json"
    assert_includes out, "--agent"
    assert_includes out, "--skill"
  end

  def test_setup_help_exposes_explicit_command_receipt_installation
    help = capture_io { Hive::CLI.start(%w[help setup]) }.first

    assert_includes help, "--install-command-receipts"
    assert_includes help, "published rollback package"
  end

  def test_receipt_help_documents_destructive_subcommands_and_parser_examples
    help = capture_io { Hive::CLI.start(%w[help receipt]) }.first
    assert_includes help, "orphaned-owner"
    assert_includes help, "release-pin"
    assert_includes help, "abandon-batch"
    assert_includes help, "--expected-generation"
    assert_includes help, "hive receipt prune --project demo --json"
    assert_equal "hive-receipt-prune",
                 Hive::CliUsageContracts.contract(
                   %w[receipt prune --project demo --json]
                 ).fetch(:schema)
    assert_equal "hive-command-receipt",
                 Hive::CliUsageContracts.contract(
                   %w[receipt release-pin PIN --expected-generation 1 --confirm]
                 ).fetch(:schema)
  end

  def test_patrol_help_distinguishes_cycle_and_findings_json_contracts
    out, _err = capture_io { Hive::CLI.start([ "help", "patrol" ]) }

    assert_includes out, "hive-patrol.v3"
    assert_includes out, "hive-patrol-findings.v1"
  end

  def test_doctor_help_advertises_v2_read_only_health_contract
    out, _err = capture_io { Hive::CLI.start([ "help", "doctor" ]) }

    assert_includes out, "hive-doctor.v2"
    assert_includes out, "setup-agents"
    assert_includes out, "never installs"
  end

  def test_circuits_command_is_absent
    refute Hive::CLI.tasks.key?("circuits")
  end

  CommandDouble = Struct.new(:return_value, :calls) do
    def call
      calls << :call
      return_value
    end

    # `hive review --pr` drives AdhocReview through #enqueue (not #call) so it
    # can return the resolved {slug:, project:} the CLI forwards to StageAction.
    def enqueue
      calls << :enqueue
      return_value
    end
  end


  def with_command_new_stub(klass, return_value: true)
    calls = []
    double = CommandDouble.new(return_value, calls)
    with_replaced_singleton_method(klass, :new, lambda { |*args, **kwargs|
      calls << { args: args, kwargs: kwargs }
      double
    }) do
      yield calls
    end
  end

  def test_exit_on_failure_and_version_output
    assert_equal true, Hive::CLI.exit_on_failure?

    out, _err = capture_io { Hive::CLI.start([ "version" ]) }
    assert_equal "#{Hive::VERSION}\n", out
  end

  def test_module_drop_and_tui_routes_reach_their_command_boundaries
    with_command_new_stub(Hive::Commands::Module) do |calls|
      Hive::CLI.start([ "module", "status", "demo", "--json" ])
      assert_equal [ "status", "demo" ], calls.first.fetch(:args)
      assert_equal true, calls.first.dig(:kwargs, :json)
      assert_equal :call, calls.last
    end

    with_command_new_stub(Hive::Commands::Drop) do |calls|
      Hive::CLI.start([ "drop", "demo:task", "--project", "demo" ])
      assert_equal [ "demo:task" ], calls.first.fetch(:args)
      assert_equal "demo", calls.first.dig(:kwargs, :project)
      assert_equal :call, calls.last
    end

    called = false
    with_replaced_singleton_method(Hive::Tui, :run, -> { called = true }) do
      Hive::CLI.start([ "tui" ])
    end
    assert called
  end

  def test_version_json_identifies_the_active_dogfood_build
    sha = "0864de726d9a75f7bc46610a89db851c90b402ee"
    out, _err = with_env(
      "HIVE_RUNTIME_CHANNEL" => "dogfood",
      "HIVE_RUNTIME_BUILD_SHA" => sha,
      "HIVE_RUNTIME_DEPLOYMENT_ID" => "hive-dogfood-0864de726"
    ) do
      capture_io { Hive::CLI.start([ "version", "--json" ]) }
    end

    payload = JSON.parse(out)
    assert_equal "hive-version", payload.fetch("schema")
    assert_equal 1, payload.fetch("schema_version")
    assert_equal true, payload.fetch("ok")
    assert_equal "dogfood", payload.dig("runtime", "channel")
    assert_equal sha, payload.dig("runtime", "build_sha")
    assert_equal "#{Hive::VERSION}+dogfood.0864de726",
                 payload.dig("runtime", "display_version")

    require "json_schemer"
    schema = JSONSchemer.schema(JSON.parse(File.read(Hive::Schemas.schema_path("hive-version"))))
    assert_empty schema.validate(payload).to_a
  end

  def test_init_forget_prune_update_uninstall_pass_options
    with_command_new_stub(Hive::Commands::Init) do |calls|
      Hive::CLI.start([ "init", "/tmp/project", "--force", "--json", "--workflow", "content_fixture" ])
      assert_equal [ "/tmp/project" ], calls.first.fetch(:args)
      assert_equal({
                     force: true, json: true, workflow: "content_fixture",
                     new_workflow: nil, refactor_patrol: nil, minimal: false, preview: false
                   },
                   calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end

    with_command_new_stub(Hive::Commands::Init) do |calls|
      Hive::CLI.start([ "init", "/tmp/project", "--new-workflow", "writing" ])
      assert_equal [ "/tmp/project" ], calls.first.fetch(:args)
      assert_equal({
                     force: false, json: false, workflow: nil,
                     new_workflow: "writing", refactor_patrol: nil, minimal: false, preview: false
                   },
                   calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end

    with_command_new_stub(Hive::Commands::Init) do |calls|
      Hive::CLI.start([
        "init", "/tmp/project", "--new-workflow", "writing", "--minimal", "--preview", "--json"
      ])
      assert_equal true, calls.first.fetch(:kwargs).fetch(:minimal)
      assert_equal true, calls.first.fetch(:kwargs).fetch(:preview)
      assert_equal true, calls.first.fetch(:kwargs).fetch(:json)
      assert_equal :call, calls.last
    end

    with_command_new_stub(Hive::Commands::Init) do |calls|
      Hive::CLI.start([ "init", "/tmp/project", "--no-refactor-patrol" ])
      assert_equal false, calls.first.fetch(:kwargs).fetch(:refactor_patrol)
      assert_equal :call, calls.last
    end

    with_command_new_stub(Hive::Commands::Forget) do |calls|
      Hive::CLI.start([ "forget", "demo", "--json" ])
      Hive::CLI.start([ "forget", "demo", "--json", "--if-exists" ])

      constructor_calls = calls.grep(Hash)
      assert_equal [ "demo" ], constructor_calls.first.fetch(:args)
      assert_equal({ json: true, if_exists: false }, constructor_calls.first.fetch(:kwargs))
      assert_equal [ "demo" ], constructor_calls.last.fetch(:args)
      assert_equal({ json: true, if_exists: true }, constructor_calls.last.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Prune) do |calls|
      Hive::CLI.start([ "prune", "--dry-run", "--json" ])
      assert_equal({ dry_run: true, json: true }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Update) do |calls|
      Hive::CLI.start([ "update", "--dry-run" ])
      assert_equal({ dry_run: true }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Connect) do |calls|
      Hive::CLI.start([ "connect", "screenote", "--base-url", "https://screenote.test", "--json" ])
      assert_equal [ "screenote" ], calls.first.fetch(:args)
      assert_equal({ base_url: "https://screenote.test", json: true }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Disconnect) do |calls|
      Hive::CLI.start([ "disconnect", "screenote", "--json" ])
      assert_equal [ "screenote" ], calls.first.fetch(:args)
      assert_equal({ json: true }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Uninstall) do |calls|
      Hive::CLI.start([ "uninstall", "--purge", "--force-purge-state" ])
      assert_equal({ purge: true, force_purge_state: true }, calls.first.fetch(:kwargs))
    end

    require "hive/commands/runtime"
    with_command_new_stub(Hive::Commands::Runtime, return_value: 1) do |calls|
      _out, _err, status = with_captured_exit { Hive::CLI.start([ "runtime", "status", "--json" ]) }
      assert_equal 1, status
      assert_equal [ "status" ], calls.first.fetch(:args)
      assert_equal({ json: true }, calls.first.fetch(:kwargs))
    end
  end

  def test_doctor_passes_the_directory_for_trusted_project_resolution_and_exits_with_command_status
    with_command_new_stub(Hive::Commands::Doctor, return_value: 65) do |calls|
      _out, _err, status = with_captured_exit { Hive::CLI.start([ "doctor", "--json" ]) }
      assert_equal 65, status
      assert_equal({ project_root: Dir.pwd, json: true }, calls.first.fetch(:kwargs))
    end
  end

  def test_verify_routes_subcommand_path_and_setup_options
    require "hive/commands/verify"
    with_command_new_stub(Hive::Commands::Verify, return_value: 65) do |calls|
      _, _, status = with_captured_exit do
        Hive::CLI.start(%w[verify init project --agent codex --force --commit --json])
      end
      assert_equal 65, status
      assert_equal [ "init", "project" ], calls.first.fetch(:args)
      assert_equal({ agent: "codex", force: true, commit: true, json: true }, calls.first.fetch(:kwargs))
    end
  end

  def test_setup_agents_loads_project_config_forwards_filters_and_exits
    loaded = []
    with_replaced_singleton_method(Hive::Config, :load, lambda { |path|
      loaded << path
      { "ok" => true }
    }) do
      with_command_new_stub(Hive::Commands::SetupAgents, return_value: 1) do |calls|
        _out, _err, status = with_captured_exit do
          Hive::CLI.start([
            "setup-agents", "--yes", "--json",
            "--agent", "claude", "codex", "--skill", "ce-brainstorm"
          ])
        end

        assert_equal 1, status
        assert_equal [ Dir.pwd ], loaded
        assert_equal(
          {
            config: { "ok" => true }, project_root: Dir.pwd,
            yes: true, json: true, agents: %w[claude codex], skills: [ "ce-brainstorm" ]
          },
          calls.first.fetch(:kwargs)
        )
      end
    end
  end

  def test_setup_wires_options_and_exits_with_command_status
    with_command_new_stub(Hive::Commands::Setup, return_value: 3) do |calls|
      _out, _err, status = with_captured_exit do
        Hive::CLI.start([
          "setup", "--json", "--yes", "--service", "--no-bootstrap", "--no-init",
          "--install-command-receipts"
        ])
      end

      assert_equal 3, status, "the CLI must exit with the Setup command's return value"
      assert_equal(
        { json: true, service: true, no_bootstrap: true, no_init: true,
          install_command_receipts: true, yes: true },
        calls.first.fetch(:kwargs),
        "every setup flag must be forwarded to Hive::Commands::Setup.new"
      )
      assert_includes calls, :call, "the setup command must actually be invoked"
    end
  end

  def test_setup_no_service_uses_the_canonical_negative_boolean
    with_command_new_stub(Hive::Commands::Setup, return_value: 0) do |calls|
      _out, _err, status = with_captured_exit do
        Hive::CLI.start([ "setup", "--no-service" ])
      end

      assert_equal 0, status
      assert_equal false, calls.first.fetch(:kwargs).fetch(:service)
    end
  end

  def test_setup_defaults_when_no_flags_given
    with_command_new_stub(Hive::Commands::Setup, return_value: 0) do |calls|
      _out, _err, status = with_captured_exit { Hive::CLI.start([ "setup" ]) }

      assert_equal 0, status
      assert_equal(
        { json: false, service: true, no_bootstrap: false, no_init: false,
          install_command_receipts: false, yes: false },
        calls.first.fetch(:kwargs),
        "with no flags the CLI must pass the documented defaults"
      )
    end
  end

  def test_new_task_dispatches_joined_text_and_rejects_blank_text
    with_command_new_stub(Hive::Commands::New) do |calls|
      _out, err = capture_io { Hive::CLI.start([ "new", "proj", "build", "thing" ]) }
      assert_match(/context=local.*authority=unrestricted-local-operator.*target=proj/, err)
      assert_equal [ "proj", "build thing" ], calls.first.fetch(:args)
      assert_equal(
        { base: nil, depends_on: nil, workflow: nil, idempotency_key: nil, json: false },
        calls.first.fetch(:kwargs)
      )
    end

    with_command_new_stub(Hive::Commands::New) do |calls|
      _out, err = capture_io do
        Hive::CLI.start([
          "new", "proj", "--depends-on", "base-task", "--workflow", "content_fixture",
          "--idempotency-key", "creator:v1", "--json", "build", "thing"
        ])
      end
      assert_match(/context=local.*authority=unrestricted-local-operator.*target=proj/, err)
      assert_equal [ "proj", "build thing" ], calls.first.fetch(:args)
      assert_equal(
        {
          base: nil, depends_on: "base-task", workflow: "content_fixture",
          idempotency_key: "creator:v1", json: true
        },
        calls.first.fetch(:kwargs)
      )
    end

    with_command_new_stub(Hive::Commands::New) do |calls|
      _out, err = capture_io do
        Hive::CLI.start([
          "new", "proj", "--depends-on", "base-task", "build", "thing",
          "--depends-on", "api:other-task"
        ])
      end
      assert_equal [ "base-task", "api:other-task" ], calls.first.dig(:kwargs, :depends_on)
      assert_includes err, "branches from the project default"
      assert_includes err, "require 9-done"
    end

    _out, err, status = with_captured_exit { Hive::CLI.start([ "new", "proj" ]) }
    assert_equal Hive::ExitCodes::GENERIC, status
    assert_match(/missing task text/, err)
  end


  def test_new_help_explains_multi_dependency_base_and_gate_transition
    out, _err = capture_io { Hive::CLI.start([ "help", "new" ]) }

    assert_includes out, "Repeat --depends-on"
    assert_includes out, "project default branch"
    assert_includes out, "9-done"
  end

  def test_workflow_option_help_advertises_project_authored_workflows
    new_out, _new_err = capture_io { Hive::CLI.start([ "help", "new" ]) }
    init_out, _init_err = capture_io { Hive::CLI.start([ "help", "init" ]) }

    [ new_out, init_out ].each do |out|
      assert_match(/or any project-authored workflow/, out,
                   "--workflow help must say project-authored workflows are valid")
      assert_match(/hive workflow new/, out,
                   "--workflow help must point at the authoring command")
      assert_includes out, Hive::CLI::WORKFLOW_VOCABULARY,
                      "--workflow help must advertise the built-in workflows (#{Hive::CLI::WORKFLOW_VOCABULARY})"
    end
  end

  def test_init_help_advertises_the_current_schema_registry_version
    out, _err = capture_io { Hive::CLI.start([ "help", "init" ]) }
    current = Hive::Schemas::SCHEMA_VERSIONS.fetch("hive-init")

    assert_includes out, "hive-init.v#{current}",
                    "init help must derive its JSON contract version from SCHEMA_VERSIONS"
  end

  def test_workflow_option_help_does_not_enumerate_project_workflows
    # Plan-central contract: `--workflow` help lists built-ins only and never
    # enumerates active-project descriptors, so the rendered string stays static
    # regardless of which project is registered (WORKFLOW_VOCABULARY is frozen to
    # built-ins at class load). Register a fixture into the runtime overlay and
    # assert its id never leaks into `help new`.
    with_registered_workflow(content_workflow) do
      # Direct helper-level guard: assert the contract at its source, not only
      # after Thor renders the option desc. A future rewrite of
      # `workflow_option_desc` to dynamically enumerate `Registry.ids` would
      # leave the frozen, class-load option desc unchanged, so the rendered
      # check below would stay green while the helper silently became
      # project-dependent. Calling the helper inside the runtime overlay catches
      # that regression directly. (A deliberate dynamic upgrade would update
      # this assertion on purpose.)
      refute_includes Hive::CLI.workflow_option_desc, content_workflow.id.to_s,
                      "workflow_option_desc must stay built-ins-only, independent of the registered project workflow"

      new_out, _new_err = capture_io { Hive::CLI.start([ "help", "new" ]) }
      refute_includes new_out, content_workflow.id.to_s,
                      "--workflow help must list built-ins only, never active-project workflows"
    end
  end

  def test_workflow_option_desc_is_symmetric_and_dry
    desc = Hive::CLI.workflow_option_desc
    # Anchor on the frozen constant the helper actually interpolates, not a live
    # Registry.ids recomputation: WORKFLOW_VOCABULARY is built-ins-only at class
    # load, so a sibling test that registers a project/runtime workflow (even
    # under Minitest's randomized order) can't make this diverge and flake.
    built_ins = Hive::CLI::WORKFLOW_VOCABULARY

    assert_includes desc, built_ins
    assert_includes desc, "or any project-authored workflow"
    assert_includes desc, "hive workflow new ID"

    new_out, _new_err = capture_io { Hive::CLI.start([ "help", "new" ]) }
    init_out, _init_err = capture_io { Hive::CLI.start([ "help", "init" ]) }
    assert_includes new_out, desc
    assert_includes init_out, desc

    cli_source = File.read(File.expand_path("../../lib/hive/cli.rb", __dir__))
    # Match the bare built-in names regardless of a leading prefix: the prior
    # `/["']coding, content/` only caught a quote-hugging literal, so it would
    # have missed the most-likely regression — the pre-PR prefixed form
    # `"valid: coding, content"`. The names never appear verbatim in cli.rb;
    # they must come from the registry.
    refute_match(/coding, content/, cli_source,
                 "built-in workflow names must come from the registry")
  end

  def test_workflow_new_dispatches_to_command_with_json
    with_command_new_stub(Hive::Commands::Workflow) do |calls|
      Hive::CLI.start([ "workflow", "new", "my-flow", "--json" ])

      assert_equal [ "new", "my-flow" ], calls.first.fetch(:args)
      assert_equal(
        { project_root: Dir.pwd, json: true, template: nil, yes: false, dry_run: false,
          allow_escalation: false, mapping_overrides: [], input_bindings: [], version: nil,
          expected_release_digest: nil, from: nil, ref: nil },
        calls.first.fetch(:kwargs)
      )
      assert_equal :call, calls.last
    end
  end

  def test_generate_name_passes_lookup_options
    with_command_new_stub(Hive::Commands::GenerateName) do |calls|
      Hive::CLI.start([ "generate-name", "slug", "--project", "proj", "--stage", "inbox" ])

      assert_equal [ "slug" ], calls.first.fetch(:args)
      assert_equal({ project: "proj", stage: "inbox" }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end
  end

  def test_stack_passes_repeated_prerequisites_and_lookup_options
    with_command_new_stub(Hive::Commands::Stack) do |calls|
      Hive::CLI.start([ "stack", "slug", "--on", "api-task", "--on", "web:ui-task", "--project", "proj", "--json" ])

      assert_equal [ "slug" ], calls.first.fetch(:args)
      assert_equal({ on: [ "api-task", "web:ui-task" ], clear: false, project: "proj", json: true },
                   calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end

    with_command_new_stub(Hive::Commands::Stack) do |calls|
      Hive::CLI.start([ "stack", "42", "--clear" ])

      assert_equal({ on: nil, clear: true, project: nil, json: false }, calls.first.fetch(:kwargs))
    end
  end

  def test_run_and_rebase_status_pass_lookup_options
    with_command_new_stub(Hive::Commands::Run) do |calls|
      Hive::CLI.start([ "run", "slug", "--project", "proj", "--stage", "plan", "--json", "--no-rebase" ])
      assert_equal [ "slug" ], calls.first.fetch(:args)
      assert_equal({ project: "proj", stage: "plan", json: true, no_rebase: true, durable: true },
                   calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::RebaseStatus) do |calls|
      Hive::CLI.start([ "rebase-status", "slug", "--project", "proj", "--stage", "execute", "--json" ])
      assert_equal [ "slug" ], calls.first.fetch(:args)
      assert_equal({ project: "proj", stage: "execute", json: true }, calls.first.fetch(:kwargs))
    end
  end

  def test_worktree_passes_recovery_options
    with_command_new_stub(Hive::Commands::Worktree) do |calls|
      Hive::CLI.start([
        "worktree", "repair", "slug", "--project", "proj", "--stage", "review",
        "--paths", "wiki/a.md", "wiki/b.md", "--message", "preserve residue",
        "--strategy", "commit", "--json"
      ])

      assert_equal [ "repair", "slug" ], calls.first.fetch(:args)
      assert_equal(
        {
          project: "proj", stage: "review", json: true,
          paths: [ "wiki/a.md", "wiki/b.md" ],
          message: "preserve residue", complete_execute: false, strategy: "commit"
        },
        calls.first.fetch(:kwargs)
      )
      assert_equal :call, calls.last
    end
  end

  def test_workflow_verbs_dispatch_stage_action_with_options
    expected = {
      "brainstorm" => "brainstorm",
      "plan" => "plan",
      "develop" => "develop",
      "open-pr" => "open-pr",
      "pr" => "open-pr",
      "review" => "review",
      "artifacts" => "artifacts",
      "finalize" => "finalize",
      "archive" => "archive"
    }

    with_command_new_stub(Hive::Commands::StageAction) do |calls|
      expected.each_key do |verb|
        Hive::CLI.start([ verb, "slug", "--from", "inbox", "--project", "proj", "--json" ])
      end

      actual = calls.grep(Hash).map { |call| [ call.fetch(:args), call.fetch(:kwargs) ] }
      assert_equal expected.values.map { |verb|
        [ [ verb, "slug" ], { project: "proj", from: "inbox", json: true, durable: true } ]
      }, actual
    end
  end

  def test_review_pr_dispatches_adhoc_enqueue_then_stage_action
    # enqueue returns the RESOLVED project (here "resolved-proj"), deliberately
    # different from the raw --project "proj", so the assertion proves the CLI
    # forwards the resolved name to StageAction rather than the raw option.
    enqueue_result = { slug: "adhoc-review-pr-197", project: "resolved-proj" }
    with_command_new_stub(Hive::Commands::AdhocReview, return_value: enqueue_result) do |adhoc_calls|
      with_command_new_stub(Hive::Commands::StageAction) do |stage_calls|
        Hive::CLI.start([ "review", "--pr", "#197", "--project", "proj", "--json" ])

        adhoc_ctor = adhoc_calls.grep(Hash).first
        assert_equal [], adhoc_ctor.fetch(:args)
        assert_equal({ pr: "#197", project: "proj", json: true }, adhoc_ctor.fetch(:kwargs))
        assert_equal :enqueue, adhoc_calls.last

        stage_ctor = stage_calls.grep(Hash).first
        assert_equal [ "review", "adhoc-review-pr-197" ], stage_ctor.fetch(:args)
        assert_equal({ project: "resolved-proj", json: true, durable: true }, stage_ctor.fetch(:kwargs))
        assert_equal :call, stage_calls.last
      end
    end
  end

  def test_review_bare_number_still_dispatches_as_task_target
    with_command_new_stub(Hive::Commands::StageAction) do |calls|
      Hive::CLI.start([ "review", "197", "--project", "proj", "--json" ])

      ctor = calls.grep(Hash).first
      assert_equal [ "review", "197" ], ctor.fetch(:args)
      assert_equal({ project: "proj", from: nil, json: true, durable: true }, ctor.fetch(:kwargs))
      assert_equal :call, calls.last
    end
  end

  def test_review_pr_rejects_positional_target
    _out, err, status = with_captured_exit do
      Hive::CLI.start([ "review", "197", "--pr", "198" ])
    end

    assert_equal Hive::ExitCodes::USAGE, status
    assert_match(/pass either TARGET or --pr/, err)
  end

  def test_review_pr_rejects_from_flag
    # --from only disambiguates a TARGET lookup; combining it with --pr must
    # be a usage error, not a silently-dropped flag.
    _out, err, status = with_captured_exit do
      Hive::CLI.start([ "review", "--pr", "197", "--from", "6-review" ])
    end

    assert_equal Hive::ExitCodes::USAGE, status
    assert_match(/--from is not valid with --pr/, err)
  end

  def test_review_requires_target_or_pr
    _out, err, status = with_captured_exit { Hive::CLI.start([ "review" ]) }

    assert_equal Hive::ExitCodes::USAGE, status
    assert_match(/missing TARGET/, err)
  end

  def test_review_usage_error_warns_when_envelope_is_not_serialisable
    # The JSON usage-error envelope's GeneratorError arm must warn (a
    # non-serialisable payload is a bug) rather than be silently swallowed;
    # the bare-text rescue in bin/hive still carries the failure.
    with_replaced_singleton_method(JSON, :generate, ->(*_args) { raise JSON::GeneratorError, "nope" }) do
      _out, err, status = with_captured_exit { Hive::CLI.start([ "review", "--json" ]) }

      assert_equal Hive::ExitCodes::USAGE, status
      assert_match(/review usage-error envelope was not serialisable/, err)
    end
  end

  def test_review_help_mentions_pr_option
    out, _err = capture_io { Hive::CLI.start([ "help", "review" ]) }

    assert_match(/--pr/, out)
    assert_match(/ad-hoc review/, out)
  end

  def test_archive_without_target_lists_archived_tasks_via_status
    with_command_new_stub(Hive::Commands::Status) do |calls|
      Hive::CLI.start([ "archive", "--json" ])

      assert_equal({ json: true, project: nil, archive: true }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end
  end

  def test_archive_without_target_warns_when_from_is_supplied
    with_command_new_stub(Hive::Commands::Status) do |calls|
      _stdout, stderr = capture_io do
        Hive::CLI.start([ "archive", "--from", "8-finalize" ])
      end

      assert_includes stderr, "--from is ignored when listing"
      assert_equal({ json: false, project: nil, archive: true }, calls.first.fetch(:kwargs))
    end
  end

  def test_archive_without_target_scopes_to_project
    with_command_new_stub(Hive::Commands::Status) do |calls|
      Hive::CLI.start([ "archive", "--project", "proj" ])

      assert_equal({ json: false, project: "proj", archive: true }, calls.first.fetch(:kwargs))
    end
  end

  # Resolves TARGET to a registered task and stubs TaskClosure so the CLI's
  # preview/confirm wiring is exercised without GitHub or a real task.
  def with_stubbed_closure(preview_payload: { "ok" => true }, valid: true, receipt: closure_receipt_fixture)
    task = Struct.new(:project_root, :slug).new("/tmp/app", "task")
    resolver = Struct.new(:task) { def resolve = task }.new(task)
    preview = Struct.new(:preview_digest, :payload, :valid) do
      def valid? = valid
      def blockers = payload.fetch("blockers", [])
      def to_h = payload
    end.new("a" * 64, preview_payload, valid)
    confirmations = []
    previous_stdin = $stdin
    $stdin = StringIO.new("")

    with_replaced_singleton_method(Hive::TaskResolver, :new, ->(*) { resolver }) do
      with_replaced_singleton_method(
        Hive::Config, :registered_projects, -> { [ { "name" => "app", "path" => "/tmp/app" } ] }
      ) do
        with_replaced_singleton_method(Hive::TaskClosure, :preview, ->(**) { preview }) do
          with_replaced_singleton_method(
            Hive::TaskClosure, :confirm!, lambda { |**kwargs| confirmations << kwargs; receipt }
          ) do
            yield confirmations
          end
        end
      end
    end
  ensure
    $stdin = previous_stdin
  end

  def closure_receipt_fixture
    {
      "schema" => "hive-task-closure", "schema_version" => 1, "status" => "confirmed",
      "reason" => "cancelled", "authority" => "operator_attestation",
      "task" => { "project" => "app", "slug" => "task", "id" => 7, "workflow" => "coding" },
      "preview_digest" => "a" * 64, "receipt_digest" => "b" * 64
    }
  end

  def single_json_document(out)
    assert_equal 1, out.lines.length, "stdout must be exactly one JSON document, got: #{out.inspect}"
    JSON.parse(out)
  end

  def assert_valid_closure_result(document)
    require "json_schemer"
    schema = JSON.parse(File.read(Hive::Schemas.schema_path("hive-task-closure-result")))
    assert_empty JSONSchemer.schema(schema).validate(document).to_a,
                 "hive-task-closure-result.v1 must accept #{document.inspect}"
  end

  # `--json` without `--yes` is a read-only preview, and the document says so:
  # `ok` only reports a valid preview, so `applied: false` and `mode` keep an
  # agent from reading it as an archived task.
  def test_archive_closure_json_emits_a_preview_that_says_nothing_was_applied
    payload = {
      "schema" => "hive-task-closure-input",
      "schema_version" => 1,
      "ok" => true,
      "preview_digest" => "a" * 64
    }

    with_stubbed_closure(preview_payload: payload) do |confirmations|
      out, = capture_io do
        Hive::CLI.start([
          "archive", "task", "--reason", "already_delivered",
          "--evidence", "acme/app#42", "--project", "app", "--json"
        ])
      end

      document = single_json_document(out)
      assert_equal payload, document.slice(*payload.keys)
      assert_equal "preview", document.fetch("mode")
      assert_equal false, document.fetch("applied")
      assert_equal "hive archive task --reason already_delivered --evidence acme/app\\#42 " \
                   "--project app --yes --json",
                   document.fetch("next")
      assert_empty confirmations, "a JSON preview must never confirm the closure"
    end
  end

  def test_archive_closure_json_preview_of_a_blocked_task_has_no_next_command
    payload = { "schema" => "hive-task-closure-input", "schema_version" => 1, "ok" => false }

    with_stubbed_closure(preview_payload: payload, valid: false) do |confirmations|
      out, = capture_io do
        Hive::CLI.start([
          "archive", "task", "--reason", "cancelled", "--attestation", "Not wanted", "--json"
        ])
      end

      document = single_json_document(out)
      assert_equal false, document.fetch("ok")
      assert_equal false, document.fetch("applied")
      assert_nil document.fetch("next")
      assert_empty confirmations
    end
  end

  # `--json --yes` once printed the preview with `ok: true` and archived
  # nothing; it now applies the closure and reports the receipt.
  def test_archive_closure_json_yes_applies_and_reports_one_result_document
    receipt = closure_receipt_fixture

    with_stubbed_closure(receipt: receipt) do |confirmations|
      out, err = capture_io do
        Hive::CLI.start([
          "archive", "task", "--reason", "cancelled", "--attestation", "Not wanted",
          "--yes", "--json"
        ])
      end

      document = single_json_document(out)
      assert_valid_closure_result(document)
      assert_equal true, document.fetch("ok")
      assert_equal "apply", document.fetch("mode")
      assert_equal true, document.fetch("applied")
      assert_equal "cancelled", document.fetch("reason")
      assert_equal receipt.fetch("receipt_digest"), document.fetch("receipt_digest")
      assert_equal receipt, document.fetch("receipt")
      refute_includes out, "hive: archived"
      refute_includes err, "[y/N]"
      assert_equal 1, confirmations.length
      assert_equal "a" * 64, confirmations.first.fetch(:preview_digest)
    end
  end

  def test_archive_closure_json_yes_blocked_preview_reports_one_failure_and_archives_nothing
    payload = {
      "schema" => "hive-task-closure-input", "schema_version" => 1, "ok" => false,
      "errors" => [], "blockers" => [ { "code" => "live_owner", "message" => "task is running" } ]
    }

    with_stubbed_closure(preview_payload: payload, valid: false) do |confirmations|
      out, = capture_io do
        assert_raises(Hive::TaskClosure::VerificationFailed) do
          Hive::CLI.start([
            "archive", "task", "--reason", "cancelled", "--attestation", "Not wanted",
            "--yes", "--json"
          ])
        end
      end

      document = single_json_document(out)
      assert_valid_closure_result(document)
      assert_equal false, document.fetch("ok")
      assert_equal "apply", document.fetch("mode")
      refute document.key?("applied")
      assert_equal "verification_failed", document.fetch("error_kind")
      assert_equal payload, document.fetch("preview")
      assert_empty confirmations
    end
  end

  def test_archive_closure_json_wraps_an_unexpected_failure_as_one_internal_document
    with_stubbed_closure do
      with_replaced_singleton_method(Hive::TaskClosure, :preview, ->(**) { raise Errno::EACCES, "closure.json" }) do
        out, = capture_io do
          assert_raises(Hive::InternalError) do
            Hive::CLI.start([
              "archive", "task", "--reason", "cancelled", "--attestation", "Not wanted", "--yes", "--json"
            ])
          end
        end

        document = single_json_document(out)
        assert_valid_closure_result(document)
        assert_equal "internal", document.fetch("error_kind")
        assert_equal Hive::ExitCodes::SOFTWARE, document.fetch("exit_code")

        human_out, = capture_io do
          assert_raises(Errno::EACCES) do
            Hive::CLI.start([ "archive", "task", "--reason", "cancelled", "--attestation", "Not wanted", "--yes" ])
          end
        end
        assert_empty human_out, "human mode keeps the original exception and prints no JSON"
      end
    end
  end

  def test_archive_closure_json_failure_with_a_closed_stdout_still_raises_the_original_error
    closed = Object.new
    closed.define_singleton_method(:puts) { |*| raise Errno::EPIPE }
    closed.define_singleton_method(:write) { |*| raise Errno::EPIPE }
    closed.define_singleton_method(:flush) { nil }
    previous_stdout = $stdout
    $stdout = closed

    assert_raises(Hive::UsageError) do
      Hive::CLI.start([
        "archive", "task", "--reason", "cancelled", "--attestation", "Not wanted",
        "--idempotency-key", "closure-1", "--json"
      ])
    end
  ensure
    $stdout = previous_stdout
  end

  def test_archive_closure_does_not_accept_and_ignore_a_key_on_read_only_preview
    out, = capture_io do
      error = assert_raises(Hive::UsageError) do
        Hive::CLI.start([
          "archive", "task", "--reason", "already_delivered",
          "--evidence", "acme/app#42", "--idempotency-key", "closure-1", "--json"
        ])
      end
      assert_includes error.message, "confirmed archive closure"
    end

    document = single_json_document(out)
    assert_valid_closure_result(document)
    assert_equal "usage", document.fetch("error_kind")
    assert_equal "preview", document.fetch("mode")
  end

  def test_keyed_archive_closure_json_yes_reports_the_replayed_receipt_as_a_result
    receipt = closure_receipt_fixture.merge(
      "command_receipt" => { "id" => "receipt-1", "generation" => 2, "state" => "succeeded" }
    )
    operation = Object.new
    operation.define_singleton_method(:call) { |&_block| receipt }

    with_replaced_singleton_method(Hive::CommandOperation, :new, ->(**) { operation }) do
      out, = capture_io do
        Hive::CLI.start([
          "archive", "task", "--reason", "cancelled", "--attestation", "Not wanted",
          "--idempotency-key", "closure-1", "--yes", "--json"
        ])
      end

      document = single_json_document(out)
      assert_valid_closure_result(document)
      assert_equal true, document.fetch("applied")
      assert_equal "receipt-1", document.dig("receipt", "command_receipt", "id")
    end
  end

  def test_keyed_archive_closure_looks_up_receipts_across_registered_project_roots
    operation = Object.new
    operation.define_singleton_method(:call) do |&_block|
      { "reason" => "already_delivered", "receipt_digest" => "a" * 64 }
    end
    roots = nil
    constructor = lambda do |**options|
      roots = options.fetch(:project_roots).call
      operation
    end
    projects = [ { "name" => "demo", "path" => "/tmp/demo" } ]

    with_replaced_singleton_method(Hive::Config, :registered_projects, -> { projects }) do
      with_replaced_singleton_method(Hive::CommandOperation, :new, constructor) do
        capture_io do
          Hive::CLI.start([
            "archive", "task", "--reason", "already_delivered",
            "--evidence", "acme/app#42", "--idempotency-key", "closure-1"
          ])
        end
      end
    end

    assert_equal [ "/tmp/demo" ], roots
  end

  def test_archive_closure_retry_horizon_requires_an_idempotency_key
    error = assert_raises(Hive::UsageError) do
      Hive::CLI.start([
        "archive", "task", "--reason", "already_delivered",
        "--retry-horizon-expires-at", "2030-01-01T00:00:00Z"
      ])
    end

    assert_includes error.message, "requires --idempotency-key"
  end

  def test_archive_closure_rejects_noninteractive_confirmation
    noninteractive_error = assert_raises(Hive::TaskClosure::Unauthorized) do
      Hive::CLI.start([
        "archive", "task", "--reason", "already_delivered",
        "--evidence", "acme/app#42"
      ])
    end
    assert_match(%r{y/N prompt or pass --yes}, noninteractive_error.message)
  end

  def test_archive_closure_interactive_confirmation_archives_exact_preview
    task = Struct.new(:project_root, :slug).new("/tmp/app", "task")
    resolver = Struct.new(:task) { def resolve = task }.new(task)
    preview = Struct.new(:preview_digest, :payload) do
      def valid? = true
      def blockers = []
      def to_h = payload
    end.new(
      "a" * 64,
      {
        "schema" => "hive-task-closure-input",
        "schema_version" => 1,
        "ok" => true,
        "preview_digest" => "a" * 64
      }
    )
    confirmations = []
    input = StringIO.new("y\n")
    input.define_singleton_method(:tty?) { true }
    previous_stdin = $stdin
    $stdin = input

    with_replaced_singleton_method(
      Hive::TaskResolver, :new, ->(*) { resolver }
    ) do
      with_replaced_singleton_method(
        Hive::Config, :registered_projects,
        -> { [ { "name" => "app", "path" => "/tmp/app" } ] }
      ) do
        with_replaced_singleton_method(
          Hive::TaskClosure, :preview, ->(**) { preview }
        ) do
          with_replaced_singleton_method(
            Hive::TaskClosure, :confirm!, lambda { |**kwargs|
              confirmations << kwargs
              {
                "reason" => "already_delivered",
                "receipt_digest" => "b" * 64
              }
            }
          ) do
            out, = capture_io do
              Hive::CLI.start([
                "archive", "task", "--reason", "already_delivered",
                "--evidence", "https://github.com/acme/app/pull/42"
              ])
            end

            assert_includes out, "Archive task as already_delivered? [y/N]"
            assert_includes out, "archived task as already_delivered"
          end
        end
      end
    end

    assert_equal 1, confirmations.length
    assert_equal "a" * 64, confirmations.first.fetch(:preview_digest)
    assert_equal "cli", confirmations.first.fetch(:channel)
    assert_equal true, confirmations.first.fetch(:authorized)
  ensure
    $stdin = previous_stdin
  end

  # --yes confirms without a terminal or prompt; the evidence preview
  # still has to pass before anything is archived.
  def test_archive_closure_yes_confirms_without_a_prompt
    task = Struct.new(:project_root, :slug).new("/tmp/app", "task")
    resolver = Struct.new(:task) { def resolve = task }.new(task)
    preview = Struct.new(:preview_digest) do
      def valid? = true
      def blockers = []
      def to_h = { "ok" => true }
    end.new("a" * 64)
    confirmations = []
    previous_stdin = $stdin
    $stdin = StringIO.new("")

    with_replaced_singleton_method(Hive::TaskResolver, :new, ->(*) { resolver }) do
      with_replaced_singleton_method(
        Hive::Config, :registered_projects, -> { [ { "name" => "app", "path" => "/tmp/app" } ] }
      ) do
        with_replaced_singleton_method(Hive::TaskClosure, :preview, ->(**) { preview }) do
          with_replaced_singleton_method(
            Hive::TaskClosure, :confirm!,
            lambda { |**kwargs| confirmations << kwargs; { "reason" => "already_delivered", "receipt_digest" => "b" * 64 } }
          ) do
            out, = capture_io do
              Hive::CLI.start([
                "archive", "task", "--reason", "already_delivered",
                "--evidence", "https://github.com/acme/app/pull/42", "--yes"
              ])
            end
            refute_includes out, "[y/N]"
          end
        end
      end
    end

    assert_equal 1, confirmations.length
  ensure
    $stdin = previous_stdin
  end

  def test_archive_closure_interactive_flow_rejects_blocked_preview_and_wrong_phrase
    task = Struct.new(:project_root, :slug).new("/tmp/app", "task")
    resolver = Struct.new(:task) { def resolve = task }.new(task)
    preview_class = Struct.new(:preview_digest, :payload, :valid)
    previews = [
      preview_class.new("a" * 64, { "ok" => false, "blockers" => [ {
        "code" => "unique_worktree_changes", "message" => "PR already merged; retained fixes",
        "details" => { "local_fix_shas" => [ "b" * 40 ], "worktree" => "/owned/a b" }
      } ] }, false),
      preview_class.new("a" * 64, { "ok" => true }, true)
    ]
    previews.each do |preview|
      preview.define_singleton_method(:to_h) { payload }
      preview.define_singleton_method(:valid?) { valid }
      preview.define_singleton_method(:blockers) { payload.fetch("blockers", []) }
    end
    inputs = [ "ignored\n", "n\n" ]
    previous_stdin = $stdin

    with_replaced_singleton_method(
      Hive::TaskResolver, :new, ->(*) { resolver }
    ) do
      with_replaced_singleton_method(
        Hive::Config, :registered_projects,
        -> { [ { "name" => "app", "path" => "/tmp/app" } ] }
      ) do
        previews.zip(inputs).each do |preview, input_text|
          input = StringIO.new(input_text)
          input.define_singleton_method(:tty?) { true }
          $stdin = input
          with_replaced_singleton_method(
            Hive::TaskClosure, :preview, ->(**) { preview }
          ) do
            expected = preview.valid? ?
              Hive::TaskClosure::Unauthorized :
              Hive::TaskClosure::VerificationFailed
            output, = capture_io do
              assert_raises(expected) do
                Hive::CLI.start([
                  "archive", "task", "--reason", "already_delivered",
                  "--evidence", "acme/app#42"
                ])
              end
            end
            unless preview.valid?
              assert_includes output, "b" * 40
              assert_includes output, "/owned/a b"
            end
          end
        end
      end
    end
  ensure
    $stdin = previous_stdin
  end

  def test_archive_closure_flags_require_target
    error = assert_raises(Hive::InvalidTaskPath) do
      Hive::CLI.start([
        "archive", "--reason", "already_delivered",
        "--evidence", "acme/app#42"
      ])
    end
    assert_match(/require an archive TARGET/, error.message)

    error = assert_raises(Hive::UsageError) do
      Hive::CLI.start([ "archive", "--idempotency-key", "stable" ])
    end
    assert_match(/idempotency-key requires an archive TARGET/, error.message)

    error = assert_raises(Hive::UsageError) do
      Hive::CLI.start([
        "archive", "--retry-horizon-expires-at", "2030-01-01T00:00:00Z"
      ])
    end
    assert_match(/retry-horizon-expires-at requires an archive TARGET/, error.message)
  end

  def test_plan_retry_horizon_requires_an_idempotency_key
    error = assert_raises(Hive::UsageError) do
      Hive::CLI.start([
        "plan", "task", "--retry-horizon-expires-at", "2030-01-01T00:00:00Z"
      ])
    end

    assert_includes error.message, "requires --idempotency-key"
  end

  def test_status_approve_findings_and_finding_toggles_pass_options
    with_command_new_stub(Hive::Commands::Status) do |calls|
      Hive::CLI.start([ "status", "--diagnose", "slug", "--project", "proj", "--stage", "2-gather", "--write", "--force", "--json" ])
      assert_equal({
        json: true, diagnose: "slug", project: "proj", stage: "2-gather",
        write: true, force: true, operational: false, full: false,
        daemon_tasks: nil
      }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Status) do |calls|
      Hive::CLI.start([
        "status", "--json", "--daemon-task", "demo:first-task", "demo:second-task"
      ])
      assert_equal [ "demo:first-task", "demo:second-task" ],
                   calls.first.dig(:kwargs, :daemon_tasks)
    end

    with_command_new_stub(Hive::Commands::Status) do |calls|
      Hive::CLI.start([ "status", "--operational", "--json" ])
      assert_equal true, calls.first.dig(:kwargs, :operational)
      assert_equal false, calls.first.dig(:kwargs, :full)
    end

    with_command_new_stub(Hive::Commands::Status) do |calls|
      Hive::CLI.start([ "status", "--operational", "--project", "proj" ])
      assert_equal true, calls.first.dig(:kwargs, :operational)
      assert_equal "proj", calls.first.dig(:kwargs, :project)
    end

    with_command_new_stub(Hive::Commands::Status) do |calls|
      Hive::CLI.start([ "status", "--internal-task-graph", "--json" ])
      assert_equal true, calls.first.dig(:kwargs, :full)
    end

    with_command_new_stub(Hive::Commands::Act) do |calls|
      Hive::CLI.start([ "act", "workflow.advance", "demo:slug", "--observation", "#{'a' * 64}", "--json" ])
      assert_equal [ "workflow.advance", "demo:slug" ], calls.first.fetch(:args)
      assert_equal({ observation: "a" * 64, json: true }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Act) do |calls|
      Hive::CLI.start([ "act", "workflow.secret_rework", "demo:slug", "--observation", "#{'a' * 64}", "--confirm" ])
      assert_equal [ "workflow.secret_rework", "demo:slug" ], calls.first.fetch(:args)
      assert_equal({ observation: "a" * 64, json: false, confirm: true }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Approve) do |calls|
      Hive::CLI.start([ "approve", "slug", "--to", "3-report", "--from", "2-gather", "--project", "proj", "--force", "--json" ])
      assert_equal [ "slug" ], calls.first.fetch(:args)
      assert_equal({ to: "3-report", from: "2-gather", project: "proj", force: true, json: true }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Findings) do |calls|
      Hive::CLI.start([ "findings", "slug", "--pass", "2", "--project", "proj", "--stage", "execute", "--json" ])
      assert_equal [ "slug" ], calls.first.fetch(:args)
      assert_equal({ pass: 2, project: "proj", stage: "execute", json: true }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::FindingToggle) do |calls|
      Hive::CLI.start([ "accept-finding", "slug", "1", "2", "--all", "--severity", "high", "--pass", "3", "--project", "proj", "--stage", "execute", "--json" ])
      Hive::CLI.start([ "reject-finding", "slug", "4", "--severity", "low", "--project", "proj", "--json" ])

      accept = calls.grep(Hash).first
      reject = calls.grep(Hash).last
      assert_equal [ Hive::Commands::FindingToggle::ACCEPT, "slug" ], accept.fetch(:args)
      assert_equal({ ids: [ "1", "2" ], all: true, severity: "high", pass: 3, project: "proj", stage: "execute", json: true }, accept.fetch(:kwargs))
      assert_equal [ Hive::Commands::FindingToggle::REJECT, "slug" ], reject.fetch(:args)
      assert_equal({ ids: [ "4" ], all: false, severity: "low", pass: nil, project: "proj", stage: nil, json: true }, reject.fetch(:kwargs))
    end
  end

  def test_plan_review_and_raise_only_plan_option_pass_exact_observation_fields
    with_command_new_stub(Hive::Commands::PlanReview) do |calls|
      Hive::CLI.start([
        "plan-review", "slug", "answer-finding",
        "--review-id", "pr-#{'a' * 64}",
        "--task-generation", "generation-1",
        "--policy-fingerprint", "b" * 64,
        "--expected-artifact-digest", "c" * 64,
        "--target-fingerprint", "prf-#{'d' * 64}",
        "--answer", "Use the export path", "--reason", "operator response",
        "--project", "demo", "--json"
      ])

      assert_equal [ "slug", "answer-finding" ], calls.first.fetch(:args)
      assert_equal(
        {
          review_id: "pr-#{'a' * 64}", task_generation: "generation-1",
          policy_fingerprint: "b" * 64, expected_artifact_digest: "c" * 64,
          target_fingerprint: "prf-#{'d' * 64}", answer: "Use the export path",
          alternative: nil, coverage: nil, level: nil, reason: "operator response",
          project: "demo", json: true
        },
        calls.first.fetch(:kwargs)
      )
    end

    raises = []
    replacement = lambda do |target, **kwargs|
      raises << [ target, kwargs ]
      { "applied" => true }
    end
    with_replaced_singleton_method(
      Hive::Commands::PlanReview, :persist_raise_for_target!, replacement
    ) do
      with_command_new_stub(Hive::Commands::StageAction) do |calls|
        Hive::CLI.start([
          "plan", "slug", "--review-level", "mandatory",
          "--from", "3-plan", "--project", "demo"
        ])

        assert_equal "slug", raises.first.first
        assert_equal "mandatory", raises.first.last.fetch(:level)
        assert_equal "3-plan", raises.first.last.fetch(:stage)
        assert_equal [ "plan", "slug" ], calls.first.fetch(:args)
      end
    end
  end

  def test_plan_review_show_wires_read_only_target_project_and_json_options
    with_command_new_stub(Hive::Commands::PlanReviewShow) do |calls|
      Hive::CLI.start([ "plan-review", "demo:task", "show", "--project", "demo", "--json" ])

      assert_equal [ "demo:task" ], calls.first.fetch(:args)
      assert_equal({ project: "demo", json: true }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end
  end

  def test_cli_parses_decline_and_optional_alternative_alongside_the_guarded_observation
    with_command_new_stub(Hive::Commands::PlanReview) do |calls|
      Hive::CLI.start([ "plan-review", "demo:task", "decline-finding",
        "--review-id", "pr-1", "--task-generation", "gen", "--policy-fingerprint", "policy",
        "--expected-artifact-digest", "digest", "--target-fingerprint", "finding",
        "--reason", "Readers may hang.", "--alternative", "Record the checkpoint.", "--json" ])
      assert_equal [ "demo:task", "decline-finding" ], calls.first.fetch(:args)
      assert_equal [ "pr-1", "gen", "policy", "digest", "finding", "Readers may hang.", "Record the checkpoint." ],
        calls.first.fetch(:kwargs).values_at(:review_id, :task_generation, :policy_fingerprint,
          :expected_artifact_digest, :target_fingerprint, :reason, :alternative)
    end
  end

  def test_status_help_documents_bounded_default_and_operational_mode
    out, = capture_io { Hive::CLI.start([ "help", "status" ]) }

    assert_match(/bounded.*running/i, out)
    refute_match(/--full/, out)
    refute_match(/--internal-task-graph/, out)
    refute_match(/--daemon-task/, out)
    assert_match(/--operational/, out)
    refute_match(/--running/, out)
    assert_match(/hive-running-status/, out)
  end

  def test_watch_passes_bounded_stream_options_and_documents_json_lines
    with_command_new_stub(Hive::Commands::Watch) do |calls|
      Hive::CLI.start([
        "watch", "alpha:first", "second", "--project", "alpha",
        "--until", "completion", "--timeout", "90", "--max-events", "7",
        "--interval", "2.5", "--json-lines"
      ])

      assert_equal({
        targets: [ "alpha:first", "second" ], project: "alpha",
        until_condition: "completion", timeout: 90, max_events: 7,
        interval: 2.5, json_lines: true, json: false
      }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end

    out, = capture_io { Hive::CLI.start([ "help", "watch" ]) }
    assert_match(/--json-lines/, out)
    assert_match(/hive-watch-event\.v1/, out)
    assert_match(/never treated as completion/, out)
  end

  def test_patrol_markers_daemon_bot_and_metrics_pass_options
    with_command_new_stub(Hive::Commands::Patrol) do |calls|
      Hive::CLI.start([ "patrol", "proj", "--dry-run", "--json" ])
      assert_equal [ "proj" ], calls.first.fetch(:args)
      assert_equal({ json: true, dry_run: true, list: false, once: false }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Patrol) do |calls|
      Hive::CLI.start([ "patrol", "proj", "--list", "--json" ])
      assert_equal [ "proj" ], calls.first.fetch(:args)
      assert_equal({ json: true, dry_run: false, list: true, once: false }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::RefactorPatrol) do |calls|
      Hive::CLI.start([
        "refactor-patrol", "proj", "--list", "--limit", "25",
        "--cursor", "cursor-1", "--json"
      ])
      assert_equal [ "proj" ], calls.first.fetch(:args)
      assert_equal true, calls.first.fetch(:kwargs).fetch(:list)
      assert_nil calls.first.fetch(:kwargs).fetch(:show)
      assert_equal 25, calls.first.fetch(:kwargs).fetch(:limit)
      assert_equal "cursor-1", calls.first.fetch(:kwargs).fetch(:cursor)
      assert_equal false, calls.first.fetch(:kwargs).fetch(:full)
      assert_equal true, calls.first.fetch(:kwargs).fetch(:json)
    end

    with_command_new_stub(Hive::Commands::RefactorPatrol) do |calls|
      Hive::CLI.start([
        "refactor-patrol", "proj", "--archive", "pr-1015-legacy", "--json"
      ])
      assert_equal [ "proj" ], calls.first.fetch(:args)
      assert_equal "pr-1015-legacy", calls.first.fetch(:kwargs).fetch(:archive)
      assert_equal true, calls.first.fetch(:kwargs).fetch(:json)
    end

    with_command_new_stub(Hive::Commands::AnswerDigest) do |calls|
      Hive::CLI.start([ "answer-digest", "--date", "2026-06-27", "--dry-run", "--json" ])
      assert_equal [], calls.first.fetch(:args)
      assert_equal({ date: "2026-06-27", json: true, dry_run: true }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Answer) do |calls|
      Hive::CLI.start([
        "answer", "task-1", "--project", "demo", "--binding", "opaque-token", "--json"
      ])
      assert_equal [ "task-1" ], calls.first.fetch(:args)
      assert_equal({ project: "demo", binding: "opaque-token", json: true }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end

    with_command_new_stub(Hive::Commands::Markers) do |calls|
      Hive::CLI.start([ "markers", "clear", "slug", "--name", "ERROR", "--project", "proj", "--match-attr", "exit_code=1", "--json" ])
      assert_equal [ "clear", "slug" ], calls.first.fetch(:args)
      assert_equal({ name: "ERROR", project: "proj", match_attr: "exit_code=1", json: true }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Daemon) do |calls|
      Hive::CLI.start([ "daemon", "start", "--detach", "--dry-run", "--json" ])
      assert_equal [ "start", nil ], calls.first.fetch(:args)
      assert_equal({ detach: true, dry_run: true, all: false, json: true, force: false,
                     timeout: nil, queue_args: [] },
                   calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Bot) do |calls|
      Hive::CLI.start([ "bot", "start", "--detach", "--dry-run", "--json" ])
      assert_equal [ "start" ], calls.first.fetch(:args)
      assert_equal({ foreground: false, dry_run: true, json: true, force: false }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Pairing) do |calls|
      Hive::CLI.start([ "pairing", "approve", "telegram", "ABCDEFGH", "--json" ])
      assert_equal [ "approve" ], calls.first.fetch(:args)
      assert_equal({ args: [ "telegram", "ABCDEFGH" ], json: true }, calls.first.fetch(:kwargs))
    end

    with_command_new_stub(Hive::Commands::Metrics) do |calls|
      Hive::CLI.start([ "metrics", "rollback-rate", "--days", "30", "--project", "proj", "--json" ])
      assert_equal [ "rollback-rate" ], calls.first.fetch(:args)
      assert_equal({ days: 30, project: "proj", json: true }, calls.first.fetch(:kwargs))
    end
  end

  def test_one_shot_modes_route_to_all_four_components
    require "hive/commands/babysit"
    result = Hive::OneShot::Result.ok(
      component: :dispatch, project: "demo", started_at: Time.utc(2026, 9, 25),
      finished_at: Time.utc(2026, 9, 25), ran: [], items: [], safe_to_stop: true
    )

    with_command_new_stub(Hive::Commands::Patrol, return_value: result) do |calls|
      Hive::CLI.start(%w[patrol demo --once --dry-run])
      assert_equal true, calls.first.fetch(:kwargs).fetch(:once)
      assert_equal true, calls.first.fetch(:kwargs).fetch(:dry_run)
    end
    with_command_new_stub(Hive::Commands::RefactorPatrol, return_value: result) do |calls|
      Hive::CLI.start(%w[refactor-patrol demo --once --dry-run])
      assert_equal true, calls.first.fetch(:kwargs).fetch(:once)
    end
    with_command_new_stub(Hive::Commands::Babysit, return_value: result) do |calls|
      Hive::CLI.start(%w[babysit demo --once --dry-run])
      assert_equal [ nil, "demo" ], calls.first.fetch(:args)
      assert_equal true, calls.first.fetch(:kwargs).fetch(:once)
    end
    with_command_new_stub(Hive::Commands::Babysit, return_value: {}) do |calls|
      Hive::CLI.start(%w[babysit sweep demo --dry-run --json])
      assert_equal [ "sweep", "demo" ], calls.first.fetch(:args)
      assert_equal true, calls.first.fetch(:kwargs).fetch(:dry_run)
      assert_equal true, calls.first.fetch(:kwargs).fetch(:json)
      assert_equal false, calls.first.fetch(:kwargs).fetch(:once)
    end
    with_command_new_stub(Hive::Commands::Daemon, return_value: result) do |calls|
      Hive::CLI.start(%w[daemon demo --once --dry-run])
      assert_equal [ nil, "demo" ], calls.first.fetch(:args)
      assert_equal true, calls.first.fetch(:kwargs).fetch(:once)
    end
  end

  def test_one_shot_modes_reject_service_and_manual_selector_options
    assert_raises(Hive::InvalidTaskPath) do
      Hive::CLI.start(%w[refactor-patrol demo --once --pr 7])
    end
    assert_raises(Hive::InvalidTaskPath) do
      Hive::CLI.start(%w[babysit demo --once --detach])
    end
    assert_raises(Hive::InvalidTaskPath) do
      Hive::CLI.start(%w[daemon demo extra --once])
    end
    assert_raises(Hive::InvalidTaskPath) do
      Hive::CLI.start(%w[daemon demo --once --detach])
    end
  end

  def test_internal_patrol_commands_forward_fenced_identifiers
    require "hive/commands/refactor_patrol_scheduled"
    with_command_new_stub(Hive::Commands::RefactorPatrolScheduled, return_value: { "ok" => true }) do |calls|
      Hive::CLI.start([ "refactor-patrol-scheduled", "proj", "--result-file", "/tmp/result.json", "--json" ])
      assert_equal [ "proj" ], calls.first.fetch(:args)
      assert_equal({ result_file: "/tmp/result.json" }, calls.first.fetch(:kwargs))
    end
    with_command_new_stub(Hive::Commands::RefactorPatrolScheduled, return_value: { "ok" => false }) do
      _out, _err, status = with_captured_exit do
        Hive::CLI.start([ "refactor-patrol-scheduled", "proj", "--result-file", "/tmp/result.json" ])
      end
      assert_equal 1, status
    end
    require "hive/commands/refactor_patrol_classify"
    with_command_new_stub(Hive::Commands::RefactorPatrolClassify) do |calls|
      Hive::CLI.start([
        "refactor-patrol-classify", "proj", "--occurrence-id", "occurrence-1",
        "--reservation-id", "#{'a' * 64}", "--result-file", "/tmp/result.json"
      ])
      assert_equal [ "proj" ], calls.first.fetch(:args)
      assert_equal({
        occurrence_id: "occurrence-1", reservation_id: "a" * 64,
        result_file: "/tmp/result.json"
      }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end

    require "hive/commands/patrol_fix_semantic_decision"
    with_command_new_stub(Hive::Commands::PatrolFixSemanticDecision, return_value: 0) do |calls|
      _out, _err, status = with_captured_exit do
        Hive::CLI.start([
          "__patrol-fix-semantic-decision", "proj", "--source", "ordinary_patrol",
          "--occurrence-id", "occurrence-1", "--reservation-id", "#{'b' * 64}"
        ])
      end
      assert_equal 0, status
      assert_equal [ "proj" ], calls.first.fetch(:args)
      assert_equal({
        source: "ordinary_patrol", occurrence_id: "occurrence-1",
        reservation_id: "b" * 64
      }, calls.first.fetch(:kwargs))
      assert_equal :call, calls.last
    end
  end


  def test_bot_rejects_foreground_and_detach_together
    _out, err, status = with_captured_exit do
      Hive::CLI.start([ "bot", "start", "--foreground", "--detach" ])
    end

    assert_equal Hive::ExitCodes::USAGE, status
    assert_match(/do not combine it with --foreground/, err)
  end

  def test_bot_rejects_force_on_non_install_subcommand
    _out, err, status = with_captured_exit do
      Hive::CLI.start([ "bot", "start", "--force" ])
    end

    assert_equal Hive::ExitCodes::USAGE, status
    assert_match(/--force only applies to `install`/, err)
  end

  # A closed stdout (broken pipe) while writing the bot argv-error --json
  # envelope must be swallowed: emit_bot_argv_error still raises the
  # InvalidTaskPath usage failure rather than letting a raw Errno::EPIPE
  # escape. Covers the `rescue Errno::EPIPE, JSON::GeneratorError` arm around
  # `puts JSON.generate(payload)`.
  def test_bot_argv_error_json_swallows_broken_pipe
    cli = Hive::CLI.new([], { json: true, force: true })
    cli.define_singleton_method(:puts) { |_payload| raise Errno::EPIPE, "closed pipe" }

    error = assert_raises(Hive::InvalidTaskPath) { cli.bot("status") }
    assert_match(/--force only applies to `install`/, error.message)
  end

  # P3: `hive web --json` previously accepted the global --json and silently
  # ignored it. Mirror `hive tui`'s rejection: emit a structured error
  # envelope and exit with EX_USAGE rather than booting a long-lived server.
  def test_web_rejects_json_with_usage_error
    out, _err, status = with_captured_exit { Hive::CLI.start([ "web", "--json" ]) }

    assert_equal Hive::ExitCodes::USAGE, status, "hive web --json must exit EX_USAGE, not start a server"
    payload = JSON.parse(out)
    assert_equal false, payload.fetch("ok")
    assert_equal "invalid_task_path", payload.fetch("error_kind")
    assert_match(/no JSON output/, payload.fetch("message"))
  end

  # The non-JSON `hive web` path boots the long-lived server via
  # Commands::Web.new(...).call. A unit test can't run Puma, so swap
  # Commands::Web for a recorder class for the duration of the call (the same
  # constant-swap technique web_command_test.rb uses for Puma::Server). This
  # proves the CLI wires bind/port through to the command and invokes #call,
  # without booting a socket.
  def test_web_help_discloses_force_refresh_and_service_repair
    out, = capture_io { Hive::CLI.start([ "help", "web" ]) }

    assert_includes out, "refresh managed bundle"
    assert_includes out, "overwrite differing service unit"
  end

  def test_web_wires_bind_and_port_into_the_web_command
    require "hive/commands/web"
    captured = []
    recorder = Class.new do
      # The constructor now takes a positional `subcommand` (nil for the
      # foreground server) plus the bind/port/no_bootstrap/unsafe/force/json/
      # detach kwargs the CLI forwards. Accept the positional + swallow the
      # extra kwargs so the recorder matches the real signature.
      define_method(:initialize) { |subcommand = nil, bind:, port:, **| captured << { bind: bind, port: port } }
      define_method(:call) { captured << :called }
    end

    original = Hive::Commands.const_get(:Web)
    Hive::Commands.send(:remove_const, :Web)
    Hive::Commands.const_set(:Web, recorder)
    begin
      capture_io { Hive::CLI.start([ "web", "--bind", "0.0.0.0", "--port", "9123" ]) }
    ensure
      Hive::Commands.send(:remove_const, :Web)
      Hive::Commands.const_set(:Web, original)
    end

    assert_equal({ bind: "0.0.0.0", port: 9123 }, captured.first,
                 "the --bind/--port flags must reach the web command")
    assert_equal :called, captured.last, "hive web must invoke the web command's #call"
  end

  def test_daemon_argv_errors_emit_json_envelopes_before_raising
    out, _err, status = with_captured_exit { Hive::CLI.start([ "daemon", "--json" ]) }
    payload = JSON.parse(out)
    assert_equal Hive::ExitCodes::USAGE, status
    assert_equal "hive-daemon-enroll", payload.fetch("schema")
    assert_equal Hive::Schemas::EnrollErrorKind::MISSING_PROJECT, payload.fetch("error_kind")

    out, _err, status = with_captured_exit { Hive::CLI.start([ "daemon", "enable", "one", "two", "--json" ]) }
    payload = JSON.parse(out)
    assert_equal Hive::ExitCodes::USAGE, status
    assert_equal Hive::Schemas::EnrollErrorKind::PROJECT_AND_ALL, payload.fetch("error_kind")

    out, _err, status = with_captured_exit { Hive::CLI.start([ "daemon", "status", "--force", "--json" ]) }
    payload = JSON.parse(out)
    assert_equal Hive::ExitCodes::USAGE, status
    assert_equal Hive::Schemas::EnrollErrorKind::WRONG_SUBCOMMAND_FLAG, payload.fetch("error_kind")
  end

  def test_bench_submit_dispatches_to_command
    require "hive/commands/bench_submit"
    with_command_new_stub(Hive::Commands::BenchSubmit) do |calls|
      Hive::CLI.start([ "bench", "submit", "my-slug-260601-aa11", "--project", "demo" ])
      ctor = calls.grep(Hash).first
      assert_equal [ "my-slug-260601-aa11" ], ctor.fetch(:args)
      assert_equal "demo", ctor.fetch(:kwargs)[:project]
      assert_equal :call, calls.last
    end
  end

  def test_bench_unknown_subcommand_warns_and_exits_usage
    out = +""
    err = +""
    out, err = capture_io do
      assert_raises(SystemExit) { Hive::CLI.start([ "bench", "frobnicate" ]) }
    end
    assert_match(/unknown subcommand/, "#{out}#{err}")
  end

  def test_plan_review_run_starts_critique_without_operator_authority
    with_command_new_stub(Hive::Commands::PlanReviewRun) do |calls|
      Hive::CLI.start([ "plan-review-run", "slug", "--project", "demo" ])

      assert_equal [ "slug" ], calls.first.fetch(:args)
      assert_equal({ project: "demo" }, calls.first.fetch(:kwargs))
    end
  end
end
