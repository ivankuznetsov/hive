require "hive/config"
require "hive/decision_client/answers"
require "hive/decision_client/request"
require "hive/decision_client/status"
require "hive/decision_client/transport"

module Hive
  # Put all variable or state-derived content in state or images. Question
  # names, instructions, option values, labels and descriptions are static
  # templates: they are persisted with credential-pattern redaction only.
  class DecisionClient
    CLOCK = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    Outcome = Struct.new(:outcome, :error_class, :http_status, :actual_model, :answers, :raw_usage, keyword_init: true)
    private_constant :Outcome

    def initialize(config:, environment: ENV, transport: nil, clock: CLOCK, logger: nil)
      @settings = config.fetch("decision_model", Config::DEFAULTS.fetch("decision_model"))
      @environment = environment
      @clock = clock
      @transport = transport || Transport.new(clock:)
      @logger = logger || ->(entry) { warn JSON.generate(entry) }
    end

    def call(state:, questions:, images: [], project_slug: nil, task_slug: nil, stage: nil)
      return reject_call("disabled") unless @settings["enabled"] == true
      key = @environment["OPENAI_API_KEY"]
      return reject_call("invalid_key") unless Status.key_state(key) == :present
      request = Request.new(model: @settings.fetch("model"), state:, questions:, images:,
                            max_input_bytes: @settings.fetch("max_input_bytes"))
      outcome = dispatch(request, key)
      log("dispatch", outcome: outcome.outcome, error_class: outcome.error_class, http_status: outcome.http_status)
      return unless outcome.outcome == "answered"
      result(request, outcome.actual_model, outcome.answers, nil)
    rescue Request::TooLarge => error
      reject_call("request_too_large", request_bytes: error.request_bytes, max_input_bytes: @settings["max_input_bytes"])
    rescue Request::Invalid
      reject_call("invalid_request")
    end

    private

    def dispatch(request, key)
      document = @transport.call(body: request.body, key:, timeout_sec: @settings.fetch("timeout_sec"))
      outcome = Outcome.new(outcome: "malformed", error_class: "invalid_response")
      return outcome unless document.is_a?(Hash)
      outcome.raw_usage = document["usage"]
      model = document["model"]
      return outcome unless model.is_a?(String) && model.valid_encoding? && !model.strip.empty?
      outcome.actual_model = model
      outcome.answers = Answers.from_wire(request.questions, document["answers"])
      outcome.outcome = "answered"
      outcome.error_class = nil
      outcome
    rescue Answers::Refusal
      outcome.outcome = outcome.error_class = "refusal"
      outcome
    rescue Answers::Invalid
      outcome
    rescue Transport::Failure => failure
      Outcome.new(outcome: failure.outcome, error_class: failure.error_class, http_status: failure.http_status)
    rescue StandardError
      Outcome.new(outcome: "network_error", error_class: "network_error")
    end

    def result(request, model, answers, usage)
      { "answers" => Answers.restore(request.questions, answers), "model" => model, "usage" => usage }
    end

    def reject_call(event, **details)
      log(event, **details)
      nil
    end

    def log(event, outcome: nil, error_class: nil, http_status: nil, request_bytes: nil, max_input_bytes: nil, elapsed_ms: nil)
      @logger.call({ event:, outcome:, error_class:, http_status:, request_bytes:, max_input_bytes:, elapsed_ms: }.compact)
    end
  end
end
