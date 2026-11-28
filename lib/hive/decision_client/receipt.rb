# frozen_string_literal: true

require "time"
require "hive/decision_client/accounting"
require "hive/decision_client/answers"
require "hive/decision_client/transport"
require "hive/secret_patterns"

module Hive
  class DecisionClient
    module Receipt
      class Invalid < StandardError; end

      SCHEMA = "hive-decision-receipt"
      DIGEST = /\A[0-9a-f]{64}\z/
      UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
      FIELDS = %w[
        schema schema_version request_digest attempt_id timestamp redaction_version questions answers
        requested_model actual_model elapsed_ms usage cost outcome error_class http_status
      ].freeze
      ATTRIBUTION = %w[project_slug task_slug stage].freeze
      OPTION_FIELDS = { "choice" => "choices", "score" => "levels" }.freeze
      ANSWER_FIELDS = {
        "predicate" => %w[position type probability],
        "choice" => %w[position type choice_position confidence probabilities],
        "score" => %w[position type score confidence probabilities]
      }.freeze
      ERROR_OUTCOMES = Transport::Failure::OUTCOMES.merge(
        "invalid_response" => "malformed", "refusal" => "refusal", nil => "answered"
      ).freeze

      module_function

      def build(request:, attempt_id:, timestamp:, requested_model:, outcome:, elapsed_ms:, attribution:, usage:, cost:)
        receipt = {
          "schema" => SCHEMA, "schema_version" => 1,
          "attempt_id" => attempt_id, "timestamp" => timestamp, "request_digest" => request.digest,
          "redaction_version" => SecretPatterns::REDACTION_VERSION,
          "questions" => request.questions.map.with_index { |q, index| display_question(q, index) },
          "answers" => outcome.answers,
          "requested_model" => SecretPatterns.redact(requested_model),
          "actual_model" => outcome.actual_model && SecretPatterns.redact(outcome.actual_model),
          "elapsed_ms" => elapsed_ms, "usage" => usage, "cost" => cost,
          "outcome" => outcome.outcome, "error_class" => outcome.error_class, "http_status" => outcome.http_status
        }
        if attribution["project_slug"]
          receipt.merge!(attribution.slice(*ATTRIBUTION).compact.transform_values { |value| SecretPatterns.redact(value) })
        end
        validate!(receipt, digest: request.digest, attempt_id:)
        receipt
      end

      def validate!(receipt, digest:, attempt_id:)
        fields!(receipt, FIELDS, ATTRIBUTION)
        raise Invalid unless receipt["schema"] == SCHEMA && receipt["schema_version"].eql?(1)
        raise Invalid unless digest.is_a?(String) && DIGEST.match?(digest) && receipt["request_digest"] == digest
        raise Invalid unless attempt_id.is_a?(String) && UUID.match?(attempt_id) && receipt["attempt_id"] == attempt_id
        version = receipt["redaction_version"]
        raise Invalid unless version.is_a?(Integer) && version.positive?
        elapsed = receipt["elapsed_ms"]
        raise Invalid unless (elapsed.is_a?(Integer) || elapsed.is_a?(Float)) && elapsed.finite? && elapsed >= 0
        timestamp = receipt["timestamp"]
        raise Invalid unless timestamp.is_a?(String) && timestamp.end_with?("Z")
        time = Time.iso8601(timestamp)
        raise Invalid unless timestamp.start_with?(time.strftime("%Y-%m-%dT%H:%M:%S"))
        raise Invalid unless text?(receipt["requested_model"]) && !receipt["requested_model"].strip.empty?
        actual = receipt["actual_model"]
        raise Invalid unless actual.nil? || (text?(actual) && !actual.strip.empty?)
        attribution = receipt.slice(*ATTRIBUTION).compact
        unless attribution.empty?
          raise Invalid unless attribution.values.all? { |value| text?(value) }
          project = attribution["project_slug"]
          raise Invalid unless project && !project.empty? && !project.include?("\0")
        end

        usage, cost = receipt.values_at("usage", "cost")
        raise Invalid unless usage.nil? || Accounting.valid_usage?(usage)
        raise Invalid unless (usage.nil? && cost.nil?) || Accounting.valid_cost?(cost, usage)
        questions = receipt["questions"]
        raise Invalid unless questions.is_a?(Array) && questions.size.between?(1, 400)
        questions.each_with_index { |question, index| validate_question!(question, index) }
        validate_outcome!(receipt)
        time
      rescue ArgumentError, Answers::Invalid
        raise Invalid, cause: nil
      end

      def match!(receipt, questions)
        display = receipt.fetch("questions")
        raise Invalid unless display.size == questions.size
        questions.each_with_index do |question, index|
          recorded = display[index]
          type = question.fetch("type")
          raise Invalid unless recorded.fetch("type") == type
          field = OPTION_FIELDS[type]
          raise Invalid if field && recorded.fetch(field).size != question.fetch(field).size
        end
        true
      end

      def display_question(question, index)
        type = question.fetch("type")
        display = { "position" => index, "type" => type, "name" => SecretPatterns.redact(question.fetch("name")),
                    "instructions" => SecretPatterns.redact(question.fetch("instructions")) }
        if (field = OPTION_FIELDS[type])
          display[field] = question.fetch(field).map do |option|
            option.transform_values { |value| value.is_a?(String) ? SecretPatterns.redact(value) : value }
          end
        end
        display
      end
      private_class_method :display_question

      def validate_question!(question, index)
        raise Invalid unless question.is_a?(Hash)
        type = question["type"]
        raise Invalid unless ANSWER_FIELDS.key?(type)
        field = OPTION_FIELDS[type]
        fields!(question, [ "name", "type", "instructions", "position", field ].compact)
        raise Invalid unless question["position"].eql?(index) && text?(question["name"]) && text?(question["instructions"])
        return unless field

        options = question[field]
        choice = type == "choice"
        raise Invalid unless options.is_a?(Array) && options.size.between?(2, choice ? 255 : 10)
        key = choice ? "value" : "label"
        options.each do |option|
          fields!(option, [ key ], [ "description" ])
          value = option[key]
          raise Invalid unless text?(value) || (choice && [ true, false ].include?(value))
          raise Invalid if option.key?("description") && !text?(option["description"])
        end
      end
      private_class_method :validate_question!

      def validate_outcome!(receipt)
        outcome = receipt["outcome"]
        error = receipt["error_class"]
        status = receipt["http_status"]
        raise Invalid unless ERROR_OUTCOMES.key?(error) && ERROR_OUTCOMES[error] == outcome
        raise Invalid unless status.nil? || (status.is_a?(Integer) && status.between?(100, 599))
        raise Invalid if outcome == "http_error" && (status.nil? || status.between?(200, 299))
        if outcome == "answered"
          raise Invalid if receipt["actual_model"].nil?
          questions = receipt.fetch("questions")
          answers = receipt["answers"]
          raise Invalid unless answers.is_a?(Array) && answers.size == questions.size
          answers.each_with_index do |answer, index|
            fields!(answer, ANSWER_FIELDS.fetch(questions[index]["type"]))
            next unless answer.key?("probabilities")
            entries = answer["probabilities"]
            raise Invalid unless entries.is_a?(Array)
            entries.each { |entry| fields!(entry, %w[position probability]) }
          end
          Answers.restore(questions, answers)
        else
          raise Invalid unless receipt["answers"].nil?
        end
      end
      private_class_method :validate_outcome!

      def fields!(value, required, optional = [])
        raise Invalid unless value.is_a?(Hash) && (required - value.keys).empty? && (value.keys - required - optional).empty?
      end
      private_class_method :fields!

      def text?(value)
        value.is_a?(String) && value.valid_encoding?
      end
      private_class_method :text?
    end
  end
end
