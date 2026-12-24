require "test_helper"
require "hive/plan_review/decision_service"

class PlanReviewDecisionServiceTest < Minitest::Test
  include HiveTestHelper

  FakeTask = Struct.new(
    :folder, :project_root, :hive_state_path, :slug, :id, :stage_index, :stage_name,
    keyword_init: true
  )

  def test_gated_approval_applies_once_and_identical_replay_is_a_noop
    with_service(finding: finding("gated_auto")) do |service, store, record|
      arguments = decision_arguments(record, action: "approve_finding",
                                             target: record["findings"].first.fetch("fingerprint"))
      first = service.apply(**arguments)
      replay = service.apply(**arguments)

      assert first.applied
      assert replay.noop?
      assert_equal "approved", store.current["findings"].first.fetch("lifecycle")
      assert_equal 1, store.current["decisions"].length
    end
  end

  def test_decline_persists_operator_text_in_the_projection_and_receipt
    with_service(finding: finding("gated_auto")) do |service, store, record|
      args = decline_arguments(record).merge(
        reason: "  Keep the reader alive.  ", value: { "alternative" => "Use TRUNCATE.\nRecord sidecars." }
      )
      decision = service.apply(**args).decision
      persisted = store.current_validated
      disposition = persisted["findings"].first
      assert_equal "declined", disposition.fetch("lifecycle")
      assert_equal decision.decision_id, disposition.fetch("decision_id")
      assert_equal "Keep the reader alive.", decision["reason"]
      assert_equal "Use TRUNCATE.\nRecord sidecars.", decision.value.fetch("alternative")
      assert_equal decision.to_h, persisted["decisions"].first
      receipt = persisted["artifacts"].fetch("decision_#{decision.decision_id}")
      assert_equal decision.to_h, JSON.parse(store.read_reference(receipt))
      refute persisted.execution_allowed?

      snapshot = durable_state(store)
      assert service.apply(**args).noop?
      assert_equal snapshot, durable_state(store)
      [ { task_generation: "other" }, { policy_fingerprint: "0" * 64 } ].each do |change|
        assert_rejected_without_writes(store, Hive::PlanReview::StaleDecision) { service.apply(**args.merge(change)) }
      end
    end
  end

  def test_blank_alternative_is_absent_and_operator_text_is_redacted
    with_service(finding: finding("gated_auto")) do |service, store, record|
      args = decline_arguments(record).merge(reason: "Keep password=examplesecret out of the report")
      decision = service.apply(**args.merge(value: { alternative: "  " })).decision
      assert_empty decision.value
      assert_includes decision["reason"], "[REDACTED:password_assignment]"
      refute_includes durable_state(store).values.join, "examplesecret"
      assert service.apply(**args).noop?
    end
  end

  def test_decline_rejects_malformed_text_stale_observations_and_unauthorized_origins_without_writes
    with_service(finding: finding("gated_auto")) do |service, store, record|
      args = decline_arguments(record)
      invalid = [ nil, " ", 1, false, [] ].map { |reason| { reason: } }
      invalid.concat([ false, 1, [], {} ].map { |alternative| { value: { alternative: } } })
      invalid.each do |change|
        assert_rejected_without_writes(store, Hive::PlanReview::InvalidAction) { service.apply(**args.merge(change)) }
      end

      [ { authorized: false }, { origin: "policy" }, { origin: "daemon" } ].each do |change|
        assert_rejected_without_writes(store, Hive::PlanReview::UnauthorizedAction) { service.apply(**args.merge(change)) }
      end

      stale = { review_id: "pr-#{'f' * 64}", task_generation: "other",
                policy_fingerprint: "1" * 64, expected_artifact_digest: "2" * 64 }
      stale.each do |key, changed|
        assert_rejected_without_writes(store, Hive::PlanReview::StaleDecision) { service.apply(**args.merge(key => changed)) }
      end
    end
  end

  def test_current_plan_and_policy_are_rechecked_before_decline
    with_task do |task|
      task = Hive::Task.new(task.folder)
      config = Marshal.load(Marshal.dump(Hive::Config::DEFAULTS))
      path = File.join(task.folder, "plan.md")
      plan = "# Original approach\n"
      File.write(path, plan)
      store = Hive::PlanReview::Store.new(task_folder: task.folder)
      manifest = Hive::PlanReview::Record.new(manifest_record(level: "standard").to_h.merge(
        "task_generation" => Hive::PlanReview::Identity.task_generation(task),
        "plan_digest" => Digest::SHA256.hexdigest(plan)
      ))
      store.create_review!(manifest)
      policy = store.write_review_artifact!(
        review_id: manifest.review_id, basename: "policy.json", json: true,
        content: { "configuration_fingerprint" => Hive::PlanReview::Policy.configuration_fingerprint(config) }
      )
      draft = projection_record(manifest, finding: finding("gated_auto"), routes: [], blockers: [])
      record = store.publish_current!(
        Hive::PlanReview::Record.new(draft.to_h.merge("artifacts" => { "policy" => policy })), expected_version: nil
      )
      service = Hive::PlanReview::DecisionService.new(
        task:, task_locker: ->(&block) { block.call }, commit_locker: ->(&block) { block.call },
        freshness_reader: lambda do |current|
          Hive::PlanReview::TransitionGuard.freshness(task:, projection: Hive::PlanReview::Projection.new(current), config:)
        end
      )
      args = decline_arguments(record)
      File.write(path, "# External edit\n")
      error = assert_rejected_without_writes(store, Hive::PlanReview::StaleDecision) { service.apply(**args) }
      assert_includes error.message, "canonical plan changed"
      File.write(path, plan)
      config["plan_review"]["adapter"] = "new-adapter"
      error = assert_rejected_without_writes(store, Hive::PlanReview::StaleDecision) { service.apply(**args) }
      assert_includes error.message, "policy changed"
    end
  end

  def test_decline_requires_an_open_gated_finding
    [ finding("manual"), finding("safe_auto"), finding("fyi"),
      Hive::PlanReview::Finding.new(finding("gated_auto").to_h.merge("lifecycle" => "resolved")) ].each do |entry|
      with_service(finding: entry) do |service, store, record|
        assert_rejected_without_writes(store, Hive::PlanReview::ConflictingDecision) do
          service.apply(**decline_arguments(record))
        end
      end
    end
  end

  def test_a_decline_conflicts_with_changed_reason_alternative_approval_and_answer
    with_service(finding: finding("gated_auto")) do |service, store, record|
      args = decline_arguments(record)
      service.apply(**args)
      [ { reason: "different reason" }, { value: { alternative: "Close the reader" } },
        { action: "approve_finding" }, { action: "answer_finding", value: { answer: "yes" } } ].each do |change|
        assert_rejected_without_writes(store, Hive::PlanReview::ConflictingDecision) { service.apply(**args.merge(change)) }
      end
    end
    %w[approve_finding answer_finding].each do |action|
      with_service(finding: finding("gated_auto")) do |service, store, record|
        args = decline_arguments(record)
        service.apply(**args.merge(action:, value: { answer: "yes" }))
        assert_rejected_without_writes(store, Hive::PlanReview::ConflictingDecision) { service.apply(**args) }
      end
    end
  end

  def test_interrupted_decline_owns_the_target_and_replay_finishes_its_original_receipt
    with_service(finding: finding("gated_auto")) do |service, store, record|
      args = decline_arguments(record)
      interrupted_store = service.instance_variable_get(:@store)
      interrupted_store.define_singleton_method(:publish_current!) { |*, **| raise IOError, "simulated interruption" }
      assert_raises(IOError) { service.apply(**args) }

      assert_equal record.to_h, store.current.to_h
      paths = Dir.glob(File.join(store.root, "reviews/*/decisions/*/*.json"))
      assert_equal 1, paths.length
      original_bytes = File.binread(paths.first)
      original = JSON.parse(original_bytes)
      service.instance_variable_set(:@clock, -> { Time.utc(2026, 8, 13) })
      service.instance_variable_set(:@store, store)
      assert_rejected_without_writes(store, Hive::PlanReview::ConflictingDecision) do
        service.apply(**args.merge(action: "approve_finding"))
      end
      assert_equal original, service.apply(**args).decision.to_h
      assert_equal original, store.current_validated["decisions"].fetch(0)
      assert_equal original_bytes, File.binread(paths.first)
      snapshot = durable_state(store)
      assert service.apply(**args).noop?
      assert_equal snapshot, durable_state(store)
    end
  end

  def test_sanitized_projection_must_fit_before_a_new_receipt_is_written
    with_service(finding: finding("gated_auto")) do |service, store, record|
      # Grow an existing, valid finding so the new reason fits its own
      # receipt but cannot fit in the projection alongside the finding.
      rows = record["findings"].map { |entry| entry.merge("description" => "d" * (1024 * 1024)) }
      full = Hive::PlanReview::Record.new(record.to_h.merge("version" => 2, "findings" => rows))
      store.publish_current!(full, expected_version: 1)
      args = decline_arguments(full).merge(reason: "r" * (1024 * 1024))
      error = assert_rejected_without_writes(store, Hive::PlanReview::InvalidRecord) { service.apply(**args) }
      assert_includes error.message, "size limit"
      assert_operator error.message.bytesize, :<, 200
      assert_equal full.to_h, store.current_validated.to_h
    end
  end

  def test_manual_answer_is_not_mistaken_for_verified_resolution
    with_service(finding: finding("manual")) do |service, store, record|
      result = service.apply(**decision_arguments(
        record, action: "answer_finding",
        target: record["findings"].first.fetch("fingerprint"),
        value: { "answer" => "Use the reversible export path." }
      ))

      assert result.applied
      assert_equal "answered", store.current["findings"].first.fetch("lifecycle")
      refute store.current.execution_allowed?
    end
  end

  def test_gated_finding_answer_selects_an_alternative_instead_of_approving
    with_service(finding: finding("gated_auto")) do |service, store, record|
      target = record["findings"].first.fetch("fingerprint")
      result = service.apply(**decision_arguments(
        record, action: "answer_finding", target:,
        value: { "answer" => "Decline; keep the hold for the owning task." }
      ))

      assert result.applied
      answered = store.current["findings"].first
      assert_equal "answered", answered.fetch("lifecycle")
      assert_equal "Decline; keep the hold for the owning task.", answered.fetch("answer")
      refute store.current.execution_allowed?
      assert_raises(Hive::PlanReview::ConflictingDecision) do
        service.apply(**decision_arguments(store.current, action: "approve_finding", target:))
      end
    end
  end

  def test_conflicting_and_stale_decisions_are_rejected
    with_service(finding: finding("manual")) do |service, _store, record|
      target = record["findings"].first.fetch("fingerprint")
      service.apply(**decision_arguments(
        record, action: "answer_finding", target:,
        value: { "answer" => "Use option A." }
      ))

      assert_raises(Hive::PlanReview::ConflictingDecision) do
        service.apply(**decision_arguments(
          record, action: "answer_finding", target:,
          value: { "answer" => "Use option B." }
        ))
      end
    end

    with_service(finding: finding("gated_auto")) do |service, _store, record|
      assert_raises(Hive::PlanReview::StaleDecision) do
        service.apply(**decision_arguments(
          record, action: "approve_finding",
          target: record["findings"].first.fetch("fingerprint"),
          expected_artifact_digest: "0" * 64
        ))
      end
    end
  end

  def test_coverage_waiver_and_mandatory_downgrade_require_exact_authority
    with_service(level: "mandatory") do |service, store, record|
      coverage = record["coverage"].first
      waiver = service.apply(**decision_arguments(
        record, action: "waive_coverage", target: coverage.fetch("fingerprint"),
        value: { "coverage" => coverage.fetch("name") }, reason: "Operator accepts outage."
      ))

      assert waiver.applied
      assert_equal "waived", store.current["coverage"].first.fetch("status")
      current = store.current
      downgrade = service.apply(**decision_arguments(
        current, action: "downgrade_level", value: { "level" => "standard" },
        reason: "Exact review is safe to fail open."
      ))
      assert downgrade.applied
      assert_equal "standard", store.current.effective_level
    end
  end

  def test_authority_actions_reject_agent_origin_and_missing_reason
    with_service(finding: finding("gated_auto")) do |service, _store, record|
      assert_raises(Hive::PlanReview::UnauthorizedAction) do
        service.apply(**decision_arguments(
          record, action: "approve_finding",
          target: record["findings"].first.fetch("fingerprint"),
          origin: "daemon", authorized: false
        ))
      end
    end

    with_service(level: "mandatory") do |service, _store, record|
      assert_raises(Hive::PlanReview::InvalidAction) do
        service.apply(**decision_arguments(
          record, action: "downgrade_level", value: { "level" => "standard" },
          reason: nil
        ))
      end
    end
  end

  def test_retry_only_accepts_transient_outcomes
    with_service(routes: [ route("timeout") ]) do |service, store, record|
      result = service.apply(**decision_arguments(record, action: "retry", authorized: false))

      assert result.applied
      assert_equal "reviewing", store.current.state
      assert_equal "pra-#{'e' * 64}", result.decision.target_fingerprint
      reset = store.current["routes"].last
      assert reset.fetch("recovery_reset")
      assert_nil reset["retry_at"]
      refute reset.key?("attempt_id")
    end

    with_service(routes: [ route("unsupported") ]) do |service, _store, record|
      assert_raises(Hive::PlanReview::InvalidAction) do
        service.apply(**decision_arguments(record, action: "retry", authorized: false))
      end
    end
  end

  def test_retry_can_target_transient_verification_and_request_review_resets_terminal_route
    verification = route("timeout").merge("role" => "verification")
    with_service(routes: [ verification ]) do |service, store, record|
      result = service.apply(**decision_arguments(record, action: "retry", authorized: false))
      assert result.applied
      assert_equal "reviewing", store.current.state
      assert_equal "verification", store.current["routes"].last.fetch("role")
      assert store.current["routes"].last.fetch("recovery_reset")
    end

    with_service(routes: [ route("unsupported") ]) do |service, store, record|
      result = service.apply(**decision_arguments(
        record, action: "request_review", authorized: false
      ))
      assert result.applied
      reset = store.current["routes"].last
      assert reset.fetch("recovery_reset")
      assert_equal "retryable_failure", reset.fetch("outcome")
      refute reset.key?("attempt_id")
    end
  end

  def test_request_review_cannot_clear_a_verification_finding
    blocker = {
      "owner" => "operator", "reason" => "verification_finding",
      "finding_fingerprint" => "prf-#{'f' * 64}"
    }
    with_service(routes: [ route("success").merge("role" => "verification") ],
                 blockers: [ blocker ]) do |service, store, record|
      error = assert_raises(Hive::PlanReview::InvalidAction) do
        service.apply(**decision_arguments(
          record, action: "request_review", authorized: false
        ))
      end

      assert_includes error.message, "linked plan generation"
      assert_equal 1, store.current["routes"].length
    end
  end

  def test_request_review_can_rerun_successful_adversarial_output_with_unknown_identity
    primary = route("success")
    adversarial = route("success").merge(
      "role" => "adversarial", "attempt_id" => "pra-#{'f' * 64}",
      "independence_verified" => false, "independence_reason" => "reviewer_family_unknown"
    )
    with_service(routes: [ primary, adversarial ]) do |service, store, record|
      arguments = decision_arguments(record, action: "request_review", authorized: false)
      assert service.apply(**arguments).applied
      assert_equal primary, store.current["routes"].first
      assert_equal adversarial, store.current["routes"][1]
      reset = store.current["routes"].last
      assert_equal "adversarial", reset["role"]
      assert reset["recovery_reset"]
      refute store.current.execution_allowed?
      assert_raises(Hive::PlanReview::InvalidAction) do
        service.apply(**decision_arguments(store.current, action: "request_review", authorized: false))
      end
    end
  end

  def test_request_review_does_not_reset_successful_independent_or_same_family_reviews
    [ "different_model_family", "same_model_family" ].each do |reason|
      adversarial = route("success").merge(
        "role" => "adversarial", "independence_reason" => reason,
        "independence_verified" => reason == "different_model_family"
      )
      with_service(routes: [ adversarial ]) do |service, _store, record|
        assert_raises(Hive::PlanReview::InvalidAction) do
          service.apply(**decision_arguments(record, action: "request_review", authorized: false))
        end
      end
    end
  end

  def test_request_review_resets_each_current_terminal_reviewer_route
    primary = route("terminal_failure")
    adversarial = route("unsupported").merge(
      "role" => "adversarial", "attempt_id" => "pra-#{'f' * 64}"
    )
    planner_revision = route("terminal_failure").merge(
      "role" => "planner_revision", "attempt_id" => "pra-#{'e' * 64}"
    )
    with_service(routes: [ primary, adversarial, planner_revision ]) do |service, store, record|
      result = service.apply(**decision_arguments(
        record, action: "request_review", authorized: false
      ))

      assert result.applied
      assert_match(/\Areview-[0-9a-f]{64}\z/, result.decision.target_fingerprint)
      resets = store.current["routes"].last(3)
      assert_equal %w[primary adversarial planner_revision],
                   resets.map { |entry| entry.fetch("role") }
      assert resets.all? { |entry| entry.fetch("recovery_reset") }
      assert resets.all? { |entry| entry.fetch("outcome") == "retryable_failure" }
      assert resets.none? { |entry| entry.key?("attempt_id") }
    end
  end

  def test_request_review_identity_changes_for_a_new_terminal_attempt
    with_service(routes: [ route("terminal_failure") ]) do |service, store, record|
      first = service.apply(**decision_arguments(
        record, action: "request_review", authorized: false
      ))
      current = store.current
      next_route = route("terminal_failure").merge("attempt_id" => "pra-#{'f' * 64}")
      retried = Hive::PlanReview::Record.new(current.to_h.merge(
        "version" => current.version + 1,
        "routes" => current["routes"] + [ next_route ],
        "attempt_ids" => current["attempt_ids"] + [ next_route.fetch("attempt_id") ],
        "current_attempt_id" => next_route.fetch("attempt_id")
      ))
      store.publish_current!(retried, expected_version: current.version)

      second = service.apply(**decision_arguments(
        store.current, action: "request_review", authorized: false
      ))

      assert second.applied
      refute_equal first.decision.target_fingerprint, second.decision.target_fingerprint
      refute_equal first.decision.decision_id, second.decision.decision_id
    end
  end

  def test_action_value_normalization_is_shared_by_cli_and_web_callers
    assert_equal({ "answer" => "yes" }, Hive::PlanReview::DecisionService.action_value(
      "answer-finding", answer: "yes"
    ))
    assert_equal({ "coverage" => "adversarial" }, Hive::PlanReview::DecisionService.action_value(
      "waive_coverage", coverage: "adversarial"
    ))
    assert_equal({}, Hive::PlanReview::DecisionService.action_value("retry"))
  end

  def test_persisted_raise_is_idempotent_and_never_lowers
    with_task do |task|
      first = Hive::PlanReview::DecisionService.persist_raise!(
        task:, level: "mandatory", operator: "alice"
      )
      replay = Hive::PlanReview::DecisionService.persist_raise!(
        task:, level: "mandatory", operator: "alice"
      )

      assert first.fetch("applied")
      refute replay.fetch("applied")
      assert_raises(Hive::PlanReview::InvalidAction) do
        Hive::PlanReview::DecisionService.persist_raise!(
          task:, level: "standard", operator: "alice"
        )
      end
    end
  end

  def test_raise_action_writes_level_receipt_under_the_existing_task_lock
    with_service(real_task_lock: true) do |service, store, record|
      result = service.apply(**decision_arguments(
        record, action: "raise_level", value: { "level" => "mandatory" },
        authorized: false, origin: "daemon"
      ))

      assert result.applied
      receipt = JSON.parse(File.read(File.join(store.root, "level.json")))
      assert_equal "mandatory", receipt.fetch("level")
      assert_equal "reviewing", store.current.state
    end
  end

  def test_invalid_decision_branches_remain_typed_and_fail_closed
    with_service(finding: finding("safe_auto")) do |service, _store, record|
      assert_raises(Hive::PlanReview::ConflictingDecision) do
        service.apply(**decision_arguments(
          record, action: "approve_finding", target: record["findings"].first.fetch("fingerprint")
        ))
      end
    end
    with_service(finding: finding("safe_auto")) do |service, _store, record|
      assert_raises(Hive::PlanReview::ConflictingDecision) do
        service.apply(**decision_arguments(
          record, action: "answer_finding",
          target: record["findings"].first.fetch("fingerprint"), value: { "answer" => "no" }
        ))
      end
    end
    with_service(finding: finding("gated_auto")) do |service, _store, record|
      assert_raises(Hive::PlanReview::InvalidAction) do
        service.apply(**decision_arguments(record, action: "answer_finding"))
      end
    end
    with_service do |service, _store, record|
      assert_raises(Hive::PlanReview::InvalidAction) do
        service.apply(**decision_arguments(
          record, action: "waive_coverage", target: "coverage", value: {}
        ))
      end
      assert_raises(Hive::PlanReview::InvalidAction) do
        service.apply(**decision_arguments(record, action: "unknown", target: "unknown-target"))
      end
      assert_raises(Hive::PlanReview::InvalidAction) do
        service.apply(**decision_arguments(record, action: "approve_finding"))
      end
      assert_raises(Hive::PlanReview::InvalidAction) do
        service.apply(**decision_arguments(
          record, action: "downgrade_level", value: { "level" => "skip" },
          reason: "not mandatory"
        ))
      end
      service.instance_variable_set(
        :@freshness_checker, ->(_current) { raise Hive::PlanReview::StaleObservation, "stale" }
      )
      assert_raises(Hive::PlanReview::StaleDecision) do
        service.apply(**decision_arguments(record, action: "request_review"))
      end
    end
    with_service(level: "mandatory") do |service, _store, record|
      assert_raises(Hive::PlanReview::InvalidAction) do
        service.apply(**decision_arguments(
          record, action: "raise_level", value: { "level" => "mandatory" }
        ))
      end
    end
    with_service(routes: [ route("timeout") ]) do |service, _store, record|
      assert_raises(Hive::PlanReview::StaleDecision) do
        service.apply(**decision_arguments(
          record, action: "retry", target: "pra-#{'0' * 64}", authorized: false
        ))
      end
    end
  end

  def test_persisted_raise_rejects_skip_and_recovers_from_corrupt_prior_receipt
    with_task do |task|
      assert_raises(Hive::PlanReview::InvalidAction) do
        Hive::PlanReview::DecisionService.persist_raise!(
          task:, level: "skip", operator: "alice"
        )
      end
      root = Hive::PlanReview::Store.new(task_folder: task.folder).root
      FileUtils.mkdir_p(root)
      File.write(File.join(root, "level.json"), "not json")
      result = Hive::PlanReview::DecisionService.persist_raise!(
        task:, level: "standard", operator: "alice"
      )
      assert result.fetch("applied")
    end
  end

  def test_invalid_review_rejects_decisions_and_restart_with_its_reason
    invalid = ->(*) { { "status" => "invalid", "reason" => "plan.md is missing" } }
    with_service(finding: finding("gated_auto"), freshness_reader: invalid) do |service, _store, record|
      target = record["findings"].first.fetch("fingerprint")

      stale = assert_raises(Hive::PlanReview::StaleDecision) do
        service.apply(**decision_arguments(record, action: "approve_finding", target:))
      end
      assert_equal "plan review changed; refresh the current observation", stale.message
      restart = assert_raises(Hive::PlanReview::InvalidAction) do
        service.apply(**decision_arguments(record, action: "restart"))
      end
      assert_equal "restart applies only to a stale plan review; this review is invalid (plan.md is missing); " \
                   "use retry or request-review", restart.message
    end
  end

  private

  def decline_arguments(record)
    decision_arguments(record, action: "decline_finding", target: record["findings"].first.fetch("fingerprint"),
                       reason: "Long-lived readers can block quiesce indefinitely.")
  end

  def durable_state(store)
    paths = [ store.current_path, *Dir.glob(File.join(store.root, "reviews/*/decisions/*/*.json")) ]
    paths.to_h { |path| [ path, File.binread(path) ] }
  end

  def assert_rejected_without_writes(store, error, &block)
    before = durable_state(store)
    raised = assert_raises(error, &block)
    assert_equal before, durable_state(store)
    raised
  end

  def with_service(level: "standard", finding: nil, routes: [], blockers: [], real_task_lock: false,
                   freshness_reader: nil)
    with_task do |task|
      store = Hive::PlanReview::Store.new(task_folder: task.folder)
      manifest = manifest_record(level:)
      store.create_review!(manifest)
      record = projection_record(manifest, finding:, routes:, blockers:)
      store.publish_current!(record, expected_version: nil)
      options = {
        task:, clock: -> { Time.utc(2026, 8, 12, 12) },
        commit_locker: ->(&block) { block.call }, committer: ->(*) { }
      }
      if freshness_reader
        options[:freshness_reader] = freshness_reader
      else
        options[:freshness_checker] = ->(_current) { }
      end
      options[:task_locker] = ->(&block) { block.call } unless real_task_lock
      service = Hive::PlanReview::DecisionService.new(**options)
      yield service, store, store.current
    end
  end

  def with_task
    Dir.mktmpdir("hive-plan-review-decision") do |root|
      folder = File.join(root, ".hive-state", "stages", "3-plan", "demo-task")
      FileUtils.mkdir_p(folder)
      Hive::TaskMeta.write(folder, id: "task-1", slug: "demo-task", display_name: nil)
      prepare_test_task_lease_repository(folder)
      yield FakeTask.new(
        folder:, project_root: root, hive_state_path: File.join(root, ".hive-state"),
        slug: "demo-task", id: "task-1", stage_index: 3, stage_name: "plan"
      )
    end
  end

  def manifest_record(level:)
    Hive::PlanReview::Record.new(
      "schema" => "hive-plan-review", "schema_version" => 1, "kind" => "manifest",
      "review_id" => "pr-#{'a' * 64}", "prior_review_id" => nil,
      "task_id" => "task-1", "task_generation" => "generation-1",
      "plan_digest" => "b" * 64, "policy_fingerprint" => "c" * 64,
      "computed_level" => level, "effective_level" => level,
      "created_at" => "2026-08-12T12:00:00Z"
    )
  end

  def projection_record(manifest, finding:, routes:, blockers:)
    coverage = {
      "name" => "adversarial", "required" => true, "status" => "failed",
      "fingerprint" => Hive::PlanReview::Identity.coverage(
        review_id: manifest.review_id, name: "adversarial",
        policy_fingerprint: manifest.policy_fingerprint
      )
    }
    Hive::PlanReview::Record.new(
      manifest.to_h.merge(
        "kind" => "projection", "version" => 1, "candidate_plan_digest" => nil,
        "state" => "awaiting_decision", "outcome" => nil,
        "attempt_ids" => routes.map { |entry| entry.fetch("attempt_id") },
        "current_attempt_id" => routes.last&.fetch("attempt_id"),
        "coverage" => [ coverage ], "findings" => Array(finding).map(&:to_h),
        "decisions" => [], "routes" => routes, "artifacts" => {},
        "blockers" => blockers, "required_action" => "operator action",
        "degradation_reason" => nil, "execution_allowed" => false,
        "updated_at" => "2026-08-12T12:00:00Z"
      )
    )
  end

  def finding(classification)
    Hive::PlanReview::Finding.new(
      "source" => "whole_document", "classification" => classification,
      "risk" => "high", "title" => "Resolve safety boundary",
      "description" => "The plan needs an explicit operator disposition.",
      "evidence" => {
        "path" => "plan.md", "start_line" => 2, "end_line" => 3,
        "anchor_digest" => "d" * 64
      },
      "lifecycle" => "open", "display_order" => 1
    )
  end

  def route(outcome)
    {
      "role" => "primary", "outcome" => outcome,
      "attempt_id" => "pra-#{'e' * 64}",
      "requested" => {}, "actual" => {}, "capability_result" => "present",
      "independence_verified" => false
    }
  end

  def decision_arguments(record, action:, target: nil, value: nil, reason: nil,
                         expected_artifact_digest: nil, origin: "cli", authorized: true)
    {
      action:, review_id: record.review_id,
      task_generation: record.task_generation,
      policy_fingerprint: record.policy_fingerprint,
      expected_artifact_digest: expected_artifact_digest ||
        Hive::PlanReview::Projection.new(record).observation_digest,
      target_fingerprint: target, value:, reason:, origin:, operator: "alice", authorized:
    }
  end
end
