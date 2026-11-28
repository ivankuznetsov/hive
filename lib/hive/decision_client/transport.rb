# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "timeout"

module Hive
  class DecisionClient
    class Transport
      MAX_RESPONSE_BYTES = 1_048_576
      CLOCK = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      # Net::HTTP's two-argument constructor honors the environment proxy.
      CONNECTION = ->(host, port) { Net::HTTP.new(host, port) }

      class Failure < StandardError
        OUTCOMES = {
          "content_type" => "malformed", "invalid_json" => "malformed",
          "response_too_large" => "malformed", "http_error" => "http_error",
          "timeout" => "timeout", "network_error" => "network_error"
        }.freeze

        attr_reader :outcome, :error_class, :http_status

        def initialize(error_class, http_status = nil)
          @outcome = OUTCOMES.fetch(error_class)
          @error_class = error_class
          @http_status = http_status
          super(error_class)
        end
      end

      def initialize(connection_factory: CONNECTION, clock: CLOCK)
        @connection_factory = connection_factory
        @clock = clock
      end

      def call(body:, key:, timeout_sec:)
        status = nil
        deadline = @clock.call + timeout_sec
        document = nil
        # Socket timeouts apply per operation. Bound DNS, TLS, writes and all
        # reads together, including peers that trickle response headers.
        Timeout.timeout(timeout_sec) do
          connection = @connection_factory.call("api.openai.com", 443)
          connection.use_ssl = true
          connection.verify_mode = OpenSSL::SSL::VERIFY_PEER
          connection.verify_hostname = true
          connection.max_retries = 0
          connection.open_timeout = connection.ssl_timeout = timeout_sec
          connection.read_timeout = connection.write_timeout = timeout_sec
          request = Net::HTTP::Post.new("/v1/decisions", {
            "Authorization" => "Bearer #{key}", "Accept" => "application/json",
            "Content-Type" => "application/json", "Accept-Encoding" => "identity"
          })
          request.body = body
          connection.start do |http|
            check_deadline!(deadline)
            http.request(request) do |response|
              status = response.code.to_i
              raise Failure.new("http_error", status) unless status.between?(200, 299)
              document = read_document(response, status, deadline)
            end
          end
          check_deadline!(deadline)
        end
        document
      rescue Failure
        raise
      rescue Timeout::Error
        raise Failure.new("timeout", status), cause: nil
      rescue StandardError
        raise Failure.new("network_error", status), cause: nil
      end

      private

      def read_document(response, status, deadline)
        media_type = response["content-type"].to_s.split(";", 2).first.to_s.strip.downcase
        raise Failure.new("content_type", status) unless media_type == "application/json"

        length = Integer(response["content-length"].to_s, exception: false)
        raise Failure.new("response_too_large", status) if length && length > MAX_RESPONSE_BYTES

        bytes = +"".b
        response.read_body do |part|
          check_deadline!(deadline)
          raise Failure.new("response_too_large", status) if bytes.bytesize + part.bytesize > MAX_RESPONSE_BYTES
          bytes << part
        end
        raise Failure.new("invalid_json", status) unless bytes.force_encoding(Encoding::UTF_8).valid_encoding?
        document = JSON.parse(bytes, allow_duplicate_key: false)
        raise Failure.new("invalid_json", status) unless document.is_a?(Hash)
        document
      rescue JSON::ParserError
        raise Failure.new("invalid_json", status), cause: nil
      end

      def check_deadline!(deadline)
        raise Timeout::Error if @clock.call >= deadline
      end
    end
  end
end
