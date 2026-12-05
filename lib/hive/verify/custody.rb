require "base64"
require "json"
require "rbconfig"
require "securerandom"
require "socket"
require "timeout"
require "hive/atomic_file"
require "hive/linux_subreaper"
require "hive/verify"

module Hive
  module Verify
    # A dedicated subreaper survives between adapter verbs. Its only control
    # connection is held by Hive. EOF (also during a running verb) retires the
    # entire tree, including grandchildren that changed session or daemonized.
    class Custody
      include Hive::LinuxSubreaper
      SubreaperError = Hive::ConfigError
      MAX_FRAME = 1_048_576
      POLL = 0.02
      SHUTDOWN_TIMEOUT = 35
      attr_reader :identity

      def self.start!(receipt_path: nil, run_id: nil, runtime_endpoint: {})
        unless RUBY_PLATFORM.include?("linux")
          raise Hive::ConfigError, "verification process custody requires Linux subreaper support"
        end

        new.start!(receipt_path:, run_id:, runtime_endpoint:)
      end

      def start!(receipt_path:, run_id:, runtime_endpoint:)
        @socket, child = UNIXSocket.pair
        # exec with close_others so overlapping anchors cannot inherit each
        # other's control sockets or keep unrelated controller leases alive.
        @pid = Process.spawn(
          RbConfig.ruby, "-I", $LOAD_PATH.join(File::PATH_SEPARATOR),
          "-e", "require 'hive/verify/custody'; Hive::Verify::Custody::Anchor.new.serve",
          in: child, out: child, close_others: true, pgroup: true
        )
        child.close
        nonce = SecureRandom.hex(16)
        reply = exchange({ "command" => "start", "nonce" => nonce, "receipt_path" => receipt_path,
                           "run_id" => run_id, "runtime_endpoint" => runtime_endpoint }, timeout: 15)
        @identity = {
          "custody_anchor_pid" => @pid, "custody_anchor_start_time" => reply.fetch("start_time"),
          "custody_anchor_nonce" => nonce, "custody_anchor_receipt" => receipt_path
        }
        self
      rescue StandardError
        @socket&.close
        wait_for_anchor! if @pid
        raise
      ensure
        child&.close unless child&.closed?
      end

      def run!(argv:, env:, chdir:, timeout:, stdout_limit: 262_144, stderr_limit: 16_384)
        reply = exchange(
          { "command" => "run", "argv" => argv, "env" => env, "chdir" => chdir,
            "timeout" => timeout, "limits" => [ stdout_limit, stderr_limit ] }, timeout: timeout + 5
        )
        [ Base64.strict_decode64(reply.fetch("stdout")), Base64.strict_decode64(reply.fetch("stderr")),
          reply.fetch("exitstatus") ]
      end

      def verify_listener!(port, container_owned: false)
        Socket.tcp("127.0.0.1", port, connect_timeout: 2, &:close)
        return true if container_owned

        inodes = listener_inodes(port)
        raise AdapterDefectError, "allocated port #{port} has no owned loopback listener" if inodes.empty?

        descendants = confirmed_descendants(@pid)
        observed = descendants.flat_map do |process|
          fds = "/proc/#{process.fetch(:pid)}/fd"
          sockets = Dir.children(fds).filter_map do |name|
            File.readlink(File.join(fds, name))[/\Asocket:\[(\d+)\]\z/, 1]
          rescue Errno::ENOENT
            nil
          end
          Hive::ProcessKill.captured_process_current?(process, require_identity: true) ? sockets : []
        rescue Errno::ENOENT
          []
        end
        unless (inodes - observed).empty?
          raise AdapterDefectError, "listener on port #{port} is outside the verification process tree"
        end
        true
      rescue Errno::ECONNREFUSED, Errno::ETIMEDOUT
        raise AdapterDefectError, "verification port #{port} is not accepting connections"
      rescue SystemCallError, IOError => e
        raise Hive::ConfigError, "verification listener ownership unavailable: #{e.message}"
      end

      def close!
        return unless @socket && !@socket.closed?

        exchange({ "command" => "close" }, timeout: SHUTDOWN_TIMEOUT)
      rescue Hive::ConfigError
        # A concurrent recovery may already have retired this anchor.
        raise unless @identity && @identity["custody_anchor_receipt"] && !self.class.anchor_alive?(@identity)
        self.class.verify_exit_receipt!(@identity)
      ensure
        if @socket && !@socket.closed?
          @socket.close
          wait_for_anchor!
        end
      end

      def self.reconcile!(record)
        if anchor_alive?(record)
          Process.kill("TERM", record.fetch("custody_anchor_pid"))
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SHUTDOWN_TIMEOUT
          while anchor_alive?(record)
            if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
              raise Hive::ConfigError, "verification anchor teardown could not be confirmed"
            end
            sleep POLL
          end
        end
        verify_exit_receipt!(record) if record["custody_anchor_receipt"]
      rescue Errno::ESRCH
        verify_exit_receipt!(record) if record["custody_anchor_receipt"]
      end

      def self.anchor_alive?(record)
        pid = record.fetch("custody_anchor_pid")
        expected = record.fetch("custody_anchor_start_time")
        unless Hive::ProcessKill.valid_target_pid?(pid) && expected.to_s.match?(/\A\d+\z/)
          raise Hive::ConfigError, "invalid verification anchor identity"
        end
        data = File.read("/proc/#{pid}/stat").rpartition(") ").last.split
        data.fetch(19) == expected.to_s && data.fetch(0) != "Z"
      rescue Errno::ENOENT
        false
      rescue SystemCallError, IndexError => e
        raise Hive::ConfigError, "verification anchor identity unavailable: #{e.message}"
      end

      def self.verify_exit_receipt!(record)
        bytes = File.open(record.fetch("custody_anchor_receipt"), File::RDONLY | File::NOFOLLOW) { |f| f.read(257) }
        unless bytes == record.fetch("custody_anchor_nonce")
          raise Hive::ConfigError, "verification anchor teardown receipt mismatch"
        end
      rescue SystemCallError => e
        raise Hive::ConfigError, "verification anchor teardown receipt unavailable: #{e.message}"
      end

      private

      def wait_for_anchor!
        Timeout.timeout(SHUTDOWN_TIMEOUT) { Process.waitpid(@pid) }
      rescue Errno::ECHILD
        nil
      rescue Timeout::Error
        raise Hive::ConfigError, "verification anchor exit unconfirmed"
      end

      def listener_inodes(port)
        address = format("0100007F:%04X", port)
        File.readlines("/proc/net/tcp").drop(1).filter_map do |line|
          fields = line.split
          fields.fetch(9) if fields.fetch(1) == address && fields.fetch(3) == "0A"
        end
      rescue IndexError => e
        raise Hive::ConfigError, "verification socket ownership unavailable: #{e.message}"
      end

      def exchange(request, timeout:)
        line = Timeout.timeout(timeout) do
          @socket.puts(JSON.generate(request))
          @socket.gets(MAX_FRAME + 1)
        end
        unless line && line.bytesize <= MAX_FRAME && line.end_with?("\n")
          raise Hive::ConfigError, "verification anchor disconnected before confirming #{request['command']}"
        end
        result = JSON.parse(line)
        raise Hive::ConfigError, result.fetch("error") if result["kind"] == "capability"
        raise AdapterDefectError, result.fetch("error") if result["kind"] == "adapter"
        result
      rescue Timeout::Error, SystemCallError, IOError, JSON::ParserError => e
        raise Hive::ConfigError, "verification anchor communication failed: #{e.message}"
      end

      class Anchor
        include Hive::LinuxSubreaper
        SubreaperError = Hive::ConfigError
        class Disconnected < StandardError; end

        def serve
          STDOUT.sync = true
          Signal.trap("TERM") { raise Disconnected }
          while (line = STDIN.gets(MAX_FRAME + 1))
            raise Hive::ConfigError, "invalid verification control frame" unless line.end_with?("\n")
            request = JSON.parse(line)
            break if request["command"] == "close"
            begin
              result = request["command"] == "start" ? establish!(request) : run_command!(request)
              STDOUT.puts(JSON.generate(result))
            rescue AdapterDefectError, Hive::ConfigError => e
              report(e)
            end
          end
          @requested_close = !!line
        rescue Disconnected, Errno::EPIPE, Errno::ECONNRESET
          # Controller exited while waiting, running a verb, or receiving its result.
        ensure
          Signal.trap("TERM", "IGNORE")
          retire! if @established
        end

        private

        def establish!(request)
          enable_child_subreaper!
          unless child_subreaper_enabled? && confirmed_descendants(Process.pid).empty?
            raise Hive::ConfigError, "could not establish verification process custody"
          end
          start = Hive::Lock.proc_stat_start_time(Process.pid)
          raise Hive::ConfigError, "verification anchor identity unavailable" unless start

          @setup = request
          @established = true
          { "start_time" => start }
        end

        def report(error)
          kind = error.is_a?(Hive::ConfigError) ? "capability" : "adapter"
          STDOUT.puts(JSON.generate("kind" => kind, "error" => error.message))
        end

        def run_command!(request)
          raise Hive::ConfigError, "verification process custody is unavailable" unless @established
          streams = [ IO.pipe, IO.pipe ]
          executable, *args = request.fetch("argv")
          pid = Process.spawn(
            request.fetch("env"), [ executable, executable ], *args,
            chdir: request.fetch("chdir"), in: File::NULL, out: streams[0].last,
            err: streams[1].last, pgroup: true, unsetenv_others: true, close_others: true
          )
          streams.each { |_, writer| writer.close }
          buffers = [ +"".b, +"".b ]
          read_command!(pid, streams.map(&:first), buffers, request)
        rescue Errno::ENOENT, Errno::EACCES, Errno::ENOEXEC => e
          raise AdapterDefectError, "verification verb could not start: #{e.message}"
        rescue AdapterDefectError
          terminate_descendants!
          raise
        ensure
          streams&.flatten&.each { |io| io.close unless io.closed? }
        end

        def read_command!(pid, readers, buffers, request)
          deadline = now + request.fetch("timeout")
          status = nil
          loop do
            # Reap any exited supervised daemon while the active verb runs so
            # cleanup/restart callers checking pid_alive? do not see a zombie
            # waiting for the subreaper anchor to finish this verb.
            while (waited = reap_one_child)
              status = waited.last if waited.first == pid
            end
            # Once the verb exits, drain buffered output without waiting for a
            # daemon which inherited a write descriptor to close its copy.
            ready = IO.select([ STDIN, *readers.reject(&:closed?) ], nil, nil, status ? 0 : POLL)&.first || []
            raise Disconnected if ready.include?(STDIN)
            readers.each_with_index do |io, i|
              next unless ready.include?(io)
              chunk = io.read_nonblock(8192, exception: false)
              if chunk.nil?
                io.close
              elsif chunk != :wait_readable
                buffers[i] << chunk
                if buffers[i].bytesize > request.fetch("limits").fetch(i)
                  raise AdapterDefectError, "verification verb #{%w[stdout stderr].fetch(i)} exceeded its byte limit"
                end
              end
            end
            break if status && ready.empty?
            raise AdapterDefectError, "verification verb timed out" if now >= deadline
          end
          reap_supervised_children
          { "stdout" => Base64.strict_encode64(buffers.first), "stderr" => Base64.strict_encode64(buffers.last),
            "exitstatus" => status.exitstatus || 128 + status.termsig }
        end

        def reap_one_child
          Process.waitpid2(-1, Process::WNOHANG)
        rescue Errno::ECHILD
          nil
        end

        def terminate_descendants!
          deadline = now + 2
          # Re-scan children after each signal. Orphans of a dying parent
          # become direct children, even if they changed their process group.
          loop do
            reap_supervised_children
            return if linux_child_pids(Process.pid, required: true).empty?
            raise Hive::ConfigError, "verification descendants survived termination" if now >= deadline

            signal = now >= deadline - 1.5 ? "KILL" : "TERM"
            Hive::ProcessKill.signal_captured_processes(signal, confirmed_descendants(Process.pid), require_identity: true)
            sleep POLL
          end
        end

        def retire!
          leaked = confirmed_descendants(Process.pid).any? { |child| live_descendant?(child) }
          terminate_descendants!
          if (path = @setup["receipt_path"])
            Hive::AtomicFile.write(path, @setup.fetch("nonce"), mode: 0o600)
          end
          if @requested_close
            raise AdapterDefectError, "adapter cleanup left live descendants" if leaked
            STDOUT.puts("{}")
          elsif @setup["run_id"]
            require "hive/verify/container_custody"
            ContainerCustody.new(@setup.fetch("runtime_endpoint")).cleanup!(resources: [], run_id: @setup.fetch("run_id"))
          end
        rescue AdapterDefectError, Hive::ConfigError => e
          report(e) if @requested_close
        end

        def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
