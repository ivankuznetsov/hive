require "test_helper"
require "hive/decision_client"

class DecisionClientTest < Minitest::Test
  include HiveTestHelper

  def setup
    @dir = Dir.mktmpdir
    @root = File.join(@dir, "receipts")
    @old_database = Hive::UsageDb.instance_variable_get(:@database)
    @database = Hive::RuntimeControlPlane::Database.new(path: File.join(@dir, "usage.sqlite3")).migrate!
    Hive::UsageDb.database = @database
    @settings = Hive::Config::DEFAULTS.fetch("decision_model").merge("enabled" => true)
    @key = "test-token"
    @response = fixture("mixed_response")
    @calls = []
    @logs = []
    @transport = ->(**args) { @calls << args.slice(:body, :timeout_sec); @response }
  end

  def teardown
    Hive::UsageDb.database = @old_database
    @database.disconnect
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
    assert_empty usage_rows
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
      live = call(client(receipt_root: nil), task_slug: "recorded-task")
      assert_equal "recorded-task", usage_rows.fetch(0)[:task_slug]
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

  def usage_rows
    @database.read { |db| db[:token_usage].order(:started_at).all }
  end

  def test_receipts_share_spend_identity_and_replay_never_counts_again
    data = { project_slug: "my app", task_slug: "task", stage: "patrol-review" }
    2.times { assert_equal "complete", call(client, **data).dig("usage", "classification") }
    records = receipts.map { |path| JSON.parse(File.read(path)) }
    rows = usage_rows
    assert_equal 2, rows.size
    assert_equal records.map { |r| r.fetch("attempt_id") }.sort, rows.map { |r| r.fetch(:session_id) }.sort
    assert_equal [ "openai_decisions", "openai", "gpt-6-luna", "decision-client", "my app", "task", nil, nil, nil,
      100, 0, 10, 10, 20, 1, 1, 1, 1, 1, 0 ],
      rows.first.values_at(:agent, :actual_backend, :actual_model, :source, :project_slug, :task_slug, :stage,
        :attempt_id, :task_generation, :input, :output, :cached, :cache_read, :cache_write, :input_available,
        :output_available, :cached_available, :cache_write_available, :input_includes_cache_write, :cost_available)
    assert_equal "0.0000096", records.first.dig("cost", "subtotal_usd")
    assert_equal 0, Hive::UsageDb.patrol_activity(scope: {})[:agent_spawns]
    assert_equal records.first["usage"], call(client(replay: true)).fetch("usage")
    assert_equal rows, usage_rows
  end

  def test_valid_usage_on_refusal_and_invalid_answers_and_rejected_counters
    @response["answers"][1] = { "type" => "refusal" }
    assert_nil call(client)
    @response["answers"] = []
    assert_nil call(client)
    assert_equal 2, usage_rows.size
    [ [], fixture("mixed_response")["answers"], [ { "type" => "refusal" }, {}, {} ] ].each do |answers|
      @response["answers"] = answers
      [ false, -1, 0.5, "30" ].each do |bad|
        @response["usage"] = { "input_tokens" => bad }
        call(client)
      end
    end
    assert_equal 2, usage_rows.size
    invalid = receipts.map { |path| JSON.parse(File.read(path)) }.select { |r| r["usage"].nil? }
    assert_equal 12, invalid.size
    assert invalid.all? { |r| r.dig("cost", "coverage") == "unavailable" }
  end

  def test_no_storable_usage_preserves_core_availability_until_a_partial_observation
    assert call(client)
    [ nil, {}, { "total_tokens" => 42 }, { "total_tokens" => "42" } ].each do |usage|
      @response["usage"] = usage
      result = call(client)
      if usage == { "total_tokens" => 42 }
        assert_equal "non_storable", result.dig("usage", "classification")
      else
        assert_nil result["usage"]
      end
    end
    [ "timeout", "http_error", "network_error" ].each do |code|
      error = Hive::DecisionClient::Transport::Failure.new(code, code == "http_error" ? 429 : nil)
      assert_nil call(client(transport: ->(**) { raise error }))
    end
    assert_equal 1, usage_rows.size
    aggregate = Hive::UsageDb.aggregate(scope: {}).fetch(:total)
    aggregate.each_value { |bucket| refute_equal false, bucket[:cached_available] }
    @response["usage"] = { "input_tokens" => 15, "output_tokens" => 0 }
    assert_equal "partial", call(client).dig("usage", "classification")
    assert_equal [ 1, 1, 0 ], usage_rows.last.values_at(:input_available, :output_available, :cached_available)
    assert_equal false, Hive::UsageDb.aggregate(scope: {}).dig(:total, :all, :cached_available)
  end

  def test_accounting_survives_failed_publish_and_usage_store_failure_is_independent
    broken_db = Object.new
    def broken_db.record!(**) = raise("private-db-error")
    assert call(client(usage_db: broken_db))
    assert_includes @logs.map { |e| e[:event] }, "usage_store_unavailable"

    create = Hive::AtomicFile.method(:create)
    fail_receipt = lambda do |path, *args, **kwargs|
      raise Errno::ENOSPC if path.end_with?(".json")
      create.call(path, *args, **kwargs)
    end
    with_replaced_singleton_method(Hive::AtomicFile, :create, fail_receipt) do
      assert_nil call(client(usage_db: broken_db))
      assert_nil call(client)
      @response["usage"] = { "input_tokens" => 0, "output_tokens" => 0 }
      assert_nil call(client)
      @response["usage"] = { "total_tokens" => 42 }
      assert_nil call(client)
    end
    assert_equal 1, receipts.size
    assert_equal [ 1, 0 ], usage_rows.map { |row| row[:cached_available] }
    assert_equal [ 1, 1 ], usage_rows.map { |row| row[:output_available] }
    assert_equal 4, @logs.count { |e| e[:event] == "receipt_write_failed" }
    refute_includes JSON.generate(@logs), "private-db-error"
  end
end
