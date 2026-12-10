require "json"
require "net/http"
require "socket"
require "timeout"
require "uri"
require "hive/verify"

module Hive
  module Verify
    # Target exactly the local runtime sockets selected before launch. Both
    # Docker and Podman expose the Docker-compatible API on a Unix socket.
    # Receipt names are hints; a container's immutable ID and creation-time
    # label are the authority for every removal.
    class ContainerCustody
      LABEL = "hive.verify.run_id"
      STANDALONE_LABEL = "verify.run_id"
      LABELS = [ LABEL, STANDALONE_LABEL ].freeze
      KEYS = { "podman" => "CONTAINER_HOST", "docker" => "DOCKER_HOST" }.freeze
      MAX_RESOURCES = 256
      attr_reader :endpoint

      def self.discover(environment: ENV)
        runtime = environment.fetch("XDG_RUNTIME_DIR", "/run/user/#{Process.uid}")
        defaults = { "podman" => [ File.join(runtime, "podman/podman.sock") ],
                     "docker" => [ File.join(runtime, "docker.sock"), "/var/run/docker.sock" ] }
        selected = {}
        KEYS.each do |engine, key|
          uri = environment[key]
          path = if uri.to_s.empty?
            defaults.fetch(engine).find { |candidate| reachable_socket?(candidate) }
          elsif uri.start_with?("unix:///")
            uri.delete_prefix("unix://")
          else
            raise Hive::ConfigError, "verification requires a local Unix socket for #{engine}"
          end
          selected[engine] = File.realpath(path) if path
        end
        new(selected)
      rescue SystemCallError => e
        raise Hive::ConfigError, "verification container endpoint unavailable: #{e.message}"
      end

      # Inaccessible or inactive, implicitly discovered engines are excluded
      # before launch and their adapter endpoint is disabled. An explicitly
      # configured or already journalled endpoint always fails closed.
      def self.reachable_socket?(path)
        File.socket?(path) && UNIXSocket.open(path) { true }
      rescue Errno::ECONNREFUSED, Errno::ENOENT, Errno::EACCES
        false
      end
      private_class_method :reachable_socket?

      def initialize(endpoint)
        unless endpoint.is_a?(Hash) && (endpoint.keys - KEYS.keys).empty? &&
               endpoint.values.all? { |path| path.is_a?(String) && path.start_with?("/") && !path.include?("\0") }
          raise Hive::ConfigError, "invalid verification container endpoint record"
        end
        @endpoint = endpoint.dup.freeze
      end

      def environment
        # Disable implicit engine selection when no socket was available at
        # admission. A later XDG/HOME change cannot move workloads off-record.
        KEYS.to_h { |engine, key| [ key, "unix://#{endpoint.fetch(engine, '/dev/null')}" ] }
      end

      def owns_listener?(resources:, run_id:, port:)
        Timeout.timeout(15) do
          resources.any? do |resource|
            engine, id = resource.values_at("runtime", "id")
            data = inspect_owned(engine, id, run_id)
            raise AdapterDefectError, "declared verification container absent" unless data
            ports = data.fetch("NetworkSettings").fetch("Ports")
            data.fetch("State").fetch("Running") == true && ports.any? do |guest, mappings|
              guest.end_with?("/tcp") && Array(mappings).any? do |mapping|
                mapping["HostIp"] == "127.0.0.1" && mapping["HostPort"] == port.to_s
              end
            end
          end
        end
      rescue Timeout::Error, KeyError, TypeError => e
        raise Hive::ConfigError, "could not verify container listener ownership: #{e.message}"
      end

      def cleanup!(resources:, run_id:)
        leaked = false
        errors = []
        Timeout.timeout(30) do
          declared = resources.group_by { |resource| resource.fetch("runtime") }
          (endpoint.keys | declared.keys).each do |engine|
            requested = Array(declared[engine]).map { |resource| resource.fetch("id") }
            ids = listed(engine, run_id) | requested
            ids.each do |id|
              # Continue teardown on the other independently owned IDs when one
              # recorded resource is foreign or unverifiable.
              removed = remove_owned(engine, id, run_id)
              leaked ||= removed
            rescue AdapterDefectError, Hive::ConfigError => e
              errors << e
            end
            raise Hive::ConfigError, "verification containers remain after teardown" unless listed(engine, run_id).empty?
          rescue AdapterDefectError, Hive::ConfigError => e
            errors << e
          end
        end
        raise(errors.find { |e| e.is_a?(Hive::ConfigError) } || errors.first) unless errors.empty?
        raise AdapterDefectError, "adapter cleanup left labelled verification containers" if leaked
        true
      rescue Timeout::Error, KeyError, TypeError => e
        raise Hive::ConfigError, "could not verify container teardown: #{e.message}"
      end

      private

      def remove_owned(engine, id, run_id)
        data = inspect_owned(engine, id, run_id)
        return false unless data

        immutable = data.fetch("Id")
        unless immutable.is_a?(String) && immutable.match?(/\A[a-f0-9]{64}\z/)
          raise Hive::ConfigError, "verification container has no immutable ID"
        end
        code, = request(engine, "DELETE", "/containers/#{immutable}?force=true&v=true")
        unless [ 204, 404 ].include?(code) && inspect_owned(engine, immutable, run_id).nil?
          raise Hive::ConfigError, "could not confirm verification container removal"
        end
        true
      end

      def listed(engine, run_id)
        ids = LABELS.flat_map { |label| listed_for_label(engine, label, run_id) }.uniq
        raise Hive::ConfigError, "could not list labelled #{engine} containers" if ids.size > MAX_RESOURCES

        ids
      end

      def listed_for_label(engine, label, run_id)
        filters = JSON.generate("label" => [ "#{label}=#{run_id}" ])
        query = URI.encode_www_form(all: 1, filters: filters, limit: MAX_RESOURCES + 1)
        code, body = request(engine, "GET", "/containers/json?#{query}")
        rows = code == 200 && JSON.parse(body)
        unless rows.is_a?(Array) && rows.size <= MAX_RESOURCES
          raise Hive::ConfigError, "could not list labelled #{engine} containers"
        end
        rows.map { |row| row.fetch("Id") }
      rescue JSON::ParserError, KeyError
        raise Hive::ConfigError, "invalid verification container inventory"
      end

      def inspect_owned(engine, id, run_id)
        unless id.is_a?(String) && id.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z/)
          raise Hive::ConfigError, "invalid verification container identity"
        end
        code, body = request(engine, "GET", "/containers/#{id}/json")
        return if code == 404
        raise Hive::ConfigError, "could not inspect verification container" unless code == 200
        data = JSON.parse(body)
        labels = data.dig("Config", "Labels")
        present = labels.is_a?(Hash) ? LABELS.filter_map { |label| labels[label] if labels.key?(label) } : []
        unless !present.empty? && present.all? { |value| value == run_id }
          raise AdapterDefectError, "declared container is missing its verification run label"
        end
        data
      rescue JSON::ParserError, TypeError
        raise Hive::ConfigError, "invalid verification container inspection"
      end

      def request(engine, method, path)
        socket = endpoint[engine]
        raise Hive::ConfigError, "no recorded #{engine} verification endpoint" unless socket
        UNIXSocket.open(socket) do |io|
          io.write("#{method} #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
          buffered = Net::BufferedIO.new(io, read_timeout: 5, write_timeout: 5)
          response = Net::HTTPResponse.read_new(buffered)
          result = +"".b
          response.reading_body(buffered, true) do
            response.read_body do |chunk|
              raise Hive::ConfigError, "verification container response too large" if result.bytesize + chunk.bytesize > 1_048_576
              result << chunk
            end
          end
          [ response.code.to_i, result ]
        end
      rescue SystemCallError, IOError, Net::HTTPBadResponse, Net::ProtocolError => e
        raise Hive::ConfigError, "#{engine} verification endpoint unavailable: #{e.class}"
      end
    end
  end
end
