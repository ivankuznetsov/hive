require "hive/config"
require "hive/decision_client/accounting"
require "hive/decision_client/answers"
require "hive/decision_client/request"
require "hive/decision_client/receipt_store"
require "securerandom"
require "time"
require "hive/decision_client/status"
require "hive/decision_client/transport"

module Hive
  # Put all variable or state-derived content in state or images. Question
  # names, instructions, option values, labels and descriptions are static
  # templates: they are persisted with credential-pattern redaction only.
  class DecisionClient
    CLOCK = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    Outcome = Struct.new(:outcome, :error_class, :http_status, :actual_model, :answers, :raw_usage, :service_tier, keyword_init: true)
    private_constant :Outcome

    # Replay binds the corpus at construction. A live client can attribute
    # each call separately. receipt_root overrides the selected project root.
    def initialize(config:, environment: ENV, transport: nil, clock: CLOCK, logger: nil,
                   replay: false, project_slug: nil, receipt_root: nil, usage_db: UsageDb)
      @settings = config.fetch("decision_model", Config::DEFAULTS.fetch("decision_model"))
      @environment = environment
      @clock = clock
      @transport = transport || Transport.new(clock:)
      @logger = logger || ->(entry) { warn JSON.generate(entry) }
      @usage_db = usage_db
      @receipt_root = receipt_root
      @project_slug = project_slug
      @snapshot = replay_snapshot if replay
    end

    def call(state:, questions:, images: [], project_slug: @project_slug, task_slug: nil, stage: nil)
      unless @snapshot
        return reject_call("disabled") unless @settings["enabled"] == true
        key = @environment["OPENAI_API_KEY"]
        return reject_call("invalid_key") unless Status.key_state(key) == :present
      end
      request = Request.new(model: @settings.fetch("model"), state:, questions:, images:,
                            max_input_bytes: @settings.fetch("max_input_bytes"))
      return replay_result(request) if @snapshot

      attribution = { "project_slug" => project_slug, "task_slug" => task_slug, "stage" => stage }.compact
      return reject_call("invalid_request") unless [ task_slug, stage ].compact.all? { |s| s.is_a?(String) && s.valid_encoding? }
      store = prepare_store(project_slug, request.digest)
      live_result(request, key, store, attribution) if store
    rescue Request::TooLarge => error
      reject_call("request_too_large", request_bytes: error.request_bytes, max_input_bytes: @settings["max_input_bytes"])
    rescue Request::Invalid
      reject_call("invalid_request")
    end

    private

    def receipt_store(project_slug)
      ReceiptStore.new(project_slug:, receipt_root: @receipt_root, logger: method(:log))
    end

    def prepare_store(project_slug, digest)
      store = receipt_store(project_slug)
      store.preflight!(digest)
      store
    rescue StandardError
      reject_call("store_unavailable")
    end

    def replay_snapshot
      receipt_store(@project_slug).snapshot
    rescue StandardError
      log("replay_store_unavailable")
      {}.freeze
    end

    def replay_result(request)
      receipt = @snapshot[request.digest]
      return reject_call("replay_miss") unless receipt
      return reject_call("replay_corrupt") if receipt == :corrupt
      Receipt.match!(receipt, request.questions)
      return reject_call("replay_failure_receipt") unless receipt["outcome"] == "answered"
      result(request, receipt.fetch("actual_model"), receipt.fetch("answers"), receipt.fetch("usage"))
    rescue Receipt::Invalid, Answers::Invalid
      reject_call("replay_corrupt")
    end

    def live_result(request, key, store, attribution)
      attempt_id = SecureRandom.uuid
      started_at = Time.now.utc
      start = @clock.call
      outcome = dispatch(request, key)
      elapsed_ms = ((@clock.call - start) * 1000).round
      ended_at = Time.now.utc
      accounting = Accounting.new(raw_usage: outcome.raw_usage, model: outcome.actual_model, requested_model: @settings.fetch("model"),
                                  service_tier: outcome.service_tier, started_at:)
      record_usage(accounting, attempt_id, attribution, ended_at)
      receipt = Receipt.build(request:, attempt_id:, timestamp: ended_at.iso8601(6),
                              requested_model: @settings.fetch("model"), outcome:, elapsed_ms:,
                              attribution:, usage: accounting.usage, cost: accounting.cost)
      store.publish(receipt)
      log("dispatch", outcome: outcome.outcome, error_class: outcome.error_class, http_status: outcome.http_status, elapsed_ms:)
      return unless outcome.outcome == "answered"
      result(request, outcome.actual_model, outcome.answers, accounting.usage)
    rescue StandardError
      reject_call("receipt_write_failed")
    end

    def record_usage(accounting, attempt_id, attribution, ended_at)
      accounting.record!(attempt_id:, attribution:, ended_at:, usage_db: @usage_db)
    rescue StandardError
      log("usage_store_unavailable")
    end

    def dispatch(request, key)
      document = @transport.call(body: request.body, key:, timeout_sec: @settings.fetch("timeout_sec"))
      outcome = Outcome.new(outcome: "malformed", error_class: "invalid_response")
      return outcome unless document.is_a?(Hash)
      outcome.raw_usage = document["usage"]
      outcome.service_tier = document["service_tier"]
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
