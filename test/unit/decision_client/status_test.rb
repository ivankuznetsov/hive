require "test_helper"
require "hive/decision_client/status"

class DecisionClientStatusTest < Minitest::Test
  def test_key_state_and_local_diagnostic
    defaults = Hive::Config::DEFAULTS.fetch("decision_model")
    {
      nil => [ :unset, "unset" ],
      " \t" => [ :unset, "unset" ],
      "secret-test-value" => [ :present, "present" ],
      "é" * 2048 => [ :present, "present" ],
      "é" * 2048 + "x" => [ :malformed, "present but malformed" ],
      "\u2003" => [ :unset, "unset" ],
      "key\u2003part" => [ :malformed, "present but malformed" ],
      "bad key" => [ :malformed, "present but malformed" ],
      "key\r" => [ :malformed, "present but malformed" ],
      "key\0" => [ :malformed, "present but malformed" ],
      "x" * 4097 => [ :malformed, "present but malformed" ],
      "\xff".b => [ :malformed, "present but malformed" ]
    }.each do |key, (key_state, wording)|
      [ false, true ].each do |enabled|
        config = enabled ? { "decision_model" => defaults.merge("enabled" => true) } : {}
        env = { "OPENAI_API_KEY" => key }.compact
        diagnostic = Hive::DecisionClient::Status.describe(config:, environment: env)
        expected = if key_state == :malformed || (enabled && key_state == :unset)
          "warning"
        elsif enabled
          "present"
        else
          "not_applicable"
        end
        assert_equal expected, diagnostic.status
        assert_includes diagnostic.message, "enabled=#{enabled} model=gpt-6-luna timeout_sec=15 max_input_bytes=1048576"
        wording_with_scope = "#{wording} in this process environment"
        wording_with_scope += "; unverified" unless key_state == :unset
        assert_includes diagnostic.message, "#{wording_with_scope}; service environments not checked"
      end
    end
  end
end
