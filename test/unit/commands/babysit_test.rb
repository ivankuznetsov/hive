require "test_helper"
require "hive/commands/babysit"
require "hive/commands/babysit/service_installer"
require "hive/invoked_binary"
require "hive/one_shot/result"

class HiveCommandsBabysitTest < Minitest::Test
  include HiveTestHelper

  FakeDispatcher = Struct.new(:calls) do
    def run_forever
      calls << :run_forever
    end
  end

  def babysit(subcommand = nil, **kwargs)
    Hive::Commands::Babysit.new(subcommand, **{ hive_home: @home }.merge(kwargs))
  end

  def setup
    @home = Dir.mktmpdir("hive-babysit-command")
  end

  def teardown
    FileUtils.rm_rf(@home) if @home
  end

  def daemon_config
    {
      "log_max_bytes" => 1024,
      "log_max_files" => 2
    }
  end

  def write_pid_payload(pid: 4242, process_start_time: "start-time")
    FileUtils.mkdir_p(@home)
    File.write(
      File.join(@home, ".babysitter.pid"),
      {
        "pid" => pid,
        "process_start_time" => process_start_time,
        "started_at" => Time.now.utc.iso8601
      }.to_yaml
    )
  end

  def test_start_writes_pid_runs_dispatcher_and_cleans_pid
    activate_test_control_plane(@home)
    command = babysit("start", dry_run: true)
    dispatcher = FakeDispatcher.new([])
    captured = nil
    config = daemon_config

    with_replaced_singleton_method(Hive::Lock, :process_start_time, ->(pid) { "start-#{pid}" }) do
      with_replaced_singleton_method(Hive::Config, :load_global_daemon, -> { config }) do
        with_replaced_singleton_method(Hive::Babysitter::Dispatcher, :new, lambda { |**kwargs|
          captured = kwargs
          dispatcher
        }) do
          command.call
        end
      end
    end

    assert_equal [ :run_forever ], dispatcher.calls
    assert_equal true, captured.fetch(:dry_run)
    assert captured.fetch(:persistent_admission).call
    refute File.exist?(command.pid_file)
  end

  def test_once_default_adapter_honors_persistent_installation_admission
    activate_test_control_plane(@home)
    entry = { "name" => "proj", "path" => "/tmp/proj", "hive_state_path" => "/tmp/proj/.hive-state" }
    adapter = babysit(nil, once: true).send(:one_shot_adapter, entry)
    probe = adapter.instance_variable_get(:@admission_open)

    assert probe.call
    Hive::RuntimeControlPlane::LifecycleRepository.new(
      database: Hive::RuntimeControlPlane::Database.new(
        path: Hive::Paths.runtime_control_plane_path(@home)
      ).open!
    ).begin_quiesce!(deadline_monotonic: 700, boot_id: "boot", shutdown_grace_sec: 120)
    refute probe.call
  end

  def test_start_refuses_when_pid_file_points_to_live_babysitter
    command = babysit("start")
    command.define_singleton_method(:read_live_pid) { 2222 }

    err = assert_raises(Hive::ConcurrentRunError) { command.call }
    assert_match(/already running/, err.message)
    assert_equal 2222, err.holder.fetch(:pid)
  end

  def test_status_not_running_exits_error_after_message
    command = babysit("status")

    out, _err = capture_io do
      assert_raises(Hive::Error) { command.call }
    end

    assert_includes out, "not running"
  end

  def test_status_reports_verified_running_babysitter
    command = babysit("status")
    write_pid_payload(pid: 1234)
    File.utime(Time.now - 5, Time.now - 5, command.pid_file)
    command.define_singleton_method(:pid_alive?) { |pid| pid == 1234 }
    command.define_singleton_method(:pid_owned_by_us?) { |_payload, pid| pid == 1234 }

    out, _err = capture_io { command.call }
    assert_match(/running \(pid 1234, uptime \d+s\)/, out)
  end

  def test_install_enables_managed_service_and_honors_force
    install_args = nil
    outcome = Struct.new(:kind, :backup_path, :success?, :drifted?, :failed?).new(
      :upgraded, "/tmp/unit.bak", true, false, false
    )
    installer = Object.new
    installer.define_singleton_method(:install!) do |**kwargs|
      install_args = kwargs
      outcome
    end
    installer.define_singleton_method(:messages) { [ "service restarted" ] }
    installer.define_singleton_method(:target_path) { "/tmp/hive-babysitter.service" }
    installer.define_singleton_method(:service_lifecycle_state) do
      { "service_manager_available" => true, "service_running" => true }
    end

    output, error = capture_io do
      with_replaced_singleton_method(Hive::InvokedBinary, :path, -> { "/usr/bin/hive" }) do
        with_replaced_singleton_method(
          Hive::Commands::Babysit::ServiceInstaller,
          :new,
          ->(**_kwargs) { installer }
        ) do
          babysit("install", force: true).call
        end
      end
    end

    assert_equal({ autostart: true, force: true }, install_args)
    assert_includes output, "upgraded unit at /tmp/hive-babysitter.service"
    assert_includes error, "service restarted"
  end

  def test_install_passes_the_legacy_process_home_to_the_service_owner
    events = []
    installer = Object.new
    installer.define_singleton_method(:install!) do |**_kwargs|
      events << :install
      Struct.new(:kind, :backup_path, :success?, :drifted?, :failed?).new(
        :written, nil, true, false, false
      )
    end
    installer.define_singleton_method(:messages) { [] }
    installer.define_singleton_method(:target_path) { "/tmp/hive-babysitter.service" }
    installer_args = nil
    command = babysit("install")

    with_replaced_singleton_method(Hive::InvokedBinary, :path, -> { "/usr/bin/hive" }) do
      with_replaced_singleton_method(Hive::Commands::Babysit::ServiceInstaller, :new, lambda { |**kwargs|
        installer_args = kwargs
        installer
      }) do
        capture_io { command.call }
      end
    end

    assert_equal @home, installer_args.fetch(:hive_home)
    assert_equal "/usr/bin/hive", installer_args.fetch(:binary_path)
    assert_equal [ :install ], events
  end

  def test_legacy_takeover_reuses_the_babysitter_stop_policy
    FileUtils.mkdir_p(@home)
    File.write(File.join(@home, ".babysitter.pid"), "pid")
    takeover = Hive::Commands::Babysit::ServiceInstaller::LegacyTakeover.new(hive_home: @home)
    stop_args = nil
    home = @home
    stopper = Object.new
    stopper.define_singleton_method(:call) do
      FileUtils.rm_f(File.join(home, ".babysitter.pid"))
    end

    with_replaced_singleton_method(Hive::Commands::Babysit, :new, lambda { |subcommand, **kwargs|
      stop_args = [ subcommand, kwargs ]
      stopper
    }) do
      assert takeover.pending?
      assert takeover.stop!
    end

    assert_equal "stop", stop_args.first
    assert_equal @home, stop_args.last.fetch(:hive_home)
    assert_equal true, stop_args.last.fetch(:quiet)
    refute takeover.pending?
  end

  def test_status_recommends_restart_when_runtime_predates_source
    command = babysit("status")
    write_pid_payload(pid: 1234)
    command.define_singleton_method(:pid_alive?) { |pid| pid == 1234 }
    command.define_singleton_method(:pid_owned_by_us?) { |_payload, pid| pid == 1234 }
    command.define_singleton_method(:current_source_mtime) { Time.now + 60 }

    out, _err = capture_io { command.call }
    assert_includes out, "restart recommended"
    assert_includes out, "hive babysit restart --detach"
  end

  def test_once_unknown_project_is_usage_error
    with_tmp_global_config do
      err = assert_raises(Hive::InvalidTaskPath) do
        Hive::Commands::Babysit.new(nil, "missing", once: true, hive_home: @home).call
      end
      assert_match(/unknown project/, err.message)
    end
  end

  def test_once_registered_project_emits_one_shot_report
    with_tmp_global_config do |home|
      with_tmp_dir do |project|
        data = YAML.safe_load(File.read(File.join(home, "config.yml")))
        data["registered_projects"] = [ {
          "name" => "proj", "path" => project,
          "repository_identity" => "github.com/acme/proj"
        } ]
        File.write(File.join(home, "config.yml"), data.to_yaml)

        report = Hive::OneShot::Result.ok(
          component: :babysitter, project: "proj", started_at: Time.now,
          finished_at: Time.now, ran: [], items: [], safe_to_stop: true
        )
        selected = nil
        adapter = Struct.new(:report) { def call = report }.new(report)
        out, = capture_io do
          result = Hive::Commands::Babysit.new(
            nil, "proj", once: true, hive_home: @home,
            one_shot_factory: ->(entry) { selected = entry; adapter }
          ).call
          assert_same report, result
        end

        assert_equal "proj", selected.fetch("name")
        assert_equal report.to_h, JSON.parse(out)
      end
    end
  end

  def test_once_converts_adapter_construction_and_call_failures_to_one_document
    entry = { "name" => "proj", "path" => "/tmp/proj" }
    factories = [
      ->(_entry) { raise Errno::EACCES, "cannot construct adapter" },
      lambda do |_entry|
        Object.new.tap do |adapter|
          adapter.define_singleton_method(:call) { raise Errno::ENOENT, "cannot run adapter" }
        end
      end
    ]

    with_replaced_singleton_method(Hive::Config, :find_project, ->(_name) { entry }) do
      factories.each do |factory|
        out, = capture_io do
          result = Hive::Commands::Babysit.new(
            nil, "proj", once: true, one_shot_factory: factory
          ).call
          assert_equal Hive::ExitCodes::TEMPFAIL, result.exit_code
        end
        lines = out.lines.reject { |line| line.strip.empty? }
        assert_equal 1, lines.length
        document = JSON.parse(lines.fetch(0))
        assert_equal "hive-one-shot", document.fetch("schema")
        assert_equal "babysitter", document.fetch("component")
        assert_equal "proj", document.fetch("project")
        assert_equal "error", document.fetch("status")
        assert_equal "observation_failed", document.dig("error", "code")
      end
    end
  end

  def test_once_all_retains_malformed_registry_rows_as_project_errors
    entries = [
      nil,
      { "name" => "broken", "path" => 42 },
      { "path" => "/tmp/missing-name" }
    ]
    factory_called = false
    requested_preservation = nil
    loader = lambda do |preserve_invalid:|
      requested_preservation = preserve_invalid
      entries
    end

    with_replaced_singleton_method(Hive::Config, :registered_project_entries, loader) do
      out, = capture_io do
        result = Hive::Commands::Babysit.new(
          nil, nil, once: true, all: true,
          one_shot_factory: ->(_entry) { factory_called = true }
        ).call
        assert_equal Hive::ExitCodes::TEMPFAIL, result.exit_code
      end
      document = JSON.parse(out)
      assert_equal true, requested_preservation
      refute factory_called
      assert_equal "partial_failure", document.dig("error", "code")
      assert_equal [ "invalid-registry-entry-1", "broken", "invalid-registry-entry-3" ],
                   document.fetch("projects").map { |row| row.fetch("project") }
      assert document.fetch("projects").all? { |row| row.dig("error", "code") == "config" }
      refute document.fetch("safe_to_stop")
      refute document.fetch("host_stop_allowed")
    end
  end

  def test_once_all_retains_routine_refusal_and_vetoes_host_stop
    with_tmp_global_config do
      entries = %w[one two].map { |name| { "name" => name, "path" => "/tmp/#{name}" } }
      now = Time.now
      reports = {
        "one" => Hive::OneShot::Result.ok(
          component: :babysitter, project: "one", started_at: now,
          finished_at: now, ran: [], items: [], safe_to_stop: true
        ),
        "two" => Hive::OneShot::Result.refused(
          component: :babysitter, project: "two", started_at: now,
          finished_at: now, code: "daemon_owned", message: "owned",
          owner: { "kind" => "daemon", "pid" => 42, "process_identity" => "boot:42" }
        )
      }
      factory = ->(entry) { Struct.new(:report) { def call = report }.new(reports.fetch(entry["name"])) }

      loader = ->(preserve_invalid:) { preserve_invalid ? entries : [] }
      with_replaced_singleton_method(Hive::Config, :registered_project_entries, loader) do
        out, = capture_io do
          result = Hive::Commands::Babysit.new(
            nil, nil, once: true, all: true, one_shot_factory: factory
          ).call
          assert_equal Hive::ExitCodes::SUCCESS, result.exit_code
        end
        payload = JSON.parse(out)
        assert_equal "ok", payload.fetch("status")
        refute payload.fetch("safe_to_stop")
        refute payload.fetch("host_stop_allowed")
        assert_equal [ "two" ], payload.fetch("owning_projects").map { |row| row["project"] }
      end
    end
  end

  def test_reload_success_sends_hup
    command = babysit("reload")
    write_pid_payload(pid: 1234)
    signals = []
    command.define_singleton_method(:pid_alive?) { |_pid| true }
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| :verified }
    command.define_singleton_method(:send_signal_safely) { |pid, signal| signals << [ pid, signal ] }

    out, _err = capture_io { command.call }
    assert_equal [ [ 1234, :HUP ] ], signals
    assert_includes out, "reload requested"
  end

  def test_reload_warns_when_runtime_predates_source
    command = babysit("reload")
    write_pid_payload(pid: 1234)
    command.define_singleton_method(:pid_alive?) { |_pid| true }
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| :verified }
    command.define_singleton_method(:send_signal_safely) { |_pid, _signal| nil }
    command.define_singleton_method(:current_source_mtime) { Time.now + 60 }

    _out, err = capture_io { command.call }
    assert_includes err, "reload will not update Ruby code"
    assert_includes err, "hive babysit restart --detach"
  end

  def test_restart_stops_existing_process_then_starts
    command = babysit("restart")
    calls = []
    home = @home
    command.define_singleton_method(:pid_file) { File.join(home, ".babysitter.pid") }
    File.write(command.pid_file, { "pid" => 1234 }.to_yaml)
    command.define_singleton_method(:stop_daemon) { calls << :stop }
    command.define_singleton_method(:start_daemon) { calls << :start }

    command.call
    assert_equal %i[stop start], calls
  end

  def test_detached_restart_reexecs_canonical_start_command
    command = babysit("restart", detach: true, dry_run: true)
    calls = []
    home = @home
    command.define_singleton_method(:pid_file) { File.join(home, ".babysitter.pid") }
    File.write(command.pid_file, { "pid" => 1234 }.to_yaml)
    command.define_singleton_method(:stop_daemon) { calls << :stop }
    command.define_singleton_method(:start_daemon) { calls << :start }

    exec_args = nil
    with_replaced_singleton_method(Hive::InvokedBinary, :path, -> { "/tmp/hive-wrapper/bin/hive" }) do
      with_replaced_singleton_method(Kernel, :exec, lambda { |*args| exec_args = args; throw :exec_called }) do
        assert_raises(UncaughtThrowError) { command.call }
      end
    end

    assert_equal [ :stop ], calls
    assert_equal [ "/tmp/hive-wrapper/bin/hive", "babysit", "start", "--detach", "--context", "local", "--dry-run" ], exec_args
  end

  def test_detached_restart_without_dry_run_omits_dry_run_flag
    command = babysit("restart", detach: true)
    home = @home
    command.define_singleton_method(:pid_file) { File.join(home, ".babysitter.pid") }
    File.write(command.pid_file, { "pid" => 1234 }.to_yaml)
    command.define_singleton_method(:stop_daemon) { true }

    exec_args = nil
    with_replaced_singleton_method(Hive::InvokedBinary, :path, -> { "/tmp/hive-wrapper/bin/hv" }) do
      with_replaced_singleton_method(Kernel, :exec, lambda { |*args| exec_args = args; throw :exec_called }) do
        assert_raises(UncaughtThrowError) { command.call }
      end
    end

    assert_equal [ "/tmp/hive-wrapper/bin/hv", "babysit", "start", "--detach", "--context", "local" ], exec_args
  end

  def test_detached_restart_surfaces_reexec_failure
    command = babysit("restart", detach: true)
    calls = []
    home = @home
    command.define_singleton_method(:pid_file) { File.join(home, ".babysitter.pid") }
    File.write(command.pid_file, { "pid" => 1234 }.to_yaml)
    command.define_singleton_method(:stop_daemon) { calls << :stop }

    with_replaced_singleton_method(Hive::InvokedBinary, :path, -> { "/tmp/hive-wrapper/bin/hive" }) do
      with_replaced_singleton_method(Kernel, :exec, ->(*_args) { raise Errno::ENOENT, "missing hive" }) do
        error = assert_raises(Hive::Error) { command.call }
        assert_includes error.message, "failed to re-exec detached start"
      end
    end
    assert_equal [ :stop ], calls
  end

  def test_detached_restart_errors_when_invoked_binary_cannot_be_resolved
    command = babysit("restart", detach: true)
    calls = []
    home = @home
    command.define_singleton_method(:pid_file) { File.join(home, ".babysitter.pid") }
    File.write(command.pid_file, { "pid" => 1234 }.to_yaml)
    command.define_singleton_method(:stop_daemon) { calls << :stop }

    with_replaced_singleton_method(Hive::InvokedBinary, :path, -> { nil }) do
      error = assert_raises(Hive::Error) { command.call }
      assert_includes error.message, "failed to resolve invoked hive binary"
    end
    assert_equal [ :stop ], calls
  end

  def test_restart_aborts_when_stop_leaves_existing_process_alive
    command = babysit("restart")
    calls = []
    home = @home
    command.define_singleton_method(:pid_file) { File.join(home, ".babysitter.pid") }
    File.write(command.pid_file, { "pid" => 1234 }.to_yaml)
    command.define_singleton_method(:stop_daemon) { calls << :stop; false }
    command.define_singleton_method(:start_daemon) { calls << :start }

    error = assert_raises(Hive::Error) { command.call }

    assert_equal [ :stop ], calls
    assert_includes error.message, "stop failed"
  end

  def test_stop_leaves_pid_file_when_kill_ownership_becomes_unverified
    command = babysit("stop")
    write_pid_payload(pid: 1234)
    signals = []
    command.define_singleton_method(:pid_alive?) { |_pid| true }
    command.define_singleton_method(:pid_ownership) do |_payload, _pid|
      signals.empty? ? :verified : :unverified
    end
    command.define_singleton_method(:send_signal_safely) { |_pid, signal| signals << signal }
    command.define_singleton_method(:sleep) { |_sec| nil }
    times = [ Time.at(0), Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) ]

    _out, err = capture_io do
      assert_raises(Hive::Error) do
        with_replaced_singleton_method(Time, :now, -> { times.shift || Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) }) do
          command.call
        end
      end
    end

    assert_equal [ :TERM ], signals
    assert File.exist?(command.pid_file)
    assert_includes err, "refusing KILL"
  end

  def test_stop_does_not_remove_replacement_pid_file_after_process_exits
    command = babysit("stop")
    write_pid_payload(pid: 1234, process_start_time: "old-start")
    replacement_payload = {
      "pid" => 9999,
      "process_start_time" => "new-start",
      "started_at" => Time.now.utc.iso8601
    }
    alive = true
    signals = []
    command.define_singleton_method(:pid_alive?) { |_pid| alive }
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| :owned }
    command.define_singleton_method(:send_signal_safely) do |_pid, signal|
      signals << signal
      alive = false
      File.write(command.pid_file, replacement_payload.to_yaml)
    end

    out, _err = capture_io { command.call }

    assert_equal [ :TERM ], signals
    assert_includes out, "stopped"
    assert_equal replacement_payload, YAML.safe_load(File.read(command.pid_file))
  end

  def test_stop_succeeds_when_process_exits_during_post_grace_ownership_check
    command = babysit("stop")
    write_pid_payload(pid: 1234)
    alive_checks = 0
    signals = []
    command.define_singleton_method(:pid_alive?) do |_pid|
      alive_checks += 1
      alive_checks < 4
    end
    command.define_singleton_method(:pid_ownership) do |_payload, _pid|
      signals.empty? ? :verified : :unverified
    end
    command.define_singleton_method(:send_signal_safely) { |_pid, signal| signals << signal }
    command.define_singleton_method(:sleep) { |_sec| nil }
    times = [ Time.at(0), Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) ]

    out, _err = capture_io do
      with_replaced_singleton_method(Time, :now, -> { times.shift || Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) }) do
        command.call
      end
    end

    assert_equal [ :TERM ], signals
    refute File.exist?(command.pid_file)
    assert_includes out, "stopped"
  end

  def test_stop_succeeds_when_process_exits_during_ownership_probe
    command = babysit("stop")
    write_pid_payload(pid: 1234)
    alive = true
    signals = []
    command.define_singleton_method(:pid_alive?) { |_pid| alive }
    command.define_singleton_method(:pid_ownership) do |_payload, _pid|
      alive = false if signals.any?
      alive ? :verified : :unverified
    end
    command.define_singleton_method(:send_signal_safely) { |_pid, signal| signals << signal }
    command.define_singleton_method(:sleep) { |_sec| nil }
    times = [ Time.at(0), Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) ]

    out, _err = capture_io do
      with_replaced_singleton_method(Time, :now, -> { times.shift || Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) }) do
        command.call
      end
    end

    assert_equal [ :TERM ], signals
    refute File.exist?(command.pid_file)
    assert_includes out, "stopped"
  end

  def test_stop_refuses_kill_when_ownership_changes_before_kill
    command = babysit("stop")
    write_pid_payload(pid: 1234)
    signals = []
    ownership_checks = 0
    command.define_singleton_method(:pid_alive?) { |_pid| true }
    command.define_singleton_method(:pid_ownership) do |_payload, _pid|
      ownership_checks += 1
      ownership_checks < 3 ? :verified : :reused
    end
    command.define_singleton_method(:send_signal_safely) { |_pid, signal| signals << signal }
    command.define_singleton_method(:sleep) { |_sec| nil }
    times = [ Time.at(0), Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) ]

    _out, err = capture_io do
      assert_raises(Hive::Error) do
        with_replaced_singleton_method(Time, :now, -> { times.shift || Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) }) do
          command.call
        end
      end
    end

    assert_equal [ :TERM ], signals
    assert File.exist?(command.pid_file)
    assert_includes err, "before KILL"
  end

  def test_stop_succeeds_when_process_exits_before_kill_reprobe
    command = babysit("stop")
    write_pid_payload(pid: 1234)
    alive_checks = 0
    signals = []
    command.define_singleton_method(:pid_alive?) do |_pid|
      alive_checks += 1
      alive_checks < 5
    end
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| :verified }
    command.define_singleton_method(:send_signal_safely) { |_pid, signal| signals << signal }
    command.define_singleton_method(:sleep) { |_sec| nil }
    times = [ Time.at(0), Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) ]

    out, _err = capture_io do
      with_replaced_singleton_method(Time, :now, -> { times.shift || Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) }) do
        command.call
      end
    end

    assert_equal [ :TERM ], signals
    refute File.exist?(command.pid_file)
    assert_includes out, "stopped"
  end

  def test_stop_succeeds_when_process_exits_during_pre_kill_ownership_probe
    command = babysit("stop")
    write_pid_payload(pid: 1234)
    alive = true
    ownership_checks = 0
    signals = []
    command.define_singleton_method(:pid_alive?) { |_pid| alive }
    command.define_singleton_method(:pid_ownership) do |_payload, _pid|
      ownership_checks += 1
      if ownership_checks >= 3
        alive = false
        :unverified
      else
        :verified
      end
    end
    command.define_singleton_method(:send_signal_safely) { |_pid, signal| signals << signal }
    command.define_singleton_method(:sleep) { |_sec| nil }
    times = [ Time.at(0), Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) ]

    out, _err = capture_io do
      with_replaced_singleton_method(Time, :now, -> { times.shift || Time.at(Hive::Commands::Babysit::STOP_GRACE_SEC + 1) }) do
        command.call
      end
    end

    assert_equal [ :TERM ], signals
    refute File.exist?(command.pid_file)
    assert_includes out, "stopped"
  end

  def test_stop_kill_grace_loop_sleeps_before_process_exits
    command = babysit("stop")
    write_pid_payload(pid: 1234)
    kill_sent = false
    kill_loop_checks = 0
    slept = false
    signals = []
    command.define_singleton_method(:pid_alive?) do |_pid|
      if kill_sent
        kill_loop_checks += 1
        kill_loop_checks < 2
      else
        true
      end
    end
    command.define_singleton_method(:pid_ownership) { |_payload, _pid| :verified }
    command.define_singleton_method(:send_signal_safely) do |_pid, signal|
      signals << signal
      kill_sent = true if signal == :KILL
    end
    command.define_singleton_method(:sleep) { |_sec| slept = true }
    after_grace = Hive::Commands::Babysit::STOP_GRACE_SEC + 1
    times = [ Time.at(0), Time.at(after_grace), Time.at(after_grace), Time.at(after_grace) ]

    out, _err = capture_io do
      with_replaced_singleton_method(Time, :now, -> { times.shift || Time.at(after_grace) }) do
        command.call
      end
    end

    assert_equal %i[TERM KILL], signals
    assert slept
    refute File.exist?(command.pid_file)
    assert_includes out, "stopped"
  end

  def test_stop_succeeds_when_process_exits_during_initial_ownership_probe
    command = babysit("stop")
    write_pid_payload(pid: 1234)
    alive = true
    signals = []
    command.define_singleton_method(:pid_alive?) { |_pid| alive }
    command.define_singleton_method(:pid_ownership) do |_payload, _pid|
      alive = false
      :unverified
    end
    command.define_singleton_method(:send_signal_safely) { |_pid, signal| signals << signal }

    _out, err = capture_io { command.call }

    assert_empty signals
    refute File.exist?(command.pid_file)
    assert_includes err, "exited before signaling"
  end

  def test_stop_succeeds_when_process_exits_during_initial_reuse_probe
    command = babysit("stop")
    write_pid_payload(pid: 1234)
    alive = true
    command.define_singleton_method(:pid_alive?) { |_pid| alive }
    command.define_singleton_method(:pid_ownership) do |_payload, _pid|
      alive = false
      :reused
    end

    _out, err = capture_io { command.call }

    refute File.exist?(command.pid_file)
    assert_includes err, "exited before signaling"
  end

  def test_guarded_pid_cleanup_returns_false_when_current_payload_is_unreadable
    command = babysit("stop")
    command.define_singleton_method(:read_pid_file_payload) { raise "unreadable" }

    refute command.send(:remove_pid_file_if_current, { "pid" => 1234 })
  end

  def test_pid_file_mutex_times_out_when_lock_cannot_be_acquired
    command = babysit("stop")
    fake_lock = Object.new
    fake_lock.define_singleton_method(:flock) do |mode|
      mode == File::LOCK_UN ? true : false
    end
    command.define_singleton_method(:sleep) { |_sec| nil }
    times = [ Time.at(0), Time.at(0), Time.at(Hive::Commands::Babysit::PID_LOCK_WAIT_SEC + 1) ]

    error = assert_raises(Hive::Error) do
      with_replaced_singleton_method(Time, :now, -> { times.shift || Time.at(Hive::Commands::Babysit::PID_LOCK_WAIT_SEC + 1) }) do
        command.send(:acquire_pid_file_mutex, fake_lock)
      end
    end

    assert_includes error.message, "timed out waiting"
  end

  def test_stale_runtime_ignores_malformed_started_at
    command = babysit("status")
    command.define_singleton_method(:current_source_mtime) { Time.now + 60 }

    refute command.send(:stale_runtime?, { "started_at" => "not-a-time" })
  end

  def test_current_source_mtime_returns_nil_when_source_scan_fails
    command = babysit("status")
    original_glob = Dir.method(:glob)
    Dir.define_singleton_method(:glob) { |_pattern| raise Errno::EACCES, "blocked" }

    assert_nil command.send(:current_source_mtime)
  ensure
    Dir.define_singleton_method(:glob, original_glob) if original_glob
  end

  def test_sweep_subcommand_validates_arguments_and_renders_text_and_json_output
    assert_raises(Hive::InvalidTaskPath) { babysit("sweep", all: true).call }
    assert_raises(Hive::InvalidTaskPath) { babysit("sweep", detach: true).call }
    assert_raises(Hive::InvalidTaskPath) { babysit("sweep").call }

    with_replaced_singleton_method(Hive::Config, :find_project, ->(_name) { nil }) do
      err = assert_raises(Hive::InvalidTaskPath) do
        Hive::Commands::Babysit.new("sweep", "missing", hive_home: @home).call
      end
      assert_match(/unknown project/, err.message)
    end

    with_tmp_dir do |project_dir|
      FileUtils.mkdir_p(File.join(project_dir, ".hive-state"))
      File.write(File.join(project_dir, ".hive-state", "config.yml"), { "babysitter" => { "enabled" => true } }.to_yaml)
      entry = { "name" => "demo", "path" => project_dir }

      sweep_result = {
        ran: true,
        skipped_reason: nil,
        dry_run: true,
        evaluated: 1,
        interrupted: false,
        counts: { "UNSAFE_DEP" => 1 },
        prs: [
          { number: 42, verdict: "UNSAFE_DEP", headline: "Needs maintainer review", detail: "release.yml", error: nil },
          { number: 43, verdict: nil, headline: nil, detail: nil, error: "rate limit" }
        ],
        error: nil
      }
      captured = nil

      with_replaced_singleton_method(Hive::Config, :find_project, ->(_name) { entry }) do
        with_replaced_singleton_method(Hive::Babysitter::SweepPass, :run, lambda { |_proj, _cfg, **kwargs|
          captured = kwargs
          sweep_result
        }) do
          text_out, _err = capture_io do
            Hive::Commands::Babysit.new("sweep", "demo", dry_run: true, hive_home: @home).call
          end
          assert_includes text_out, "hive babysit sweep (demo, dry-run): evaluated 1 PR(s)"
          assert_includes text_out, "#42 [UNSAFE_DEP] Needs maintainer review"
          assert_includes text_out, "#43 [ERROR] rate limit"
          assert_equal true, captured.fetch(:dry_run)
          assert_equal true, captured.fetch(:force)

          json_out, _err = capture_io do
            Hive::Commands::Babysit.new("sweep", "demo", dry_run: false, json: true, hive_home: @home).call
          end
          payload = JSON.parse(json_out)
          assert_equal "demo", payload.fetch("project")
          assert_equal true, payload.fetch("dry_run")
          assert_equal 1, payload.fetch("evaluated")
          assert_equal 2, payload.fetch("prs").size
        end

        live_result = sweep_result.merge(dry_run: false, prs: [])
        with_replaced_singleton_method(Hive::Babysitter::SweepPass, :run, ->(*_a, **_k) { live_result }) do
          out, _err = capture_io { Hive::Commands::Babysit.new("sweep", "demo", hive_home: @home).call }
          assert_includes out, "(demo, live)"
        end

        err_result = sweep_result.merge(error: { code: "github_observation_failed", message: "gh failed" })
        with_replaced_singleton_method(Hive::Babysitter::SweepPass, :run, ->(*_a, **_k) { err_result }) do
          err = assert_raises(Hive::GhError) do
            Hive::Commands::Babysit.new("sweep", "demo", hive_home: @home).call
          end
          assert_equal "gh failed", err.message
        end
      end
    end
  end
end
