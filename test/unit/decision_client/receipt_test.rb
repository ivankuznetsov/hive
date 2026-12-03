require "test_helper"
require "hive/decision_client/receipt"
require "hive/decision_client/request"

class DecisionClientReceiptTest < Minitest::Test
  Receipt = Hive::DecisionClient::Receipt
  Answers = Hive::DecisionClient::Answers
  Outcome = Struct.new(:outcome, :error_class, :http_status, :actual_model, :answers, keyword_init: true)
  UUID = "12345678-9abc-4def-a012-112233445566"
  TIME = "2026-11-28T01:02:03.456789Z"

  def setup
    dir = File.expand_path("../../fixtures/decisions", __dir__)
    @questions = JSON.parse(File.read(File.join(dir, "questions.json")))
    @wire = JSON.parse(File.read(File.join(dir, "mixed_response.json"))).fetch("answers")
    @outcome = Outcome.new(outcome: "answered", actual_model: "gpt-6-luna", answers: Answers.from_wire(@questions, @wire))
  end

  def test_structure_and_redaction
    token = "sk-" + "x" * 30
    @questions[0]["name"] = token + "-one"
    @questions[1]["name"] = token
    @questions[1]["choices"][1].merge!("value" => token, "description" => token)
    @questions[2]["levels"][1]["description"] = token
    @questions[2]["instructions"] = token
    @outcome.actual_model = token
    receipt = build_receipt(attribution: { "project_slug" => "   ", "task_slug" => token, "stage" => "patrol-review" })
    serialized = JSON.generate(receipt)
    [ token, "STATE-TEXT", "STATE-IMAGE" ].each { |secret| refute_includes serialized, secret }
    assert_includes serialized, "[REDACTED:openai_api_key]"
    assert_includes serialized, "Choose a route."
    assert_equal [ 0, 1, 2 ], receipt.fetch("questions").map { |q| q.fetch("position") }
    assert_equal "   ", receipt.fetch("project_slug")
    assert_equal Time.iso8601(TIME), validate(receipt)
  end

  def test_template_match_ignores_display_and_redaction_versions
    receipt = build_receipt
    receipt["questions"].each { |q| q["name"] = q["instructions"] = "[redacted]" }
    receipt["questions"][1]["choices"].each { |option| option["value"] = "[redacted]" }
    receipt["redaction_version"] = 15
    assert_equal Time.iso8601(TIME), validate(receipt)
    assert Receipt.match!(receipt, @request.questions)
    assert_raises(Receipt::Invalid) { Receipt.match!(receipt, @request.questions.reverse) }
    assert_raises(Receipt::Invalid) { Receipt.match!(receipt, @request.questions.first(1)) }
    receipt["questions"][1]["choices"].pop
    assert_raises(Receipt::Invalid) { Receipt.match!(receipt, @request.questions) }
  end

  def test_each_dispatched_failure_has_a_closed_schema
    {
      "refusal" => [ "refusal", nil ],
      "content_type" => [ "malformed", 200 ], "invalid_json" => [ "malformed", 200 ],
      "invalid_response" => [ "malformed", nil ], "response_too_large" => [ "malformed", 200 ],
      "http_error" => [ "http_error", 429 ], "timeout" => [ "timeout", nil ], "network_error" => [ "network_error", nil ]
    }.each do |error, (outcome, http_status)|
      @outcome = Outcome.new(outcome:, error_class: error, http_status:)
      receipt = build_receipt
      assert_nil receipt.fetch("answers")
      assert_nil receipt.fetch("usage")
      assert_nil receipt.fetch("cost")
      assert_equal outcome, receipt["outcome"]
      refute receipt.key?("project_slug")
      assert_equal Time.iso8601(TIME), validate(receipt)
    end
    @outcome = Outcome.new(outcome: "timeout", error_class: "timeout", answers: [])
    assert_raises(Receipt::Invalid) { build_receipt }
  end

  def test_rejects_unsupported_or_inconsistent_receipt_identity_and_metadata
    receipt = build_receipt
    invalid = {
      "schema" => "other", "schema_version" => 1.0, "redaction_version" => -1,
      "request_digest" => "f" * 64, "attempt_id" => "99999999-9abc-4def-a012-112233445566",
      "timestamp" => "2026-11-31T10:00:00Z", "questions" => [], "answers" => [],
      "requested_model" => "", "actual_model" => nil, "usage" => false, "cost" => false,
      "elapsed_ms" => Float::INFINITY, "outcome" => "unknown", "error_class" => "provider secret",
      "http_status" => 600, "additional" => "field"
    }
    invalid.each do |key, value|
      assert_raises(Receipt::Invalid, key) { validate(receipt.merge(key => value)) }
    end
    [ "yesterdayZ", "2026-11-28T00:00:00+00:00" ].each do |time|
      assert_raises(Receipt::Invalid) { validate(receipt.merge("timestamp" => time)) }
    end
    [ { "task_slug" => "no-project" }, { "project_slug" => "" }, { "project_slug" => 1 } ].each do |bad_attribution|
      assert_raises(Receipt::Invalid) { validate(receipt.merge(bad_attribution)) }
    end
    assert_raises(Receipt::Invalid) { validate(receipt.except("usage")) }
    assert_raises(Receipt::Invalid) do
      validate(receipt.merge("outcome" => "http_error", "error_class" => "http_error", "http_status" => 201, "answers" => nil))
    end
  end

  def test_rejects_bad_question_answer_and_distribution_fields
    receipt = build_receipt
    mutations = [
      ->(r) { r["questions"][0] = 1 },
      ->(r) { r["questions"][0]["type"] = "anything" },
      ->(r) { r["questions"][1]["position"] = 0.0 },
      ->(r) { r["questions"][0].delete("instructions") },
      ->(r) { r["questions"][1]["choices"] = "incorrect" },
      ->(r) { r["questions"][1]["choices"][0]["value"] = 1 },
      ->(r) { r["questions"][2]["levels"][0]["description"] = nil },
      ->(r) { r["answers"][0]["probability"] = 1.1 },
      ->(r) { r["answers"][0]["raw"] = "free text" },
      ->(r) { r["answers"][1]["probabilities"] = {} },
      ->(r) { r["answers"][1]["choice_position"] = -1 },
      ->(r) { r["answers"][2]["probabilities"][0]["value"] = "unknown" },
      ->(r) { r["answers"][2]["probabilities"][0]["position"] = 2 }
    ]
    mutations.each do |change|
      copy = Marshal.load(Marshal.dump(receipt))
      change.call(copy)
      assert_raises(Receipt::Invalid) { validate(copy) }
    end
  end

  def test_replay_validates_numeric_usage_and_cost_projection
    receipt = build_receipt
    counts = {
      "input" => 100, "output" => 0, "cached" => 10, "cache_read" => 10, "cache_write" => 5,
      "reasoning" => 0, "total_tokens" => 100, "classification" => "complete"
    }
    cost = { "coverage" => "complete", "subtotal_usd" => "0.01023", "observed_subtotal_usd" => nil }
    assert_equal Time.iso8601(TIME), validate(receipt.merge("usage" => counts, "cost" => cost))
    [ counts.except("cached"), counts.merge("extra" => 1), counts.merge("input" => "100"), counts.merge("output" => 1),
      counts.merge("cache_read" => 11), counts.merge("cache_write" => 100), counts.merge("reasoning" => 1),
      counts.merge("classification" => "partial") ].each do |bad_counts|
      assert_raises(Receipt::Invalid) { validate(receipt.merge("usage" => bad_counts, "cost" => cost)) }
    end
    [ cost.merge("coverage" => "invalid"), cost.merge("subtotal_usd" => "NaN"),
      cost.merge("coverage" => "unavailable"), cost.merge("observed_subtotal_usd" => "0.1"),
      cost.merge("extra" => "unknown") ].each do |bad_cost|
      assert_raises(Receipt::Invalid) { validate(receipt.merge("usage" => counts, "cost" => bad_cost)) }
    end
    partial = counts.merge("cached" => nil, "cache_read" => nil, "classification" => "partial")
    observed = { "coverage" => "partial", "subtotal_usd" => nil, "observed_subtotal_usd" => "0.0" }
    assert_equal Time.iso8601(TIME), validate(receipt.merge("usage" => partial, "cost" => observed))
    assert_raises(Receipt::Invalid) { validate(receipt.merge("usage" => partial, "cost" => cost)) }
    assert_raises(Receipt::Invalid) { validate(receipt.merge("cost" => observed)) }
    unavailable = { "coverage" => "unavailable", "subtotal_usd" => nil, "observed_subtotal_usd" => nil }
    assert_equal Time.iso8601(TIME), validate(receipt.merge("cost" => unavailable))
  end

  private

  def build_receipt(attribution: {})
    @request = Hive::DecisionClient::Request.new(model: "gpt-6-luna", state: "STATE-TEXT", questions: @questions,
                                                images: [ "https://example.org/STATE-IMAGE.png" ], max_input_bytes: 10_000)
    Receipt.build(request: @request, attempt_id: UUID, timestamp: TIME, requested_model: "gpt-6-luna",
                  outcome: @outcome, elapsed_ms: 120, attribution:, usage: nil, cost: nil)
  end

  def validate(receipt)
    Receipt.validate!(receipt, digest: @request.digest, attempt_id: UUID)
  end
end
