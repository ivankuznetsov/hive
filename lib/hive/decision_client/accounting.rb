# frozen_string_literal: true

require "hive/model_pricing"
require "hive/usage_db"

module Hive
  class DecisionClient
    class Accounting
      CORE = %w[input output cached].freeze
      STORABLE = (CORE + %w[cache_read cache_write reasoning]).freeze
      COUNTERS = (STORABLE + %w[total_tokens]).freeze
      UNAVAILABLE = { "coverage" => "unavailable", "subtotal_usd" => nil, "observed_subtotal_usd" => nil }.freeze
      INCLUSION = { input_includes_cache_read: true, input_includes_cache_write: true, output_includes_reasoning: true }.freeze

      attr_reader :usage, :cost

      def initialize(raw_usage:, model:, requested_model:, started_at:, service_tier: nil)
        @model = model || requested_model
        @requested_model = requested_model
        @started_at = started_at
        @usage = normalize(raw_usage)&.freeze
        @cost = estimate(service_tier || "standard").freeze
      end

      def record!(attempt_id:, attribution:, ended_at:, usage_db: UsageDb)
        return unless storable?

        usage_db.record!(
          agent: "openai_decisions", model: @model, actual_model: @model, actual_provider: "openai",
          requested_model: @requested_model, source: "decision-client", session_id: attempt_id,
          project_slug: attribution["project_slug"], task_slug: attribution["task_slug"], stage: nil,
          billing_route: "api", billing_evidence_source: "direct_api_transport",
          started_at: @started_at, ended_at:, **metrics, **INCLUSION
        )
      end

      # Used by receipt admission too. Keep raw-provider coercion and replay
      # on the same count, inclusion, and availability rules.
      def self.valid_usage?(usage)
        return false unless usage.is_a?(Hash) && usage.keys.sort == (COUNTERS + [ "classification" ]).sort
        return false unless COUNTERS.all? { |key| usage[key].nil? || count?(usage[key]) }
        return false if COUNTERS.all? { |key| usage[key].nil? }
        return false unless usage["cached"] == usage["cache_read"]
        return false if usage["input"] && usage["cache_read"].to_i + usage["cache_write"].to_i > usage["input"]
        return false if usage["output"] && usage["reasoning"] && usage["reasoning"] > usage["output"]

        usage["classification"] == classify(usage)
      end

      def self.valid_cost?(cost, usage)
        return false unless cost.is_a?(Hash) && cost.keys.sort == UNAVAILABLE.keys.sort
        return false if cost["coverage"] != "unavailable" && usage&.fetch("output").to_i.positive?
        subtotal, observed = cost.values_at("subtotal_usd", "observed_subtotal_usd")
        case cost["coverage"]
        when "unavailable" then subtotal.nil? && observed.nil?
        when "complete" then usage && usage["classification"] == "complete" && decimal?(subtotal) && observed.nil?
        when "partial" then usage && usage["classification"] != "non_storable" && subtotal.nil? && (observed.nil? || decimal?(observed))
        else false
        end
      end

      def self.classify(metrics)
        return "complete" if CORE.all? { |key| !metrics[key].nil? }
        return "partial" if STORABLE.any? { |key| !metrics[key].nil? }
        "non_storable"
      end

      def self.count?(value)
        value.is_a?(Integer) && value >= 0
      end

      def self.decimal?(value)
        value.is_a?(String) && /\A(?:0|[1-9][0-9]*)\.[0-9]+\z/.match?(value)
      end
      private_class_method :decimal?

      private

      def normalize(raw)
        return unless raw.is_a?(Hash)
        input = raw.fetch("input_tokens_details", {})
        output = raw.fetch("output_tokens_details", {})
        return unless input.is_a?(Hash) && output.is_a?(Hash)
        return unless valid_counters?(raw, %w[input_tokens output_tokens total_tokens]) &&
                      valid_counters?(input, %w[cached_tokens cache_write_tokens]) &&
                      valid_counters?(output, %w[reasoning_tokens])

        values = {
          "input" => raw["input_tokens"], "output" => raw["output_tokens"], "cached" => input["cached_tokens"],
          "cache_read" => input["cached_tokens"], "cache_write" => input["cache_write_tokens"],
          "reasoning" => output["reasoning_tokens"], "total_tokens" => raw["total_tokens"]
        }
        values["classification"] = Accounting.classify(values)
        values if Accounting.valid_usage?(values)
      end

      def valid_counters?(raw, keys)
        keys.all? { |key| !raw.key?(key) || Accounting.count?(raw[key]) }
      end

      def storable?
        @usage && @usage["classification"] != "non_storable"
      end

      def metrics
        @usage.slice(*STORABLE).transform_keys(&:to_sym)
      end

      def estimate(service_tier)
        # Decisions output is free. The shared model card also prices general
        # generation, so it can be used directly only for zero observed output
        # (or an incomplete observation with unknown output).
        return UNAVAILABLE unless storable? && !@usage["output"].to_i.positive?

        estimate = ModelPricing.new.estimate(
          provider: "openai", model: @model, started_at: @started_at.getutc.iso8601(6), **metrics, **INCLUSION,
          pricing_dimensions: { service_tier:, context_tokens: @usage["input"], server_tool_usage: "none" }
        )
        { "coverage" => estimate.fetch(:coverage), "subtotal_usd" => estimate[:subtotal_usd]&.to_s("F"),
          "observed_subtotal_usd" => estimate[:observed_subtotal_usd]&.to_s("F") }
      rescue ModelPricing::CatalogError, SystemCallError
        UNAVAILABLE
      end
    end
  end
end
