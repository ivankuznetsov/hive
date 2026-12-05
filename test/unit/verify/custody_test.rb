require "test_helper"
require "socket"
require "hive/verify/custody"
require "hive/verify/container_custody"

class VerifyCustodyTest < Minitest::Test
  include HiveTestHelper

  def with_anchor
    skip "Linux process-custody check" unless RUBY_PLATFORM.include?("linux")
    Dir.mktmpdir("hive-verify-custody-test") do |dir|
      anchor = Hive::Verify::Custody.start!(receipt_path: File.join(dir, "exit"))
      yield anchor
    ensure
      anchor&.close!
    end
  end

  def execute(anchor, program, *args, **options)
    anchor.run!(argv: [ RbConfig.ruby, "-e", program, *args ], env: {}, chdir: Dir.pwd,
                timeout: 5, **options)
  end

  def test_double_fork_listener_owned_and_reaped_after_adapter_cleanup_leak
    with_anchor do |anchor|
      port = TCPServer.open("127.0.0.1", 0) { |s| s.local_address.ip_port }
      program = <<~'APP'
        require "socket"
        r, w = IO.pipe
        intermediate = fork do
          r.close
          Process.setsid
          fork do
            sock = TCPServer.new("127.0.0.1", Integer(ARGV[0]))
            w.puts Process.pid
            w.close
            sleep
          end
          exit!
        end
        w.close
        puts r.gets
        Process.wait(intermediate)
      APP
      out, _, status = execute(anchor, program, port.to_s)
      assert_equal 0, status
      pid = Integer(out)
      assert anchor.verify_listener!(port)
      assert_match(/descendant/, assert_raises(Hive::Verify::AdapterDefectError) { anchor.close! }.message)
      assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
      TCPServer.open("127.0.0.1", port, &:close)
    end
  end

  def test_foreign_listener_and_unsupported_process_introspection_fail_closed
    with_anchor do |anchor|
      TCPServer.open("127.0.0.1", 0) do |server|
        assert_raises(Hive::Verify::AdapterDefectError) do
          anchor.verify_listener!(server.local_address.ip_port)
        end
        with_replaced_singleton_method(File, :readlines, ->(*) { raise Errno::EACCES }) do
          assert_raises(Hive::ConfigError) { anchor.verify_listener!(server.local_address.ip_port) }
        end
      end
    end
  end

  def test_limits_and_timeout_leave_a_responsive_anchor
    with_anchor do |anchor|
      assert_match(/stdout/, assert_raises(Hive::Verify::AdapterDefectError) {
        execute(anchor, 'print "a" * 1024', stdout_limit: 100)
      }.message)
      assert_match(/stderr/, assert_raises(Hive::Verify::AdapterDefectError) {
        execute(anchor, 'warn "a" * 1024', stderr_limit: 100)
      }.message)
      assert_match(/timed out/, assert_raises(Hive::Verify::AdapterDefectError) {
        execute(anchor, "sleep", timeout: 0.05)
      }.message)
      assert_equal [ "ok", "", 0 ], execute(anchor, 'print "ok"')
    end
  end

  def test_controller_disconnect_reaps_before_returning_a_teardown_receipt
    skip "Linux process-custody check" unless RUBY_PLATFORM.include?("linux")
    Dir.mktmpdir("hive-verify-disconnect") do |dir|
      receipt = File.join(dir, "exit")
      child_id = File.join(dir, "child")
      reader, writer = IO.pipe
      controller = Process.fork do
        reader.close
        anchor = Hive::Verify::Custody.start!(receipt_path: receipt)
        writer.puts(JSON.generate(anchor.identity))
        writer.close
        execute(anchor, "File.write(ARGV[0], Process.pid.to_s); Process.setsid; sleep", child_id, timeout: 60)
        exit! 1
      end
      writer.close
      identity = Timeout.timeout(5) { JSON.parse(reader.gets) }
      Timeout.timeout(5) { sleep 0.01 until File.size?(child_id) }
      Process.kill("KILL", controller)
      Process.waitpid(controller)
      controller = nil
      Timeout.timeout(5) { sleep 0.01 until File.exist?(receipt) }
      assert_equal identity.fetch("custody_anchor_nonce"), File.read(receipt)
      assert_raises(Errno::ESRCH) { Process.kill(0, Integer(File.read(child_id))) }
      Hive::Verify::Custody.reconcile!(identity)
    ensure
      reader&.close
      if controller
        Process.kill("KILL", controller)
        Process.waitpid(controller)
      end
    end
  end

  def test_recovery_reaps_running_anchor_by_its_persisted_identity
    with_anchor do |anchor|
      out, = execute(anchor, "puts(fork { Process.setsid; sleep })")
      Hive::Verify::Custody.reconcile!(anchor.identity)
      assert_raises(Errno::ESRCH) { Process.kill(0, Integer(out)) }
    end
  end
end

