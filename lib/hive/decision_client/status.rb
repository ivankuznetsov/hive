require "hive/config"

module Hive
  class DecisionClient
    module Status
      Diagnostic = Data.define(:model, :status, :message)
      KEY_DESCRIPTIONS = {
        unset: "unset in this process environment; service environments not checked",
        present: "present in this process environment; unverified; service environments not checked",
        malformed: "present but malformed in this process environment; unverified; service environments not checked"
      }.freeze

      module_function

      def describe(config:, environment:)
        settings = config.fetch("decision_model", Config::DEFAULTS.fetch("decision_model"))
        enabled = settings.fetch("enabled")
        model = settings.fetch("model")
        key = key_state(environment["OPENAI_API_KEY"])
        status = if key == :malformed || (enabled && key == :unset)
          "warning"
        elsif enabled
          "present"
        else
          "not_applicable"
        end
        message = "enabled=#{enabled} model=#{model} timeout_sec=#{settings.fetch('timeout_sec')} " \
                  "max_input_bytes=#{settings.fetch('max_input_bytes')} OPENAI_API_KEY #{KEY_DESCRIPTIONS.fetch(key)}"
        Diagnostic.new(model:, status:, message:)
      end

      def key_state(value)
        return :unset if value.nil?
        return :malformed unless value.is_a?(String)
        text = value.dup.force_encoding(Encoding::UTF_8)
        return :malformed unless text.valid_encoding?
        return :unset if text.match?(/\A[[:space:]]*\z/)
        return :malformed if text.bytesize > 4096 || text.match?(/[[:space:]\x00-\x1f\x7f]/)
        :present
      end
    end
  end
end
