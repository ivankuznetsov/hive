# frozen_string_literal: true

require "test_helper"
require "hive/decision_client/transport"

class DecisionTransportTest < Minitest::Test
  include HiveTestHelper

  Transport = Hive::DecisionClient::Transport

  class Connection
    attr_accessor :use_ssl, :verify_mode, :verify_hostname, :max_retries,
      :open_timeout, :ssl_timeout, :write_timeout, :read_timeout, :response, :on_request
    attr_reader :closed, :requests

    def initialize
      @requests = []
    end

    def start
      yield self
    ensure
      @closed = true
    end

    def request(outgoing)
      @requests << outgoing
      on_request&.call
      yield response
    end
  end

  class Response
    attr_reader :code

    def initialize(parts:, code: "200", type: "application/json", length: nil)
      @parts = parts
      @code = code
      @headers = { "content-type" => type, "content-length" => length }
    end

    def [](name) = @headers[name.downcase]

    def read_body
      @parts.each { |part| yield part }
    end
  end

  def setup
    @connection = Connection.new
    @transport = Transport.new(connection_factory: ->(_host, _port) { @connection })
  end

  def dispatch(transport = @transport, timeout_sec: 5)
    transport.call(body: '{"fixture":1}', key: "local-test-key", timeout_sec:)
  end

  def test_default_factory_preserves_proxy_environment_and_sends_one_verified_post
    @connection.response = Response.new(parts: [ '{"a":', "1}" ], type: "Application/JSON; charset=utf-8")
    connection = @connection
    endpoint = []
    factory = ->(host, port) { endpoint.replace([ host, port ]); connection }
    result = with_replaced_singleton_method(Net::HTTP, :new, factory) { dispatch(Transport.new) }
    assert_equal [ "api.openai.com", 443 ], endpoint

    assert_equal({ "a" => 1 }, result)
    assert_equal 1, @connection.requests.size
    request = @connection.requests.first
    assert_equal "POST", request.method
    assert_equal "/v1/decisions", request.path
    assert request["authorization"] == "Bearer local-test-key"
    assert_equal "application/json", request["content-type"]
    assert_equal "application/json", request["accept"]
    assert_equal '{"fixture":1}', request.body
    assert @connection.use_ssl
    assert @connection.verify_hostname
    assert_equal OpenSSL::SSL::VERIFY_PEER, @connection.verify_mode
    assert_equal 0, @connection.max_retries
    assert @connection.closed
  end

  def test_http_statuses_and_redirects_are_closed_errors
    [ 302, 401, 403, 404, 429, 503 ].each do |status|
      @connection.response = Response.new(parts: nil, code: status.to_s, type: "text/html")
      error = assert_raises(Transport::Failure) { dispatch }
      assert_equal [ "http_error", "http_error", status ], [ error.outcome, error.error_class, error.http_status ]
      assert @connection.closed
    end
    assert_equal 6, @connection.requests.size
  end

  def test_content_type_and_json_must_be_valid
    [
      [ nil, "{}", "content_type" ], [ "text/html", "{}", "content_type" ],
      [ "application/json", "operator-secret", "invalid_json" ],
      [ "application/json", '["operator-secret"]', "invalid_json" ],
      [ "application/json", "{\"x\":\"\xff\"}".b, "invalid_json" ]
    ].each do |type, bytes, code|
      @connection.response = Response.new(type:, parts: [ bytes ])
      error = assert_raises(Transport::Failure) { dispatch }
      assert_equal [ "malformed", code, 200 ], [ error.outcome, error.error_class, error.http_status ]
      assert_nil error.cause
      refute_includes error.message, "operator-secret"
    end
  end

  def test_size_cap_applies_before_body_read_and_while_streaming
    limit = 1_048_576
    accepted = '{"v":"' + "x" * (limit - 8) + '"}'
    @connection.response = Response.new(parts: [ accepted ], length: limit.to_s)
    assert_equal limit - 8, dispatch.fetch("v").bytesize
    [
      Response.new(parts: nil, length: (limit + 1).to_s),
      Response.new(parts: [ accepted, " " ], length: nil)
    ].each do |response|
      @connection.response = response
      error = assert_raises(Transport::Failure) { dispatch }
      assert_equal [ "malformed", "response_too_large", 200 ], [ error.outcome, error.error_class, error.http_status ]
      assert @connection.closed
    end
  end

  def test_deadline_spans_streamed_chunks
    elapsed = 0
    parts = Enumerator.new do |stream|
      [ "{", " ", "}" ].each do |part|
        elapsed += 2
        stream << part
      end
    end
    @connection.response = Response.new(parts:)
    transport = Transport.new(connection_factory: ->(*) { @connection }, clock: -> { elapsed })
    error = assert_raises(Transport::Failure) { dispatch(transport) }
    assert_equal [ "timeout", "timeout" ], [ error.outcome, error.error_class ]
    assert @connection.closed
  end

  def test_wall_deadline_interrupts_a_blocked_exchange
    @connection.on_request = -> { sleep 5 }
    error = assert_raises(Transport::Failure) { dispatch(timeout_sec: 0.03) }
    assert_equal "timeout", error.error_class
    assert @connection.closed
  end

  def test_network_exceptions_have_no_raw_message_or_cause
    [ OpenSSL::SSL::SSLError, IOError, Net::ReadTimeout ].each do |klass|
      @connection.on_request = -> { raise klass, "private-exception-sentinel" }
      error = assert_raises(Transport::Failure) { dispatch }
      assert_equal klass == Net::ReadTimeout ? "timeout" : "network_error", error.outcome
      assert_nil error.cause
      refute_includes error.message, "sentinel"
      assert @connection.closed
    end
  end
end
