require "test_helper"
require "hive/commands/daemon"

class HiveCommandsDaemonTest < Minitest::Test
  include HiveTestHelper

  FakeDispatcher = Struct.new(:calls, :reexec_requested) do
    def initialize(calls, reexec_requested = false)
      super
    end

    def run_forever
      calls << :run_forever
    end

    def reexec_requested?
      reexec_requested
    end
  end

  class FakeActivationLock
    attr_reader :events, :release_attempts

    def initialize
      @events = []
      @release_attempts = 0
      @held = false
    end

    def acquire!
      raise "activation lock acquired twice" if @held

      @held = true
      @events << :acquire
      self
    end

    def release!
      @release_attempts += 1
      return false unless @held

      @held = false
      @events << :release
      true
    end

    def held? = @held
  end

  FakeInstaller = Struct.new(:target_path, :last_backup_path, :last_restart_invoked,
                             :envelope_platform, :messages, keyword_init: true)

  # install! now returns a ServiceInstaller::Outcome (carrying the kind plus
  # backup_path/restarted), so the emit_* helpers and install! stubs are
  # driven with real Outcome objects rather than bare symbols.
  def fake_outcome(kind, backup_path: nil, restarted: false)
    require "hive/commands/service_installer/outcome"
    Hive::Commands::ServiceInstaller::Outcome.new(kind, backup_path: backup_path, restarted: restarted)
  end

  def setup
    @home = Dir.mktmpdir("hive-daemon-command")
    @runtime_database = Hive::RuntimeControlPlane::Database.new(
      path: Hive::Paths.runtime_control_plane_path(@home)
    ).migrate!
  end

  def teardown
    @runtime_database&.disconnect
    FileUtils.rm_rf(@home) if @home
  end

  def daemon(subcommand, **kwargs)
    Hive::Commands::Daemon.new(subcommand, **{ hive_home: @home }.merge(kwargs))
  end

  def test_clear_hold_rejects_each_unsupported_or_ambiguous_invocation
    cases = [
      [ { all: true, target: "demo" }, /--all is not supported/ ],
      [ { json: true, target: "demo" }, /--json is not supported/ ],
      [ { dry_run: true, target: "demo" }, /--dry-run and --detach/ ],
      [ { target: " " }, /missing PROJECT/ ],
      [ { target: "missing" }, /unknown project/ ]
    ]

    cases.each do |kwargs, message|
      target = kwargs.fetch(:target, nil)
      options = kwargs.reject { |key, _| key == :target }
      error = assert_raises(Hive::InvalidTaskPath) do
        Hive::Commands::Daemon.new("clear-hold", target, hive_home: @home, **options).call
      end
      assert_match message, error.message
    end

    with_replaced_singleton_method(Hive::Config, :find_project, ->(_) { { "name" => "demo" } }) do
      error = assert_raises(Hive::InvalidTaskPath) do
        Hive::Commands::Daemon.new("clear-hold", "demo", hive_home: @home,
                                  queue_args: [ "clear-hold", " " ]).call
      end
      assert_match(/SLUG must not be empty/, error.message)
    end
  end

  def write_pid_payload(pid: 4242, process_start_time: "start-time",
                        runtime: Hive::RuntimeIdentity.new.to_h)
    File.write(
      File.join(@home, ".daemon.pid"),
      {
        "pid" => pid,
        "process_start_time" => process_start_time,
        "started_at" => Time.now.utc.iso8601,
        "runtime" => runtime
      }.to_yaml
    )
  end

  def daemon_config
    {
      "max_concurrent_runs" => 2,
      "max_concurrent_per_project" => 1,
      "max_runs_per_day_per_project" => 3,
      "max_concurrent_patrol_scans" => 1,
      "log_file" => File.join(@home, "logs", "daemon.log"),
      "log_max_bytes" => 1024,
      "log_max_files" => 2,
      "pr_merge_poll_interval_sec" => 5
    }
  end

  def default_update_config
    { "check" => true, "auto" => true }
  end

  def default_answer_digest_config
    {
      "enabled" => false,
      "hour" => Hive::Daemon::AnswerDigestScheduler::DEFAULT_HOUR
    }
  end

  def default_daily_digest_config
    {
      "enabled" => false,
      "time_zone" => nil,
      "coverage_started_at" => nil,
      "initial_membership" => nil,
      "first_interval" => nil,
      "materialization_interval_sec" => 300,
      "freshness_budget_sec" => 900,
      "telegram" => { "enabled" => false, "hour" => 9 }
    }
  end

  def with_global_start_config(config, update_config: default_update_config,
                               answer_digest_config: default_answer_digest_config,
                               daily_digest_config: default_daily_digest_config,
                               daily_digest_loader: nil)
    daily_digest_loader ||= -> { daily_digest_config }
    with_replaced_singleton_method(Hive::Config, :load_global_daemon, -> { config }) do
      with_replaced_singleton_method(Hive::Config, :load_global_update, -> { update_config }) do
        with_replaced_singleton_method(Hive::Config, :load_global_answer_digest_block, -> { answer_digest_config }) do
          with_replaced_singleton_method(
            Hive::Config, :load_global_daily_digest, daily_digest_loader
          ) do
            yield
          end
        end
      end
    end
  end


  def test_daemon_composition_offers_a_periodic_architecture_scan_without_merged_jobs
    captured = nil
    with_global_start_config(daemon_config) do
      with_replaced_singleton_method(Hive::Daemon::Dispatcher, :new, lambda { |**kwargs|
        captured = kwargs
        FakeDispatcher.new([])
      }) { daemon("start", dry_run: true).call }
    end
    entry = { "name" => "demo", "path" => @home, "project_id" => "demo-id",
              "hive_state_path" => File.join(@home, ".hive-state") }
    cfg = Hive::Config.merge_defaults(
      "daemon" => { "enabled" => true }, "patrol" => { "enabled" => false },
      "refactor_patrol" => { "enabled" => true }
    )
    budget = Object.new
    budget.define_singleton_method(:remaining_launches) { 1 }
    with_replaced_singleton_method(Hive::Config, :registered_projects, -> { [ entry ] }) do
      with_replaced_singleton_method(Hive::Config, :load, ->(*) { cfg }) do
        with_replaced_singleton_method(Hive::Patrol::LaunchBudget, :new, ->(*) { budget }) do
          ownership = captured.fetch(:project_ownership)
          assert_equal [ "demo" ], ownership.refresh!
          scope = captured.fetch(:controller).instance_variable_get(:@persistence_scope_projects)
          assert_equal [ "demo" ], scope.call
          candidate = captured.fetch(:patrol_arbiter).candidates(now: Time.now).find do |item|
            item[:action_phase] == :scheduled
          end
          refute_nil candidate, "daemon must schedule current-main sweeps without any merged-PR jobs"
          dispatch = captured.fetch(:refactor_patrol_scheduler).reserve(candidate, now: Time.now)
          assert_includes dispatch.fetch(:command), "refactor-patrol-scheduled"
          assert_equal :architecture_patrol, dispatch.dig(:dispatch_token, :kind)
        ensure
          ownership&.release_all!
        end
      end
    end
  end

  def test_start_daemon_writes_pid_loads_global_config_runs_dispatcher_and_cleans_pid
    command = daemon("start", dry_run: true)
    dispatcher = FakeDispatcher.new([])
    config = daemon_config
    captured = nil

    update_config = default_update_config
    answer_digest_config = default_answer_digest_config
    daily_digest_config = default_daily_digest_config
    with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(pid) { "start-#{pid}" }) do
      with_global_start_config(
        config,
        update_config: update_config,
        answer_digest_config: answer_digest_config,
        daily_digest_config: daily_digest_config
      ) do
        with_replaced_singleton_method(Hive::Daemon::Dispatcher, :new, lambda { |**kwargs|
          captured = kwargs
          dispatcher
        }) do
          command.call
        end
      end
    end

    assert_equal [ :run_forever ], dispatcher.calls
    assert_equal(
      {
        "daemon" => config,
        "update" => update_config,
        "answer_digest" => answer_digest_config,
        "daily_digest" => daily_digest_config
      },
      captured.fetch(:config)
    )
    assert_equal true, captured.fetch(:dry_run)
    assert_equal true, captured.fetch(:patrol_discovery_async)
    assert_instance_of Hive::Daemon::AnswerDigestScheduler, captured.fetch(:answer_digest_scheduler)
    assert_instance_of(
      Hive::Daemon::DailyDigestCloseScheduler,
      captured.fetch(:daily_digest_close_scheduler)
    )
    assert_instance_of(
      Hive::Daemon::DailyDigestDeliveryScheduler,
      captured.fetch(:daily_digest_delivery_scheduler)
    )
    attempts_api = captured.fetch(:attempt_dispatcher)
    assert_instance_of Hive::Attempts::API, attempts_api
    assert_equal :daemon_backed, attempts_api.instance_variable_get(:@store).database.checkpoint_role
    assert_instance_of Hive::Daemon::CheckpointMaintenance, captured.fetch(:checkpoint_maintenance)
    assert_equal :daemon_backed, captured.fetch(:checkpoint_maintenance).database.checkpoint_role
    assert_equal(
      Hive::Paths.runtime_payload_root(@home),
      attempts_api.instance_variable_get(:@store).root
    )
    refute File.exist?(File.join(@home, "attempts", "v2")),
           "daemon startup must not run attempt migration"
    refute File.exist?(File.join(@home, "recovery-migration-v6.json")),
           "daemon startup must leave existing state untouched"
    reconciler = captured.fetch(:refactor_patrol_merge_reconciler)
    assert_instance_of Hive::Daemon::RefactorPatrolMergeReconciler, reconciler
    assert_same reconciler, captured.fetch(:merge_watcher).instance_variable_get(:@merge_intake),
                "immediate watcher and catch-up must share one intake boundary"
    assert_equal true, reconciler.instance_variable_get(:@dry_run)
    admission = captured.fetch(:patrol_fix_admission_scheduler)
    with_replaced_singleton_method(Hive::Config, :registered_projects, -> { [] }) do
      assert_empty admission.instance_variable_get(:@sources).call
    end
    capacity = admission.instance_variable_get(:@capacity_available)
    refute capacity.call(source: Object.new, now: Time.now.utc)
    assert capacity.call(source: Struct.new(:project).new("demo"), now: Time.now.utc)
    refute File.exist?(command.pid_file), "clean shutdown must remove the YAML PID file it wrote"
  end

  def test_first_start_prepares_before_logs_and_lock_without_bootstrapping_a_database
    state = File.join(@home, "fresh")
    activation = FakeActivationLock.new
    mutations = []
    runner = lambda do |command, *args|
      case command
      when "stat" then "9123683e btrfs"
      when "lsattr" then "----------------#{mutations.empty? ? '-' : 'C'}----- #{args.last}"
      when "chattr"
        assert_empty Dir.children(state), "first start must prepare before the logs directory"
        mutations << args.last
        ""
      end
    end
    command = daemon("start", hive_home: state, activation_lock: activation)
    # Stop at the lock boundary, after the log directory has been created.
    activation.define_singleton_method(:acquire!) { raise Hive::ConcurrentRunError, "lock held" }
    with_linux_storage(runner: runner) do
      assert_raises(Hive::ConcurrentRunError) { command.call }
    end
    assert_equal [ state ], mutations
    assert File.directory?(File.dirname(command.log_file))
    refute_path_exists Hive::Paths.runtime_control_plane_path(state)
  end

  def test_start_warns_on_stderr_and_runs_with_an_existing_cow_database
    runner = lambda do |command, *args|
      case command
      when "stat" then "9123683e btrfs"
      when "lsattr" then "---------------------- #{args.last}"
      else flunk "unexpected #{command} on populated storage"
      end
    end
    dispatcher = FakeDispatcher.new([])
    stdout, stderr = capture_io do
      with_linux_storage(runner: runner) do
        with_global_start_config(daemon_config) do
          with_replaced_singleton_method(Hive::Daemon::Dispatcher, :new, ->(**) { dispatcher }) do
            daemon("start", dry_run: true).call
          end
        end
      end
    end
    assert_equal [ :run_forever ], dispatcher.calls
    assert_includes stderr, "#{@runtime_database.path}: btrfs NOCOW flag C is missing"
    refute_includes stdout, "NOCOW"
  end

  def test_start_holds_activation_lock_until_runtime_readiness_is_published
    activation_lock = FakeActivationLock.new
    command = daemon(
      "start", dry_run: true,
      activation_lock: activation_lock
    )
    captured = nil
    test_case = self
    clock_reading = nil
    dispatcher = FakeDispatcher.new([])
    dispatcher.define_singleton_method(:run_forever) do
      calls << :run_forever
      clock_reading = captured.fetch(:clock).call
      test_case.assert captured.fetch(:persistent_admission).call
      captured.fetch(:runtime_ready_callback).call
    end

    with_replaced_singleton_method(
      Hive::Lock, :process_start_time,
      ->(pid) { "start-#{pid}" }
    ) do
      with_global_start_config(daemon_config) do
        with_replaced_singleton_method(
          Hive::Daemon::Dispatcher, :new,
          lambda { |**kwargs|
            test_case.assert activation_lock.held?
            captured = kwargs
            dispatcher
          }
        ) do
          command.call
        end
      end
    end

    assert_equal [ :run_forever ], dispatcher.calls
    assert_equal %i[acquire release], activation_lock.events
    assert_equal 2, activation_lock.release_attempts,
                 "outer cleanup may retry the idempotent release"
    # Every durable daemon timestamp is derived from this injected clock, so a
    # local-zone reading would write ambiguous times into recovery receipts.
    assert_kind_of Time, clock_reading
    assert_predicate clock_reading, :utc?,
                     "the daemon clock must hand the dispatcher UTC"
  end

  def test_manual_daemon_start_pins_children_to_the_invoked_hive_binary
    command = daemon("start")
    invoked = File.join(@home, "checkout", "bin", "hive")
    command.define_singleton_method(:current_binary_path) { invoked }

    with_env("HIVE_BIN" => nil) do
      assert_equal invoked, command.send(:pin_runtime_hive_bin!)
      assert_equal invoked, ENV.fetch("HIVE_BIN")
    end
  end

  def test_manual_daemon_start_preserves_explicit_hive_bin_override
    command = daemon("start")
    command.define_singleton_method(:current_binary_path) do
      flunk "explicit HIVE_BIN should avoid invoked-binary resolution"
    end

    with_env("HIVE_BIN" => "/opt/hive/bin/hive") do
      assert_equal "/opt/hive/bin/hive", command.send(:pin_runtime_hive_bin!)
      assert_equal "/opt/hive/bin/hive", ENV.fetch("HIVE_BIN")
    end
  end

  def test_start_wires_the_invoked_binary_only_into_child_launchers_without_leaking_env
    command = daemon("start", dry_run: true)
    invoked = File.join(@home, "checkout", "bin", "hive")
    command.define_singleton_method(:current_binary_path) { invoked }
    dispatcher = FakeDispatcher.new([])
    captured_bins = nil

    with_env("HIVE_BIN" => nil) do
      with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(pid) { "start-#{pid}" }) do
        with_global_start_config(daemon_config) do
          with_replaced_singleton_method(Hive::Daemon::Dispatcher, :new, lambda { |**kwargs|
            captured_bins = [
              kwargs.fetch(:supervisor).instance_variable_get(:@hive_bin),
              kwargs.fetch(:status_consumer).instance_variable_defined?(:@hive_bin)
            ]
            dispatcher
          }) do
            command.call
          end
        end
      end

      refute ENV.key?("HIVE_BIN"), "a completed foreground run must restore its caller environment"
    end

    assert_equal [ invoked, false ], captured_bins
  end

  def test_start_restores_explicit_hive_bin_after_foreground_run
    command = daemon("start", dry_run: true)
    dispatcher = FakeDispatcher.new([])

    with_env("HIVE_BIN" => "/opt/hive/bin/hive") do
      with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(pid) { "start-#{pid}" }) do
        with_global_start_config(daemon_config) do
          with_replaced_singleton_method(Hive::Daemon::Dispatcher, :new, ->(**_kwargs) { dispatcher }) do
            command.call
          end
        end
      end

      assert_equal "/opt/hive/bin/hive", ENV.fetch("HIVE_BIN")
    end
  end

  def test_start_daemon_forwards_answer_digest_enabled_and_hour_to_scheduler
    command = daemon("start", dry_run: true)
    dispatcher = FakeDispatcher.new([])
    config = daemon_config
    captured = nil

    with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(pid) { "start-#{pid}" }) do
      with_global_start_config(config, answer_digest_config: { "enabled" => true, "hour" => 14 }) do
        with_replaced_singleton_method(Hive::Daemon::Dispatcher, :new, lambda { |**kwargs|
          captured = kwargs
          dispatcher
        }) do
          command.call
        end
      end
    end

    scheduler = captured.fetch(:answer_digest_scheduler)
    assert_equal true, scheduler.instance_variable_get(:@enabled),
                 "answer_digest.enabled must be forwarded into the scheduler, not just instantiated"
    assert_equal 14, scheduler.instance_variable_get(:@hour),
                 "answer_digest.hour must be forwarded into the scheduler"
  end

  def test_start_daemon_forwards_daily_digest_scheduler_configuration
    command = daemon("start", dry_run: true)
    dispatcher = FakeDispatcher.new([])
    captured = nil
    daily = default_daily_digest_config.merge(
      "enabled" => true,
      "time_zone" => "Europe/London",
      "coverage_started_at" => "2026-08-30T00:00:00Z",
      "initial_membership" => [],
      "first_interval" => {
        "local_date" => "2026-08-30",
        "time_zone" => "Europe/London",
        "starts_at" => "2026-08-29T23:00:00Z",
        "ends_at" => "2026-08-30T23:00:00Z",
        "boundary_kind" => "calendar"
      },
      "materialization_interval_sec" => 75,
      "telegram" => { "enabled" => true, "hour" => 14 }
    )

    with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(pid) { "start-#{pid}" }) do
      with_global_start_config(daemon_config, daily_digest_config: daily) do
        with_replaced_singleton_method(Hive::Daemon::Dispatcher, :new, lambda { |**kwargs|
          captured = kwargs
          dispatcher
        }) do
          command.call
        end
      end
    end

    close = captured.fetch(:daily_digest_close_scheduler)
    delivery = captured.fetch(:daily_digest_delivery_scheduler)
    assert_equal true, close.instance_variable_get(:@enabled)
    assert_equal 75, close.instance_variable_get(:@interval_sec)
    assert_equal true, delivery.instance_variable_get(:@enabled)
    assert_equal 14, delivery.instance_variable_get(:@hour)
  end

  def test_start_daemon_isolates_invalid_daily_digest_configuration
    command = daemon("start", dry_run: true)
    dispatcher = FakeDispatcher.new([])
    captured = nil
    loader = lambda do
      raise Hive::ConfigError, "daily_digest requires an initialized coverage frontier"
    end

    with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(pid) { "start-#{pid}" }) do
      with_global_start_config(daemon_config, daily_digest_loader: loader) do
        with_replaced_singleton_method(Hive::Daemon::Dispatcher, :new, lambda { |**kwargs|
          captured = kwargs
          dispatcher
        }) do
          command.call
        end
      end
    end

    assert_equal [ :run_forever ], dispatcher.calls,
                 "digest initialization failure must not stop unrelated daemon automation"
    assert_equal false,
                 captured.fetch(:daily_digest_close_scheduler).instance_variable_get(:@enabled)
    assert_equal false,
                 captured.fetch(:daily_digest_delivery_scheduler).instance_variable_get(:@enabled)
    events = File.readlines(daemon_config.fetch("log_file"), chomp: true).map { |line| JSON.parse(line) }
    diagnostic = events.find { |event| event["event"] == "daily_digest_configuration_disabled" }
    refute_nil diagnostic
    assert_includes diagnostic.fetch("message"), "coverage frontier"
  end

  def test_start_daemon_invokes_reexec_when_dispatcher_signals_drift
    command = daemon("start", dry_run: true)
    dispatcher = FakeDispatcher.new([], true) # signals drift
    config = daemon_config
    reexec_invoked = false
    command.define_singleton_method(:reexec_with_fresh_code!) { reexec_invoked = true }

    with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(pid) { "start-#{pid}" }) do
      with_global_start_config(config) do
        with_replaced_singleton_method(Hive::Daemon::Dispatcher, :new, ->(**_) { dispatcher }) do
          command.call
        end
      end
    end

    assert reexec_invoked,
           "dispatcher.reexec_requested? true must route through reexec_with_fresh_code!"
    refute File.exist?(command.pid_file),
           "the ensure block must still delete the PID file before the re-exec call"
  end

  def test_reexec_with_fresh_code_calls_kernel_exec_with_daemon_start_argv
    command = daemon("start", dry_run: true)
    captured_argv = nil
    fake_method = ->(*args) { captured_argv = args; raise "exec replaced" }

    # Replace Kernel.method(:exec).call with a recorder that raises so
    # we don't actually exec the test runner away. The raise keeps us
    # in the rescue path of the caller (the test) rather than letting
    # control return into ruby and continue.
    with_replaced_singleton_method(Kernel, :exec, fake_method) do
      assert_raises(RuntimeError) { command.send(:reexec_with_fresh_code!) }
    end

    refute_nil captured_argv, "Kernel.exec stub must have been called"
    assert_equal [ Process.argv0, "daemon", "start", "--context", "local", "--dry-run" ], captured_argv
    assert_includes captured_argv, "daemon"
    assert_includes captured_argv, "start"
    assert_includes captured_argv, "--dry-run",
                    "--dry-run must be forwarded so the re-exec'd process mirrors the current run mode"
  end

  def test_reexec_with_fresh_code_omits_dry_run_when_not_a_dry_run
    command = daemon("start", dry_run: false)
    captured_argv = nil
    fake_method = ->(*args) { captured_argv = args; raise "exec replaced" }

    with_replaced_singleton_method(Kernel, :exec, fake_method) do
      assert_raises(RuntimeError) { command.send(:reexec_with_fresh_code!) }
    end

    refute_includes captured_argv, "--dry-run",
                    "non-dry-run daemons must re-exec without --dry-run"
  end


  def test_start_daemon_refuses_when_pid_file_points_to_live_daemon
    command = daemon("start")
    command.define_singleton_method(:read_live_pid) { 2222 }

    error = assert_raises(Hive::ConcurrentRunError) { command.call }

    assert_match(/already running/, error.message)
    assert_equal 2222, error.holder.fetch(:pid)
  end

  def test_start_daemon_detaches_when_requested
    command = daemon("start", detach: true, dry_run: true)
    dispatcher = FakeDispatcher.new([])
    config = daemon_config
    daemon_calls = []

    with_replaced_singleton_method(Process, :daemon, lambda { |nochdir, noclose|
      daemon_calls << [ nochdir, noclose ]
    }) do
      with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(pid) { "start-#{pid}" }) do
        with_global_start_config(config) do
          with_replaced_singleton_method(Hive::Daemon::Dispatcher, :new, ->(**_kwargs) { dispatcher }) do
            command.call
          end
        end
      end
    end

    assert_equal [ [ true, true ] ], daemon_calls
    assert_equal [ :run_forever ], dispatcher.calls
  end

  def test_start_daemon_ignores_pid_payload_cleanup_failures
    command = daemon("start", dry_run: true)
    dispatcher = FakeDispatcher.new([])
    config = daemon_config
    command.define_singleton_method(:read_pid_file_payload) { raise RuntimeError, "bad pid file" }

    with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(pid) { "start-#{pid}" }) do
      with_global_start_config(config) do
        with_replaced_singleton_method(Hive::Daemon::Dispatcher, :new, ->(**_kwargs) { dispatcher }) do
          command.call
        end
      end
    end

    assert_equal [ :run_forever ], dispatcher.calls
    assert File.exist?(command.pid_file), "cleanup failure is swallowed and leaves pid file for manual recovery"
  end


  def test_start_daemon_refuses_when_own_start_time_is_unavailable
    command = daemon("start")

    error = with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(_pid) { }) do
      assert_raises(Hive::Error) { command.call }
    end

    assert_match(/cannot read process start time/, error.message)
    refute File.exist?(command.pid_file)
  end

  def test_status_json_reports_running_verified_daemon
    command = daemon("status", json: true)
    write_pid_payload(pid: 1234)
    File.utime(Time.now - 7, Time.now - 7, command.pid_file)
    report = command.status_report
    report.define_singleton_method(:pid_alive?) { |pid| pid == 1234 }
    report.define_singleton_method(:pid_owned_by_us?) { |_payload, pid| pid == 1234 }

    out, _err = capture_io { command.call }

    doc = JSON.parse(out)
    assert_equal true, doc.fetch("running")
    assert_equal 1234, doc.fetch("pid")
    assert_operator doc.fetch("uptime_sec"), :>=, 0
  end


  def test_status_json_includes_update_nudge_when_present
    with_env("HIVE_HOME" => @home) do
      Hive::UpdateCheck::State.new.set_nudge(latest: "9.9.9", channel: "brew",
                                             command: "brew upgrade ivankuznetsov/hive/hive")
      command = daemon("status", json: true)
      write_pid_payload(pid: 1234)
      report = command.status_report
      report.define_singleton_method(:pid_alive?) { |pid| pid == 1234 }
      report.define_singleton_method(:pid_owned_by_us?) { |_payload, pid| pid == 1234 }

      out, _err = capture_io { command.call }
      doc = JSON.parse(out)
      assert_equal "9.9.9", doc.dig("update_nudge", "latest")
      assert_equal "brew", doc.dig("update_nudge", "channel")
      assert_equal Hive::VERSION, doc.fetch("current_version")
    end
  end

  def test_status_json_update_nudge_null_when_state_raises
    command = daemon("status", json: true)
    write_pid_payload(pid: 1234)
    report = command.status_report
    report.define_singleton_method(:pid_alive?) { |pid| pid == 1234 }
    report.define_singleton_method(:pid_owned_by_us?) { |_payload, pid| pid == 1234 }

    out, _err = with_replaced_singleton_method(
      Hive::UpdateCheck::State, :new, ->(*_a, **_k) { raise "state boom" }
    ) { capture_io { command.call } }
    doc = JSON.parse(out)
    assert_nil doc.fetch("update_nudge"), "a failed state read degrades update_nudge to null, not a crash"
    assert_equal true, doc.fetch("running")
  end

  def test_status_json_merges_service_state_fields
    command = daemon("status", json: true)
    write_pid_payload(pid: 1234)
    File.utime(Time.now - 7, Time.now - 7, command.pid_file)
    report = command.status_report
    report.define_singleton_method(:pid_alive?) { |pid| pid == 1234 }
    report.define_singleton_method(:pid_owned_by_us?) { |_payload, pid| pid == 1234 }
    # Stub the version probe so a same-path binary that can't actually be
    # `--version`ed (the fake path below does not exist) still resolves to a
    # deterministic non-drift ("none") state rather than "unreadable".
    report.define_singleton_method(:binary_version) { |_binary| Hive::VERSION }
    # Inject a fake installer so the merged service-state fields are
    # deterministic and we exercise the merge, not the host's systemd.
    state = {
      "platform" => "linux",
      "unit_path" => "/home/u/.config/systemd/user/hive-daemon.service",
      "service_installed" => true,
      "service_enabled" => true
    }
    fake = Struct.new(:state) do
      def service_state = state
      # Same path for installed + expected so binary_drift resolves to a
      # deterministic non-drift state without depending on the host binary.
      def installed_exec_binary = "/home/u/.local/bin/hive"
      def expected_binary = "/home/u/.local/bin/hive"
    end.new(state)
    require "hive/commands/daemon/service_installer"
    out, _err = with_replaced_singleton_method(
      Hive::Commands::Daemon::ServiceInstaller, :new, ->(**_kwargs) { fake }
    ) { capture_io { command.call } }

    doc = JSON.parse(out)
    assert_equal "hive-daemon-status", doc.fetch("schema")
    assert_equal true, doc.fetch("service_installed")
    assert_equal true, doc.fetch("service_enabled")
    assert_equal "/home/u/.config/systemd/user/hive-daemon.service", doc.fetch("unit_path")
    assert_equal "/home/u/.local/bin/hive", doc.fetch("installed_binary")
    assert_equal "/home/u/.local/bin/hive", doc.fetch("expected_binary")
    assert_equal "none", doc.fetch("binary_drift")
    assert_equal "release", doc.dig("runtime", "channel")
    assert_equal Hive::VERSION, doc.dig("runtime", "display_version")
    # Existing fields must survive the merge.
    assert_equal true, doc.fetch("running")
    assert_equal 1234, doc.fetch("pid")

    require "json_schemer"
    schema = JSONSchemer.schema(JSON.parse(File.read(Hive::Schemas.schema_path("hive-daemon-status"))))
    assert_empty schema.validate(doc).map { |error| error["error"] }
  end

  def test_status_report_identifies_the_exact_dogfood_runtime
    sha = "0864de726d9a75f7bc46610a89db851c90b402ee"
    runtime = Hive::RuntimeIdentity.new(
      environment: {
        "HIVE_RUNTIME_CHANNEL" => "dogfood",
        "HIVE_RUNTIME_BUILD_SHA" => sha,
        "HIVE_RUNTIME_DEPLOYMENT_ID" => "hive-dogfood-0864de726"
      }
    ).to_h
    write_pid_payload(pid: 1234, runtime: runtime)
    report = Hive::Daemon::StatusReport.new(hive_home: @home, environment: {})
    report.define_singleton_method(:pid_alive?) { |pid| pid == 1234 }
    report.define_singleton_method(:pid_owned_by_us?) { |_payload, pid| pid == 1234 }
    report.define_singleton_method(:probe_service_state) do
      {
        "service_installed" => false,
        "service_enabled" => false,
        "unit_path" => nil,
        "installed_binary" => nil,
        "expected_binary" => nil
      }
    end
    report.define_singleton_method(:update_nudge_payload) { nil }

    runtime = report.payload.fetch("runtime")
    assert_equal "dogfood", runtime.fetch("channel")
    assert_equal sha, runtime.fetch("build_sha")
    assert_equal "hive-dogfood-0864de726", runtime.fetch("deployment_id")
  end

  def test_status_report_does_not_stamp_the_observer_identity_onto_a_legacy_daemon
    write_pid_payload(pid: 1234, runtime: nil)
    report = Hive::Daemon::StatusReport.new(
      hive_home: @home,
      environment: {
        "HIVE_RUNTIME_CHANNEL" => "dogfood",
        "HIVE_RUNTIME_BUILD_SHA" => "a" * 40,
        "HIVE_RUNTIME_DEPLOYMENT_ID" => "hive-dogfood-aaaaaaaaa"
      }
    )
    report.define_singleton_method(:pid_alive?) { |pid| pid == 1234 }
    report.define_singleton_method(:pid_owned_by_us?) { |_payload, pid| pid == 1234 }
    report.define_singleton_method(:probe_service_state) do
      {
        "service_installed" => false, "service_enabled" => false, "unit_path" => nil,
        "installed_binary" => nil, "expected_binary" => nil
      }
    end
    report.define_singleton_method(:update_nudge_payload) { nil }

    assert_equal "unknown", report.payload.dig("runtime", "channel")
  end

  def test_status_probe_uses_explicit_runtime_hive_bin_instead_of_private_path_wrapper
    stable_hive = File.join(@home, ".local", "bin", "hive")
    private_hive = File.join(@home, "web-gems", "bin", "hive")
    report = Hive::Daemon::StatusReport.new(
      hive_home: @home,
      environment: {
        "HIVE_BIN" => stable_hive,
        "PATH" => File.dirname(private_hive)
      }
    )
    captured = nil
    fake = Struct.new(:stable_hive) do
      def service_state
        {
          "service_installed" => true,
          "service_enabled" => true,
          "unit_path" => "/home/u/.config/systemd/user/hive-daemon.service"
        }
      end

      def installed_exec_binary = stable_hive
      def expected_binary = stable_hive
    end.new(stable_hive)

    require "hive/commands/daemon/service_installer"
    state = with_replaced_singleton_method(
      Hive::Commands::Daemon::ServiceInstaller, :new,
      lambda { |**kwargs|
        captured = kwargs
        fake
      }
    ) { report.send(:probe_service_state) }

    assert_equal stable_hive, captured.fetch(:binary_path),
                 "the managed web process must honor the unit's explicit HIVE_BIN"
    assert_equal stable_hive, state.fetch("expected_binary")
  end

  def test_status_json_degrades_service_fields_to_null_when_probe_raises
    command = daemon("status", json: true)
    write_pid_payload(pid: 1234)
    File.utime(Time.now - 7, Time.now - 7, command.pid_file)
    report = command.status_report
    report.define_singleton_method(:pid_alive?) { |pid| pid == 1234 }
    report.define_singleton_method(:pid_owned_by_us?) { |_payload, pid| pid == 1234 }
    fake = Object.new
    fake.define_singleton_method(:service_state) { raise "probe blew up" }
    require "hive/commands/daemon/service_installer"
    out, _err = with_replaced_singleton_method(
      Hive::Commands::Daemon::ServiceInstaller, :new, ->(**_kwargs) { fake }
    ) { capture_io { command.call } }

    doc = JSON.parse(out)
    assert_nil doc.fetch("service_installed")
    assert_nil doc.fetch("service_enabled")
    assert_nil doc.fetch("unit_path")
    assert_equal true, doc.fetch("running")

    require "json_schemer"
    schema = JSONSchemer.schema(JSON.parse(File.read(Hive::Schemas.schema_path("hive-daemon-status"))))
    assert_empty schema.validate(doc).map { |error| error["error"] },
                 "null service fields must still validate against the required-but-nullable schema"
  end


  def drift_for(service_state, version: nil)
    report = Hive::Daemon::StatusReport.new(hive_home: @home)
    report.define_singleton_method(:binary_version) { |_binary| version }
    report.send(:binary_state, service_state).fetch("binary_drift")
  end

  def test_binary_drift_not_applicable_when_no_unit_installed
    assert_equal "not_applicable",
                 drift_for({ "service_installed" => false, "installed_binary" => nil, "expected_binary" => nil })
  end

  def test_binary_drift_unparseable_when_unit_present_but_binary_unreadable
    # service_installed true but the parser could not extract a binary (nil):
    # distinct from "no unit", so the operator gets a corrupt-unit signal.
    assert_equal "unparseable",
                 drift_for({ "service_installed" => true, "installed_binary" => nil, "expected_binary" => "/x/hive" })
  end

  def test_binary_drift_path_when_installed_differs_from_expected
    assert_equal "path",
                 drift_for({ "service_installed" => true,
                             "installed_binary" => "/old/hive", "expected_binary" => "/new/hive" })
  end

  def test_binary_drift_version_when_same_path_older_version
    assert_equal "version",
                 drift_for({ "service_installed" => true,
                             "installed_binary" => "/x/hive", "expected_binary" => "/x/hive" },
                           version: "0.0.1")
  end

  def test_binary_drift_none_when_path_and_version_match
    assert_equal "none",
                 drift_for({ "service_installed" => true,
                             "installed_binary" => "/x/hive", "expected_binary" => "/x/hive" },
                           version: Hive::VERSION)
  end

  def test_binary_drift_none_when_installed_symlink_targets_expected_binary
    expected = File.join(@home, "deployments", "hive", "bin", "hive")
    installed = File.join(@home, ".local", "bin", "hive")
    FileUtils.mkdir_p(File.dirname(expected))
    FileUtils.mkdir_p(File.dirname(installed))
    File.write(expected, "#!/bin/sh\n")
    File.symlink(expected, installed)

    assert_equal "none",
                 drift_for({ "service_installed" => true,
                             "installed_binary" => installed, "expected_binary" => expected },
                           version: Hive::VERSION)
  end

  def test_binary_drift_path_when_file_identity_probe_fails
    with_replaced_singleton_method(File, :identical?, ->(*) { raise Errno::EIO, "identity unavailable" }) do
      assert_equal "path",
                   drift_for({ "service_installed" => true,
                               "installed_binary" => "/old/hive", "expected_binary" => "/new/hive" })
    end
  end

  def test_binary_drift_unreadable_when_version_probe_fails_at_expected_path
    # Unit present, path matches, but `--version` returns nil (wedged binary):
    # surfaced as actionable "unreadable" drift, not a healthy "none".
    assert_equal "unreadable",
                 drift_for({ "service_installed" => true,
                             "installed_binary" => "/x/hive", "expected_binary" => "/x/hive" },
                           version: nil)
  end

  def test_binary_state_raises_when_drift_not_in_declared_states
    # The producer asserts every drift value against BINARY_DRIFT_STATES so the
    # schema/web/docs can't silently diverge. Shrink the constant to exclude
    # the value this input produces ("none") and confirm the guard fires.
    report = Hive::Daemon::StatusReport.new(hive_home: @home)
    report.define_singleton_method(:binary_version) { |_binary| Hive::VERSION }
    klass = Hive::Daemon::StatusReport
    original = klass.const_get(:BINARY_DRIFT_STATES)
    klass.send(:remove_const, :BINARY_DRIFT_STATES)
    klass.const_set(:BINARY_DRIFT_STATES, %w[path version].freeze)
    begin
      error = assert_raises(RuntimeError) do
        report.send(:binary_state,
                    { "service_installed" => true, "installed_binary" => "/x/hive",
                      "expected_binary" => "/x/hive" })
      end
      assert_match(/BUG: binary_drift "none" not in BINARY_DRIFT_STATES/, error.message)
    ensure
      klass.send(:remove_const, :BINARY_DRIFT_STATES)
      klass.const_set(:BINARY_DRIFT_STATES, original)
    end
  end

  # safe_payload is the in-process ($stdout-free) status snapshot the web
  # dashboard renders directly. Happy path returns the full envelope hash.
  def test_safe_payload_returns_full_status_hash_for_running_daemon
    report = Hive::Daemon::StatusReport.new(hive_home: @home)
    write_pid_payload(pid: 1234)
    File.utime(Time.now - 5, Time.now - 5, report.pid_file)
    report.define_singleton_method(:pid_alive?) { |pid| pid == 1234 }
    report.define_singleton_method(:pid_owned_by_us?) { |_payload, pid| pid == 1234 }

    payload = report.safe_payload

    assert_equal "hive-daemon-status", payload.fetch("schema")
    assert_equal true, payload.fetch("ok")
    assert_equal true, payload.fetch("running")
    assert_equal 1234, payload.fetch("pid")
  end

  def test_running_state_bounds_filesystem_probe_failures_only_for_bounded_callers
    report = Hive::Daemon::StatusReport.new(hive_home: @home)
    write_pid_payload(pid: 1234)
    report.define_singleton_method(:read_pid_file_payload) do |**|
      raise Errno::EIO, "pid file became unreadable"
    end

    assert_equal(
      {
        running: false, pid: nil, uptime_sec: nil,
        runtime: Hive::RuntimeIdentity.unknown, runtime_observable: false
      },
      report.running_state(max_pid_bytes: 4 * 1024)
    )
    assert_raises(Errno::EIO) { report.running_state }
  end

  # A probe failure must degrade to a minimal not-running hash rather than
  # raising out of the web render path.
  def test_safe_payload_degrades_to_not_running_hash_on_probe_failure
    report = Hive::Daemon::StatusReport.new(hive_home: @home)
    report.define_singleton_method(:running_state) { raise "probe exploded" }

    payload = report.safe_payload

    assert_equal false, payload.fetch("ok")
    assert_equal false, payload.fetch("running")
    assert_equal "probe exploded", payload.fetch("message")
  end

  def test_status_payload_reads_legacy_registry_without_mutating_disk
    with_tmp_dir do |root|
      home = File.join(root, "home")
      project = File.join(root, "project")
      legacy = File.join(home, "Dev", "hive", "config.yml")
      xdg_config = File.join(root, "config")
      current = File.join(xdg_config, "hive", "config.yml")
      state_home = File.join(root, "state", "hive")
      stale_tmp = File.join(state_home, ".update_check.json.1.1.tmp")
      FileUtils.mkdir_p([
        File.dirname(legacy),
        project,
        state_home
      ])
      File.write(
        legacy,
        {
          "registered_projects" => [
            {
              "name" => "legacy",
              "path" => project,
              "project_id" => "11111111-1111-4111-a111-111111111111"
            }
          ]
        }.to_yaml
      )
      File.write(stale_tmp, "old")
      File.utime(Time.now - 300, Time.now - 300, stale_tmp)

      with_env(
        "HOME" => home,
        "HIVE_HOME" => nil,
        "XDG_CONFIG_HOME" => xdg_config,
        "XDG_STATE_HOME" => File.join(root, "state")
      ) do
        report = Hive::Daemon::StatusReport.new(hive_home: state_home)
        report.define_singleton_method(:probe_service_state) do
          {
            "service_installed" => false,
            "service_enabled" => false,
            "unit_path" => nil,
            "installed_binary" => nil,
            "expected_binary" => nil
          }
        end

        payload = report.payload

        refute payload.key?("job_store_resets")
        assert File.file?(legacy),
               "status must preserve the legacy registry at its exact path"
        refute File.exist?(current),
               "status must not run the legacy registry migration"
        refute File.exist?(
          File.join(File.dirname(current), ".migrated-from")
        )
        assert File.file?(stale_tmp),
               "status must not perform update-state tmp cleanup"
      end
    end
  end

  def test_status_text_reports_running_daemon
    command = daemon("status")
    write_pid_payload(pid: 2468)
    File.utime(Time.now - 3, Time.now - 3, command.pid_file)
    report = command.status_report
    report.define_singleton_method(:pid_alive?) { |_pid| true }
    report.define_singleton_method(:pid_owned_by_us?) { |_payload, _pid| true }

    out, _err = capture_io { command.call }

    assert_match(/running \(pid 2468, uptime \d+s\)/, out)
  end


  def test_binary_version_extracts_semver_from_probe_output
    report = Hive::Daemon::StatusReport.new(hive_home: @home)
    ok = Struct.new(:success) { def success? = success }.new(true)

    version = with_replaced_singleton_method(
      Open3, :capture3, ->(*_args) { [ "hive 0.3.2 (build abc)\n", "", ok ] }
    ) { report.send(:binary_version, "/x/hive") }

    assert_equal "0.3.2", version, "the X.Y.Z version must be extracted from --version stdout"
  end

  def test_binary_version_falls_back_to_stripped_output_without_a_version_pattern
    report = Hive::Daemon::StatusReport.new(hive_home: @home)
    ok = Struct.new(:success) { def success? = success }.new(true)

    version = with_replaced_singleton_method(
      Open3, :capture3, ->(*_args) { [ "  unreleased-dev  \n", "", ok ] }
    ) { report.send(:binary_version, "/x/hive") }

    assert_equal "unreleased-dev", version,
                 "stdout without an X.Y.Z pattern falls back to the stripped raw output"
  end

  def test_binary_version_returns_nil_on_unsuccessful_probe
    report = Hive::Daemon::StatusReport.new(hive_home: @home)
    fail_status = Struct.new(:success) { def success? = success }.new(false)

    version = with_replaced_singleton_method(
      Open3, :capture3, ->(*_args) { [ "9.9.9", "", fail_status ] }
    ) { report.send(:binary_version, "/x/hive") }

    assert_nil version, "a non-success probe status must yield nil, not a parsed version"
  end

  def test_binary_version_returns_nil_when_probe_raises_syscall_or_timeout
    report = Hive::Daemon::StatusReport.new(hive_home: @home)

    enoent = with_replaced_singleton_method(
      Open3, :capture3, ->(*_args) { raise Errno::ENOENT, "no such binary" }
    ) { report.send(:binary_version, "/x/hive") }
    assert_nil enoent, "a spawn failure (SystemCallError) must degrade to nil, not raise"

    timed_out = with_replaced_singleton_method(
      Open3, :capture3, ->(*_args) { raise Timeout::Error, "probe wedged" }
    ) { report.send(:binary_version, "/x/hive") }
    assert_nil timed_out, "a wedged binary (Timeout::Error) must degrade to nil, not hang the caller"
  end

  def test_reload_json_success_sends_hup_and_emits_envelope
    command = daemon("reload", json: true)
    write_pid_payload(pid: 1234)
    signals = []
    command.define_singleton_method(:pid_alive?) { |_pid| true }
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| :verified }
    command.define_singleton_method(:send_signal_safely) { |pid, signal| signals << [ pid, signal ] }

    out, _err = capture_io { command.call }

    assert_equal [ [ 1234, :HUP ] ], signals
    doc = JSON.parse(out)
    assert_equal true, doc.fetch("ok")
    assert_equal 1234, doc.fetch("pid")
    refute doc.key?("reason")
  end

  def test_reload_text_success_reports_pid
    command = daemon("reload")
    write_pid_payload(pid: 5678)
    command.define_singleton_method(:pid_alive?) { |_pid| true }
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| :legacy }
    command.define_singleton_method(:send_signal_safely) { |_pid, _signal| true }

    out, _err = capture_io { command.call }

    assert_includes out, "daemon reload requested (pid 5678)"
  end

  def test_stop_json_handles_malformed_and_dead_pid_files
    malformed = daemon("stop", json: true)
    File.write(malformed.pid_file, "not a pid payload")

    out, _err = capture_io { malformed.call }
    doc = JSON.parse(out)
    assert_equal "malformed_pid_file", doc.fetch("reason")
    refute File.exist?(malformed.pid_file)

    dead = daemon("stop", json: true)
    write_pid_payload(pid: 9999)
    dead.define_singleton_method(:pid_alive?) { |_pid| false }

    out, _err = capture_io { dead.call }
    doc = JSON.parse(out)
    assert_equal 9999, doc.fetch("stale_pid")
    refute File.exist?(dead.pid_file)
  end


  def test_stop_text_handles_malformed_pid_file
    command = daemon("stop")
    File.write(command.pid_file, "not a pid payload")

    _out, err = capture_io { command.call }

    assert_match(/PID file.*malformed/, err)
    refute File.exist?(command.pid_file)
  end

  def test_stop_json_reports_reused_and_unverified_pid_ownership
    reused = daemon("stop", json: true)
    write_pid_payload(pid: 1234)
    reused.define_singleton_method(:pid_alive?) { |_pid| true }
    reused.define_singleton_method(:pid_ownership) { |_payload, _pid| :reused }

    out, _err = capture_io { reused.call }
    doc = JSON.parse(out)
    assert_equal "pid_reused", doc.fetch("reason")
    refute File.exist?(reused.pid_file)

    unverified = daemon("stop", json: true)
    write_pid_payload(pid: 5678)
    unverified.define_singleton_method(:pid_alive?) { |_pid| true }
    unverified.define_singleton_method(:pid_ownership) { |_payload, _pid| :unverified }

    out, _err = capture_io { unverified.call }
    doc = JSON.parse(out)
    assert_equal "unverified", doc.fetch("reason")
    assert File.exist?(unverified.pid_file), "unverified pid is left for the operator to inspect"
  end

  def test_stop_aborts_kill_when_pid_ownership_flips_mid_stop
    command = daemon("stop")
    write_pid_payload(pid: 2468)
    signals = []
    command.define_singleton_method(:pid_alive?) { |_pid| true }
    ownerships = [ :verified, :reused ]
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| ownerships.shift || :reused }
    command.define_singleton_method(:send_signal_safely) { |pid, signal| signals << [ pid, signal ] }
    base = Time.utc(2026, 5, 22, 12, 0, 0)
    times = [ base, base + 601 ]

    _out, err = with_replaced_singleton_method(Time, :now, -> { times.shift || base + 601 }) do
      capture_io { command.call }
    end

    assert_equal [ [ 2468, :TERM ] ], signals
    assert_match(/ownership flipped to reused/, err)
  end

  def test_stop_json_reports_success_after_term
    command = daemon("stop", json: true)
    write_pid_payload(pid: 1357)
    alive_results = [ true, false, false ]
    command.define_singleton_method(:pid_alive?) { |_pid| alive_results.shift }
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| :verified }
    command.define_singleton_method(:send_signal_safely) { |_pid, _signal| true }

    out, _err = capture_io { command.call }
    doc = JSON.parse(out)

    assert_equal true, doc.fetch("was_running")
    assert_equal false, doc.fetch("running")
  end


  def test_stop_sends_term_and_reports_success_when_process_exits
    command = daemon("stop")
    write_pid_payload(pid: 4321)
    alive_results = [ true, true, false, false ]
    signals = []
    command.define_singleton_method(:pid_alive?) { |_pid| alive_results.shift }
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| :verified }
    command.define_singleton_method(:send_signal_safely) { |pid, signal| signals << [ pid, signal ] }
    command.define_singleton_method(:sleep) { |_seconds| true }

    out, _err = capture_io { command.call }

    assert_equal [ [ 4321, :TERM ] ], signals
    assert_includes out, "daemon stopped (pid 4321)"
  end

  def test_stop_escalates_to_kill_when_process_survives_grace
    command = daemon("stop")
    write_pid_payload(pid: 2468)
    signals = []
    command.define_singleton_method(:pid_alive?) { |_pid| true }
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| :verified }
    command.define_singleton_method(:send_signal_safely) { |pid, signal| signals << [ pid, signal ] }
    base = Time.utc(2026, 5, 22, 12, 0, 0)
    times = [ base, base + 601 ]

    with_replaced_singleton_method(Time, :now, -> { times.shift || base + 601 }) do
      capture_io { command.call }
    end

    assert_equal [ [ 2468, :TERM ], [ 2468, :KILL ] ], signals
    refute File.exist?(command.pid_file)
  end

  def test_tail_streams_existing_log_until_interrupted
    command = daemon("tail")
    FileUtils.mkdir_p(File.dirname(command.log_file))
    File.write(command.log_file, "")
    sleeps = 0
    command.define_singleton_method(:sleep) do |_seconds|
      sleeps += 1
      if sleeps == 1
        File.open(command.log_file, "a") { |file| file.write("ready\n") }
      else
        raise Interrupt
      end
    end

    out, _err = capture_io { command.call }

    assert_equal "ready\n", out
  end

  def test_emit_install_success_summary_covers_positive_outcomes
    command = daemon("install")
    installer = FakeInstaller.new(
      target_path: "/tmp/hive-daemon.service",
      last_backup_path: "/tmp/hive-daemon.service.bak",
      last_restart_invoked: true,
      envelope_platform: "linux-systemd-user",
      messages: []
    )

    out, _err = capture_io do
      command.send(:emit_install_success_summary, installer, fake_outcome(:written))
      command.send(:emit_install_success_summary, installer,
                   fake_outcome(:upgraded, backup_path: "/tmp/hive-daemon.service.bak", restarted: true))
      command.send(:emit_install_success_summary, installer, fake_outcome(:unchanged))
      command.send(:emit_install_success_summary, installer, fake_outcome(:unsupported))
    end

    assert_includes out, "installed unit"
    assert_includes out, "upgraded unit"
    assert_includes out, "backup: /tmp/hive-daemon.service.bak"
    assert_includes out, "unit already up to date"
  end

  def test_emit_install_outcome_json_drifted_raises_with_error_envelope
    command = daemon("install", json: true)
    installer = FakeInstaller.new(
      target_path: "/tmp/hive-daemon.service",
      last_backup_path: nil,
      last_restart_invoked: false,
      envelope_platform: "linux-systemd-user",
      messages: [ "changed locally" ]
    )

    out, _err = capture_io do
      assert_raises(Hive::DaemonInstallDriftError) do
        command.send(:emit_install_outcome, installer, fake_outcome(:drifted))
      end
    end

    doc = JSON.parse(out)
    assert_equal false, doc.fetch("ok")
    assert_equal "drifted", doc.fetch("outcome")
    assert_equal Hive::ExitCodes::USAGE, doc.fetch("exit_code")
  end


  def test_install_daemon_non_json_warns_messages_and_emits_success_summary
    require "hive/commands/daemon/service_installer"

    command = daemon("install")
    installer = FakeInstaller.new(
      target_path: "/tmp/hive-daemon.service",
      last_backup_path: nil,
      last_restart_invoked: false,
      envelope_platform: "linux-systemd-user",
      messages: [ "installed by fake" ]
    )
    installer.define_singleton_method(:install!) { |autostart:, force:| Hive::Commands::ServiceInstaller::Outcome.new(:written) }

    with_replaced_singleton_method(Hive::Commands::Daemon::ServiceInstaller, :new, ->(**_kwargs) { installer }) do
      out, err = capture_io { command.call }
      assert_includes err, "hive: installed by fake"
      assert_includes out, "installed unit at /tmp/hive-daemon.service"
    end
  end

  def test_install_daemon_uses_invoked_wrapper_path_for_service_unit
    require "hive/commands/daemon/service_installer"

    with_tmp_dir do |dir|
      wrapper = File.join(dir, "bin", "hive")
      FileUtils.mkdir_p(File.dirname(wrapper))
      File.write(wrapper, "#!/bin/sh\n")
      FileUtils.chmod(0o755, wrapper)
      shim = File.join(dir, "gems", "shims", "hive")
      captured = nil
      command = daemon("install", json: true)
      installer = FakeInstaller.new(
        target_path: "/tmp/hive-daemon.service",
        last_backup_path: nil,
        last_restart_invoked: false,
        envelope_platform: "linux-systemd-user",
        messages: []
      )
      installer.define_singleton_method(:install!) { |autostart:, force:| Hive::Commands::ServiceInstaller::Outcome.new(:written) }

      previous_program = $PROGRAM_NAME
      with_env("HIVE_INVOKED_BIN" => wrapper) do
        $PROGRAM_NAME = shim
        with_replaced_singleton_method(Hive::Commands::Daemon::ServiceInstaller, :new, lambda { |**kwargs|
          captured = kwargs
          installer
        }) do
          capture_io { command.call }
        end
      ensure
        $PROGRAM_NAME = previous_program
      end

      assert_equal wrapper, captured.fetch(:binary_path)
    end
  end

  def test_install_daemon_json_wraps_filesystem_errors
    require "hive/commands/daemon/service_installer"

    command = daemon("install", json: true)
    installer = FakeInstaller.new(
      target_path: "/tmp/hive-daemon.service",
      last_backup_path: nil,
      last_restart_invoked: false,
      envelope_platform: "linux-systemd-user",
      messages: [ "before write" ]
    )
    installer.define_singleton_method(:install!) do |autostart:, force:|
      raise Errno::EACCES, "denied"
    end

    out, _err = capture_io do
      assert_raises(Hive::DaemonInstallFailed) do
        with_replaced_singleton_method(Hive::Commands::Daemon::ServiceInstaller, :new, ->(**_kwargs) { installer }) do
          command.call
        end
      end
    end

    doc = JSON.parse(out)
    assert_equal false, doc.fetch("ok")
    assert_equal "failed", doc.fetch("outcome")
    assert_equal "DaemonInstallFailed", doc.fetch("error_class")
    assert_match(/Errno::EACCES/, doc.fetch("message"))
    assert_equal [ "before write" ], doc.fetch("messages")
  end

  def test_install_daemon_reraises_hive_errors_from_installer_without_exception_envelope
    require "hive/commands/daemon/service_installer"

    command = daemon("install", json: true)
    installer = FakeInstaller.new(
      target_path: "/tmp/hive-daemon.service",
      last_backup_path: nil,
      last_restart_invoked: false,
      envelope_platform: "linux-systemd-user",
      messages: []
    )
    installer.define_singleton_method(:install!) do |autostart:, force:|
      raise Hive::DaemonInstallFailed, "already wrapped"
    end

    out, _err = capture_io do
      assert_raises(Hive::DaemonInstallFailed) do
        with_replaced_singleton_method(Hive::Commands::Daemon::ServiceInstaller, :new, ->(**_kwargs) { installer }) do
          command.call
        end
      end
    end

    assert_equal "", out
  end

  def test_install_exception_envelope_helpers_have_safe_fallbacks
    command = daemon("install", json: true)
    broken = Object.new
    broken.define_singleton_method(:envelope_platform) { raise "platform unavailable" }
    broken.define_singleton_method(:target_path) { raise "target unavailable" }
    broken.define_singleton_method(:messages) { raise "messages unavailable" }

    assert_equal "unsupported", command.send(:safe_install_platform, broken)
    assert_nil command.send(:safe_install_target_path, broken)
    assert_equal [], command.send(:safe_install_messages, broken)
  end

  def test_emit_install_outcome_json_success_mappings
    command = daemon("install", json: true)
    installer = FakeInstaller.new(
      target_path: "/tmp/hive-daemon.service",
      last_backup_path: "/tmp/hive-daemon.service.bak",
      last_restart_invoked: true,
      envelope_platform: "linux-systemd-user",
      messages: []
    )

    expectations = {
      written: "written",
      upgraded: "upgraded",
      unchanged: "unchanged",
      unsupported: "unsupported",
      autostart_unavailable: "unsupported"
    }
    expectations.each do |result, outcome|
      out, _err = capture_io { command.send(:emit_install_outcome, installer, fake_outcome(result)) }
      doc = JSON.parse(out)
      assert_equal outcome, doc.fetch("outcome")
      assert_equal true, doc.fetch("ok"), "#{result} must be a success envelope"
    end
  end

  def test_emit_install_outcome_autostart_unavailable_preserves_target_path
    command = daemon("install", json: true)
    installer = FakeInstaller.new(
      target_path: "/home/u/.config/systemd/user/hive-daemon.service",
      last_backup_path: nil,
      last_restart_invoked: false,
      envelope_platform: "linux",
      messages: [ "systemd not detected; daemon unit was written but autostart was not enabled." ]
    )

    out, _err = capture_io { command.send(:emit_install_outcome, installer, fake_outcome(:autostart_unavailable)) }
    doc = JSON.parse(out)
    assert_equal "unsupported", doc.fetch("outcome")
    assert_equal true, doc.fetch("ok")
    assert_equal "/home/u/.config/systemd/user/hive-daemon.service", doc.fetch("target_path"),
                 "a written-but-not-enabled unit must still report where it lives"
  end

  def test_emit_install_success_summary_reports_autostart_unavailable_non_json
    command = daemon("install")
    installer = FakeInstaller.new(
      target_path: "/home/u/.config/systemd/user/hive-daemon.service",
      last_backup_path: nil,
      last_restart_invoked: false,
      envelope_platform: "linux",
      messages: []
    )

    out, _err = capture_io { command.send(:emit_install_success_summary, installer, fake_outcome(:autostart_unavailable)) }
    assert_includes out,
                    "hive daemon: unit written at /home/u/.config/systemd/user/hive-daemon.service; " \
                    "autostart not enabled on this host"
  end

  def test_emit_install_outcome_json_failed_raises_with_error_envelope
    command = daemon("install", json: true)
    installer = FakeInstaller.new(
      target_path: "/tmp/hive-daemon.service",
      last_backup_path: nil,
      last_restart_invoked: false,
      envelope_platform: "linux-systemd-user",
      messages: [ "systemctl failed" ]
    )

    out, _err = capture_io do
      assert_raises(Hive::DaemonInstallFailed) do
        command.send(:emit_install_outcome, installer, fake_outcome(:failed))
      end
    end

    doc = JSON.parse(out)
    assert_equal false, doc.fetch("ok")
    assert_equal "failed", doc.fetch("outcome")
    assert_match(/reported a failure/, doc.fetch("message"))
  end


  def test_enroll_next_action_reports_reload_only_when_values_changed
    command = daemon("enable")

    reload_action = command.send(:enroll_next_action, [ { "previous" => false } ], true)
    assert_equal "reload", reload_action.fetch("kind")
    assert_equal false, reload_action.fetch("required")

    no_op = command.send(:enroll_next_action, [ { "previous" => true } ], true)
    assert_equal({ "kind" => "no_op", "reason" => "no projects changed" }, no_op)
  end

  def test_write_daemon_block_rejects_missing_and_non_mapping_config
    command = daemon("enable")
    missing = File.join(@home, "missing", "config.yml")

    error = nil
    capture_io do
      error = assert_raises(Hive::Commands::Daemon::UsageError) do
        command.send(:write_daemon_block, missing, true)
      end
    end
    assert_equal Hive::Schemas::EnrollErrorKind::NOT_INITIALISED, error.error_kind

    cfg = File.join(@home, "config.yml")
    File.write(cfg, "daemon: nope\n")
    assert_raises(Hive::ConfigError) { command.send(:write_daemon_block, cfg, true) }
  end

  def test_upsert_daemon_enabled_preserves_comments_and_inserts_missing_keys
    command = daemon("enable")

    replaced = command.send(:upsert_daemon_enabled, "daemon:\n  enabled: false # keep\n  poll: 30\n", true)
    assert_equal "daemon:\n  enabled: true # keep\n  poll: 30\n", replaced

    inserted = command.send(:upsert_daemon_enabled, "daemon:\n  poll: 30\n", false)
    assert_equal "daemon:\n  enabled: false\n  poll: 30\n", inserted

    appended = command.send(:upsert_daemon_enabled, "default_branch: main\n", true)
    assert_equal "default_branch: main\n\ndaemon:\n  enabled: true\n", appended
  end


  def test_error_kind_defaults_unknown_errors_to_internal
    command = daemon("enable")

    assert_equal Hive::Schemas::EnrollErrorKind::INTERNAL,
                 command.send(:error_kind_for, RuntimeError.new("boom"))
  end

  def test_atomic_rewrite_cleans_temp_file_when_rename_fails
    command = daemon("enable")
    cfg = File.join(@home, "config.yml")
    File.write(cfg, "daemon:\n  enabled: false\n")
    tmp = "#{cfg}.tmp.#{Process.pid}"

    with_replaced_singleton_method(File, :rename, ->(_from, _to) { raise Errno::EXDEV, "cross-device" }) do
      assert_raises(Hive::ConfigError) { command.send(:atomic_rewrite_with_lock, cfg, true) }
    end

    refute File.exist?(tmp), "failed atomic rewrite must delete its temp file"
  end

  def test_upsert_daemon_enabled_inserts_before_next_top_level_key
    command = daemon("enable")
    text = "daemon:\n  poll: 30\ndefault_branch: main\n"

    assert_equal "daemon:\n  enabled: true\n  poll: 30\ndefault_branch: main\n",
                 command.send(:upsert_daemon_enabled, text, true)
  end

  def test_read_live_pid_returns_verified_live_pid
    command = daemon("status")
    write_pid_payload(pid: 2468)
    command.define_singleton_method(:pid_alive?) { |_pid| true }
    command.define_singleton_method(:pid_owned_by_us?) { |_payload, _pid| true }

    assert_equal 2468, command.send(:read_live_pid)
  end

  def test_pid_alive_treats_eperm_as_alive
    command = daemon("status")

    with_replaced_singleton_method(Process, :kill, ->(_signal, _pid) { raise Errno::EPERM }) do
      assert_equal true, command.send(:pid_alive?, 1234)
    end
  end

  def test_pid_owned_by_us_accepts_verified_and_legacy_only
    command = daemon("status")
    outcomes = [ :verified, :legacy, :reused ]
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| outcomes.shift }

    assert_equal true, command.send(:pid_owned_by_us?, {}, 1)
    assert_equal true, command.send(:pid_owned_by_us?, {}, 1)
    assert_equal false, command.send(:pid_owned_by_us?, {}, 1)
  end

  def test_warn_unsupported_json_flag_mentions_subcommand
    command = daemon("tail", json: true)

    _out, err = capture_io { command.send(:warn_unsupported_json_flag) }

    assert_match(/--json is not supported on `tail`/, err)
  end


  def test_pid_helpers_cover_legacy_reused_unverified_and_payload_shapes
    command = daemon("status")
    assert_equal :unverified, command.send(:pid_ownership, nil, 1)
    assert_equal :legacy, command.send(:pid_ownership, { "_legacy" => true }, 1)

    with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(_pid) { "live" }) do
      assert_equal :verified, command.send(:pid_ownership, { "process_start_time" => "live" }, 1)
      assert_equal :reused, command.send(:pid_ownership, { "process_start_time" => "old" }, 1)
    end

    File.write(command.pid_file, "123\n")
    assert_equal({ "pid" => 123, "process_start_time" => nil, "_legacy" => true }, command.send(:read_pid_file_payload))

    File.write(command.pid_file, "not yaml")
    assert_nil command.send(:read_pid_file_payload)

    payload = command.send(:pid_file_payload, 456, "supplied")
    assert_equal 456, payload.fetch("pid")
    assert_equal "supplied", payload.fetch("process_start_time")
  end

  def test_read_live_pid_requires_alive_pid_owned_by_this_daemon
    command = daemon("status")
    write_pid_payload(pid: 1234)
    command.define_singleton_method(:pid_alive?) { |_pid| true }
    command.define_singleton_method(:pid_owned_by_us?) { |_payload, _pid| false }

    assert_nil command.send(:read_live_pid)
  end

  def test_send_signal_safely_ignores_esrch_and_warns_on_eperm
    command = daemon("stop")

    with_replaced_singleton_method(Process, :kill, ->(_signal, _pid) { raise Errno::ESRCH }) do
      capture_io { command.send(:send_signal_safely, 123, :TERM) }
    end

    _out, err = with_replaced_singleton_method(Process, :kill, ->(_signal, _pid) { raise Errno::EPERM }) do
      capture_io { command.send(:send_signal_safely, 123, :TERM) }
    end
    assert_match(/insufficient permissions/, err)
  end

  def test_once_emits_dispatch_report
    entry = { "name" => "hive", "path" => "/repo", "hive_state_path" => "/state" }
    result = Hive::OneShot::Result.ok(
      component: :dispatch, project: "hive", started_at: Time.utc(2026, 9, 25),
      finished_at: Time.utc(2026, 9, 25), ran: [], items: [], safe_to_stop: true
    )
    adapter = Object.new
    adapter.define_singleton_method(:call) { result }
    command = Hive::Commands::Daemon.new(
      nil, "hive", once: true, hive_home: @home,
      one_shot_factory: ->(actual) { assert_equal entry, actual; adapter }
    )

    out = with_replaced_singleton_method(Hive::Config, :find_project, ->(_) { entry }) do
      capture_io { assert_same result, command.call }.first
    end

    assert_equal "hive-one-shot", JSON.parse(out).fetch("schema")
  end

  def test_once_requires_a_project
    command = Hive::Commands::Daemon.new(nil, nil, once: true, hive_home: @home)

    assert_raises(Hive::InvalidTaskPath) { command.call }
  end

  def test_clear_hold_removes_only_the_selected_persisted_state
    state_root = File.join(@home, "project", ".hive-state")
    entry = { "name" => "proj", "path" => File.dirname(state_root),
              "hive_state_path" => state_root }
    state = Hive::OneShot::ScheduleState.new(state_root: state_root)
    state.update("dispatch") do
      {
        "cooldowns" => [ { "slug" => "cool", "next_check_at" => Time.now.utc.iso8601(6) } ],
        "transient_failures" => { "retry" => 2 },
        "quarantined" => %w[bad other],
        "dropped" => true
      }
    end

    with_replaced_singleton_method(Hive::Config, :find_project, ->(_name) { entry }) do
      out, = capture_io do
        Hive::Commands::Daemon.new(
          "clear-hold", "proj", queue_args: %w[proj bad], hive_home: @home
        ).call
      end
      assert_includes out, "cleared quarantine for bad"
      after_slug = state.read("dispatch")
      assert_equal [ "other" ], after_slug.fetch("quarantined")
      assert_equal true, after_slug.fetch("dropped")
      assert_equal({ "retry" => 2 }, after_slug.fetch("transient_failures"))
      assert_equal [ "cool" ], after_slug.fetch("cooldowns").map { |row| row.fetch("slug") }

      out, = capture_io do
        Hive::Commands::Daemon.new(
          "clear-hold", "proj", hive_home: @home
        ).call
      end
      assert_includes out, "cleared dropped-project hold"
      after_project = state.read("dispatch")
      assert_equal false, after_project.fetch("dropped")
      assert_equal [ "other" ], after_project.fetch("quarantined")
    end
  end

  def test_clear_hold_refuses_while_a_daemon_pid_file_remains
    state_root = File.join(@home, "project", ".hive-state")
    entry = { "name" => "proj", "path" => File.dirname(state_root),
              "hive_state_path" => state_root }
    state = Hive::OneShot::ScheduleState.new(state_root: state_root)
    state.update("dispatch") do
      {
        "cooldowns" => [], "transient_failures" => {},
        "quarantined" => [ "bad" ], "dropped" => false
      }
    end
    File.write(File.join(@home, ".daemon.pid"), "stale")
    command = Hive::Commands::Daemon.new(
      "clear-hold", "proj", queue_args: %w[proj bad], hive_home: @home
    )

    error = with_replaced_singleton_method(Hive::Config, :find_project, ->(_name) { entry }) do
      assert_raises(Hive::ConcurrentRunError) { command.call }
    end
    assert_match(/stop the daemon/, error.message)
    assert_equal [ "bad" ], state.read("dispatch").fetch("quarantined")
  end

  def test_clear_hold_refuses_while_a_one_shot_owns_the_project
    state_root = File.join(@home, "project", ".hive-state")
    entry = { "name" => "proj", "path" => File.dirname(state_root),
              "hive_state_path" => state_root }
    guard = Hive::OneShot::ProjectGuard.new(
      state_root: state_root, project: "proj", kind: :one_shot
    ).acquire!
    command = Hive::Commands::Daemon.new(
      "clear-hold", "proj", queue_args: %w[proj bad], hive_home: @home
    )

    error = with_replaced_singleton_method(Hive::Config, :find_project, ->(_name) { entry }) do
      assert_raises(Hive::OneShot::ProjectGuard::OwnershipError) { command.call }
    end
    assert_equal "one_shot_busy", error.code
  ensure
    guard&.release!
  end
end
