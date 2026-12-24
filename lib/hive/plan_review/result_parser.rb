require "digest"
require "json"
require "set"
require "time"
require "hive/plan_review/adapters/base"
require "hive/plan_review/finding"
require "hive/plan_review/record"

module Hive
  module PlanReview
    module ResultParser
      SCHEMA = "hive-plan-review-adapter-result".freeze
      SCHEMA_VERSION = 1
      MAX_BYTES = 1024 * 1024
      OUTCOMES = Adapters::Base::OUTCOMES
      LENS_NAME = /\A[a-z][a-z0-9_-]{0,63}\z/.freeze
      COVERAGE_RESULT_KEYS = %w[name required status reason retry_at].freeze
      # Keys Hive writes on its own coverage rows (Record::COVERAGE_KEYS) that
      # a reviewer never owns.
      COVERAGE_REQUEST_KEYS = (Record::COVERAGE_KEYS - COVERAGE_RESULT_KEYS).freeze
      CONTROLLER_FINDING_KEYS = %w[decision_id answer incorporated_at verified_at verified_candidate_digest].freeze
      KEYS = %w[
        schema schema_version attempt_id plan_digest policy_fingerprint outcome findings coverage
        selected_lenses residual_evidence diagnostic retry_at decision_assessments
      ].freeze

      Parsed = Data.define(
        :attempt_id, :plan_digest, :policy_fingerprint, :outcome, :findings,
        :coverage, :selected_lenses, :residual_evidence, :diagnostic, :retry_at, :decision_assessments
      ) do
        def to_h
          {
            "schema" => ResultParser::SCHEMA,
            "schema_version" => ResultParser::SCHEMA_VERSION,
            "attempt_id" => attempt_id,
            "plan_digest" => plan_digest,
            "policy_fingerprint" => policy_fingerprint,
            "outcome" => outcome,
            "findings" => findings.map(&:to_h),
            "coverage" => coverage,
            "selected_lenses" => selected_lenses,
            "residual_evidence" => residual_evidence,
            "decision_assessments" => decision_assessments,
            "diagnostic" => diagnostic,
            "retry_at" => retry_at
          }
        end
      end

      module_function

      def parse(bytes, expected: nil, snapshot_bytes: nil, standing_declines: [], kind: nil)
        raw = bytes.to_s
        raise InvalidRecord, "plan review result exceeds the size limit" if raw.bytesize > MAX_BYTES
        raise InvalidRecord, "plan review result is not valid UTF-8" unless raw.dup.force_encoding(Encoding::UTF_8).valid_encoding?

        data = JSON.parse(raw)
        raise InvalidRecord, "plan review result must be a JSON object" unless data.is_a?(Hash)
        unknown = data.keys - KEYS
        missing = %w[
          schema schema_version attempt_id plan_digest policy_fingerprint outcome findings coverage
          selected_lenses residual_evidence diagnostic
        ] - data.keys
        raise InvalidRecord, "plan review result has unknown fields: #{unknown.sort.join(', ')}" unless unknown.empty?
        raise InvalidRecord, "plan review result is missing fields: #{missing.join(', ')}" unless missing.empty?
        unless data["schema"] == SCHEMA && data["schema_version"] == SCHEMA_VERSION
          raise InvalidRecord, "invalid plan review adapter result envelope"
        end
        raise InvalidRecord, "unknown plan review result outcome" unless OUTCOMES.include?(data["outcome"])
        validate_identity!(data)
        validate_expected!(data, expected) if expected

        findings = reconcile_findings(data["findings"], standing_declines, snapshot_bytes)
        coverage = validate_coverage!(data["coverage"])
        lenses = validate_names!(data["selected_lenses"], "selected_lenses")
        residual = validate_residual_evidence!(data["residual_evidence"], standing_declines:, kind:)
        unless data.fetch("decision_assessments", []).is_a?(Array)
          raise InvalidRecord, "decision_assessments must be an Array"
        end
        diagnostic = data["diagnostic"]
        unless diagnostic.nil? || diagnostic.is_a?(String)
          raise InvalidRecord, "plan review diagnostic must be a String or null"
        end
        retry_at = data["retry_at"]
        validate_retry_at!(retry_at, "retry_at") if retry_at

        Parsed.new(
          attempt_id: data["attempt_id"].freeze,
          plan_digest: data["plan_digest"].freeze,
          policy_fingerprint: data["policy_fingerprint"].freeze,
          outcome: data["outcome"].freeze,
          findings: findings.freeze,
          coverage: coverage.freeze,
          selected_lenses: lenses.freeze,
          residual_evidence: residual.freeze,
          decision_assessments: Hive::PlanReview.deep_freeze(data.fetch("decision_assessments", [])),
          diagnostic: diagnostic&.freeze,
          retry_at: retry_at&.freeze
        ).freeze
      rescue JSON::ParserError => e
        raise InvalidRecord, "plan review result is not valid JSON: #{e.message}"
      end

      def validate_identity!(data)
        unless data["attempt_id"].to_s.match?(/\Apra-[0-9a-f]{64}\z/) &&
               data["plan_digest"].to_s.match?(Record::DIGEST) &&
               data["policy_fingerprint"].to_s.match?(Record::DIGEST)
          raise InvalidRecord, "plan review result identity is malformed"
        end
      end

      def validate_expected!(data, expected)
        expected.each do |key, value|
          next if data[key.to_s] == value

          raise StaleObservation, "plan review result #{key} does not match its request"
        end
      end

      def reconcile_findings(rows, declines, snapshot_bytes)
        raise InvalidRecord, "plan review findings must be an Array" unless rows.is_a?(Array)

        prior = declines.to_h { |decline| [ decline.fetch("fingerprint"), decline ] }
        lines = snapshot_lines(snapshot_bytes) if snapshot_bytes
        rows.filter_map do |row|
          data = row.is_a?(Finding) ? row.to_h : row
          unless data.is_a?(Hash) && data["lifecycle"] == "open" && (data.keys & CONTROLLER_FINDING_KEYS).empty?
            raise InvalidRecord, "new findings must be open and cannot include decision or disposition progress"
          end
          finding = Finding.build(data)
          anchor = anchored_text!(finding["evidence"], lines) if lines
          relation = finding["decline_relation"]
          if relation.nil?
            raise InvalidRecord, "a decline_relation is required on every new finding" unless prior.empty?
            next finding
          end
          if relation == "unrelated"
            next prior.key?(finding.fingerprint) ? nil : finding
          end
          decline = prior[relation.fetch("finding_fingerprint")]
          raise InvalidRecord, "decline_relation must reference a supplied decline" unless decline

          delta = relation["evidence_delta"]
          next if delta.to_s.strip.empty?
          if prior.key?(finding.fingerprint)
            raise InvalidRecord, "new evidence collides with a declined fingerprint; supply its distinct primary anchor"
          end
          unless anchor&.include?(delta)
            raise InvalidRecord, "evidence_delta must quote the finding's primary candidate anchor"
          end
          baseline = decline.dig("baseline", "text")
          raise InvalidRecord, "decline evidence requires its original snapshot" unless baseline

          previous = anchored_text!(decline.fetch("evidence"), snapshot_lines(baseline))
          finding unless previous.include?(delta)
        end
      end

      def snapshot_lines(snapshot_bytes)
        text = snapshot_bytes.to_s.dup.force_encoding(Encoding::UTF_8)
        raise InvalidRecord, "plan review snapshot is not valid UTF-8" unless text.valid_encoding?

        text.lines(chomp: true)
      end

      def anchored_text!(evidence, lines)
        unless evidence.fetch("path") == "plan.md"
          raise InvalidRecord, "finding evidence path must reference the immutable plan snapshot"
        end
        first = evidence.fetch("start_line")
        last = evidence.fetch("end_line")
        raise InvalidRecord, "finding evidence line range is outside the immutable plan snapshot" if last > lines.length

        text = lines[(first - 1)..(last - 1)].join("\n")
        unless Digest::SHA256.hexdigest(text.b) == evidence.fetch("anchor_digest")
          raise InvalidRecord, "finding evidence anchor does not match the immutable plan snapshot"
        end
        text
      end

      def validate_coverage!(value)
        raise InvalidRecord, "plan review coverage must be an Array" unless value.is_a?(Array)
        names = Set.new
        value.map.with_index do |entry, index|
          # A reviewer that echoes a requested coverage row back carries the
          # request's Hive-owned identity keys. They are not reviewer
          # evidence, so drop them instead of failing the whole attempt.
          entry = entry.except(*COVERAGE_REQUEST_KEYS) if entry.is_a?(Hash)
          problem = coverage_entry_problem(entry)
          raise InvalidRecord, "invalid plan review coverage entry #{index}: #{problem}" if problem
          raise InvalidRecord, "duplicate plan review coverage item" unless names.add?(entry["name"])

          validate_retry_at!(entry["retry_at"], "coverage retry_at") if entry["retry_at"]
          Hive::PlanReview.deep_freeze(entry)
        end
      end

      # Names the first offending key or value so an operator can see what the
      # reviewer produced without the raw output.
      def coverage_entry_problem(entry)
        return "must be an object, got #{entry.class.name}" unless entry.is_a?(Hash)

        unknown = entry.keys - COVERAGE_RESULT_KEYS
        return "unknown keys #{unknown.map(&:to_s).sort.join(', ')}" unless unknown.empty?
        unless entry["name"].to_s.match?(/\A[a-z][a-z0-9_]{0,63}\z/)
          return "name #{entry['name'].inspect[0, 80]} is not a lowercase coverage name"
        end
        unless [ true, false ].include?(entry["required"])
          return "required #{entry['required'].inspect[0, 80]} is not a boolean"
        end
        return if Record::COVERAGE_STATUSES.include?(entry["status"])

        "status #{entry['status'].inspect[0, 80]} is not one of #{Record::COVERAGE_STATUSES.join(', ')}"
      end

      def validate_names!(value, label)
        unless value.is_a?(Array) &&
               value.all? { |name| name.is_a?(String) && name.match?(LENS_NAME) }
          raise InvalidRecord,
                "plan review #{label} must contain lowercase names of 1-64 characters that " \
                "start with a letter and use only lowercase letters, digits, hyphens, or underscores"
        end
        value.uniq
      end

      def validate_residual_evidence!(value, standing_declines: [], kind: nil)
        raise InvalidRecord, "residual_evidence must be an Array" unless value.is_a?(Array)

        seen = Set.new
        value.map do |entry|
          unless entry.is_a?(Hash) &&
                 entry.keys.sort == %w[evidence finding_fingerprint status] &&
                 entry["finding_fingerprint"].to_s.match?(Record::FINDING_ID) &&
                 (entry["status"] == "verified" ||
                  entry["status"] == "not_followed" && kind == "verification" &&
                  standing_declines.any? { |row| row["fingerprint"] == entry["finding_fingerprint"] }) &&
                 entry["evidence"].is_a?(String) && !entry["evidence"].strip.empty?
            raise InvalidRecord, "invalid plan review residual evidence entry"
          end
          unless seen.add?(entry["finding_fingerprint"])
            raise InvalidRecord, "duplicate plan review residual evidence item"
          end

          Hive::PlanReview.deep_freeze(entry)
        end
      end

      def validate_retry_at!(value, label)
        unless value.is_a?(String)
          raise InvalidRecord, "plan review #{label} must be a timestamp String"
        end
        Time.iso8601(value)
      rescue ArgumentError
        raise InvalidRecord, "plan review #{label} must be ISO-8601"
      end
    end
  end
end
