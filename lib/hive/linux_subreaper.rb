require "fiddle"
require "hive/process_kill"

module Hive
  # Linux-only primitives shared by short-lived capture commands and persistent
  # verification sessions. The caller supplies its domain-specific error type.
  module LinuxSubreaper
    PR_SET_CHILD_SUBREAPER = 36
    PR_GET_CHILD_SUBREAPER = 37

    private

    def confirmed_descendants(root_pid)
      first = linux_descendant_snapshot(root_pid)
      confirmation = linux_descendant_snapshot(root_pid).to_h do |target|
        [ target.fetch(:pid), target ]
      end
      first.select do |target|
        current = confirmation[target.fetch(:pid)]
        current && current.fetch(:start_time) == target.fetch(:start_time)
      end
    end

    # Subreaper custody deliberately adopts grandchildren, including shells'
    # already-exited process substitutions. A zombie needs reaping but is no
    # longer running work; keep live detached descendants fail-closed while
    # avoiding a false leak verdict for confirmed zombies.
    def live_descendant?(target)
      return false unless Hive::ProcessKill.captured_process_alive?(target)

      state = File.foreach("/proc/#{target.fetch(:pid)}/status").find do |line|
        line.start_with?("State:")
      end
      raise self.class::SubreaperError, "provider process state is unavailable" unless state

      !state.match?(/\AState:\s+Z\b/)
    rescue Errno::ENOENT
      false
    rescue Errno::EACCES, Errno::EIO
      raise self.class::SubreaperError, "provider process state is unavailable"
    end

    def linux_descendant_snapshot(root_pid)
      pending = linux_child_pids(root_pid, required: true).map { |pid| [ pid, 1 ] }
      seen = { root_pid => true }
      targets = []
      until pending.empty?
        pid, depth = pending.shift
        next if seen[pid]

        seen[pid] = true
        start_time = Hive::ProcessKill.process_start_time(pid)
        if start_time.to_s.empty?
          next unless Hive::ProcessKill.pid_alive?(pid)

          raise self.class::SubreaperError, "provider process identity custody is unavailable"
        end
        targets << { pid: pid, start_time: start_time, depth: depth }
        linux_child_pids(pid, required: false).each do |child_pid|
          pending << [ child_pid, depth + 1 ]
        end
      end
      targets.sort_by { |target| [ -target.fetch(:depth), target.fetch(:pid) ] }
    end

    def linux_child_pids(pid, required:)
      task_root = "/proc/#{pid}/task"
      task_ids = Dir.children(task_root)
      task_ids.flat_map do |task_id|
        File.read(File.join(task_root, task_id, "children")).split.filter_map do |value|
          child_pid = Integer(value, 10)
          child_pid if Hive::ProcessKill.valid_target_pid?(child_pid)
        end
      rescue Errno::ENOENT
        []
      end.uniq
    rescue Errno::ENOENT
      raise self.class::SubreaperError, "provider process-tree custody is unavailable" if required

      []
    rescue Errno::EACCES, Errno::EIO, ArgumentError
      raise self.class::SubreaperError, "provider process-tree custody is unavailable"
    end

    def reap_supervised_children
      loop do
        break unless Process.waitpid(-1, Process::WNOHANG)
      end
    rescue Errno::ECHILD
      nil
    end

    def enable_child_subreaper!
      unless RUBY_PLATFORM.include?("linux")
        raise self.class::SubreaperError,
              "project capture provider custody requires Linux child-subreaper support"
      end

      prctl = Fiddle::Function.new(
        Fiddle::Handle::DEFAULT["prctl"],
        [ Fiddle::TYPE_INT, Fiddle::TYPE_LONG, Fiddle::TYPE_LONG,
          Fiddle::TYPE_LONG, Fiddle::TYPE_LONG ],
        Fiddle::TYPE_INT
      )
      result = prctl.call(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0)
      raise self.class::SubreaperError, "provider child-subreaper custody is unavailable" unless result.zero?
    rescue Fiddle::DLError
      raise self.class::SubreaperError, "provider child-subreaper custody is unavailable"
    end

    def disable_child_subreaper!
      prctl = Fiddle::Function.new(
        Fiddle::Handle::DEFAULT["prctl"],
        [ Fiddle::TYPE_INT, Fiddle::TYPE_LONG, Fiddle::TYPE_LONG,
          Fiddle::TYPE_LONG, Fiddle::TYPE_LONG ],
        Fiddle::TYPE_INT
      )
      result = prctl.call(PR_SET_CHILD_SUBREAPER, 0, 0, 0, 0)
      raise self.class::SubreaperError, "provider child-subreaper custody could not be restored" unless result.zero?
    rescue Fiddle::DLError
      raise self.class::SubreaperError, "provider child-subreaper custody could not be restored"
    end

    def child_subreaper_enabled?
      unless RUBY_PLATFORM.include?("linux")
        raise self.class::SubreaperError,
              "project capture provider custody requires Linux child-subreaper support"
      end

      value = Fiddle::Pointer.malloc(Fiddle::SIZEOF_INT)
      value[0, Fiddle::SIZEOF_INT] = [ 0 ].pack("i")
      prctl = Fiddle::Function.new(
        Fiddle::Handle::DEFAULT["prctl"],
        [ Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_LONG,
          Fiddle::TYPE_LONG, Fiddle::TYPE_LONG ],
        Fiddle::TYPE_INT
      )
      result = prctl.call(PR_GET_CHILD_SUBREAPER, value, 0, 0, 0)
      raise self.class::SubreaperError, "provider child-subreaper custody is unavailable" unless result.zero?

      value[0, Fiddle::SIZEOF_INT].unpack1("i") == 1
    rescue Fiddle::DLError
      raise self.class::SubreaperError, "provider child-subreaper custody is unavailable"
    end
  end
end
