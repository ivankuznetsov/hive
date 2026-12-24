require "digest"
require "json"
require "time"
require "hive/plan_review"
require "hive/plan_review/identity"

module Hive
  module PlanReview
    class Finding
      CLASSIFICATIONS = %w[safe_auto gated_auto manual fyi].freeze
      LIFECYCLES = %w[open approved answered declined incorporated verified resolved waived].freeze
      RESOLVED_LIFECYCLES = %w[verified resolved waived].freeze
      RISKS = %w[low medium high critical].freeze
      KEYS = %w[
        fingerprint source classification risk title description evidence lifecycle display_order
        decision_id answer incorporated_at verified_at verified_candidate_digest decline_relation
      ].freeze
      EVIDENCE_KEYS = %w[path start_line end_line anchor_digest excerpt].freeze

      attr_reader :data

      def self.build(attributes)
        new(attributes)
      end

      def initialize(attributes)
        @data = stringify(attributes)
        validate!
        expected = self.class.fingerprint_for(@data)
        supplied = @data["fingerprint"]
        if supplied && supplied != expected
          raise InvalidRecord, "finding fingerprint does not match semantic evidence"
        end
        @data["fingerprint"] = expected
        Hive::PlanReview.deep_freeze(@data)
        freeze
      end

      def fingerprint = data.fetch("fingerprint")
      def classification = data.fetch("classification")
      def lifecycle = data.fetch("lifecycle")
      def declined? = lifecycle == "declined"
      def resolved? = RESOLVED_LIFECYCLES.include?(lifecycle) || (declined? && !self["verified_at"].nil?)
      def verified_on?(digest) = !self["verified_at"].nil? && self["verified_candidate_digest"] == digest
      # A decision blocker is narrower than an unresolved finding: approved,
      # answered, and incorporated findings still need revision/verification,
      # but no longer await operator authority.
      def self.blocking?(classification:, lifecycle:)
        %w[gated_auto manual].include?(classification.to_s) && lifecycle.to_s == "open"
      end
      def blocking? = self.class.blocking?(classification:, lifecycle:)
      def to_h = JSON.parse(JSON.generate(data))

      def [](key)
        data[key.to_s]
      end

      def self.fingerprint_for(data)
        semantic = {
          "source" => data.fetch("source").to_s.strip,
          "classification" => data.fetch("classification").to_s,
          "risk" => data.fetch("risk").to_s,
          "evidence" => data.fetch("evidence").slice(
            "path", "start_line", "end_line", "anchor_digest"
          )
        }
        "prf-#{Digest::SHA256.hexdigest(JSON.generate(Identity.normalize(semantic)))}"
      end

      private

      def validate!
        unknown = data.keys - KEYS
        raise InvalidRecord, "finding has unknown fields: #{unknown.sort.join(', ')}" unless unknown.empty?

        %w[source title description].each do |key|
          value = data[key]
          unless value.is_a?(String) && !value.strip.empty?
            raise InvalidRecord, "finding #{key} must be a non-empty string"
          end
        end
        unless CLASSIFICATIONS.include?(data["classification"])
          raise InvalidRecord, "finding classification must be one of #{CLASSIFICATIONS.inspect}"
        end
        unless RISKS.include?(data["risk"])
          raise InvalidRecord, "finding risk must be one of #{RISKS.inspect}"
        end
        unless LIFECYCLES.include?(data["lifecycle"])
          raise InvalidRecord, "finding lifecycle must be one of #{LIFECYCLES.inspect}"
        end
        unless data["display_order"].is_a?(Integer) && data["display_order"].positive?
          raise InvalidRecord, "finding display_order must be a positive integer"
        end
        validate_disposition!
        validate_evidence!
        validate_decline_relation! if data.key?("decline_relation")
      end

      def validate_decline_relation!
        relation = data["decline_relation"]
        return if relation == "unrelated"
        unless relation.is_a?(Hash) && (relation.keys - %w[finding_fingerprint evidence_delta]).empty? &&
               relation["finding_fingerprint"].to_s.match?(/\Aprf-[0-9a-f]{64}\z/) &&
               (!relation.key?("evidence_delta") || relation["evidence_delta"].is_a?(String))
          raise InvalidRecord, "invalid decline_relation: supply unrelated or a declined fingerprint with optional evidence_delta"
        end
      end

      def validate_disposition!
        if !declined?
          raise InvalidRecord, "only a decline carries an attested digest" if data.key?("verified_candidate_digest")
          return
        end
        unless classification == "gated_auto" && self["decision_id"].to_s.match?(/\Aprd-[0-9a-f]{64}\z/)
          raise InvalidRecord, "a declined gated finding requires a decision id"
        end
        %w[incorporated_at verified_at].each do |key|
          Time.iso8601(data[key]) if data.key?(key)
        rescue ArgumentError, TypeError
          raise InvalidRecord, "decline #{key} must be ISO-8601"
        end
        return unless data.key?("verified_at") || data.key?("verified_candidate_digest")

        unless self["incorporated_at"] && self["verified_at"] &&
               self["verified_candidate_digest"].is_a?(String) && self["verified_candidate_digest"].match?(/\A[0-9a-f]{64}\z/)
          raise InvalidRecord, "decline attestation requires incorporation, verification time and a candidate digest"
        end
      end

      def validate_evidence!
        evidence = data["evidence"]
        raise InvalidRecord, "finding evidence must be a mapping" unless evidence.is_a?(Hash)

        unknown = evidence.keys - EVIDENCE_KEYS
        raise InvalidRecord, "finding evidence has unknown fields: #{unknown.sort.join(', ')}" unless unknown.empty?
        unless evidence["path"].is_a?(String) && !evidence["path"].empty? &&
               evidence["start_line"].is_a?(Integer) && evidence["start_line"].positive? &&
               evidence["end_line"].is_a?(Integer) && evidence["end_line"] >= evidence["start_line"] &&
               evidence["anchor_digest"].to_s.match?(/\A[0-9a-f]{64}\z/)
          raise InvalidRecord, "finding evidence must have a path, valid line range, and anchor digest"
        end
      end

      def stringify(value)
        case value
        when Hash
          value.to_h { |key, child| [ key.to_s, stringify(child) ] }
        when Array then value.map { |child| stringify(child) }
        when Symbol then value.to_s
        else value
        end
      end
    end
  end
end
