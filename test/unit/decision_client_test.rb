require "test_helper"
require "hive/decision_client"

class DecisionClientTest < Minitest::Test
  include HiveTestHelper

  def setup
    @dir = Dir.mktmpdir
    @root = File.join(@dir, "receipts")
    @settings = Hive::Config::DEFAULTS.fetch("decision_model").merge("enabled" => true)
    @key = "test-token"
    @response = fixture("mixed_response")
    @calls = []
    @logs = []
    @transport = ->(**args) { @calls << args.slice(:body, :timeout_sec); @response }
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def fixture(name)
    JSON.parse(File.read(File.expand_path("../fixtures/decisions/#{name}.json", __dir__)))
  end

  def client(settings: @settings, key: @key, transport: @transport, receipt_root: @root, **options)
    Hive::DecisionClient.new(config: { "decision_model" => settings },
                             environment: { "OPENAI_API_KEY" => key }, transport:, receipt_root:,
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
    refute_path_exists @root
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

  def receipts
    Dir.glob(File.join(@root, "*", "*.json"))
  end

  def test_dispatched_outcomes_are_receipted
    [ "timeout", "http_error", "network_error", "response_too_large" ].each do |code|
      failure = Hive::DecisionClient::Transport::Failure.new(code, code == "http_error" ? 403 : nil)
      assert_nil call(client(transport: ->(**) { raise failure }))
    end
    @response["answers"][0]["type"] = "refusal"
    assert_nil call(client)
    @response["answers"] = []
    assert_nil call(client)
    assert_equal 6, receipts.size
    records = receipts.map { |path| JSON.parse(File.read(path)) }
    assert_equal %w[http_error invalid_response network_error refusal response_too_large timeout], records.map { |r| r["error_class"] }.sort
    assert_equal 403, records.find { |r| r["outcome"] == "http_error" }.fetch("http_status")
    assert records.all? { |r| r["answers"].nil? }
  end

  def test_unattributed_default_corpus_replays_offline_after_file_removal
    with_env("HIVE_HOME" => @dir) do
      live = call(client(receipt_root: nil))
      path, = Dir.glob(File.join(@dir, "decision-receipts/v1/unattributed/*/*.json"))
      refute_nil path
      record = JSON.parse(File.read(path))
      %w[project_slug task_slug stage].each { |key| refute record.key?(key) }
      replay = client(receipt_root: nil, replay: true, key: nil, settings: @settings.merge("enabled" => false))
      File.unlink(path)
      assert_equal live, call(replay)
      assert_nil call(client(receipt_root: nil, replay: true))
      assert_equal 1, @calls.size
    end
  end

  def test_replay_rehydrates_secret_looking_templates_from_request
    secret = "ghp_" + "a" * 36
    questions = fixture("questions")
    questions[0]["name"] = secret
    questions[1]["choices"][0]["value"] = secret
    questions[1]["choices"][0]["description"] = secret
    @response["answers"][1]["choice"] = secret
    @response["answers"][1]["probabilities"][1]["value"] = secret
    image = "https://example.org/private-image"
    args = { state: { "private-state" => "private-json" }, images: [ image, "data:image/png;base64,U0VDUkVU" ], questions: }
    live = client.call(**args, project_slug: "   ", task_slug: "round", stage: "patrol-review")
    assert_equal secret, live.dig("answers", "route", "choice")
    bytes = File.read(receipts.fetch(0))
    [ image, "U0VDUkVU", "private-state", "private-json", secret, @key ].each do |sentinel|
      refute_includes bytes + JSON.generate(@logs), sentinel
    end
    assert_includes bytes, "Choose a route"
    assert_equal [ "   ", "round", "patrol-review" ], JSON.parse(bytes).values_at("project_slug", "task_slug", "stage")
    replay = client(replay: true)
    assert_equal live, replay.call(**args)
    assert_nil replay.call(**args.merge(state: "different"))
    assert_nil replay.call(**args.merge(images: []))
    assert_nil replay.call(**args.merge(questions: questions.reverse))
    assert_nil client(replay: true, settings: @settings.merge("model" => "other")).call(**args)
    assert_nil client(replay: true, settings: @settings.merge("max_input_bytes" => 1)).call(**args)
    assert_equal 1, @calls.size
    assert_equal 1, receipts.size
  end

  def test_snapshot_selects_newest_including_failures_and_holds_corruption
    success = call(client)
    first = client(replay: true)
    @response["answers"] = []
    assert_nil call(client)
    assert_nil call(client(replay: true))
    assert_equal "replay_failure_receipt", @logs.last[:event]
    assert_equal success, call(first)
    File.write(receipts.first, "{}")
    corrupt = client(replay: true)
    receipts.each { |path| File.unlink(path) }
    assert_nil call(corrupt)
    assert_equal "replay_corrupt", @logs.last[:event]
    assert_equal success, call(first)
    assert_nil call(client(replay: true))
    assert_equal "replay_miss", @logs.last[:event]
  end

  def test_invalid_attribution_and_post_dispatch_publication_failure
    assert_nil call(client(project_slug: ""))
    assert_equal "store_unavailable", @logs.last[:event]
    assert_nil call(client, stage: {})
    assert_empty @calls
    assert_nil call(client(project_slug: "", replay: true))
    assert_empty receipts
    disrupt = lambda do |**args|
      response = @transport.call(**args)
      Dir.glob(File.join(@root, "*")).each { |digest_dir| Dir.rmdir(digest_dir); File.write(digest_dir, "") }
      response
    end
    assert_nil call(client(transport: disrupt))
    assert_equal "receipt_write_failed", @logs.last[:event]
    assert_equal 1, @calls.size
    assert_empty receipts
  end

  def test_schema_valid_receipt_for_different_question_structure_is_rejected
    assert call(client)
    path = receipts.first
    record = JSON.parse(File.read(path))
    record["questions"][1]["choices"].pop
    File.write(path, JSON.generate(record))
    assert_nil call(client(replay: true))
    assert_equal "replay_corrupt", @logs.last[:event]
  end

  def test_default_log_sink_is_closed_json
    _, err = capture_io { Hive::DecisionClient.new(config: {}).call(state: "private", questions: []) }
    assert_equal({ "event" => "disabled" }, JSON.parse(err))
  end
end
