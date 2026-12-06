require "fileutils"
require "json"
require "time"
require "yaml"
require "hive/config"
require "hive/invoked_binary"
require "hive/one_shot/babysitter_adapter"
require "hive/one_shot/project_guard"
require "hive/paths"
require "hive/lock"
require "hive/pid_file"
require "hive/babysitter/dispatcher"
require "hive/babysitter/logger"
require "hive/babysitter/sweep_pass"
require "hive/commands/service_installer/result_presenter"
require "hive/runtime_control_plane/database"
require "hive/runtime_control_plane/lifecycle_repository"

module Hive
  module Commands
    class Babysit
      include Hive::PidFile
      include Hive::Commands::ServiceInstaller::ResultPresenter

      VALID_SUBCOMMANDS = %w[start stop restart status reload tail install sweep].freeze
      # Give an active PR repair tick time to drain; PrFixer may be inside
      # a synchronous agent spawn with child processes and temporary worktrees.
      STOP_GRACE_SEC = 600
      KILL_GRACE_SEC = 5
      PID_LOCK_WAIT_SEC = 10
      POLL_INTERVAL_SEC = 0.5

      def initialize(subcommand = nil, target = nil, detach: false, dry_run: false,
                     once: false, all: false, force: false,
                     hive_home: Hive::Paths.state_home, quiet: false, json: false,
                     one_shot_factory: nil)
        @subcommand = subcommand
        @target = target
        @detach = detach
        @dry_run = dry_run
        @once = once
        @all = all
        @force = force
        @json = json
        @one_shot_factory = one_shot_factory
        @hive_home = hive_home
        @quiet = quiet
      end

      def call
        return run_once if @once

        unless VALID_SUBCOMMANDS.include?(@subcommand)
          raise Hive::InvalidTaskPath,
                "hive babysit: unknown or missing subcommand #{@subcommand.inspect} " \
                "(expected: #{VALID_SUBCOMMANDS.join(', ')}, or --once PROJECT)"
        end

        case @subcommand
        when "start"  then start_daemon
        when "stop"    then stop_daemon_or_raise
        when "restart" then restart_daemon
        when "status"  then status_daemon
        when "reload"  then reload_daemon
        when "tail"    then tail_daemon
        when "install" then install_babysitter
        when "sweep"   then sweep_project
        end
      end

      def pid_file
        @pid_file ||= File.join(@hive_home, ".babysitter.pid")
      end

      def log_file
        @log_file ||= File.join(@hive_home, "logs", "babysitter.log")
      end

      private

      def install_babysitter
        require "hive/commands/babysit/service_installer"
        installer = Hive::Commands::Babysit::ServiceInstaller.new(
          binary_path: Hive::InvokedBinary.path,
          hive_home: @hive_home
        )
        perform_service_install(installer)
      end

      def sweep_project
        raise Hive::InvalidTaskPath, "hive babysit sweep: --all is not supported; pass PROJECT" if @all
        raise Hive::InvalidTaskPath, "hive babysit sweep: --detach is a service-only option" if @detach
        raise Hive::InvalidTaskPath, "hive babysit sweep: missing PROJECT" unless present?(@target)

        entry = Hive::Config.find_project(@target)
        unless entry
          raise Hive::InvalidTaskPath,
                "hive babysit sweep: unknown project #{@target.inspect} " \
                "(see `hive status` for the registered set)"
        end

        cfg = Hive::Config.load(entry.fetch("path"))
        state_root = entry["hive_state_path"].to_s
        state_root = File.join(entry.fetch("path"), ".hive-state") if state_root.empty?
        guard = Hive::OneShot::ProjectGuard.new(
          state_root: state_root,
          project: entry.fetch("name"),
          kind: :babysitter,
          lock_name: Hive::Babysitter::ProjectTick::EXECUTION_LOCK_NAME
        )
        summary = guard.synchronize do
          Hive::Babysitter::SweepPass.run(
            entry,
            cfg,
            dry_run: @dry_run,
            force: true
          )
        end

        raise Hive::GhError, summary.dig(:error, :message) if summary[:error]

        render_sweep_output(entry, summary)
        summary
      end

      def render_sweep_output(entry, summary)
        if @json
          payload = {
            "project" => entry.fetch("name"),
            "dry_run" => summary.fetch(:dry_run),
            "evaluated" => summary.fetch(:evaluated),
            "interrupted" => summary.fetch(:interrupted),
            "counts" => summary.fetch(:counts),
            "prs" => summary.fetch(:prs).map { |row| row.transform_keys(&:to_s) }
          }
          puts JSON.generate(payload)
          return
        end

        mode_label = summary[:dry_run] ? "dry-run" : "live"
        project_name = entry.fetch("name")
        puts "hive babysit sweep (#{project_name}, #{mode_label}): evaluated #{summary[:evaluated]} PR(s)"
        summary[:prs].each do |row|
          if row[:error]
            puts "  ##{row[:number]} [ERROR] #{row[:error]}"
          else
            puts "  ##{row[:number]} [#{row[:verdict]}] #{row[:headline]} \u2014 #{row[:detail]}"
          end
        end
      end

      def service_install_label = "babysit"
      def service_install_drift_error = Hive::BabysitterInstallDriftError
      def service_install_failure_error = Hive::BabysitterInstallFailed

      def start_daemon
        FileUtils.mkdir_p(@hive_home)
        FileUtils.mkdir_p(File.dirname(log_file))

        handle = nil
        with_pid_file_mutex do
          if (existing = read_live_pid)
            raise Hive::ConcurrentRunError.new(
              "hive babysitter already running (pid #{existing})",
              holder: { pid: existing },
              lock_path: pid_file
            )
          end
          # No live daemon owns the PID file, so clear any stale/dead remnant
          # and reserve the slot with an exclusive create. The sidecar mutex
          # keeps stop cleanup from deleting a replacement PID file between
          # payload comparison and unlink.
          FileUtils.rm_f(pid_file)
          begin
            handle = File.open(pid_file, File::WRONLY | File::CREAT | File::EXCL)
          rescue Errno::EEXIST
            raise Hive::ConcurrentRunError.new(
              "hive babysitter already starting (PID file #{pid_file} created concurrently)",
              holder: { pid: (read_pid_file_payload || {})["pid"] },
              lock_path: pid_file
            )
          end

          Hive::RuntimeControlPlane::ProcessGuard.daemonize(true, true) if @detach

          own_start_time = Hive::Lock.send(:process_start_time, Process.pid)
          if own_start_time.nil?
            FileUtils.rm_f(pid_file)
            raise Hive::Error,
                  "hive babysitter: cannot read process start time " \
                  "(neither /proc/#{Process.pid}/stat nor `ps -o lstart=` worked); " \
                  "PID-reuse defense would be disabled. Refusing to start."
          end

          handle.write(pid_file_payload(Process.pid, own_start_time).to_yaml)
          handle.flush
        ensure
          handle&.close unless handle&.closed?
        end

        dispatcher = build_dispatcher
        begin
          dispatcher.run_forever
        ensure
          with_pid_file_mutex do
            payload = begin
              read_pid_file_payload
            rescue StandardError
              nil
            end
            File.delete(pid_file) if payload && payload["pid"] == Process.pid && File.exist?(pid_file)
          end
        end
      end

      def run_once
        resolve_once_project_name
        entries = if @all
          Hive::Config.registered_project_entries(preserve_invalid: true)
        else
          [ @once_entry ]
        end
        started = Time.now.utc
        reports = entries.each_with_index.map do |entry, index|
          one_shot_report(entry, index: index)
        end
        result = if @all
          Hive::OneShot::Result.aggregate(
            component: :babysitter, reports: reports, started_at: started,
            finished_at: Time.now.utc
          )
        else
          reports.fetch(0)
        end
        puts result.to_json
        result
      end

      def one_shot_adapter(entry)
        return @one_shot_factory.call(entry) if @one_shot_factory

        require "hive/one_shot/babysitter_adapter"
        Hive::OneShot::BabysitterAdapter.new(
          entry: entry, dry_run: @dry_run, admission_open: persistent_admission_probe
        )
      end

      def one_shot_report(entry, index:)
        started = Time.now.utc
        project = one_shot_project_name(entry, index: index)
        unless one_shot_registry_entry?(entry)
          return Hive::OneShot::Result.error(
            component: :babysitter, project: project,
            started_at: started, finished_at: Time.now.utc,
            code: "config",
            message: "registered project entry #{index + 1} is malformed; expected non-empty string name and path",
            exit_code: Hive::ExitCodes::CONFIG
          )
        end

        one_shot_adapter(entry).call
      rescue StandardError => error
        Hive::OneShot::Result.error(
          component: :babysitter, project: project,
          started_at: started, finished_at: Time.now.utc,
          code: error.respond_to?(:code) ? error.code : "observation_failed",
          message: error.message,
          exit_code: error.respond_to?(:exit_code) ? error.exit_code : Hive::ExitCodes::TEMPFAIL
        )
      end

      def one_shot_registry_entry?(entry)
        entry.is_a?(Hash) && entry["name"].is_a?(String) && !entry["name"].empty? &&
          entry["path"].is_a?(String) && !entry["path"].empty?
      end

      def one_shot_project_name(entry, index:)
        name = entry["name"] if entry.is_a?(Hash)
        return name if name.is_a?(String) && !name.empty?

        "invalid-registry-entry-#{index + 1}"
      end

      def resolve_once_project_name
        if @all
          raise Hive::InvalidTaskPath, "hive babysit --once: do not also pass PROJECT when using --all" if present?(@target)

          return nil
        end

        unless present?(@target)
          raise Hive::InvalidTaskPath, "hive babysit --once: missing PROJECT (or pass --all)"
        end

        entry = Hive::Config.find_project(@target)
        unless entry
          raise Hive::InvalidTaskPath,
                "hive babysit --once: unknown project #{@target.inspect} " \
                "(see `hive status` for the registered set)"
        end
        @once_entry = entry
        entry["name"]
      end

      def present?(value)
        !value.nil? && !value.to_s.strip.empty?
      end

      def build_dispatcher(project_name: nil, max_ticks: nil)
        daemon_cfg = Hive::Config.load_global_daemon
        logger = Hive::Babysitter::Logger.new(
          path: log_file,
          max_bytes: daemon_cfg.fetch("log_max_bytes"),
          max_files: daemon_cfg.fetch("log_max_files")
        )
        Hive::Babysitter::Dispatcher.new(
          logger: logger,
          dry_run: @dry_run,
          project_name: project_name,
          max_ticks: max_ticks,
          persistent_admission: persistent_admission_probe(runtime_lifecycle_repository)
        )
      end

      def runtime_lifecycle_repository
        Hive::RuntimeControlPlane::LifecycleRepository.new(
          database: Hive::RuntimeControlPlane::Database.new(
            path: Hive::Paths.runtime_control_plane_path(@hive_home)
          ).open!
        )
      end

      # Durable installation admission (closed by `hive daemon quiesce`),
      # shared by the resident dispatcher and the `--once` adapter. Without a
      # repository the runtime database opens lazily on first probe; callers
      # treat any probe failure as closed admission.
      def persistent_admission_probe(lifecycle_repository = nil)
        lambda do
          lifecycle_repository ||= runtime_lifecycle_repository
          lifecycle_repository.current.admission_open?
        end
      end

      def stop_daemon
        unless File.exist?(pid_file)
          warn "hive: babysitter not running (no PID file at #{pid_file})"
          return true
        end

        payload = read_pid_file_payload
        pid = payload && payload["pid"]
        if pid.nil? || pid <= 0
          removed = remove_pid_file_if_current(payload)
          action = removed ? "removing" : "not removing because it changed"
          warn "hive: babysitter PID file at #{pid_file} is malformed; #{action}"
          return true
        end

        unless pid_alive?(pid)
          removed = remove_pid_file_if_current(payload)
          action = removed ? "removed stale" : "left changed"
          warn "hive: babysitter PID #{pid} is not alive; #{action} #{pid_file}"
          return true
        end

        case pid_ownership(payload, pid)
        when :reused
          unless pid_alive?(pid)
            remove_pid_file_if_current(payload)
            warn "hive: babysitter PID #{pid} exited before signaling; removed stale #{pid_file}"
            return true
          end
          removed = remove_pid_file_if_current(payload)
          action = removed ? "Removed stale" : "Left changed"
          warn "hive: PID #{pid} appears reused (start_time mismatch); refusing to signal. #{action} #{pid_file}."
          return true
        when :unverified
          unless pid_alive?(pid)
            remove_pid_file_if_current(payload)
            warn "hive: babysitter PID #{pid} exited before signaling; removed stale #{pid_file}"
            return true
          end
          warn "hive: cannot verify PID #{pid} is the hive babysitter; refusing to signal. Manually confirm and clean #{pid_file}."
          return false
        end

        send_signal_safely(pid, :TERM)
        deadline = Time.now + STOP_GRACE_SEC
        while pid_alive?(pid) && Time.now < deadline
          sleep POLL_INTERVAL_SEC
        end
        if pid_alive?(pid)
          unless pid_alive?(pid)
            remove_pid_file_if_current(payload)
            puts "hive babysitter: stopped (pid #{pid})"
            return true
          end
          ownership_now = pid_ownership(payload, pid)
          if %i[reused unverified].include?(ownership_now)
            unless pid_alive?(pid)
              remove_pid_file_if_current(payload)
              puts "hive babysitter: stopped (pid #{pid})"
              return true
            end
            warn "hive: babysitter PID #{pid} still alive after TERM but ownership is #{ownership_now}; " \
                 "refusing KILL and leaving #{pid_file} for manual inspection"
            return false
          end
          warn "hive: babysitter PID #{pid} did not stop within #{STOP_GRACE_SEC}s; sending KILL"
          unless pid_alive?(pid)
            remove_pid_file_if_current(payload)
            puts "hive babysitter: stopped (pid #{pid})"
            return true
          end
          ownership_before_kill = pid_ownership(payload, pid)
          if %i[reused unverified].include?(ownership_before_kill)
            unless pid_alive?(pid)
              remove_pid_file_if_current(payload)
              puts "hive babysitter: stopped (pid #{pid})"
              return true
            end
            warn "hive: babysitter PID #{pid} ownership is #{ownership_before_kill} before KILL; " \
                 "leaving #{pid_file} for manual inspection"
            return false
          end
          send_signal_safely(pid, :KILL)
          kill_deadline = Time.now + KILL_GRACE_SEC
          while pid_alive?(pid) && Time.now < kill_deadline
            sleep POLL_INTERVAL_SEC
          end
          if pid_alive?(pid)
            warn "hive: babysitter PID #{pid} is still alive after KILL; leaving #{pid_file}"
            return false
          end
        end
        remove_pid_file_if_current(payload)
        puts "hive babysitter: stopped (pid #{pid})"
        true
      end

      def remove_pid_file_if_current(expected_payload)
        with_pid_file_mutex do
          current_payload = begin
            read_pid_file_payload
          rescue StandardError
            nil
          end
          return false unless current_payload == expected_payload

          FileUtils.rm_f(pid_file)
          true
        end
      end

      def with_pid_file_mutex
        lock_path = "#{pid_file}.lock"
        FileUtils.mkdir_p(File.dirname(lock_path))
        File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
          acquire_pid_file_mutex(lock)
          yield
        ensure
          lock.flock(File::LOCK_UN) unless lock.closed?
        end
      end

      def acquire_pid_file_mutex(lock)
        deadline = Time.now + PID_LOCK_WAIT_SEC
        loop do
          return true if lock.flock(File::LOCK_EX | File::LOCK_NB)

          break if Time.now >= deadline

          sleep POLL_INTERVAL_SEC
        end
        raise Hive::Error, "timed out waiting for babysitter PID-file lock #{pid_file}.lock"
      end

      def stop_daemon_or_raise
        return true if stop_daemon

        raise Hive::Error, "hive babysitter: stop failed; inspect #{pid_file}"
      end

      def puts(*messages)
        Kernel.puts(*messages) unless @quiet
      end

      def warn(*messages)
        Kernel.warn(*messages) unless @quiet
      end

      def restart_daemon
        stop_daemon_or_raise if File.exist?(pid_file)
        reexec_detached_start! if @detach

        start_daemon
      end

      def reexec_detached_start!
        argv = [ "babysit", "start", "--detach", "--context", "local" ]
        argv << "--dry-run" if @dry_run
        binary = Hive::InvokedBinary.path
        unless binary
          raise Hive::Error,
                "hive babysitter: failed to resolve invoked hive binary for detached restart"
        end

        # Match daemon re-exec: stable wrapper path, array argv, no shell. The
        # wrapper path comes from the process that launched this Hive command.
        Hive::RuntimeControlPlane::ProcessGuard.exec(binary, *argv)
      rescue SystemCallError => error
        raise Hive::Error,
              "hive babysitter: failed to re-exec detached start: " \
              "#{error.class}: #{error.message}"
      end

      def status_daemon
        running = false
        pid = nil
        uptime_sec = nil
        payload = nil
        if File.exist?(pid_file)
          payload = read_pid_file_payload
          pid = payload && payload["pid"]
          if pid && pid > 0 && pid_alive?(pid) && pid_owned_by_us?(payload, pid)
            running = true
            uptime_sec = (Time.now - File.stat(pid_file).mtime).to_i
          end
        end

        if running
          puts "hive babysitter: running (pid #{pid}, uptime #{uptime_sec}s)"
          if stale_runtime?(payload)
            puts "hive babysitter: restart recommended; running process predates current Hive source " \
                 "checkout (run `hive babysit restart --detach`)"
          end
        else
          puts "hive babysitter: not running"
          raise Hive::Error, "babysitter not running"
        end
      end

      def reload_daemon
        unless File.exist?(pid_file)
          raise Hive::Error, "babysitter not running (no PID file at #{pid_file})"
        end

        payload = read_pid_file_payload
        pid = payload && payload["pid"]
        unless pid && pid > 0 && pid_alive?(pid)
          raise Hive::Error, "babysitter PID #{pid.inspect} is not alive; remove #{pid_file} and restart"
        end

        case pid_ownership(payload, pid)
        when :reused
          raise Hive::Error, "PID #{pid} appears reused (start_time mismatch); refusing HUP"
        when :unverified
          raise Hive::Error, "cannot verify PID #{pid} is the hive babysitter; refusing HUP"
        end
        if stale_runtime?(payload)
          warn "hive: babysitter process predates current Hive source checkout; " \
               "reload will not update Ruby code. Run `hive babysit restart --detach`."
        end

        send_signal_safely(pid, :HUP)
        puts "hive babysitter: reload requested (pid #{pid})"
      end

      def tail_daemon
        unless File.exist?(log_file)
          warn "hive: babysitter log file not found at #{log_file}"
          raise Hive::Error, "babysitter log file missing"
        end

        File.open(log_file, "r") do |file|
          file.seek(0, IO::SEEK_END)
          loop do
            chunk = file.read
            if chunk && !chunk.empty?
              $stdout.write(chunk)
              $stdout.flush
            else
              sleep 0.5
            end
          end
        end
      rescue Interrupt
        nil
      end

      def stale_runtime?(payload)
        started_at = parse_started_at(payload && payload["started_at"])
        source_mtime = current_source_mtime
        started_at && source_mtime && started_at < source_mtime
      end

      def parse_started_at(value)
        return value if value.is_a?(Time)
        return nil unless value.is_a?(String) && !value.empty?

        Time.parse(value)
      rescue ArgumentError
        nil
      end

      def current_source_mtime
        root = File.expand_path("../../..", __dir__)
        files = [
          File.join(root, "bin", "hive"),
          File.join(root, "lib", "hive.rb"),
          *Dir.glob(File.join(root, "lib", "hive", "**", "*.rb"))
        ].select { |path| File.file?(path) }
        files.map { |path| File.mtime(path) }.max
      rescue SystemCallError
        nil
      end
    end
  end
end

require "hive/cli_usage_contracts"
require "hive/one_shot/result"

Hive::OneShot::Result.declare_usage_contract("babysit", component: :babysitter)
