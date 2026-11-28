require "test_helper"
require "hive/decision_client/answers"

class DecisionClientAnswersTest < Minitest::Test
  Answers = Hive::DecisionClient::Answers

  def setup
    directory = File.expand_path("../../fixtures/decisions", __dir__)
    @questions = JSON.parse(File.read(File.join(directory, "questions.json")))
    @wire = JSON.parse(File.read(File.join(directory, "mixed_response.json"))).fetch("answers")
  end

  def test_sparse_reordered_batch_with_nullable_and_omitted_names
    @wire[2].delete("name")
    positional = Answers.from_wire(@questions, @wire)
    assert_equal({ "position" => 0, "type" => "predicate", "probability" => 0.7 }, positional.first)
    assert_equal 0, positional[1].fetch("choice_position")
    assert_equal [ { "position" => 0, "probability" => 0.3 }, { "position" => 1, "probability" => 0.3 } ],
                 positional[1].fetch("probabilities")
    assert_equal [ 0, 2 ], positional[2].fetch("probabilities").map { |item| item.fetch("position") }
    restored = Answers.restore(@questions, positional)
    assert_equal @questions.map { |question| question.fetch("name") }, restored.keys
    assert_equal({ "type" => "predicate", "probability" => 0.7 }, restored.fetch("ready"))
    assert_equal true, restored.dig("route", "choice")
    assert_equal [ true, "true" ], restored.dig("route", "probabilities").map { |item| item.fetch("value") }
    assert_equal 1.4, restored.dig("severity", "score")
    assert_equal @wire.last.fetch("probabilities").reverse, restored.dig("severity", "probabilities")
  end

  def test_empty_distributions_and_no_probability_sum_assumption
    @wire[1]["probabilities"] = []
    @wire[1]["choice"] = false
    @wire[2]["probabilities"].each { |entry| entry["probability"] = 0.9 }
    restored = Answers.restore(@questions, Answers.from_wire(@questions, @wire))
    assert_equal [], restored.dig("route", "probabilities")
    assert_equal false, restored.dig("route", "choice")
    assert_equal [ 0.9, 0.9 ], restored.dig("severity", "probabilities").map { |item| item["probability"] }
  end

  def test_refused_and_malformed_batches
    assert_raises(Answers::Refusal) { project_with(1, { "type" => "refusal", "name" => "route" }) }
    [ {}, nil, [], @wire.reverse, @wire.first(2), @wire + @wire ].each do |answers|
      assert_raises(Answers::Invalid) { Answers.from_wire(@questions, answers) }
    end
    [ nil, "secret-name", @wire[0].merge("name" => "secret-name"), @wire[0].except("type") ].each do |answer|
      err = assert_raises(Answers::Invalid) { project_with(0, answer) }
      refute_includes err.message, "secret-name"
    end
    assert_raises(Answers::Invalid) { project_with(1, @wire[1].merge("choice" => "unknown")) }
  end

  def test_distribution_entries_require_unique_typed_values_and_level_indices_and_labels
    [ nil, {}, [ nil ], [ {} ], [ { "value" => 1, "probability" => 0.2 } ],
      [ @wire[1]["probabilities"][0] ] * 2, @wire[1]["probabilities"] * 2 ].each do |entries|
      assert_raises(Answers::Invalid) { project_with(1, @wire[1].merge("probabilities" => entries)) }
    end
    [ [ -1, "high" ], [ 3, "high" ], [ "2", "high" ], [ 2.0, "high" ], [ 2, "low" ], [ 2, nil ] ].each do |value, label|
      entry = { "value" => value, "label" => label, "probability" => 1 }
      assert_raises(Answers::Invalid) { project_with(2, @wire[2].merge("probabilities" => [ entry ])) }
    end
    duplicates = [ @wire[2].fetch("probabilities").first ] * 2
    assert_raises(Answers::Invalid) { project_with(2, @wire[2].merge("probabilities" => duplicates)) }
  end

  def test_number_checks_apply_to_live_and_replay
    positional = Answers.from_wire(@questions, @wire)
    [ [ 0, "probability", 1 ], [ 1, "confidence", 1 ], [ 2, "score", 2 ], [ 2, "confidence", 1 ] ].each do |index, key, max|
      [ -0.1, max + 0.1, Float::INFINITY, Float::NAN, nil, "0.5", true ].each do |bad|
        assert_raises(Answers::Invalid) { project_with(index, @wire[index].merge(key => bad)) }
        corrupt = positional.dup
        corrupt[index] = corrupt[index].merge(key => bad)
        assert_raises(Answers::Invalid) { Answers.restore(@questions, corrupt) }
      end
    end
    [ -0.1, 1.5, Float::NAN, nil, false ].each do |bad|
      [ [ @wire, :from_wire ], [ positional, :restore ] ].each do |source, method|
        altered = Marshal.load(Marshal.dump(source))
        altered[2]["probabilities"].first["probability"] = bad
        assert_raises(Answers::Invalid) { Answers.public_send(method, @questions, altered) }
      end
    end
  end

  def test_replay_rejects_inconsistent_positions_and_types
    positional = Answers.from_wire(@questions, @wire)
    [ [ 0, "position", 1 ], [ 0, "position", 0.0 ], [ 0, "type", "choice" ],
      [ 1, "choice_position", -1 ], [ 1, "choice_position", 3 ], [ 1, "choice_position", "0" ],
      [ 2, "probabilities", [ { "probability" => 0.5, "position" => 3 } ] ],
      [ 1, "probabilities", [ { "probability" => 0.5, "position" => 0 } ] * 2 ] ].each do |index, key, value|
      altered = positional.dup
      altered[index] = altered[index].merge(key => value)
      assert_raises(Answers::Invalid) { Answers.restore(@questions, altered) }
    end
    unknown_type = [ @questions.first.merge("type" => "unknown") ]
    unknown_answer = [ positional.first.merge("type" => "unknown") ]
    assert_raises(Answers::Invalid) { Answers.restore(unknown_type, unknown_answer) }
  end

  def test_redacted_display_collisions_still_validate_every_position
    duplicate_display = Marshal.load(Marshal.dump(@questions))
    duplicate_display.each { |q| q["name"] = "[REDACTED]" }
    duplicate_display[1].fetch("choices").each { |option| option["value"] = "[REDACTED]" }
    positional = Answers.from_wire(@questions, @wire)
    assert Answers.restore(duplicate_display, positional)
    positional.first["probability"] = -1
    assert_raises(Answers::Invalid) { Answers.restore(duplicate_display, positional) }
  end

  private

  def project_with(index, answer)
    batch = @wire.dup
    batch[index] = answer
    Answers.from_wire(@questions, batch)
  end
end
