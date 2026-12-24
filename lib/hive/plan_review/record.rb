require "json"
require "time"
require "hive/plan_review"
require "hive/plan_review/decision"
require "hive/plan_review/decline_recovery"
require "hive/plan_review/finding"
require "hive/plan_review/identity"

module Hive
  module PlanReview
    class Record
      COMMON_KEYS = %w[
        schema schema_version kind review_id prior_review_id task_id task_generation plan_digest
        policy_fingerprint computed_level effective_level created_at
      ].freeze
      MANIFEST_KEYS = COMMON_KEYS.freeze
      PROJECTION_KEYS = (COMMON_KEYS + %w[
        version candidate_plan_digest state outcome attempt_ids current_attempt_id coverage findings
        decisions routes artifacts blockers required_action degradation_reason execution_allowed updated_at
        policy_reasons level_sources retry_at
      ]).freeze
      OPTIONAL_PROJECTION_KEYS = %w[policy_reasons level_sources retry_at].freeze
      KINDS = %w[manifest projection].freeze
      STATES = %w[
        uninitialized skipped reviewing retry_scheduled awaiting_decision revising verifying cleared
        degraded_cleared blocked
      ].freeze
      OUTCOMES = %w[skipped cleared degraded_cleared blocked].freeze
      EXECUTABLE_STATES = %w[skipped cleared degraded_cleared].freeze
      COVERAGE_STATUSES = %w[requested completed failed unsupported waived].freeze
      COVERAGE_KEYS = %w[
        name required status fingerprint reason retry_at decision_id
      ].freeze
      DIGEST = /\A[0-9a-f]{64}\z/
      REVIEW_ID = /\Apr-[0-9a-f]{64}\z/
      ATTEMPT_ID = /\Apra-[0-9a-f]{64}\z/
      DECISION_ID = /\Aprd-[0-9a-f]{64}\z/
      FINDING_ID = /\Aprf-[0-9a-f]{64}\z/
      DEGRADATION_REASONS = %w[partial_coverage review_unavailable terminal_failure].freeze

      attr_reader :data

      def initialize(attributes)
        @data = Identity.normalize(attributes)
        validate!
        @data = Hive::PlanReview.deep_freeze(JSON.parse(JSON.generate(@data)))
        freeze
      rescue JSON::GeneratorError, TypeError => e
        raise InvalidRecord, "plan review record is not JSON-safe: #{e.message}"
      end

      def [](key) = data[key.to_s]
      def to_h = JSON.parse(JSON.generate(data))
      def kind = self["kind"]
      def review_id = self["review_id"]
      def prior_review_id = self["prior_review_id"]
      def version = self["version"]
      def task_generation = self["task_generation"]
      def plan_digest = self["plan_digest"]
      def policy_fingerprint = self["policy_fingerprint"]
      def computed_level = self["computed_level"]
      def effective_level = self["effective_level"]
      def state = self["state"]
      def outcome = self["outcome"]
      def required_action = self["required_action"]
      def decline_conflict = DeclineRecovery.conflict(self)

      def execution_allowed? = self["execution_allowed"] == true

      private

      def validate!
        unless data["schema"] == SCHEMA && data["schema_version"] == SCHEMA_VERSION
          raise InvalidRecord, "invalid plan review schema envelope"
        end
        unless KINDS.include?(kind)
          raise InvalidRecord, "plan review kind must be one of #{KINDS.inspect}"
        end
        allowed = kind == "manifest" ? MANIFEST_KEYS : PROJECTION_KEYS
        missing = allowed - OPTIONAL_PROJECTION_KEYS - data.keys
        unknown = data.keys - allowed
        raise InvalidRecord, "plan review record missing fields: #{missing.join(', ')}" unless missing.empty?
        raise InvalidRecord, "plan review record has unknown fields: #{unknown.join(', ')}" unless unknown.empty?

        validate_identity!
        validate_projection! if kind == "projection"
      end

      def validate_identity!
        raise InvalidRecord, "invalid plan review id" unless review_id.to_s.match?(REVIEW_ID)
        if prior_review_id && !prior_review_id.to_s.match?(REVIEW_ID)
          raise InvalidRecord, "invalid prior plan review id"
        end
        unless self["task_id"].is_a?(String) && !self["task_id"].empty?
          raise InvalidRecord, "plan review task_id must be non-empty"
        end
        unless (task_generation.is_a?(String) && !task_generation.empty?) || task_generation.is_a?(Integer)
          raise InvalidRecord, "plan review task_generation must be non-empty"
        end
        %w[plan_digest policy_fingerprint].each do |key|
          raise InvalidRecord, "plan review #{key} must be a SHA-256 digest" unless self[key].to_s.match?(DIGEST)
        end
        %w[computed_level effective_level].each do |key|
          Hive::PlanReview.level!(self[key], label: "plan review #{key}")
        rescue Hive::ConfigError => e
          raise InvalidRecord, e.message
        end
        parse_time!(self["created_at"], "created_at")
      end

      def validate_projection!
        unless version.is_a?(Integer) && version.positive?
          raise InvalidRecord, "plan review projection version must be positive"
        end
        if self["candidate_plan_digest"] && !self["candidate_plan_digest"].to_s.match?(DIGEST)
          raise InvalidRecord, "candidate plan digest must be SHA-256"
        end
        raise InvalidRecord, "unknown plan review state #{state.inspect}" unless STATES.include?(state)
        if outcome && !OUTCOMES.include?(outcome)
          raise InvalidRecord, "unknown plan review outcome #{outcome.inspect}"
        end
        if self["degradation_reason"] && !DEGRADATION_REASONS.include?(self["degradation_reason"])
          raise InvalidRecord, "unknown plan review degradation reason #{self['degradation_reason'].inspect}"
        end
        validate_artifacts!
        validate_arrays!
        validate_optional_projection_fields!
        parse_time!(self["updated_at"], "updated_at")

        executable = EXECUTABLE_STATES.include?(state) && outcome == state && self["blockers"].empty?
        unless execution_allowed? == executable
          raise InvalidRecord, "execution_allowed conflicts with review state, outcome, or blockers"
        end
      end

      def validate_arrays!
        %w[attempt_ids coverage findings decisions routes blockers].each do |key|
          raise InvalidRecord, "plan review #{key} must be an Array" unless self[key].is_a?(Array)
        end
        unless self["attempt_ids"].all? { |id| id.to_s.match?(ATTEMPT_ID) }
          raise InvalidRecord, "plan review attempt_ids contains an invalid id"
        end
        current = self["current_attempt_id"]
        if current && (!current.to_s.match?(ATTEMPT_ID) || !self["attempt_ids"].include?(current))
          raise InvalidRecord, "current attempt must belong to attempt_ids"
        end
        self["coverage"].each { |entry| validate_coverage!(entry) }
        findings = self["findings"].map { |entry| Finding.new(entry) }
        decisions = self["decisions"].map do |entry|
          Decision.new(entry)
        rescue InvalidAction, UnauthorizedAction => e
          raise InvalidRecord, "invalid plan review decision: #{e.message}"
        end
        validate_declines!(findings, decisions)
      end

      def validate_declines!(findings, decisions)
        receipts = decisions.select { |decision| decision.action == "decline_finding" }
                            .to_h { |decision| [ decision.decision_id, decision ] }
        findings.select(&:declined?).each do |finding|
          id = finding["decision_id"]
          decision = receipts.delete(id)
          unless decision && decision.target_fingerprint == finding.fingerprint
            raise InvalidRecord, "declined finding must link to its operator decision"
          end
          path = "reviews/#{decision['review_id']}/decisions/#{finding.fingerprint}/#{id}.json"
          unless self["artifacts"].dig("decision_#{id}", "path") == path
            raise InvalidRecord, "declined finding must reference its original receipt"
          end
          if (execution_allowed? || finding["verified_at"]) && !finding.verified_on?(self["candidate_plan_digest"])
            raise InvalidRecord, "decline attestation must match the current candidate"
          end
        end
        raise InvalidRecord, "decline decision requires its declined finding" unless receipts.empty?
      end

      def validate_coverage!(entry)
        unless entry.is_a?(Hash) && (entry.keys - COVERAGE_KEYS).empty? &&
               entry["name"].is_a?(String) &&
               (entry["required"] == true || entry["required"] == false) &&
               COVERAGE_STATUSES.include?(entry["status"])
          raise InvalidRecord, "invalid plan review coverage entry"
        end
        expected = Identity.coverage(
          review_id:, name: entry.fetch("name"), policy_fingerprint:
        )
        unless entry["fingerprint"] == expected
          raise InvalidRecord, "plan review coverage fingerprint does not match its review"
        end
        if entry["retry_at"]
          parse_time!(entry["retry_at"], "coverage retry_at")
        end
        if entry["decision_id"] && !entry["decision_id"].to_s.match?(/\Aprd-[0-9a-f]{64}\z/)
          raise InvalidRecord, "plan review coverage decision id is malformed"
        end
        if entry["status"] == "waived" && entry["decision_id"].nil?
          raise InvalidRecord, "waived plan review coverage requires a decision id"
        end
      end

      def validate_artifacts!
        artifacts = self["artifacts"]
        raise InvalidRecord, "plan review artifacts must be a mapping" unless artifacts.is_a?(Hash)
        artifacts.each_value do |reference|
          unless reference.is_a?(Hash) && reference.keys.sort == %w[bytes path sha256] &&
                 reference["path"].is_a?(String) && reference["sha256"].to_s.match?(DIGEST) &&
                 reference["bytes"].is_a?(Integer) && reference["bytes"] >= 0
            raise InvalidRecord, "invalid plan review artifact reference"
          end
        end
      end

      def validate_optional_projection_fields!
        if data.key?("policy_reasons") && !self["policy_reasons"].is_a?(Array)
          raise InvalidRecord, "plan review policy_reasons must be an Array"
        end
        if data.key?("level_sources") && !self["level_sources"].is_a?(Hash)
          raise InvalidRecord, "plan review level_sources must be a mapping"
        end
        parse_time!(self["retry_at"], "retry_at") if self["retry_at"]
      end

      def parse_time!(value, label)
        Time.iso8601(value)
      rescue ArgumentError, TypeError
        raise InvalidRecord, "plan review #{label} must be ISO-8601"
      end
    end
  end
end
