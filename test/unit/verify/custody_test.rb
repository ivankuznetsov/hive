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
        anchor = Hive::Verify::Custody.start!(receipt_path: receipt, run_id: "disconnect-run", runtime_endpoint: {})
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

  def test_custody_fail_closed_boundaries_and_error_paths
    skip "Linux process-custody check" unless RUBY_PLATFORM.include?("linux")

    original_platform = RUBY_PLATFORM
    prev_verbose = $VERBOSE
    begin
      $VERBOSE = nil
      Object.const_set(:RUBY_PLATFORM, "darwin")
      assert_match(/Linux subreaper/, assert_raises(Hive::ConfigError) { Hive::Verify::Custody.start! }.message)
    ensure
      Object.const_set(:RUBY_PLATFORM, original_platform)
      $VERBOSE = prev_verbose
    end

    # start! cleans up its socket and anchor child when handshake exchange fails.
    custody = Hive::Verify::Custody.new
    custody.define_singleton_method(:exchange) { |*, **| raise Hive::ConfigError, "boom" }
    assert_raises(Hive::ConfigError) { custody.start!(receipt_path: nil, run_id: nil, runtime_endpoint: {}) }

    # verify_listener! handles closed port, transient ENOENT on fd/proc, and malformed /proc/net/tcp.
    with_anchor do |anchor|
      closed_port = TCPServer.open("127.0.0.1", 0) { |s| s.local_address.ip_port }
      assert_match(/not accepting/, assert_raises(Hive::Verify::AdapterDefectError) { anchor.verify_listener!(closed_port) }.message)

      out, = execute(anchor, "puts(fork { Process.setsid; sleep })")
      child_pid = Integer(out)
      assert_operator child_pid, :>, 0
      begin
        TCPServer.open("127.0.0.1", 0) do |server|
          port = server.local_address.ip_port
          with_replaced_singleton_method(File, :readlink, ->(*) { raise Errno::ENOENT }) do
            assert_raises(Hive::Verify::AdapterDefectError) { anchor.verify_listener!(port) }
          end
          real_children = Dir.method(:children)
          with_replaced_singleton_method(Dir, :children, ->(path) { path.end_with?("/fd") ? raise(Errno::ENOENT) : real_children.call(path) }) do
            assert_raises(Hive::Verify::AdapterDefectError) { anchor.verify_listener!(port) }
          end
          with_replaced_singleton_method(File, :readlines, ->(*) { [ "header\n", "short\n" ] }) do
            assert_match(/socket ownership unavailable/, assert_raises(Hive::ConfigError) { anchor.verify_listener!(port) }.message)
          end
        end
      ensure
        Process.kill("KILL", child_pid) rescue nil
        execute(anchor, "begin; loop { Process.kill(0, Integer(ARGV[0])); sleep 0.01 }; rescue Errno::ESRCH; end", child_pid.to_s)
      end

      # Missing executable raises AdapterDefectError from Anchor#run_command!.
      assert_match(/could not start/, assert_raises(Hive::Verify::AdapterDefectError) {
        anchor.run!(argv: [ "/nonexistent/hive-verify-verb" ], env: {}, chdir: Dir.pwd, timeout: 5)
      }.message)
    end

    # anchor_alive?, verify_exit_receipt!, reconcile!, wait_for_anchor!, exchange, Anchor#establish!
    assert_raises(Hive::ConfigError) { Hive::Verify::Custody.anchor_alive?({ "custody_anchor_pid" => 0, "custody_anchor_start_time" => "1" }) }
    with_replaced_singleton_method(File, :read, ->(*) { raise Errno::EACCES }) do
      assert_raises(Hive::ConfigError) { Hive::Verify::Custody.anchor_alive?({ "custody_anchor_pid" => Process.pid, "custody_anchor_start_time" => "1" }) }
    end

    Dir.mktmpdir do |dir|
      receipt = File.join(dir, "exit")
      record = { "custody_anchor_pid" => Process.pid, "custody_anchor_start_time" => "1",
                 "custody_anchor_nonce" => "expected", "custody_anchor_receipt" => receipt }
      assert_match(/unavailable/, assert_raises(Hive::ConfigError) { Hive::Verify::Custody.verify_exit_receipt!(record) }.message)
      File.write(receipt, "wrong")
      assert_match(/mismatch/, assert_raises(Hive::ConfigError) { Hive::Verify::Custody.verify_exit_receipt!(record) }.message)
      File.write(receipt, "expected")

      with_replaced_singleton_method(Hive::Verify::Custody, :anchor_alive?, ->(_) { true }) do
        with_replaced_singleton_method(Process, :kill, ->(*_) { raise Errno::ESRCH }) do
          Hive::Verify::Custody.reconcile!(record)
        end
        ticks = [ 0.0, 100.0 ]
        with_replaced_singleton_method(Process, :kill, ->(*_) { 1 }) do
          with_replaced_singleton_method(Process, :clock_gettime, ->(*_) { ticks.shift || 100.0 }) do
            assert_match(/could not be confirmed/, assert_raises(Hive::ConfigError) { Hive::Verify::Custody.reconcile!(record) }.message)
          end
        end
      end
    end

    instance = Hive::Verify::Custody.new
    instance.instance_variable_set(:@pid, Process.pid)
    with_replaced_singleton_method(Process, :waitpid, ->(*) { raise Errno::ECHILD }) do
      assert_nil instance.send(:wait_for_anchor!)
    end
    with_replaced_singleton_method(Timeout, :timeout, ->(*_, &_) { raise Timeout::Error }) do
      assert_match(/exit unconfirmed/, assert_raises(Hive::ConfigError) { instance.send(:wait_for_anchor!) }.message)
    end
    reader, writer = UNIXSocket.pair
    writer.shutdown(Socket::SHUT_WR)
    instance.instance_variable_set(:@socket, reader)
    assert_match(/disconnected/, assert_raises(Hive::ConfigError) { instance.send(:exchange, { "command" => "ping" }, timeout: 1) }.message)
    reader.close
    writer.close

    bad_anchor = Hive::Verify::Custody::Anchor.new
    bad_anchor.define_singleton_method(:enable_child_subreaper!) { nil }
    bad_anchor.define_singleton_method(:child_subreaper_enabled?) { false }
    assert_match(/could not establish/, assert_raises(Hive::ConfigError) { bad_anchor.send(:establish!, {}) }.message)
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
          body = response.is_a?(String) ? response : (response ? JSON.generate(response) : "")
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
    return state[:override].call(method, url) if state[:override]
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

  def test_standalone_verify_run_id_container_label_and_conflict_rejection
    with_engine do |custody, state|
      resource = { "runtime" => "docker", "kind" => "container", "id" => state.fetch(:id) }
      state[:override] = lambda do |method, url|
        if url.start_with?("/containers/json?")
          filters = URI.decode_www_form(URI.parse(url).query).to_h.fetch("filters")
          visible = state[:exists] && JSON.parse(filters).fetch("label") == [ "verify.run_id=run1" ]
          [ 200, visible ? [ { "Id" => state[:id] } ] : [] ]
        elsif method == "DELETE"
          state[:deletes] << url
          state[:exists] = false
          [ 204, nil ]
        elsif state[:exists]
          [ 200, { "Id" => state[:id], "Config" => { "Labels" => { "verify.run_id" => "run1" } },
                   "State" => { "Running" => true },
                   "NetworkSettings" => { "Ports" => { "80/tcp" => [ { "HostIp" => "127.0.0.1", "HostPort" => "5900" } ] } } } ]
        else
          [ 404, {} ]
        end
      end
      assert custody.owns_listener?(resources: [ resource ], run_id: "run1", port: 5900)
      assert_match(/left labelled/, assert_raises(Hive::Verify::AdapterDefectError) {
        custody.cleanup!(resources: [], run_id: "run1")
      }.message)
      refute state.fetch(:exists)

      # Conflicting hive.verify.run_id and verify.run_id labels fail closed.
      state[:exists] = true
      state[:override] = lambda do |_method, _url|
        [ 200, { "Id" => state[:id], "Config" => { "Labels" => { "hive.verify.run_id" => "run1", "verify.run_id" => "other" } },
                 "State" => { "Running" => true },
                 "NetworkSettings" => { "Ports" => { "80/tcp" => [ { "HostIp" => "127.0.0.1", "HostPort" => "5900" } ] } } } ]
      end
      assert_match(/missing its verification run label/, assert_raises(Hive::Verify::AdapterDefectError) {
        custody.owns_listener?(resources: [ resource ], run_id: "run1", port: 5900)
      }.message)

      # Exceeding MAX_RESOURCES across combined labels fails closed.
      state[:override] = lambda do |_method, url|
        next [ 200, {} ] unless url.start_with?("/containers/json?")

        filters = URI.decode_www_form(URI.parse(url).query).to_h.fetch("filters")
        label = JSON.parse(filters).fetch("label").first
        prefix = label.start_with?("hive.") ? "a" : "b"
        rows = (0...200).map { |idx| { "Id" => format("%s%063x", prefix, idx) } }
        [ 200, rows ]
      end
      assert_match(/could not list/, assert_raises(Hive::ConfigError) { custody.cleanup!(resources: [], run_id: "run1") }.message)
    end
  end

  def test_unavailable_recorded_endpoint_is_typed_capability_failure
    custody = Hive::Verify::ContainerCustody.new({ "docker" => "/missing/hive-verify/runtime.sock" })
    assert_raises(Hive::ConfigError) { custody.cleanup!(resources: [], run_id: "run1") }
  end

  def test_container_custody_validation_and_malformed_engine_responses_fail_closed
    assert_match(/local Unix socket/, assert_raises(Hive::ConfigError) {
      Hive::Verify::ContainerCustody.discover(environment: { "DOCKER_HOST" => "tcp://127.0.0.1:2375" })
    }.message)
    assert_match(/endpoint unavailable/, assert_raises(Hive::ConfigError) {
      Hive::Verify::ContainerCustody.discover(environment: { "DOCKER_HOST" => "unix:///nonexistent/hive-verify.sock" })
    }.message)
    assert_match(/invalid verification container endpoint/, assert_raises(Hive::ConfigError) {
      Hive::Verify::ContainerCustody.new({ "bogus" => "/tmp/x.sock" })
    }.message)

    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "podman"))
      stale = File.join(dir, "podman", "podman.sock")
      UNIXServer.new(stale).close
      discovered = Hive::Verify::ContainerCustody.discover(environment: { "XDG_RUNTIME_DIR" => dir })
      assert_equal "unix:///dev/null", discovered.environment.fetch("CONTAINER_HOST")
    end

    with_engine do |custody, state|
      resource = { "runtime" => "docker", "kind" => "container", "id" => state.fetch(:id) }
      assert_match(/could not verify container teardown/, assert_raises(Hive::ConfigError) {
        custody.cleanup!(resources: [ { "kind" => "container" } ], run_id: "run1")
      }.message)
      assert_match(/invalid verification container identity/, assert_raises(Hive::ConfigError) {
        custody.cleanup!(resources: [ { "runtime" => "docker", "id" => "../bad" } ], run_id: "run1")
      }.message)

      state[:override] = ->(_m, url) { url.start_with?("/containers/json?") ? [ 500, "err" ] : [ 200, {} ] }
      assert_match(/could not list/, assert_raises(Hive::ConfigError) { custody.cleanup!(resources: [], run_id: "run1") }.message)

      state[:override] = ->(_m, url) { url.start_with?("/containers/json?") ? [ 200, "not-json" ] : [ 200, {} ] }
      assert_match(/invalid verification container inventory/, assert_raises(Hive::ConfigError) { custody.cleanup!(resources: [], run_id: "run1") }.message)

      state[:override] = ->(_m, _url) { [ 200, "not-json" ] }
      assert_match(/invalid verification container inspection/, assert_raises(Hive::ConfigError) {
        custody.owns_listener?(resources: [ resource ], run_id: "run1", port: 5900)
      }.message)

      state[:override] = ->(_m, _url) { [ 200, { "Config" => { "Labels" => { "hive.verify.run_id" => "run1" } } } ] }
      assert_match(/listener ownership/, assert_raises(Hive::ConfigError) {
        custody.owns_listener?(resources: [ resource ], run_id: "run1", port: 5900)
      }.message)

      state[:override] = lambda do |_m, url|
        if url.start_with?("/containers/json?")
          [ 200, [ { "Id" => state[:id] } ] ]
        else
          [ 200, { "Id" => "short", "Config" => { "Labels" => { "hive.verify.run_id" => "run1" } } } ]
        end
      end
      assert_match(/no immutable ID/, assert_raises(Hive::ConfigError) { custody.cleanup!(resources: [], run_id: "run1") }.message)

      state[:override] = lambda do |m, url|
        if url.start_with?("/containers/json?")
          [ 200, [ { "Id" => state[:id] } ] ]
        elsif m == "DELETE"
          [ 500, {} ]
        else
          [ 200, { "Id" => state[:id], "Config" => { "Labels" => { "hive.verify.run_id" => "run1" } } } ]
        end
      end
      assert_match(/could not confirm/, assert_raises(Hive::ConfigError) { custody.cleanup!(resources: [], run_id: "run1") }.message)
    end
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
