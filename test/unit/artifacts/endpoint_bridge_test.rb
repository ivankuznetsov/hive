require "test_helper"
require "timeout"
require "hive/artifacts/endpoint_bridge"

class ArtifactsEndpointBridgeTest < Minitest::Test
  include HiveTestHelper

  Bridge = Hive::Artifacts::EndpointBridge

  def test_close_joins_connected_workers_and_releases_private_socket
    TCPServer.open("127.0.0.1", 0) do |server|
      bridge = Bridge.new(server.local_address.ip_port)
      socket = bridge.mount_arguments.fetch(1)
      assert_equal 0o600, File.stat(socket).mode & 0o777
      UNIXSocket.open(socket) do |client|
        upstream = server.accept
        client.write("live")
        assert_equal "live", upstream.read(4)
        Timeout.timeout(5) { bridge.close }
        assert_equal "", client.read
        assert_equal "", upstream.read
        refute_path_exists socket
      ensure
        upstream&.close
      end
    ensure
      bridge&.close
    end
  end

  def test_relay_supports_server_initiated_half_close
    TCPServer.open("127.0.0.1", 0) do |server|
      bridge = Bridge.new(server.local_address.ip_port)
      UNIXSocket.open(bridge.mount_arguments.fetch(1)) do |client|
        upstream = server.accept
        Timeout.timeout(5) do
          upstream.write("done")
          upstream.close_write
          assert_equal "done", client.read
          client.write("ack")
          client.close_write
          assert_equal "ack", upstream.read
        end
      ensure
        upstream&.close
      end
    ensure
      bridge&.close
    end
  end

  def test_capacity_is_bounded_while_existing_streams_are_served
    TCPServer.open("127.0.0.1", 0) do |server|
      bridge = Bridge.new(server.local_address.ip_port)
      clients, servers = [], []
      Timeout.timeout(5) do
        Bridge::MAX_CONNECTIONS.times do
          clients << UNIXSocket.new(bridge.mount_arguments.fetch(1))
          servers << server.accept
        end
        UNIXSocket.open(bridge.mount_arguments.fetch(1)) do |excess|
          assert_equal "", excess.read
        end
        clients.first.write("ping")
        assert_equal "ping", servers.first.read(4)
      end
    ensure
      bridge&.close
      clients&.each(&:close)
      servers&.each(&:close)
    end
  end

  def test_failed_socket_setup_removes_the_private_directory
    path = nil
    original = File.method(:chmod)
    chmod = lambda do |mode, socket|
      next original.call(mode, socket) unless File.socket?(socket)

      path = socket
      raise Errno::EPERM
    end
    assert_raises(Errno::EPERM) do
      with_replaced_singleton_method(File, :chmod, chmod) { Bridge.new(8080) }
    end
    refute_path_exists File.dirname(path)
  end

  def test_forwarder_preserves_the_terminal_command_exit_status
    port = TCPServer.open("127.0.0.1", 0) { |server| server.local_address.ip_port }
    assert_equal 23, Bridge.forward(port, [ RbConfig.ruby, "-e", "exit 23" ])
  end
end
