require "fileutils"
require "socket"
require "tmpdir"

module Hive
  module Artifacts
    # The same relay runs on either side of the network namespace. Each side
    # has a fixed listener and a fixed upstream. The wire carries bytes only.
    class EndpointBridge
      SOCKET_PATH = "/run/hive-evidence/endpoint.sock"
      FORWARDER_PATH = "/run/hive-evidence/forwarder.rb"
      MAX_CONNECTIONS = 16

      class Relay
        def initialize(listener, &connect)
          @listener = listener
          @connect = connect
          @lock = Mutex.new
          @connections = {}
          @thread = Thread.new { accept_connections }
        end

        def close
          @listener.close
          @thread.join
          workers = @lock.synchronize do
            @closed = true
            @connections.each_value do |sockets|
              sockets.each do |socket|
                socket.shutdown unless socket.closed?
              rescue Errno::ENOTCONN, IOError
                # Worker already disconnected.
              end
            end
            @connections.keys
          end
          workers.each(&:join)
        end

        private

        def accept_connections
          loop do
            client = @listener.accept
            @lock.synchronize do
              if @connections.size < MAX_CONNECTIONS
                worker = Thread.new(client) { |socket| relay(socket) }
                @connections[worker] = [ client ]
              else
                client.close
              end
            end
          end
        rescue IOError, Errno::EBADF
          raise unless @listener.closed?
        end

        def relay(client)
          upstream = @connect.call
          @lock.synchronize do
            return if @closed
            @connections.fetch(Thread.current) << upstream
          end
          upload = Thread.new { copy(client, upstream) }
          copy(upstream, client)
          upload.join
        rescue IOError, SystemCallError
          # The upstream may disappear during a request or verification stop.
        ensure
          upstream&.close
          client.close
          upload&.join
          @lock.synchronize { @connections.delete(Thread.current) }
        end

        def copy(source, destination)
          IO.copy_stream(source, destination)
          destination.close_write
        rescue IOError, SystemCallError
          # Peer closed its half of the connection.
        end
      end

      def initialize(port)
        @port = port
        @root = Dir.mktmpdir("hive-ep-", "/tmp")
        @socket_path = File.join(@root, "endpoint.sock")
        listener = UNIXServer.new(@socket_path)
        File.chmod(0o600, @socket_path)
        @relay = Relay.new(listener) { Socket.tcp("127.0.0.1", @port, connect_timeout: 2) }
      rescue StandardError
        listener&.close
        close
        raise
      end

      def mount_arguments
        [ "--ro-bind", @socket_path, SOCKET_PATH, "--ro-bind", __FILE__, FORWARDER_PATH ]
      end

      def wrap(ruby, command)
        [ ruby, "--disable-gems", "-r", FORWARDER_PATH, "-e",
          "exit Hive::Artifacts::EndpointBridge.forward(ARGV.shift, ARGV)", "--", @port.to_s, *command ]
      end

      def close
        @relay&.close
      ensure
        FileUtils.remove_entry_secure(@root) if @root && File.directory?(@root)
      end

      def self.forward(port, argv)
        listener = TCPServer.new("127.0.0.1", Integer(port))
        relay = Relay.new(listener) { UNIXSocket.new(SOCKET_PATH) }
        command, *args = argv
        pid = Process.spawn([ command, command ], *args)
        _, status = Process.waitpid2(pid)
        status.exitstatus || 128 + status.termsig
      ensure
        relay&.close
      end
    end
  end
end