class VerifyContainerCustodyTest < Minitest::Test
  include HiveTestHelper

  def with_engine
    Dir.mktmpdir("hive-container-custody") do |root|
      path = File.join(root, "engine.sock")
      server = UNIXServer.new(path)
      state = { exists: true, label: "run1", id: "a" * 64, published_port: "5900", deletes: [] }
      thread = Thread.new do
        loop do
          client = server.accept
          line = client.gets
          while (header = client.gets) && header != "\r\n"
            next
          end
          method, url = line.to_s.split
          code, response = respond(state, method, url)
          body = response ? JSON.generate(response) : ""
          client.write("HTTP/1.1 #{code} Result\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
          client.close
        end
      rescue IOError, Errno::EBADF
        # Test closes its own listener after the last reply.
      end
      custody = Hive::Verify::ContainerCustody.discover(environment: {
        "DOCKER_HOST" => "unix://#{path}", "CONTAINER_HOST" => "unix://#{path}"
      })
      # An adapter can choose either engine. Use a single copy of the test
      # socket as a recorded engine when simulating interrupted launches.
      yield Hive::Verify::ContainerCustody.new(custody.endpoint.slice("docker")), state
    ensure
      server&.close
      thread&.join(2) || thread&.kill
    end
  end

  def respond(state, method, url)
    if url.start_with?("/containers/json?")
      filters = URI.decode_www_form(URI.parse(url).query).to_h.fetch("filters")
      visible = state[:exists] && JSON.parse(filters).fetch("label") == [ "hive.verify.run_id=#{state[:label]}" ]
      [ 200, visible ? [ { "Id" => state[:id] } ] : [] ]
    elsif method == "DELETE"
      state[:deletes] << url
      state[:exists] = false
      [ 204, nil ]
    elsif state[:exists]
      [ 200, { "Id" => state[:id], "Config" => { "Labels" => { "hive.verify.run_id" => state[:label] } },
               "State" => { "Running" => true },
               "NetworkSettings" => { "Ports" => { "80/tcp" => [ { "HostIp" => "127.0.0.1",
                                                                    "HostPort" => state[:published_port] } ] } } } ]
    else
      [ 404, {} ]
    end
  end

  def test_unreported_pre_readiness_workload_reaped_by_label_on_recorded_endpoint
    with_engine do |custody, state|
      assert_match(/left labelled/, assert_raises(Hive::Verify::AdapterDefectError) {
        custody.cleanup!(resources: [], run_id: "run1")
      }.message)
      refute state.fetch(:exists)
      assert_equal 1, state.fetch(:deletes).size
      assert custody.cleanup!(resources: [], run_id: "run1")
    end
  end

  def test_listener_is_bound_to_reported_container_port_and_creation_time_label
    with_engine do |custody, state|
      resource = { "runtime" => "docker", "kind" => "container", "id" => state.fetch(:id) }
      assert custody.owns_listener?(resources: [ resource ], run_id: "run1", port: 5900)
      refute custody.owns_listener?(resources: [ resource ], run_id: "run1", port: 5901)
      state[:label] = "another-run"
      assert_raises(Hive::Verify::AdapterDefectError) do
        custody.cleanup!(resources: [ resource ], run_id: "run1")
      end
      assert_empty state.fetch(:deletes)
    end
  end

  def test_unavailable_recorded_endpoint_is_typed_capability_failure
    custody = Hive::Verify::ContainerCustody.new({ "docker" => "/missing/hive-verify/runtime.sock" })
    assert_raises(Hive::ConfigError) { custody.cleanup!(resources: [], run_id: "run1") }
  end

  def test_anchor_reaps_stopped_daemon_while_cleanup_verb_is_running
    skip "Linux subreaper required" unless RUBY_PLATFORM.include?("linux")

    anchor = Hive::Verify::Custody.start!
    Dir.mktmpdir do |dir|
      pidfile = File.join(dir, "daemon.pid")
      start_daemon = <<~'RUBY'
        pid = Process.spawn(RbConfig.ruby, "-e", "sleep 60", in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true)
        File.write(ARGV.fetch(0), pid.to_s)
      RUBY
      _, err, code = anchor.run!(argv: [ RbConfig.ruby, "-e", start_daemon, pidfile ], env: {}, chdir: dir, timeout: 5)
      assert_equal 0, code, err
      daemon_pid = Integer(File.read(pidfile))

      stop_daemon = <<~'RUBY'
        pid = Integer(ARGV.fetch(0))
        Process.kill("TERM", pid)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
        loop do
          Process.kill(0, pid)
          abort "daemon stayed zombie under subreaper" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          sleep 0.02
        rescue Errno::ESRCH
          break
        end
      RUBY
      _, err, code = anchor.run!(argv: [ RbConfig.ruby, "-e", stop_daemon, daemon_pid.to_s ], env: {}, chdir: dir, timeout: 5)
      assert_equal 0, code, err
    end
    anchor.close!
  ensure
    anchor&.close!
  end
end
