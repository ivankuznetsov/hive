require "test_helper"
require "hive/decision_client"

class DecisionClientTest < Minitest::Test
  def setup
    @settings = Hive::Config::DEFAULTS.fetch("decision_model").merge("enabled" => true)
    @key = "test-token"
    @response = fixture("mixed_response")
    @calls = []
    @logs = []
    @transport = ->(**args) { @calls << args.slice(:body, :timeout_sec); @response }
  end

  def fixture(name)
    JSON.parse(File.read(File.expand_path("../fixtures/decisions/#{name}.json", __dir__)))
  end

  def client(settings: @settings, key: @key, transport: @transport, **options)
    Hive::DecisionClient.new(config: { "decision_model" => settings },
                             environment: { "OPENAI_API_KEY" => key }, transport:,
                             logger: ->(event) { @logs << event }, **options)
  end

  def call(client, **options)
    client.call(state: "private-state", questions: fixture("questions"), **options)
  end

  def test_fresh_typed_answers_and_canonical_dispatch
    live = client
    2.times do
      response = call(live)
      assert_equal 0.7, response.dig("answers", "ready", "probability")
      assert_equal true, response.dig("answers", "route", "choice")
      assert_equal 1.4, response.dig("answers", "severity", "score")
      assert_equal "gpt-6-luna", response.fetch("model")
    end
    assert_equal 2, @calls.size
    assert_equal @calls.first, @calls.last
    assert_equal "private-state", JSON.parse(@calls.first.fetch(:body)).fetch("input")
  end

  def test_preflight_rejections_are_private_and_skip_transport
    [ nil, "", " ", "bad key", "key\r", "x\x01", "x" * 4097, "\xff".b ].each do |key|
      assert_nil call(client(key:))
    end
    assert_nil call(client(settings: @settings.merge("enabled" => false)))
    assert_nil call(client(settings: @settings.merge("max_input_bytes" => 1)))
    assert_nil client.call(state: { "secret-name" => 1, :"secret-name" => 2 }, questions: fixture("questions"))
    assert_empty @calls
    bytes = JSON.generate(@logs)
    %w[test-token private-state secret-name bad\ key].each { |value| refute_includes bytes, value }
    assert_includes bytes, "request_too_large"
  end

  def test_refusal_bad_envelope_and_transport_failure_are_closed
    @response["answers"][1] = { "type" => "refusal", "name" => "route" }
    assert_nil call(client)
    [ nil, [], {}, { "answers" => [] }, { "model" => "x", "answers" => false } ].each do |bad|
      @response = bad
      assert_nil call(client)
    end
    assert_nil call(client(transport: ->(**) { raise "private-exception-message" }))
    refute_includes JSON.generate(@logs), "private-exception-message"
  end
end
