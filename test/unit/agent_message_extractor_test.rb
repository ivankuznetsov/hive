require "test_helper"
require "hive/agent/message_extractor"
require "hive/agent_profile"
require "hive/agent_support/grok"
require "hive/agent_support/pi"

class AgentMessageExtractorTest < Minitest::Test
  def test_extracts_claude_result_message
    assert_equal "Final title",
                 Hive::Agent::MessageExtractor.extract({ "type" => "result", "result" => "Final title" })
  end

  def test_extracts_codex_item_completed_message
    event = {
      "type" => "item.completed",
      "item" => {
        "type" => "agent_message",
        "content" => [ { "type" => "output_text", "text" => "Codex title" } ]
      }
    }
    assert_equal "Codex title", Hive::Agent::MessageExtractor.extract(event)
  end

  def test_extracts_from_json_line
    line = JSON.generate("type" => "agent_message", "text" => "Line title")
    assert_equal "Line title", Hive::Agent::MessageExtractor.extract(line)
  end

  def test_extracts_claude_assistant_content_and_rejects_malformed_messages
    assert_nil Hive::Agent::MessageExtractor.extract({
      "type" => "assistant", "message" => "not-a-hash"
    })
    assert_equal "assistant content", Hive::Agent::MessageExtractor.extract({
      "type" => "assistant",
      "message" => {
        "content" => [ { "type" => "text", "text" => "assistant content" } ]
      }
    })
  end

  def test_extracts_grok_text_chunk_without_stripping_significant_space
    event = { "type" => "text", "data" => " a summary" }

    assert_equal " a summary", Hive::Agent::MessageExtractor.extract(event)
    assert Hive::Agent::MessageExtractor.streaming_text_event?(event)
  end

  def test_grok_terminal_output_requires_an_explicit_profile_protocol
    event = {
      "type" => "end",
      "structuredOutput" => { "files" => { "result.md" => "done\n" } }
    }

    assert_nil Hive::Agent::MessageExtractor.extract(event)
    refute Hive::Agent::MessageExtractor.sensitive_payload_event?(event)
    assert_equal(
      JSON.generate(event.fetch("structuredOutput")),
      Hive::Agent::MessageExtractor.extract(
        event, structured_output_protocol: Hive::AgentSupport::Grok
      )
    )
    assert Hive::Agent::MessageExtractor.sensitive_payload_event?(
      event,
      structured_output_protocol: Hive::AgentSupport::Grok
    )
  end

  def test_pi_terminal_output_extracts_the_last_assistant_text_only_for_pi
    event = {
      "type" => "agent_end",
      "messages" => [
        { "role" => "assistant", "content" => [ { "type" => "text", "text" => "draft" } ] },
        { "role" => "toolResult", "content" => [ { "type" => "text", "text" => "tool data" } ] },
        {
          "role" => "assistant",
          "content" => [
            { "type" => "thinking", "thinking" => "private reasoning" },
            { "type" => "text", "text" => '{"files":{"result.md":"done\\n"}}' }
          ]
        }
      ]
    }

    assert_nil Hive::Agent::MessageExtractor.extract(event)
    refute Hive::Agent::MessageExtractor.sensitive_payload_event?(event)
    assert_equal(
      '{"files":{"result.md":"done\\n"}}',
      Hive::Agent::MessageExtractor.extract(
        event,
        structured_output_protocol: Hive::AgentSupport::Pi
      )
    )
    assert Hive::Agent::MessageExtractor.sensitive_payload_event?(
      event,
      structured_output_protocol: Hive::AgentSupport::Pi
    )
  end

  def test_custom_profile_resolves_the_pi_terminal_protocol
    profile = Hive::AgentProfile.new(
      name: :custom,
      bin_default: "custom-agent",
      headless_flag: "-p",
      version_flag: "--version",
      skill_syntax_format: "/%{skill}",
      structured_output_protocol: :pi_agent_end
    )
    event = {
      "type" => "agent_end",
      "messages" => [
        {
          "role" => "assistant",
          "content" => [ { "type" => "text", "text" => "done" } ]
        }
      ]
    }

    support = Hive::AgentSupport.for_protocol(profile.structured_output_protocol)

    assert_same Hive::AgentSupport::Pi, support
    assert_equal "done", Hive::Agent::MessageExtractor.extract(
      event, structured_output_protocol: support
    )
  end

  def test_strict_pi_terminal_output_invalidates_a_missing_assistant_message
    accumulator = Hive::Agent::MessageExtractor::Accumulator.new(
      max_bytes: 256,
      structured_output_protocol: Hive::AgentSupport::Pi,
      require_terminal_structured_output: true
    )

    accumulator.observe({ "type" => "agent_end", "messages" => [] })

    assert_nil accumulator.value
    assert_equal :structured_invalid, accumulator.source
  end

  def test_strict_grok_terminal_output_invalidates_the_preceding_stream
    accumulator = Hive::Agent::MessageExtractor::Accumulator.new(
      max_bytes: 256,
      structured_output_protocol: Hive::AgentSupport::Grok,
      require_terminal_structured_output: true
    )
    accumulator.observe({
      "type" => "text",
      "data" => '{"files":{"result.md":"stale but schema-valid\n"}}'
    })
    accumulator.observe({ "type" => "end", "structuredOutput" => nil })

    assert_nil accumulator.value
    assert_equal :structured_invalid, accumulator.source
    refute accumulator.truncated?
  end

  def test_accumulator_replaces_streaming_text_with_complete_result
    accumulator = Hive::Agent::MessageExtractor::Accumulator.new(max_bytes: 64)
    accumulator.observe({ "type" => "text", "data" => "streamed " })
    accumulator.observe({ "type" => "text", "data" => "draft" })
    accumulator.observe({ "type" => "result", "result" => "Complete result" })

    assert_equal "Complete result", accumulator.value
    assert_equal :structured, accumulator.source
    refute accumulator.truncated?
  end

  def test_accumulator_replaces_streaming_text_with_complete_item
    accumulator = Hive::Agent::MessageExtractor::Accumulator.new(max_bytes: 64)
    accumulator.observe({ "type" => "text", "data" => "streamed " })
    accumulator.observe({ "type" => "text", "data" => "draft" })
    accumulator.observe({
      "type" => "item.completed",
      "item" => {
        "type" => "agent_message",
        "content" => [ { "type" => "output_text", "text" => "Complete item" } ]
      }
    })

    assert_equal "Complete item", accumulator.value
    assert_equal :structured, accumulator.source
    refute accumulator.truncated?
  end

  def test_accumulator_never_exposes_truncated_structured_message_as_complete
    accumulator = Hive::Agent::MessageExtractor::Accumulator.new(max_bytes: 5)
    accumulator.observe({ "type" => "text", "data" => "abc" })
    accumulator.observe({ "type" => "text", "data" => "def" })

    assert_nil accumulator.value
    assert_equal :structured_truncated, accumulator.source
    assert accumulator.truncated?

    accumulator.observe({ "type" => "text", "data" => "ghi" })

    assert_nil accumulator.value
    assert_equal :structured_truncated, accumulator.source

    accumulator.observe({ "type" => "result", "result" => "abcdef" })

    assert_nil accumulator.value
    assert_equal :structured_truncated, accumulator.source

    accumulator.observe({ "type" => "result", "result" => "exact" })

    assert_equal "exact", accumulator.value
    assert_equal :structured, accumulator.source
    refute accumulator.truncated?
  end

  def test_accumulator_keeps_bounded_plain_tail
    plain = Hive::Agent::MessageExtractor::Accumulator.new(max_bytes: 5)
    plain.observe(nil, raw_line: "abcdef")

    assert_equal "bcdef", plain.value
    assert_equal :plain, plain.source
    refute plain.truncated?
  end

  def test_accumulator_keeps_plain_tail_valid_when_byte_limit_splits_utf8
    plain = Hive::Agent::MessageExtractor::Accumulator.new(max_bytes: 3)
    plain.observe(nil, raw_line: "abααα")

    assert_equal "α", plain.value
    assert_predicate plain.value, :valid_encoding?
    assert_equal :plain, plain.source
  end

  def test_budget_failure_omits_an_invalid_observed_cost
    failure = Hive::AgentSupport.for(:claude)::Stream.failure(
      "type" => "result",
      "subtype" => "error_max_budget_usd",
      "total_cost_usd" => "not-a-number"
    )

    assert_equal "budget_exhausted", failure.fetch(:origin)
    refute failure.key?(:observed_cost_usd)
  end

  def test_accumulator_rejects_invalid_max_bytes
    [ nil, 0, -1, -64, "262144", 262_144.5, true, false ].each do |invalid|
      error = assert_raises(ArgumentError, "expected #{invalid.inspect} to fail") do
        Hive::Agent::MessageExtractor::Accumulator.new(max_bytes: invalid)
      end
      assert_match(/positive Integer/, error.message)
    end
  end

  def test_accumulator_enforces_exact_and_utf8_byte_boundaries_at_custom_256kib_cap
    limit = 256 * 1024
    exact_ascii = "a" * limit
    over_ascii = "a" * (limit + 1)

    exact = Hive::Agent::MessageExtractor::Accumulator.new(max_bytes: limit)
    exact.observe({ "type" => "item.completed", "item" => { "type" => "agent_message", "text" => exact_ascii } })
    assert_equal exact_ascii, exact.value
    assert_equal :structured, exact.source
    refute exact.truncated?

    over = Hive::Agent::MessageExtractor::Accumulator.new(max_bytes: limit)
    over.observe({ "type" => "item.completed", "item" => { "type" => "agent_message", "text" => over_ascii } })
    assert_nil over.value
    assert_equal :structured_truncated, over.source
    assert over.truncated?

    # Multi-byte UTF-8: character count is below limit, byte count hits exact limit vs limit + 1.
    utf8_exact = ("a" * (limit - 4)) + "🚀"
    assert_equal limit, utf8_exact.bytesize
    assert_operator utf8_exact.length, :<, limit

    acc_utf8_exact = Hive::Agent::MessageExtractor::Accumulator.new(max_bytes: limit)
    acc_utf8_exact.observe({ "type" => "result", "result" => utf8_exact })
    assert_equal utf8_exact, acc_utf8_exact.value
    assert_equal :structured, acc_utf8_exact.source
    refute acc_utf8_exact.truncated?

    utf8_over = ("a" * (limit - 3)) + "🚀"
    assert_equal limit + 1, utf8_over.bytesize
    assert_operator utf8_over.length, :<, limit

    acc_utf8_over = Hive::Agent::MessageExtractor::Accumulator.new(max_bytes: limit)
    acc_utf8_over.observe({ "type" => "result", "result" => utf8_over })
    assert_nil acc_utf8_over.value
    assert_equal :structured_truncated, acc_utf8_over.source
    assert acc_utf8_over.truncated?

    # Streaming multi-byte boundary: crossing max_bytes fails closed without slicing mid-character.
    stream_over = Hive::Agent::MessageExtractor::Accumulator.new(max_bytes: limit)
    stream_over.observe({ "type" => "text", "data" => "a" * (limit - 2) })
    stream_over.observe({ "type" => "text", "data" => "€" })
    assert_nil stream_over.value
    assert_equal :structured_truncated, stream_over.source
    assert stream_over.truncated?
  end
end
