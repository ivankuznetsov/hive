require "test_helper"
require "hive/artifacts/project_command_sandbox"

class ArtifactsProjectCommandSandboxTest < Minitest::Test
  include HiveTestHelper

  def test_builds_a_closed_reusable_command_boundary_and_removes_its_runtime
    Dir.mktmpdir("hive-project-command-sandbox") do |root|
      source = File.join(root, "source")
      FileUtils.mkdir_p([ source, File.join(source, "log") ])
      sandbox_binary = File.join(root, "bwrap")
      File.write(sandbox_binary, "#!/bin/sh\n")
      FileUtils.chmod(0o755, sandbox_binary)
      sandbox = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary,
        environment: {
          "LANG" => "C.UTF-8", "DBUS_SESSION_BUS_ADDRESS" => "secret-bus",
          "SSH_AUTH_SOCK" => "secret-agent"
        },
        extra_environment: { "PORT" => "45678" }
      )

      first = sandbox.command_argv([ "/bin/true" ])
      second = sandbox.command_argv([ "/bin/false" ])
      runtime = sandbox.instance_variable_get(:@runtime_root)

      assert_equal sandbox_binary, first.first
      assert_equal "/bin/true", first.last
      assert_equal "/bin/false", second.last
      assert_includes first, "--unshare-all"
      refute_includes first, "--share-net"
      assert_includes first.each_cons(3).to_a, [ "--ro-bind", source, source ]
      log = File.join(source, "log")
      binding = first.each_cons(3).find { |row| row[0] == "--bind" && row[2] == log }
      refute_nil binding
      refute_equal log, binding[1]
      assert binding[1].start_with?(runtime)
      assert_includes first.each_cons(2).to_a, [ "--setenv", "PORT" ]
      refute_includes first, "secret-bus"
      refute_includes first, "secret-agent"
      assert_path_exists runtime
      assert sandbox.close
      refute_path_exists runtime
      assert sandbox.close
    end
  end

  def test_verify_terminal_can_only_reach_its_issued_endpoint_and_writable_workspace
    bwrap = Hive::InvokedBinary.which("bwrap")
    skip "bubblewrap namespaces unavailable" unless bwrap && system(
      bwrap, "--unshare-all", "--ro-bind", "/", "/", "--", "/usr/bin/true", out: File::NULL, err: File::NULL
    )
    Dir.mktmpdir("hive-terminal-isolation") do |root|
      source, data = %w[source data].map { |name| File.join(root, name) }
      workspace = File.join(data, "workspace")
      lifecycle = File.join(data, "control", "lifecycle.json")
      FileUtils.mkdir_p([ source, workspace, File.dirname(lifecycle) ], mode: 0o700)
      File.write(lifecycle, "private receipt")
      issued = TCPServer.new("127.0.0.1", 0)
      foreign = TCPServer.new("127.0.0.1", 0)
      port = issued.local_address.ip_port
      server = Thread.new do
        connection = issued.accept
        begin
          message = connection.read
          connection.write("received #{message}")
        ensure
          connection.close
        end
      end
      sandbox = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, data_dir: data, extra_writable_mounts: [ workspace ],
        loopback_endpoint_port: port, sandbox_binary: bwrap
      )
      assert sandbox.preflight!
      probe = <<~'RUBY'
        require "socket"
        TCPSocket.open("127.0.0.1", Integer(ARGV[0])) do |connection|
          connection.write("from the terminal")
          connection.close_write
          abort "wrong endpoint" unless connection.read == "received from the terminal"
        end
        begin
          TCPSocket.open("127.0.0.1", Integer(ARGV[1]), &:close)
          abort "unrelated host listener exposed"
        rescue Errno::ECONNREFUSED
        end
        begin
          Socket.tcp("192.0.2.1", 80, connect_timeout: 1, &:close)
          abort "external endpoint exposed"
        rescue Errno::ENETUNREACH
        end
        File.write(File.join(ARGV[2], "saved"), "mutable")
        begin
          File.read(ARGV[3])
          abort "control directory exposed"
        rescue Errno::ENOENT
        end
        abort "host environment exposed" if ENV.key?("HIVE_HOST_ONLY_TEST")
      RUBY
      command = sandbox.command_argv([ RbConfig.ruby, "-e", probe, port.to_s,
                                        foreign.local_address.ip_port.to_s, workspace, lifecycle ])
      refute_includes command, "--share-net"
      output, status = Open3.capture2e({ "HIVE_HOST_ONLY_TEST" => "private" }, *command)
      assert status.success?, output
      assert_equal "mutable", File.read(File.join(workspace, "saved"))
      assert_equal "private receipt", File.read(lifecycle)
    ensure
      sandbox&.close
      server&.kill&.join
      issued&.close
      foreign&.close
    end
  end

  def test_preflight_refuses_a_broken_sandbox_before_capture
    Dir.mktmpdir("hive-terminal-preflight") do |root|
      sandbox = Hive::Artifacts::ProjectCommandSandbox.new(source_root: root, sandbox_binary: "/bin/false")
      error = assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) { sandbox.preflight! }
      assert_match(/preflight failed/, error.message)
      unavailable = ->(**) { raise Hive::Web::ProjectCaptureProvider::ProviderError, "process custody unavailable" }
      error = with_replaced_singleton_method(Hive::Web::ProjectCaptureProvider, :capture_command_with_custody, unavailable) do
        assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) { sandbox.preflight! }
      end
      assert_match(/process custody unavailable/, error.message)
    ensure
      sandbox&.close
    end
  end

  def test_rejects_unsafe_verify_mounts_and_ports
    Dir.mktmpdir("hive-terminal-paths") do |root|
      source, data = %w[source data].map { |name| File.join(root, name) }
      control = File.join(data, "control")
      workspace = File.join(data, "workspace")
      FileUtils.mkdir_p([ source, workspace, File.join(control, "runtime") ], mode: 0o700)
      File.symlink(workspace, File.join(data, "link"))
      File.write(File.join(workspace, "lifecycle.json"), "reserved")
      factory = ->(**options) { Hive::Artifacts::ProjectCommandSandbox.new(source_root: source, **options) }
      [ data, source, workspace, control, File.join(control, "runtime"), File.join(data, "link"), "/" ].each do |path|
        assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) do
          factory.call(data_dir: data, extra_writable_mounts: [ path ])
        end
      end
      assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) do
        factory.call(data_dir: data, extra_writable_mounts: workspace)
      end
      [ 0, -1, 65_536, "invalid", 1.5, false ].each do |port|
        assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) do
          factory.call(loopback_endpoint_port: port)
        end
      end
      assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) do
        factory.call(loopback_endpoint_port: 8123, share_network: true)
      end
      assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) do
        factory.call(extra_writable_mounts: [ workspace ])
      end
    end
  end

  # A conventional runtime directory can vanish between the directory check
  # and the realpath that proves it stays inside the source root. The boundary
  # then leaves that directory read-only instead of failing the whole capture,
  # because a missing writable directory is not a boundary violation.
  def test_writable_source_dirs_that_vanish_mid_scan_are_dropped
    Dir.mktmpdir("hive-project-command-sandbox-race") do |root|
      source = File.join(root, "source")
      FileUtils.mkdir_p([ File.join(source, "log"), File.join(source, "tmp") ])
      sandbox_binary = File.join(root, "bwrap")
      File.write(sandbox_binary, "#!/bin/sh\n")
      FileUtils.chmod(0o755, sandbox_binary)
      sandbox = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary, environment: {}
      )
      log = File.join(source, "log")
      tmp = File.realpath(File.join(source, "tmp"))
      original = File.method(:realpath)
      racing = lambda do |path, *rest|
        raise Errno::ENOENT, path if path == log

        original.call(path, *rest)
      end

      argv = with_replaced_singleton_method(File, :realpath, racing) do
        sandbox.command_argv([ "/bin/true" ])
      end

      bindings = argv.each_cons(3).to_a
      refute_includes bindings, [ "--bind", log, log ]
      assert bindings.any? { |row| row[0] == "--bind" && row[2] == tmp && row[1] != tmp }
      assert_includes bindings, [ "--ro-bind", source, source ]
      assert sandbox.close
    end
  end

  def test_runtime_overlay_does_not_copy_external_symlink_targets
    Dir.mktmpdir("hive-project-command-sandbox-symlink") do |root|
      source = File.join(root, "source")
      storage = File.join(source, "storage")
      FileUtils.mkdir_p(storage)
      outside = File.join(root, "operator-file")
      File.write(outside, "private fixture")
      File.symlink(outside, File.join(storage, "external"))
      sandbox = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: RbConfig.ruby
      )

      argv = sandbox.command_argv([ "/bin/true" ])
      binding = argv.each_cons(3).find { |row| row[0] == "--bind" && row[2] == storage }
      copied = File.join(binding.fetch(1), "external")
      assert File.symlink?(copied), "the controller must not materialize host file contents"
      assert_equal outside, File.readlink(copied)
      assert_equal "private fixture", File.read(outside)
    ensure
      sandbox&.close
    end
  end

  def test_runtime_writes_use_a_seeded_shared_overlay_without_touching_source
    Dir.mktmpdir("hive-project-command-sandbox-overlay") do |root|
      source = File.join(root, "source")
      storage = File.join(source, "storage")
      overlay_root = File.join(root, "overlay")
      FileUtils.mkdir_p([ storage, overlay_root ])
      File.write(File.join(storage, "primary.sqlite3"), "baseline")
      sandbox_binary = File.join(root, "bwrap")
      File.write(sandbox_binary, "#!/bin/sh\n")
      FileUtils.chmod(0o755, sandbox_binary)

      first = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary,
        runtime_overlay_root: overlay_root
      )
      argv = first.command_argv([ "/bin/true" ])
      binding = argv.each_cons(3).find { |row| row[0] == "--bind" && row[2] == storage }
      overlay = binding.fetch(1)
      assert_equal "baseline", File.read(File.join(overlay, "primary.sqlite3"))
      File.write(File.join(overlay, "runtime-blob"), "ephemeral")
      refute_path_exists File.join(storage, "runtime-blob")
      assert first.close

      second = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary,
        runtime_overlay_root: overlay_root
      )
      second.command_argv([ "/bin/true" ])
      assert_equal "ephemeral", File.read(File.join(overlay, "runtime-blob"))
      assert second.close
      assert_path_exists overlay_root
    end
  end

  def test_fresh_tmp_overlay_drops_host_pid_files_but_reuse_keeps_live_ones
    Dir.mktmpdir("hive-project-command-sandbox-pids") do |root|
      source = File.join(root, "source")
      tmp = File.join(source, "tmp")
      source_pids = File.join(tmp, "pids")
      overlay_root = File.join(root, "overlay")
      FileUtils.mkdir_p([ source_pids, overlay_root ])
      File.write(File.join(source_pids, "server.pid"), "2")
      File.write(File.join(tmp, "seed-cache"), "keep")
      sandbox_binary = File.join(root, "bwrap")
      File.write(sandbox_binary, "#!/bin/sh\n")
      FileUtils.chmod(0o755, sandbox_binary)

      first = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary,
        runtime_overlay_root: overlay_root
      )
      argv = first.command_argv([ "/bin/true" ])
      binding = argv.each_cons(3).find { |row| row[0] == "--bind" && row[2] == tmp }
      overlay = binding.fetch(1)
      overlay_pid = File.join(overlay, "pids", "server.pid")

      refute_path_exists overlay_pid,
                         "host PID ownership must not enter a fresh namespace"
      assert_equal "keep", File.read(File.join(overlay, "seed-cache"))
      assert_equal "2", File.read(File.join(source_pids, "server.pid")),
                   "seeding must not mutate the product worktree"
      File.write(overlay_pid, "77")
      assert first.close

      second = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary,
        runtime_overlay_root: overlay_root
      )
      second.command_argv([ "/bin/true" ])
      assert_equal "77", File.read(overlay_pid),
                   "a reused attempt overlay must preserve its live server PID"
      assert second.close
    end
  end

  def test_fresh_tmp_overlay_replaces_a_non_directory_pids_entry
    Dir.mktmpdir("hive-project-command-sandbox-pids-file") do |root|
      source = File.join(root, "source")
      tmp = File.join(source, "tmp")
      overlay_root = File.join(root, "overlay")
      FileUtils.mkdir_p([ tmp, overlay_root ])
      File.write(File.join(tmp, "pids"), "stale host process state")
      sandbox_binary = File.join(root, "bwrap")
      File.write(sandbox_binary, "#!/bin/sh\n")
      FileUtils.chmod(0o755, sandbox_binary)

      sandbox = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary,
        runtime_overlay_root: overlay_root
      )
      argv = sandbox.command_argv([ "/bin/true" ])
      binding = argv.each_cons(3).find { |row| row[0] == "--bind" && row[2] == tmp }
      overlay_pids = File.join(binding.fetch(1), "pids")

      assert_path_exists overlay_pids
      assert File.directory?(overlay_pids),
             "the fresh runtime must always receive a writable pids directory"
      assert_empty Dir.children(overlay_pids)
      assert_equal "stale host process state", File.read(File.join(tmp, "pids")),
                   "normalizing the overlay must not mutate the product worktree"
      assert sandbox.close
    end
  end

  def test_rejects_invalid_inputs_and_missing_or_changed_runtime_boundaries
    Dir.mktmpdir("hive-project-command-sandbox-invalid") do |root|
      source = File.join(root, "source")
      FileUtils.mkdir_p(source)
      sandbox_binary = File.join(root, "bwrap")
      File.write(sandbox_binary, "#!/bin/sh\n")
      FileUtils.chmod(0o755, sandbox_binary)

      assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) do
        Hive::Artifacts::ProjectCommandSandbox.new(
          source_root: source, sandbox_binary: sandbox_binary,
          extra_environment: { "bad-key" => "value" }
        )
      end
      assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) do
        Hive::Artifacts::ProjectCommandSandbox.new(
          source_root: File.join(root, "missing"), sandbox_binary: sandbox_binary
        )
      end

      missing = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: File.join(root, "missing-bwrap")
      )
      assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) do
        missing.command_argv([ "/bin/true" ])
      end
      assert missing.close

      removed = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary
      )
      removed.command_argv([ "/bin/true" ])
      FileUtils.remove_entry(removed.instance_variable_get(:@runtime_root))
      assert removed.close

      changed = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary
      )
      changed.command_argv([ "/bin/true" ])
      runtime = changed.instance_variable_get(:@runtime_root)
      FileUtils.remove_entry(runtime)
      File.symlink(source, runtime)
      assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) do
        changed.close
      end
    end
  end

  def test_rejects_a_replaced_overlay_root
    Dir.mktmpdir("hive-project-command-sandbox-overlay-swap") do |root|
      source = File.join(root, "source")
      overlay = File.join(root, "overlay")
      FileUtils.mkdir_p([ File.join(source, "log"), overlay ])
      sandbox_binary = File.join(root, "bwrap")
      File.write(sandbox_binary, "#!/bin/sh\n")
      FileUtils.chmod(0o755, sandbox_binary)
      sandbox = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary,
        runtime_overlay_root: overlay
      )
      FileUtils.remove_entry(overlay)
      File.symlink(source, overlay)

      error = assert_raises(Hive::Artifacts::ProjectCommandSandbox::SandboxError) do
        sandbox.command_argv([ "/bin/true" ])
      end
      assert_match(/overlay ownership is invalid/, error.message)
    end
  end

  def test_overlay_seed_races_converge_only_when_an_overlay_wins
    Dir.mktmpdir("hive-project-command-sandbox-overlay-race") do |root|
      source = File.join(root, "source")
      storage = File.join(source, "storage")
      overlay_root = File.join(root, "overlay")
      FileUtils.mkdir_p([ storage, overlay_root ])
      sandbox_binary = File.join(root, "bwrap")
      File.write(sandbox_binary, "#!/bin/sh\n")
      FileUtils.chmod(0o755, sandbox_binary)

      winner = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary,
        runtime_overlay_root: overlay_root
      )
      original_rename = File.method(:rename)
      racing_rename = lambda do |temporary, overlay|
        FileUtils.mkdir_p(overlay)
        raise Errno::EEXIST, temporary
      end
      argv = with_replaced_singleton_method(File, :rename, racing_rename) do
        winner.command_argv([ "/bin/true" ])
      end
      assert argv.each_cons(3).any? { |row| row[0] == "--bind" && row[2] == storage }
      assert winner.close

      FileUtils.remove_entry(File.join(overlay_root, "storage"))
      loser = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary,
        runtime_overlay_root: overlay_root
      )
      lost_rename = ->(temporary, _overlay) { raise Errno::ENOTEMPTY, temporary }
      assert_raises(Errno::ENOTEMPTY) do
        with_replaced_singleton_method(File, :rename, lost_rename) do
          loser.command_argv([ "/bin/true" ])
        end
      end
      assert loser.close
      assert_respond_to original_rename, :call
    end
  end

  def test_endpoint_bridge_wrap_and_preflight_success_without_live_bwrap
    Dir.mktmpdir("hive-project-command-sandbox-bridge") do |root|
      source = File.join(root, "source")
      FileUtils.mkdir_p(source)
      sandbox_binary = File.join(root, "bwrap")
      File.write(sandbox_binary, "#!/bin/sh\n")
      File.chmod(0o755, sandbox_binary)

      sandbox = Hive::Artifacts::ProjectCommandSandbox.new(
        source_root: source, sandbox_binary: sandbox_binary,
        loopback_endpoint_port: 8123
      )
      argv = sandbox.command_argv([ "/bin/true" ])
      assert_includes argv, "8123"
      assert_includes argv, Hive::Artifacts::EndpointBridge::FORWARDER_PATH

      ok = { "status" => { "success" => true }, "stdout" => "terminal-ready\n", "stderr" => "" }
      with_replaced_singleton_method(Hive::Web::ProjectCaptureProvider, :capture_command_with_custody, ->(**) { ok }) do
        assert sandbox.preflight!
      end
      assert sandbox.close
    end
  end
end
