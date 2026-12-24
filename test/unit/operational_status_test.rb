require "test_helper"
require "json_schemer"
require "hive/operational_status"
require "hive/commands/status"
require_relative "../support/review_grant_fixture"
require "hive/review_publication_recovery"

class OperationalStatusTest < Minitest::Test
  include HiveTestHelper
  include ReviewGrantFixture
  STATES = %w[
    unknown running needs_repair waiting_on_you
    waiting_on_provider_or_scheduler completion_ready idle
  ].freeze

  def setup
    Hive::RuntimeControlPlane.database.migrate!
  end

  def test_review_grant_remains_operator_owned_with_current_scheduler_and_missing_recovery_observation
    with_review_grant_task do |task, _config|
      source = review_grant_source(task)
      raw = source.dig("projects", 0, "tasks", 0)
      scheduler = scheduler_snapshot_for(raw, decision: "not_evaluated", reason: "Operator intervention required")
      scheduler.fetch("tasks").first.fetch("identity")["project"] = task.project_name
      result = review_grant_projection(task, source: source, daemon_enabled: true, scheduler: scheduler)
      row = result.fetch("tasks").first

      assert_equal "current", result.dig("scheduler", "status")
      assert_equal "recovery_observation_missing", row.dig("recovery", "reason")
      assert_equal "eligible", row.dig("review_grant", "state")
      assert_equal "waiting_on_you", row.fetch("state")
      assert_equal "operator", row.fetch("blocker_owner")
      assert_equal "review_grant_available", row.fetch("reasons").first.fetch("code")
      assert_equal "operator_attested", row.dig("review_grant", "action", "risk_class")
      assert row.fetch("closure"), "closure remains a separate operator option"
      assert_review_grant_schema(result)
    end
  end

  def test_review_grant_does_not_hide_unavailable_scheduler_evidence
    with_review_grant_task do |task, _config|
      result = review_grant_projection(task, daemon_enabled: true)

      assert_equal "eligible", result.dig("tasks", 0, "review_grant", "state")
      assert_equal "operator", result.dig("tasks", 0, "blocker_owner")
      assert_equal "unavailable", result.dig("scheduler", "status")
      assert_equal "partial", result.fetch("completeness")
      assert_includes result.fetch("issues").map { |issue| issue.fetch("code") }, "scheduler_unavailable"
      assert_review_grant_schema(result)
    end
  end

  def test_current_grant_states_and_sealed_spending_survive_fresh_status_readers
    with_review_grant_task do |task, _config|
      budget, receipt = record_review_grant(task, passes: 2)
      pending = review_grant_projection(task)
      assert_equal "pending", pending.dig("tasks", 0, "review_grant", "state")
      assert_equal 2, pending.dig("tasks", 0, "review_grant", "remaining")
      assert_review_grant_schema(pending)
      Hive::Markers.clear_current(task.state_file, expected_name: :review_stale, match_attrs: receipt.dig("evidence", "marker", "attrs"))
      applied = review_grant_projection(task)
      assert_equal "applied", applied.dig("tasks", 0, "review_grant", "state")
      assert_nil applied.dig("tasks", 0, "recovery")
      assert_review_grant_schema(applied)

      Hive::Markers.set(task.state_file, :review_working, phase: "fix", pass: 4)
      fixing = review_grant_projection(task)
      grant = fixing.dig("tasks", 0, "review_grant")
      assert_equal "fixing", grant.fetch("state")
      assert_equal({ "decision_id" => receipt.fetch("decision_id"), "slot" => 1 }, grant.fetch("incomplete_slot"))
      assert_review_grant_schema(fixing)
      2.times do |index|
        Hive::Lock.with_task_lock(task.folder) do
          budget.complete_fix!(snapshot: budget.observe, pass: 4 + index, head: Hive::Stages::Review.git_head(task.worktree_path))
        end
      end
      Hive::Markers.clear_current(task.state_file, expected_name: :review_working)
      verifying = review_grant_projection(task)
      grant = verifying.dig("tasks", 0, "review_grant")
      assert_equal "verifying", grant.fetch("state")
      assert_equal [ 2, 2, 0 ], grant.values_at("granted", "spent", "remaining")
      assert_nil grant.fetch("incomplete_slot")
      refute grant.key?("action")
      refute grant.key?("evidence_token")
      assert_nil verifying.dig("tasks", 0, "recovery")
      assert_review_grant_schema(verifying)
    end
  end

  def test_non_final_parks_keep_remaining_slots_visible_without_canonical_recovery
    with_review_grant_task do |task, _config|
      budget, receipt = record_review_grant(task, passes: 3)
      Hive::Markers.clear_current(task.state_file, expected_name: :review_stale, match_attrs: receipt.dig("evidence", "marker", "attrs"))
      Hive::Lock.with_task_lock(task.folder) do
        budget.complete_fix!(snapshot: budget.observe, pass: 4, head: Hive::Stages::Review.git_head(task.worktree_path))
      end
      [ [ :review_error, "limits_reached" ], [ :review_ci_stale, "ci_timeout" ], [ :review_stale, "max_passes" ], [ :review_stale, "wall_clock_budget" ] ].each do |marker, reason|
        Hive::Markers.set(task.state_file, marker, reason: reason, phase: "fix", pass: 5)
        result = review_grant_projection(task)
        grant = result.dig("tasks", 0, "review_grant")

        assert_equal "suspended", grant.fetch("state")
        assert_equal [ 3, 1, 2 ], grant.values_at("granted", "spent", "remaining")
        assert_equal marker.to_s, grant.dig("blocking_marker", "name")
        assert_equal reason, grant.dig("blocking_marker", "attrs", "reason")
        assert_match(/existing recovery route/, grant.fetch("remediation"))
        refute grant.key?("evidence_token")
        refute grant.key?("action")
        refute result.dig("tasks", 0, "recovery", "request_id")
        assert_review_grant_schema(result)
      end
    end
  end

  def test_completion_and_integer_generation_expiry_advertise_zero_usable_allowance
    [ :completed, :generation ].each do |cause|
      with_review_grant_task do |task, _config|
        _budget, receipt = record_review_grant(task, passes: 2)
        Hive::Markers.clear_current(task.state_file, expected_name: :review_stale, match_attrs: receipt.dig("evidence", "marker", "attrs"))
        if cause == :completed
          Hive::Markers.set(task.state_file, :review_complete, pass: 5)
        else
          event = Hive::TaskJournal::Envelope.authoritative({
            event_type: "generation_advanced", task: { "id" => task.id, "slug" => task.slug },
            workflow: "coding", stage: "6-review", attempt_id: "new-input", task_generation: 1,
            reason: "Task input changed", payload: {}
          })
          File.open(File.join(task.folder, "task-journal.jsonl"), "a") { |file| file.puts(JSON.generate(event)) }
        end
        result = review_grant_projection(task)
        grant = result.dig("tasks", 0, "review_grant")

        assert_equal(cause == :completed ? "completed" : "expired", grant.fetch("state"))
        assert_equal 0, grant.fetch("remaining")
        assert_equal receipt.fetch("decision_id"), grant.fetch("decision_id")
        assert_equal receipt.fetch("scope"), grant.fetch("original_scope")
        assert File.file?(grant.fetch("audit_path"))
        refute grant.key?("evidence_token")
        refute grant.key?("action")
        assert_review_grant_schema(result)
      end
    end
  end

  def test_invalid_history_and_changed_grant_findings_show_specific_unavailable_evidence
    [ :history, :findings ].each do |cause|
      with_review_grant_task do |task, _config|
        if cause == :history
          File.write(File.join(task.folder, "task-journal.jsonl"), "malformed history\n")
        else
          _budget, receipt = record_review_grant(task, passes: 2)
          Hive::Markers.clear_current(task.state_file, expected_name: :review_stale, match_attrs: receipt.dig("evidence", "marker", "attrs"))
          File.write(File.join(task.folder, "reviews", "codex-04.md"), "- [x] Changed accepted finding\n")
        end
        before = review_grant_files(task)
        result = review_grant_projection(task)
        row = result.fetch("tasks").first

        assert_nil row.fetch("review_grant")
        diagnostic = row.dig("evidence", "review_grant_diagnostic")
        assert_equal(cause == :history ? "invalid_task_history" : "evidence_changed", diagnostic.fetch("reason"))
        assert_match(cause == :history ? /journal|history|record/i : /artifact|findings/i, diagnostic.fetch("remediation"))
        assert_includes row.fetch("reasons").map { |reason| reason.fetch("code") }, "review_grant_unavailable"
        assert_equal before, review_grant_files(task)
      end
    end
  end

  def test_read_only_restart_preserves_derived_grant_and_audit_bytes
    with_review_grant_task do |task, _config|
      _budget, receipt = record_review_grant(task, passes: 2)
      Hive::Markers.clear_current(task.state_file, expected_name: :review_stale, match_attrs: receipt.dig("evidence", "marker", "attrs"))
      source = review_grant_source(task)
      before = review_grant_files(task)
      expected = review_grant_projection(task, source: source).dig("tasks", 0, "review_grant")
      modes = [ task.folder, *Dir.glob(File.join(task.folder, "**", "*"), File::FNM_DOTMATCH) ].reject { |path| %w[. ..].include?(File.basename(path)) }.to_h do |path|
        [ path, File.stat(path).mode & 0o777 ]
      end
      begin
        modes.each_key { |path| File.chmod(File.directory?(path) ? 0o500 : 0o400, path) }
        2.times do
          result = review_grant_projection(task, source: source)
          assert_equal expected, result.dig("tasks", 0, "review_grant")
          assert_review_grant_schema(result)
        end
        assert_equal before, review_grant_files(task)
      ensure
        modes.each { |path, mode| File.chmod(mode, path) }
      end
    end
  end

  def test_unrelated_task_skips_review_evidence_and_git_reads
    with_replaced_singleton_method(Hive::ReviewBudget, :new, ->(**) { flunk "unrelated tasks must not scan review evidence or HEAD" }) do
      result = project(status_payload(task(action: "ready_to_run", slug: "unrelated")))
      assert_nil result.dig("tasks", 0, "review_grant")
      assert_nil result.dig("tasks", 0, "evidence", "review_grant_diagnostic")
      assert_review_grant_schema(result)
    end
  end

  def test_live_owner_keeps_eligible_review_grant_unavailable_until_refresh
    with_review_grant_task do |task, _config|
      source = review_grant_source(task)
      source.dig("projects", 0, "tasks", 0).merge!("live_task_lock" => true, "action" => "agent_running", "task_lock_pid" => Process.pid)
      row = review_grant_projection(task, source: source).fetch("tasks").first

      assert_equal "running", row.fetch("state")
      assert_nil row.fetch("review_grant")
      assert_equal "live_owner", row.dig("evidence", "review_grant_diagnostic", "reason")
      assert_match(/current task owner/, row.dig("evidence", "review_grant_diagnostic", "remediation"))
    end
  end

  def test_workflow_identity_change_during_status_read_refuses_grant_without_crashing
    with_review_grant_task do |task, _config|
      source = review_grant_source(task)
      metadata = YAML.safe_load(File.read(Hive::TaskMeta.path(task.folder)))
      metadata["workflow"] = "unknown-review-workflow"
      File.write(Hive::TaskMeta.path(task.folder), metadata.to_yaml)
      before = review_grant_files(task)
      row = review_grant_projection(task, source: source).fetch("tasks").first

      assert_nil row.fetch("review_grant")
      assert_equal "evidence_unavailable", row.dig("evidence", "review_grant_diagnostic", "reason")
      assert_match(/refresh operational status/, row.dig("evidence", "review_grant_diagnostic", "remediation"))
      assert_equal before, review_grant_files(task)
    end
  end

  def test_status_reads_current_receipts_and_bounded_audit_tail_without_archived_budget
    with_review_grant_task do |task, _config|
      budget, receipt = record_review_grant(task, passes: 2)
      Hive::Markers.clear_current(task.state_file, expected_name: :review_stale, match_attrs: receipt.dig("evidence", "marker", "attrs"))
      source = review_grant_source(task)
      expected = review_grant_projection(task, source: source).dig("tasks", 0, "review_grant")
      # Older retention bytes lie outside the bounded tail; current receipts
      # and the intact recent audit entry remain the only applicable evidence.
      File.binwrite(budget.audit_path, "x" * (Hive::ReviewBudget::Store::MAX_AUDIT_TAIL + 1) + "\n" + File.binread(budget.audit_path))
      archive = File.join(task.folder, "reviews", "archive", "old-review")
      FileUtils.mkdir_p(archive)
      File.write(File.join(archive, "review-grant-#{'f' * 64}.json"), "malformed archived retention\n")
      before = review_grant_files(task)
      result = review_grant_projection(task, source: source)

      assert_equal expected, result.dig("tasks", 0, "review_grant")
      assert_equal before, review_grant_files(task)
      assert_review_grant_schema(result)
    end
  end

  def test_review_publication_evidence_is_projected_without_remote_or_git_reads
    evidence = { "publication" => "published", "verification" => "pending", "worktree" => "/owned/path with spaces",
      "branch" => "task", "local_head" => "a" * 40, "remote_head" => "a" * 40,
      "is_draft" => true, "pr_state" => "OPEN", "ready_command" => "gh pr ready 42" }
    attrs = Hive::ReviewPublicationRecovery.encode(evidence).merge("reason" => "final_fix_unverified", "pass" => "3", "accepted" => "1")
    result = project(status_payload(task(action: "recover_review", slug: "fix", marker: "review_stale", attrs: attrs))).fetch("tasks").first
    assert_nil result["action"]
    diagnostic = result.fetch("review_publication")
    assert_equal "published", diagnostic["publication"]
    assert_equal evidence["worktree"], diagnostic["worktree"]
    assert_nil diagnostic["retry_command"]
    assert_includes diagnostic["remediation"], "Commit fixes locally"
    assert_includes diagnostic["readiness_guidance"], "normal finalize"
  end

  def test_projects_complete_graph_into_closed_operational_states_and_archive_counts
    payload = status_payload(
      task(action: "agent_running", slug: "running", live_task_lock: true, task_lock_pid: 42),
      task(action: "needs_input", slug: "question", stage: "2-brainstorm", unanswered_questions: 2),
      task(action: "ready_to_run", slug: "provider", held: {
        "reason" => "quota", "provider" => "codex", "retry_after" => "2026-07-20T12:00:00Z"
      }),
      task(action: "error", slug: "repair", marker: "error", attrs: { "reason" => "agent_died" }),
      task(action: "ready_to_archive", slug: "complete", stage: "8-finalize", marker: "complete"),
      task(action: "ready_to_plan", slug: "idle", stage: "2-brainstorm", marker: "complete"),
      task(action: "archived", slug: "archived", stage: "9-done", marker: "complete"),
      hidden_count: 4
    )

    result = project(payload)

    assert_equal "hive-operational-status", result.fetch("schema")
    assert_equal Hive::Schemas::SCHEMA_VERSIONS.fetch("hive-operational-status"),
                 result.fetch("schema_version")
    assert_equal true, result.fetch("ok")
    assert_equal "release", result.dig("runtime", "channel")
    assert_equal 6, result.dig("summary", "active")
    assert_equal 1, result.dig("archive", "count")
    assert_equal 4, result.dig("summary", "hidden_archived_task_count")
    assert_equal STATES, result.dig("summary", "states").keys
    assert_equal %w[
      running waiting_on_you waiting_on_provider_or_scheduler needs_repair completion_ready idle
    ].sort, result.fetch("tasks").map { |row| row.fetch("state") }.sort
    refute result.fetch("tasks").any? { |row| row.dig("identity", "slug") == "archived" }
  end

  def test_typed_attempt_diagnostic_owner_and_digest_are_preserved_before_retry_projection
    diagnostic = {
      "summary" => "provider_rate_limited (provider)",
      "detail" => "No provider-safe detail was emitted.",
      "source" => "artifact", "source_path" => "outputs/attempt-1/diagnostic.json",
      "artifact_paths" => [ "outputs/attempt-1/diagnostic.json", "logs/attempt-1.frames" ],
      "generated_by" => "local", "marker_signature" => "c" * 64,
      "suggested_next_action" => nil, "updated_at" => "2026-07-20T10:00:00Z",
      "code" => "provider_rate_limited", "owner" => "provider",
      "diagnostic_digest" => "d" * 64
    }
    row = task(action: "error", slug: "patrol", marker: "error").merge(
      "workflow" => "patrol-fix", "diagnostic" => diagnostic
    )

    projected = project(
      status_payload(row),
      project_context: { "demo" => { "daemon_enabled" => true } }
    ).fetch("tasks").first

    assert_equal "waiting_on_provider_or_scheduler", projected.fetch("state")
    assert_equal "provider", projected.fetch("blocker_owner")
    assert_equal "provider_rate_limited", projected.dig("reasons", 0, "code")
    assert_equal "attempt_diagnostic", projected.dig("reasons", 0, "source")
    assert_equal diagnostic, projected.dig("evidence", "diagnostic")
  end

  def test_project_scope_recomputes_one_project_and_keeps_cross_project_dependency_text
    unmet = [ { "reference" => "other:base", "blocked_by" => "other:base",
                "dependency_stage" => "4-execute", "required_gate" => "9-done" } ]
    payload = two_project_status_payload(
      demo: [
        task(action: "ready_to_run", slug: "fan-in", blocked: true,
             depends_on: %w[other:base], unmet_dependencies: unmet),
        task(action: "needs_input", slug: "question", stage: "2-brainstorm", unanswered_questions: 1),
        task(action: "archived", slug: "shipped", stage: "9-done", marker: "complete")
      ],
      other: [
        task(action: "agent_running", slug: "base", stage: "4-execute", live_task_lock: true, task_lock_pid: 42),
        task(action: "error", slug: "broken", marker: "error", attrs: { "reason" => "agent_died" }),
        task(action: "archived", slug: "old", stage: "9-done", marker: "complete"),
        task(action: "archived", slug: "older", stage: "9-done", marker: "complete")
      ]
    )

    fleet = project(payload)
    scoped = project(payload, project_scope: "demo")

    refute fleet.key?("scope"), "the fleet view keeps its existing shape"
    assert_equal({ "project" => "demo" }, scoped.fetch("scope"))
    assert_equal fleet.fetch("tasks").select { |row| row.dig("identity", "project") == "demo" },
                 scoped.fetch("tasks")
    fan_in = scoped.fetch("tasks").find { |row| row.dig("identity", "slug") == "fan-in" }
    assert_equal "blocked by other:base (4-execute, needs 9-done)", fan_in.fetch("reason")
    assert_equal unmet, fan_in.dig("dependency", "unmet_dependencies")

    assert_equal [ 4, 3, 7, 2 ], fleet.fetch("summary").values_at(
      "active", "archived", "hidden_archived_task_count", "projects_total"
    )
    assert_equal [ 2, 1, 2, 1, 1 ], scoped.fetch("summary").values_at(
      "active", "archived", "hidden_archived_task_count", "projects_total", "projects_healthy"
    )
    assert_equal 2, scoped.dig("summary", "states").values.sum
    assert_equal 0, scoped.dig("summary", "states", "running")
    assert_equal "waiting_on_you", scoped.dig("summary", "overall_state")
    assert_equal({ "count" => 1, "by_project" => [ { "project" => "demo", "count" => 1 } ], "closures" => [] },
                 scoped.fetch("archive"))
    assert_equal 1, scoped.dig("source", "task_graph", "projects_total")

    assert_equal "partial", fleet.fetch("completeness"), "the other project's legacy dirs degrade the fleet"
    assert_equal "complete", scoped.fetch("completeness")
    assert_includes fleet.fetch("issues").map { |issue| issue.fetch("project") }, "other"
    assert_empty scoped.fetch("issues")
    assert_equal "project demo is not daemon-enabled", scoped.dig("scheduler", "reason")

    schema = JSONSchemer.schema(JSON.parse(File.read(Hive::Schemas.schema_path("hive-operational-status"))))
    assert_empty schema.validate(scoped).to_a
    assert_empty schema.validate(fleet).to_a
    refute schema.valid?(scoped.merge("scope" => { "project" => "" })), "scope.project must name a project"
  end

  def test_project_scope_narrows_recovery_rows_and_rejects_a_project_absent_from_the_graph
    payload = two_project_status_payload(
      demo: [ task(action: "error", slug: "mine", marker: "error", attrs: { "reason" => "agent_died" }) ],
      other: [ task(action: "error", slug: "theirs", marker: "error", attrs: { "reason" => "agent_died" }) ]
    )
    recoveries = lambda do |scope|
      Hive::OperationalStatus.new(
        status_payload: payload, project_scope: scope, now: Time.utc(2026, 7, 20, 10, 0, 2)
      ).recovery_rows.map { |row| row.dig("identity", "project") }
    end

    assert_equal %w[demo other], recoveries.call(nil).sort
    assert_equal %w[demo], recoveries.call("demo")
    error = assert_raises(ArgumentError) { project(payload, project_scope: "missing") }
    assert_includes error.message, "\"missing\" is absent from the task graph"
  end

  def test_projects_all_unmet_dependencies_and_base_mode_with_complete_reason
    unmet = [
      { "reference" => "first", "blocked_by" => "first",
        "dependency_stage" => "7-artifacts", "required_gate" => "9-done" },
      { "reference" => "other:second", "blocked_by" => "other:second",
        "dependency_stage" => "8-finalize", "required_gate" => "9-done" }
    ]
    row = task(
      action: "ready_to_run", slug: "fan-in", blocked: true,
      depends_on: %w[first other:second], unmet_dependencies: unmet,
      dependency_base_mode: "default"
    )

    projected = project(status_payload(row)).fetch("tasks").first

    assert_nil projected.dig("dependency", "blocked_by")
    assert_nil projected.dig("dependency", "dependency_stage")
    assert_equal unmet, projected.dig("dependency", "unmet_dependencies")
    assert_equal "default", projected.dig("dependency", "dependency_base_mode")
    assert_equal "blocked by first (7-artifacts, needs 9-done), " \
                 "other:second (8-finalize, needs 9-done)",
                 projected.fetch("reason")
  end

  def test_publication_secret_park_remains_operator_owned_without_action_when_daemon_enabled
    row = task(
      action: "patrol_fix_publication_blocked", slug: "publication-block",
      stage: "5-publish", marker: "none"
    ).merge(
      "workflow" => "patrol-fix",
      "action_label" => "Publication blocked by secret policy",
      "suggested_command" => nil
    )
    projected = project(
      status_payload(row),
      project_context: { "demo" => { "daemon_enabled" => true } }
    ).fetch("tasks").first

    assert_equal "waiting_on_you", projected.fetch("state")
    assert_equal "operator", projected.fetch("blocker_owner")
    assert_equal "secret_detected", projected.dig("reasons", 0, "code")
    assert_nil projected["action"]
  end

  def test_unreadable_secret_block_reports_rework_unavailable_without_an_action
    row = task(
      action: "patrol_fix_publication_blocked", slug: "publication-block",
      stage: "5-publish", marker: "none"
    ).merge("workflow" => "patrol-fix", "suggested_command" => nil)
    unreadable = ->(**) { raise Hive::PatrolFix::ReceiptStore::InvalidReceipt, "receipt journal is unreadable" }
    result = with_replaced_singleton_method(Hive::PatrolFix::SecretRework, :current_block, unreadable) do
      project(status_payload(row))
    end
    projected = result.fetch("tasks").first

    rework = projected.fetch("secret_rework")
    assert_equal [ "unavailable", "5-publish", nil, nil, nil ],
                 rework.values_at("status", "stage", "blocked_receipt_id", "command", "action")
    assert_includes rework.fetch("remediation"), "(InvalidReceipt)"
    assert_nil projected["action"]
    schema = JSONSchemer.schema(JSON.parse(File.read(Hive::Schemas.schema_path("hive-operational-status"))))
    assert schema.valid?(result), schema.validate(result).map { |error| error.fetch("error") }.inspect

    absent = with_replaced_singleton_method(Hive::PatrolFix::SecretRework, :current_block, ->(**) { nil }) do
      project(status_payload(row)).fetch("tasks").first
    end
    assert_nil absent.fetch("secret_rework")
  end

  def test_operational_snapshot_identifies_the_active_dogfood_build
    sha = "0864de726d9a75f7bc46610a89db851c90b402ee"
    result = Hive::OperationalStatus.new(
      status_payload: status_payload,
      runtime_identity: Hive::RuntimeIdentity.new(environment: {
        "HIVE_RUNTIME_CHANNEL" => "dogfood",
        "HIVE_RUNTIME_BUILD_SHA" => sha,
        "HIVE_RUNTIME_DEPLOYMENT_ID" => "hive-dogfood-0864de726"
      }).to_h,
      now: Time.utc(2026, 7, 20, 10, 0, 2)
    ).to_h

    assert_equal "dogfood", result.dig("runtime", "channel")
    assert_equal sha, result.dig("runtime", "build_sha")
    assert_equal "#{Hive::VERSION}+dogfood.0864de726",
                 result.dig("runtime", "display_version")
  end

  def test_controller_failure_is_not_hidden_by_markerless_scheduler_brake
    %w[secret_policy_publish_blocked fix_worktree_dirty worktree_head_custody_mismatch].each do |code|
      row = task(action: "ready_to_run", slug: "controller", marker: "none").merge(
        "workflow" => "patrol-fix",
        "diagnostic" => { "source" => "artifact", "code" => code,
                          "owner" => "operator", "detail" => "Exact controller failure" }
      )
      snapshot = scheduler_snapshot_for(row, decision: "markerless_stalled", reason: "No progress")
      projected = project(
        status_payload(row), scheduler_snapshot: snapshot,
        project_context: { "demo" => { "daemon_enabled" => true } }
      ).fetch("tasks").first

      assert_equal "needs_repair", projected.fetch("state")
      assert_equal "operator", projected.fetch("blocker_owner")
      assert_equal code, projected.dig("reasons", 0, "code")
      assert_equal "markerless_stalled", projected.dig("reasons", 1, "code")
    end
  end

  def test_closure_projection_advertises_operator_confirmation_and_retains_archived_receipt
    receipt = {
      "schema" => Hive::TaskClosure::SCHEMA,
      "schema_version" => 1,
      "reason" => "already_delivered",
      "authority" => "remote_merge",
      "receipt_digest" => "d" * 64,
      "evidence" => [
        {
          "repository" => "acme/app",
          "url" => "https://github.com/acme/app/pull/42",
          "oid" => "a" * 40
        }
      ]
    }
    result = project(status_payload(
      task(action: "error", slug: "candidate"),
      task(
        action: "archived", slug: "delivered", stage: "9-done",
        marker: "complete", closure: receipt
      )
    ))

    candidate = result.fetch("tasks").find do |row|
      row.dig("identity", "slug") == "candidate"
    end
    assert_equal "operator_required", candidate.dig("closure", "status")
    assert_equal "workflow.close_with_evidence",
                 candidate.dig("closure", "action", "action_id")
    assert candidate.dig("closure", "action", "confirmation_required")
    refute candidate.dig("closure", "action").key?("observation_token")

    closures = result.dig("archive", "closures")
    assert_equal 1, closures.size
    archived = closures.first
    assert_equal "delivered", archived.fetch("slug")
    assert_equal "already_delivered", archived.fetch("reason")
    assert_equal "d" * 64, archived.fetch("receipt_digest")
  end

  def test_valid_active_closure_projects_as_confirmed_pending_transition
    receipt = {
      "schema" => Hive::TaskClosure::SCHEMA,
      "reason" => "already_delivered",
      "authority" => "remote_merge",
      "receipt_digest" => "d" * 64,
      "evidence" => [ { "url" => "https://github.com/acme/app/pull/42" } ]
    }
    result = project(status_payload(
      task(action: "error", slug: "delivered", closure: receipt)
    ))

    closure = result.fetch("tasks").first.fetch("closure")
    assert_equal "confirmed_pending_transition", closure.fetch("status")
    assert_equal "already_delivered", closure.fetch("reason")
    assert_equal "remote_merge", closure.fetch("authority")
    assert_nil closure.fetch("action")
  end

  def test_invalid_closure_keeps_semantic_reason_null_and_exposes_quarantine
    invalid = {
      "status" => "invalid",
      "reason" => "closure receipt digest does not match",
      "quarantine_path" => "/tmp/hive/closure-quarantine/task/deadbeef.json"
    }
    result = project(status_payload(
      task(action: "error", slug: "candidate", closure: invalid)
    ))
    closure = result.fetch("tasks").first.fetch("closure")

    assert_equal "blocked", closure.fetch("status")
    assert_nil closure.fetch("reason")
    assert_equal invalid.fetch("reason"), closure.fetch("diagnostic")
    assert_equal invalid.fetch("quarantine_path"),
                 closure.fetch("quarantine_path")

    schema = JSONSchemer.schema(
      JSON.parse(
        File.read(Hive::Schemas.schema_path("hive-operational-status"))
      )
    )
    assert_empty schema.validate(result).to_a
  end

  # implementation.limit_fallback: the held row says which fallback the next
  # attempt substitutes, and the provider payload carries it.
  def test_provider_quota_reason_explains_the_limit_fallback
    fallback = { "agent" => "grok", "outcome" => "available" }
    row = task(
      action: "ready_to_run", slug: "limited", stage: "5-open-pr",
      held: { "reason" => "quota", "provider" => "codex", "retry_after" => "2026-11-23T14:18:00Z",
              "fallback" => fallback }
    )

    result = project(status_payload(row))
    projected = result.fetch("tasks").first

    assert_equal "codex quota hold until 2026-11-23T14:18:00Z; fallback grok available; " \
                 "the next attempt substitutes it", projected.fetch("reason")
    assert_equal fallback, projected.dig("provider", "fallback")
    schema = JSONSchemer.schema(JSON.parse(File.read(Hive::Schemas.schema_path("hive-operational-status"))))
    assert_empty schema.validate(result).to_a

    running = task(
      action: "agent_running", slug: "overlap", live_task_lock: true,
      held: { "reason" => "quota", "provider" => "codex", "retry_after" => nil,
              "fallback" => { "agent" => "grok", "outcome" => "limited" } }
    )
    reasons = project(status_payload(running)).fetch("tasks").first.fetch("reasons")
    quota = reasons.find { |reason| reason.fetch("code") == "provider_quota" }
    assert_equal "codex quota hold; fallback grok also limited", quota.fetch("message")
  end

  def test_limit_fallback_used_reason_names_the_provider_that_ran_this_attempt
    substitution = {
      "stage" => "open_pr", "role" => "open_pr", "attempt_id" => "attempt-2",
      "occurred_at" => "2026-11-20T10:00:00Z", "scope" => "attempt",
      "primary" => { "provider" => "codex", "model" => "gpt-5.6-terra" },
      "substitute" => { "provider" => "grok", "model" => "grok-4.7" },
      "limit" => "usage limit", "retry_after" => "2026-11-23T14:18:00Z"
    }
    row = task(action: "agent_running", slug: "substituted", stage: "5-open-pr", live_task_lock: true)
    row["current_attempt"] = "attempt-2"
    row["implementation_identity"] = {
      "generation" => 1, "pending" => false, "stages" => {}, "substitutions" => [ substitution ]
    }

    reasons = project(status_payload(row)).fetch("tasks").first.fetch("reasons")
    used = reasons.find { |reason| reason.fetch("code") == "limit_fallback_used" }
    assert_equal "limits_reached on codex until 2026-11-23T14:18:00Z; fallback grok used for open_pr " \
                 "in this attempt; the codex pin is unchanged", used.fetch("message")

    row["current_attempt"] = "attempt-3"
    reasons = project(status_payload(row)).fetch("tasks").first.fetch("reasons")
    refute(reasons.any? { |reason| reason.fetch("code") == "limit_fallback_used" })
    row["implementation_identity"] = { "generation" => 1, "pending" => false, "stages" => {} }
    reasons = project(status_payload(row)).fetch("tasks").first.fetch("reasons")
    refute(reasons.any? { |reason| reason.fetch("code") == "limit_fallback_used" })
  end

  def test_running_precedence_retains_provider_hold_as_secondary_reason
    row = task(
      action: "agent_running", slug: "overlap", live_task_lock: true,
      held: { "reason" => "quota", "provider" => "codex", "retry_after" => nil }
    )

    projected = project(status_payload(row)).fetch("tasks").first

    assert_equal "running", projected.fetch("state")
    assert_equal "agent", projected.fetch("blocker_owner")
    assert_equal "live_runner", projected.dig("reasons", 0, "code")
    assert_includes projected.fetch("reasons").map { |reason| reason.fetch("code") }, "provider_quota"
  end

  def test_live_task_lock_beats_stale_agent_pid
    result = project(status_payload(live_lock_with_stale_agent))
    projected = assert_live_liveness(
      result, pid: 4242, message: "task runner holds the live lock (pid 4242)"
    )

    assert_equal "live_runner", projected.dig("reasons", 0, "code")
    assert_equal "task runner holds the live lock (pid 4242)", projected.fetch("reason")
  end

  def test_live_agent_pid_beats_stale_task_lock
    result = project(status_payload(live_agent_with_stale_lock))
    projected = assert_live_liveness(result, pid: 777, message: "agent process 777 is alive")

    assert_equal "live_runner", projected.dig("reasons", 0, "code")
    assert_equal "agent process 777 is alive", projected.fetch("reason")
  end

  def test_material_scheduler_reasons_precede_both_mixed_live_explanations
    [
      [ live_lock_with_stale_agent, 4242, "task runner holds the live lock (pid 4242)" ],
      [ live_agent_with_stale_lock, 777, "agent process 777 is alive" ]
    ].each do |row, pid, message|
      %w[in_flight dispatched].each do |decision|
        scheduler_message = "scheduler reports #{decision}"
        snapshot = scheduler_snapshot_for(row, decision: decision, reason: scheduler_message)
        result = project(
          status_payload(row),
          project_context: { "demo" => { "daemon_enabled" => true } },
          scheduler_snapshot: snapshot
        )
        label = "#{row.fetch('slug')}/#{decision}"
        projected = assert_live_liveness(result, pid: pid, message: message, label: label)

        assert_equal [ "running", "agent" ], classify_row(row, daemon_enabled: true), label
        assert_equal "current", projected.dig("freshness", "scheduler_status"), label
        assert_equal decision, projected.dig("reasons", 0, "code"), label
        assert_equal "scheduler", projected.dig("reasons", 0, "source"), label
        assert_equal scheduler_message, projected.dig("reasons", 0, "message"), label
        assert_equal scheduler_message, projected.fetch("reason"), label
        assert_equal "live_runner", projected.dig("reasons", 1, "code"), label
      end
    end
  end

  def test_live_pid_and_explanation_prefer_the_first_available_verified_source
    cases = [
      [ "both-live", true, 4242, true, 777, 4242, "task runner holds the live lock (pid 4242)" ],
      [ "missing-lock-pid", true, nil, true, 777, 777, "agent process 777 is alive" ],
      [ "missing-agent-pid", true, 4242, true, nil, 4242, "task runner holds the live lock (pid 4242)" ],
      [ "missing-both-pids", true, nil, true, nil, nil, "task has a verified live runner" ],
      [ "lock-flag-only", true, nil, false, 777, nil, "task has a verified live runner" ],
      # Synthetic projector invariant: the producer retains only a live lock holder.
      [ "agent-flag-only", false, 4242, true, nil, nil, "task has a verified live runner" ]
    ]
    cases.each do |slug, lock_live, lock_pid, agent_live, agent_pid, expected_pid, message|
      row = task(
        action: "agent_running", slug: slug, live_task_lock: lock_live, task_lock_pid: lock_pid
      ).merge("claude_pid" => agent_pid, "claude_pid_alive" => agent_live)
      projected = assert_live_liveness(
        project(status_payload(row)), pid: expected_pid, message: message, label: slug
      )

      assert_equal message, projected.fetch("reason"), slug
      assert_equal "live_runner", projected.dig("reasons", 0, "code"), slug
    end
  end

  def test_unverified_pid_flags_do_not_publish_or_narrate_historical_pids
    # Synthetic projector invariant: the producer retains only a live lock holder.
    [ false, nil, :missing ].each do |flag|
      row = task(action: "agent_running", slug: "unverified-#{flag}", task_lock_pid: 4242).merge(
        "claude_pid" => 777, "live_task_lock" => flag, "claude_pid_alive" => flag,
        "attempt_id" => "current-attempt", "task_generation" => "generation-1"
      )
      if flag == :missing
        row.delete("live_task_lock")
        row.delete("claude_pid_alive")
      end

      result = project(status_payload(row))
      assert_operational_schema(result, label: flag.inspect)
      projected = result.fetch("tasks").first
      assert_nil projected.dig("liveness", "pid"), flag.inspect
      assert_equal "current-attempt", projected.dig("liveness", "attempt_id"), flag.inspect
      assert_equal "generation-1", projected.dig("liveness", "task_generation"), flag.inspect
      if flag == false
        assert_equal "needs_repair", projected.fetch("state"), flag.inspect
        assert_equal "stale_runner", projected.dig("reasons", 0, "code"), flag.inspect
      else
        assert_equal "running", projected.fetch("state"), flag.inspect
        assert_equal "task is running", projected.fetch("reason"), flag.inspect
      end

      live_lock = row.merge("live_task_lock" => true)
      assert_live_liveness(
        project(status_payload(live_lock)), pid: 4242,
        message: "task runner holds the live lock (pid 4242)", label: flag.inspect
      )
      live_agent = row.merge("claude_pid_alive" => true)
      assert_live_liveness(
        project(status_payload(live_agent)), pid: 777,
        message: "agent process 777 is alive", label: flag.inspect
      )

      historical = row.merge("action" => "ready_to_plan")
      historical_result = project(status_payload(historical))
      assert_operational_schema(historical_result, label: flag.inspect)
      historical_liveness = historical_result.fetch("tasks").first.fetch("liveness")
      assert_equal "not_running", historical_liveness.fetch("status"), flag.inspect
      %w[pid attempt_id task_generation].each do |key|
        assert_nil historical_liveness.fetch(key), "#{flag.inspect}/#{key}"
      end
    end
  end

  def test_action_derived_running_without_live_pid_keeps_ownership_metadata
    row = task(action: "agent_running", slug: "action-only").merge(
      "attempt_id" => "current-attempt", "task_generation" => "generation-1"
    )
    projected = assert_live_liveness(
      project(status_payload(row)), pid: nil, message: "task is running"
    )

    assert_equal "task is running", projected.fetch("reason")
    assert_equal "current-attempt", projected.dig("liveness", "attempt_id")
    assert_equal "generation-1", projected.dig("liveness", "task_generation")
  end

  def test_dead_recorded_runner_is_repair_not_running
    row = task(action: "agent_running", slug: "stale").merge(
      "claude_pid" => 99_999,
      "claude_pid_alive" => false,
      "attempt_id" => "stale-attempt", "task_generation" => "generation-1"
    )

    result = project(status_payload(row))
    assert_operational_schema(result)
    projected = result.fetch("tasks").first

    assert_equal "needs_repair", projected.fetch("state")
    assert_equal "hive", projected.fetch("blocker_owner")
    assert_equal "stale", projected.dig("liveness", "status")
    assert_nil projected.dig("liveness", "pid")
    assert_equal "stale-attempt", projected.dig("liveness", "attempt_id")
    assert_equal "generation-1", projected.dig("liveness", "task_generation")
    assert_equal "stale_runner", projected.dig("reasons", 0, "code")
    assert_equal "liveness", projected.dig("reasons", 0, "source")
    assert_equal "recorded task runner is no longer alive", projected.dig("reasons", 0, "message")
    assert_equal projected.dig("reasons", 0, "message"), projected.fetch("reason")
    refute_includes projected.fetch("reasons").map { |reason| reason.fetch("code") }, "live_runner"
  end

  def test_dead_runner_marker_stays_repair_after_the_action_projects_error
    %w[agent_working review_working].each do |marker|
      row = task(action: "error", slug: marker, marker: marker).merge(
        "claude_pid" => 99_999,
        "claude_pid_alive" => false
      )

      projected = project(status_payload(row)).fetch("tasks").first

      assert_equal "needs_repair", projected.fetch("state"), marker
      assert_equal "stale", projected.dig("liveness", "status"), marker
      assert_equal "stale_runner", projected.dig("reasons", 0, "code"), marker
    end
  end

  def test_patrol_fix_receipt_progress_outweighs_a_dead_predecessor_lock
    row = task(
      action: "ready_to_advance", slug: "receipt-ready",
      stage: "2-fix", marker: "none"
    ).merge(
      "workflow" => "patrol-fix",
      "claude_pid" => 99_999,
      "claude_pid_alive" => false,
      "attempt_id" => "completed-attempt",
      "task_generation" => "generation-1"
    )

    projected = project(
      status_payload(row),
      project_context: { "demo" => { "daemon_enabled" => true } }
    ).fetch("tasks").first

    assert_equal "idle", projected.fetch("state")
    assert_equal "scheduler", projected.fetch("blocker_owner")
    assert_equal "not_running", projected.dig("liveness", "status")
    assert_nil projected.dig("liveness", "pid")
    assert_nil projected.dig("liveness", "attempt_id")
    assert_nil projected.dig("liveness", "task_generation")
    assert_equal "ready_for_dispatch", projected.dig("reasons", 0, "code")
    assert_nil projected.fetch("action"), "the enrolled daemon owns the next transition"
  end

  def test_invalid_task_is_unknown_while_admission_error_needs_repair
    invalid = task(
      action: "error", slug: "invalid", marker: "error",
      attrs: { "reason" => "invalid_task", "message" => "unknown workflow" }
    )
    admission = task(
      action: "admission_error", slug: "admission", blocked: true,
      unmet_dependencies: [ {
        "reference" => "base", "blocked_by" => "base",
        "dependency_stage" => "3-plan", "required_gate" => "8-finalize"
      } ],
      admission_error: {
        "reason_code" => "dependency_cycle", "offending_ref" => "demo:a -> demo:a",
        "safe_correction" => "Break the cycle."
      }
    )

    rows = project(status_payload(invalid, admission)).fetch("tasks").to_h do |row|
      [ row.dig("identity", "slug"), row ]
    end

    assert_equal "unknown", rows.fetch("invalid").fetch("state")
    assert_equal "needs_repair", rows.fetch("admission").fetch("state")
    assert_equal "Break the cycle.", rows.fetch("admission").fetch("reason")
    assert_equal [ "base" ], rows.fetch("admission")
      .dig("dependency", "unmet_dependencies").map { |entry| entry["blocked_by"] }
    assert_nil rows.fetch("admission").fetch("action")
    refute_includes rows.fetch("admission").fetch("reasons").map { |reason| reason["code"] },
                    "dependency_wait"
  end

  def test_daemon_owned_plan_approval_is_not_reported_as_human_input
    plan = task(action: "needs_input", slug: "plan", stage: "3-plan", marker: "waiting")

    automated = project(
      status_payload(plan),
      project_context: { "demo" => { "daemon_enabled" => true } }
    ).fetch("tasks").first
    manual = project(
      status_payload(plan),
      project_context: { "demo" => { "daemon_enabled" => false } }
    ).fetch("tasks").first

    assert_equal "waiting_on_provider_or_scheduler", automated.fetch("state")
    assert_equal "scheduler", automated.fetch("blocker_owner")
    assert_equal "waiting_on_you", manual.fetch("state")
    assert_equal "operator", manual.fetch("blocker_owner")
  end

  def test_parked_patrol_fix_outcomes_are_completion_ready_without_an_operator_blocker
    rows = [
      [ "rejected", "Rejected (parked)" ],
      [ "blocked", "Blocked (parked)" ],
      [ "escalated", "Escalated (parked)" ]
    ].map do |slug, label|
      task(action: "needs_input", slug:, marker: "none").merge(
        "workflow" => "patrol-fix", "action_label" => label, "suggested_command" => nil
      )
    end

    projected = project(status_payload(*rows)).fetch("tasks")

    assert_equal [ "completion_ready" ], projected.map { |row| row.fetch("state") }.uniq
    assert_equal [ "none" ], projected.map { |row| row.fetch("blocker_owner") }.uniq
    assert_equal [ "terminal_parked" ], projected.map { |row| row.dig("reasons", 0, "code") }.uniq
    assert_equal rows.map { |row| row.fetch("action_label") }, projected.map { |row| row.fetch("reason") }
  end

  def test_plan_review_state_owner_reason_and_projection_are_preserved
    review = {
      "applicable" => true,
      "review_id" => "pr-#{'a' * 64}",
      "version" => 3,
      "observation_digest" => "b" * 64,
      "task_generation" => "generation-1",
      "plan_digest" => "c" * 64,
      "policy_fingerprint" => "d" * 64,
      "computed_level" => "mandatory",
      "effective_level" => "mandatory",
      "state" => "awaiting_decision", "required_action" => "answer manual finding",
      "outcome" => nil,
      "degraded" => false,
      "degradation_reason" => nil,
      "attempt_count" => 2,
      "current_attempt_id" => "pra-#{'e' * 64}",
      "coverage_counts" => {
        "requested" => 2, "completed" => 1, "failed" => 0,
        "unsupported" => 1, "waived" => 0
      },
      "finding_counts" => {
        "open" => 1, "approved" => 0, "answered" => 0, "declined" => 2,
        "incorporated" => 0, "verified" => 0, "resolved" => 0,
        "waived" => 0, "total" => 3, "open_gated" => 1,
        "open_manual" => 0, "fyi" => 0
      },
      "blockers" => [ {
        "owner" => "operator", "reason" => "reviewer_unlaunchable",
        "fingerprint" => "f" * 64, "diagnostic" => "review skill unavailable"
      } ],
      "blocker_owner" => "operator", "blocker_reason" => "manual_answer_required",
      "retry_at" => nil,
      "routes" => [ {
        "role" => "verification", "requested" => {}, "actual" => {},
        "capability_result" => "unsupported", "independence_verified" => true,
        "outcome" => "retryable_failure", "recovery_reset" => true,
        "capability_probe_fingerprint" => "0" * 64,
        "capability_probe_count" => 3, "verification_followup" => true,
        "incomplete_attestation_retry" => true
      } ],
      "artifacts" => {},
      "freshness" => { "status" => "current", "reason" => nil },
      "execution_allowed" => false
    }
    source = task(
      action: "plan_review_decision", slug: "review", stage: "3-plan",
      marker: "waiting", plan_review: review
    )

    projected = project(status_payload(source)).fetch("tasks").first

    assert_equal "waiting_on_you", projected.fetch("state")
    assert_equal "operator", projected.fetch("blocker_owner")
    assert_equal "answer manual finding", projected.fetch("reason")
    assert_equal review, projected.fetch("plan_review")

    schema = JSONSchemer.schema(
      JSON.parse(File.read(Hive::Schemas.schema_path("hive-operational-status")))
    )
    assert_empty schema.validate(project(status_payload(source))).to_a
  end

  def test_daemon_owned_error_retry_is_not_reported_as_operator_repair
    error = task(
      action: "error",
      slug: "retryable",
      stage: "4-execute",
      marker: "error",
      attrs: { "reason" => "agent_preflight_failed" }
    )

    automated = project(
      status_payload(error),
      project_context: {
        "demo" => { "daemon_enabled" => true }
      }
    ).fetch("tasks").first
    disabled = project(
      status_payload(error),
      project_context: {
        "demo" => { "daemon_enabled" => false }
      }
    ).fetch("tasks").first

    assert_equal "waiting_on_provider_or_scheduler", automated.fetch("state")
    assert_equal "scheduler", automated.fetch("blocker_owner")
    assert_equal "error_retry_scheduled", automated.dig("reasons", 0, "code")
    assert_equal "needs_repair", disabled.fetch("state")
    assert_equal "operator", disabled.fetch("blocker_owner")
  end

  def test_task_history_invalid_is_operator_owned_even_when_daemon_is_enabled
    repair = task(
      action: "error",
      slug: "invalid-history",
      stage: "4-execute",
      marker: "error",
      attrs: {
        "reason" => Hive::TaskProjection::INVALID_HISTORY_REASON,
        "owner" => "operator",
        "message" => "task journal is invalid"
      },
      task_history_invalid: true
    )

    projected = project(
      status_payload(repair),
      project_context: { "demo" => { "daemon_enabled" => true } }
    ).fetch("tasks").first

    assert_equal "needs_repair", projected.fetch("state")
    assert_equal "operator", projected.fetch("blocker_owner")
    assert_equal "task_repair", projected.dig("reasons", 0, "code")
    assert_nil projected.fetch("action")
  end

  def test_busy_task_history_is_transient_scheduler_work_not_repair
    busy = task(
      action: "error", slug: "busy-history", stage: "4-execute", marker: "error",
      attrs: {
        "reason" => "condition_task_history_unavailable",
        "owner" => "scheduler",
        "journal_reason" => "journal_lock_busy",
        "message" => "task journal writer holds the task lock"
      }
    )

    projected = project(
      status_payload(busy),
      project_context: { "demo" => { "daemon_enabled" => true } }
    ).fetch("tasks").first

    assert_equal "waiting_on_provider_or_scheduler", projected.fetch("state")
    assert_equal "scheduler", projected.fetch("blocker_owner")
    assert_equal "task_history_unavailable", projected.dig("reasons", 0, "code")
    refute_equal "needs_repair", projected.fetch("state")
  end

  # Supersedes #1473: a refused model is operator-owned configuration, so it
  # never reads as scheduler-owned automatic retry work, even without a
  # current scheduler snapshot.
  def test_model_unsupported_error_needs_the_operator_not_the_scheduler
    message = "model unsupported for codex: 'gpt-6-sol' is not available to this account; fix config"
    refused = task(
      action: "recover_review", slug: "refused", stage: "6-review", marker: "review_error",
      attrs: { "phase" => "triage", "reason" => "model_unsupported", "model" => "gpt-6-sol",
               "message" => message }
    )

    projected = project(
      status_payload(refused),
      project_context: { "demo" => { "daemon_enabled" => true } }
    ).fetch("tasks").first

    assert_equal "needs_repair", projected.fetch("state")
    assert_equal "operator", projected.fetch("blocker_owner")
    assert_equal message, projected.fetch("reason")
    assert_equal "model_unsupported", projected.dig("evidence", "marker_attrs", "reason")
  end

  # hivedev f4 (2026-11-10): an execute entry refused by the plan-review guard
  # was reported as "automatic retry is eligible". It is operator-owned: the
  # row must name the remedy (back to plan, restart the review) in its reason
  # and recovery block, with or without a current scheduler snapshot.
  def test_plan_review_blocked_execute_entry_names_the_operator_remedy
    message = "plan review blocks execution (canonical plan changed after plan review); " \
              "Hive will not retry this automatically. Move the task back to 3-plan " \
              "(`hive approve blocked --to 3-plan --from 4-execute`), then restart its plan review"
    blocked = task(
      action: "error", slug: "blocked", stage: "4-execute", marker: "error",
      attrs: { "reason" => "plan_review_blocked", "required_action" => "complete or resolve the plan review",
               "blocker" => "canonical plan changed after plan review", "message" => message }
    )

    projected = project(
      status_payload(blocked), project_context: { "demo" => { "daemon_enabled" => true } }
    ).fetch("tasks").first

    assert_equal [ "needs_repair", "operator", message ],
                 projected.values_at("state", "blocker_owner", "reason")
    assert_equal "plan_review_blocked", projected.fetch("reasons").first.fetch("code")
    refute_includes projected.fetch("reasons").map { |entry| entry["code"] }, "error_retry_scheduled"
    assert_equal [ "blocked", "operator", "plan_review_blocked", message ],
                 projected.fetch("recovery").values_at("status", "owner", "reason", "remediation")

    snapshot = scheduler_snapshot_for(blocked, decision: "plan_review_blocked", reason: message)
    scheduled = project(
      status_payload(blocked), project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    ).fetch("tasks").first

    assert_equal [ "needs_repair", "operator", message ],
                 scheduled.values_at("state", "blocker_owner", "reason")
    assert_nil scheduled["retry"], "an operator-owned stop is not a scheduled retry"
  end

  def test_terminal_outcome_errors_are_retried_like_any_other_error
    %w[
      terminal_outcome_blocked terminal_outcome_invalid
      outcome_evidence_capability_blocked outcome_evidence_review_blocked
      outcome_evidence_recaptures_exhausted
    ].each do |reason|
      semantic_error = task(
        action: "error",
        slug: reason,
        stage: "7-certificate",
        marker: "error",
        attrs: { "reason" => reason, "outcome" => "blocked" }
      )

      projected = project(
        status_payload(semantic_error),
        project_context: {
          "demo" => { "daemon_enabled" => true }
        }
      ).fetch("tasks").first

      # No reason is exempt from automatic retry, so none of these are
      # reported as work waiting on a human.
      refute_equal "operator", projected.fetch("blocker_owner"), reason
    end
  end

  def test_dependency_block_is_scheduler_owned_and_primary_unless_human_input_wins
    blocked = task(
      action: "ready_to_develop", slug: "blocked", blocked: true,
      depends_on: "demo:base", blocked_by: "demo:base", dependency_stage: "7-artifacts"
    )
    human = task(
      action: "needs_input", slug: "human-blocked", blocked: true,
      blocked_by: "demo:base", unanswered_questions: 1
    )

    rows = project(status_payload(blocked, human)).fetch("tasks").to_h do |row|
      [ row.dig("identity", "slug"), row ]
    end

    assert_equal "waiting_on_provider_or_scheduler", rows.fetch("blocked").fetch("state")
    assert_equal "scheduler", rows.fetch("blocked").fetch("blocker_owner")
    assert_equal "dependency_wait", rows.fetch("blocked").dig("reasons", 0, "code")
    assert_equal "waiting_on_you", rows.fetch("human-blocked").fetch("state")
    assert_equal "human_input", rows.fetch("human-blocked").dig("reasons", 0, "code")
  end

  def test_project_failures_and_invalid_rows_make_completeness_explicit
    payload = status_payload(task(action: "ready_to_plan", slug: "healthy"))
    payload.fetch("projects") << {
      "name" => "broken", "path" => "/tmp/broken", "hive_state_path" => "/tmp/broken/.hive-state",
      "error" => "project_load_failed", "tasks" => []
    }

    result = project(payload)

    assert_equal "partial", result.fetch("completeness")
    assert_equal "partial", result.dig("source", "task_graph", "status")
    assert_includes result.fetch("issues").map { |issue| issue.fetch("code") }, "project_load_failed"
    refute_equal "idle", result.dig("summary", "overall_state")
  end

  def test_legacy_stage_issue_names_hidden_directories_and_task_counts
    payload = status_payload(task(action: "ready_to_plan", slug: "visible"))
    payload.dig("projects", 0)["legacy_stage_dirs"] = [
      { "stage_dir" => "5-implement", "task_count" => 2 },
      { "stage_dir" => "6-review", "task_count" => 1 }
    ]
    payload.dig("projects", 0)["legacy_state_guide"] = "https://github.com/ivankuznetsov/hive/blob/main/docs/guides/current-format-migration.md"

    issue = project(payload).fetch("issues").find { |entry| entry.fetch("code") == "legacy_stage_dirs" }

    assert_equal "3 tasks hidden in legacy stage dirs: 5-implement (2), 6-review (1)", issue.fetch("message")
    assert_equal "https://github.com/ivankuznetsov/hive/blob/main/docs/guides/current-format-migration.md", issue.fetch("remediation")

    payload.dig("projects", 0)["legacy_stage_dirs"] = [
      { "stage_dir" => "5-implement", "task_count" => 1 }
    ]
    singular = project(payload).fetch("issues").find { |entry| entry.fetch("code") == "legacy_stage_dirs" }
    assert_equal "1 task hidden in legacy stage dirs: 5-implement (1)", singular.fetch("message")
  end

  def test_runner_and_condition_warning_reasons_preserve_available_evidence
    live_agent = task(action: "agent_running", slug: "live-agent").merge(
      "claude_pid" => 4242,
      "claude_pid_alive" => true
    )
    warned = task(action: "ready_to_plan", slug: "warned").merge(
      "condition_warning" => "review evidence could not be verified"
    )

    rows = project(status_payload(live_agent, warned)).fetch("tasks").to_h do |row|
      [ row.dig("identity", "slug"), row ]
    end

    assert_equal "agent process 4242 is alive", rows.fetch("live-agent").fetch("reason")
    assert_includes rows.fetch("warned").fetch("reasons").map { |reason| reason.fetch("code") },
                    "condition_warning"
  end

  def test_empty_registry_is_complete_and_not_scheduler_degraded
    result = project(status_payload)

    assert_equal "complete", result.fetch("completeness")
    assert_equal 0, result.dig("summary", "active")
    assert_equal 0, result.dig("archive", "count")
    assert_equal "not_applicable", result.dig("scheduler", "status")
    assert_equal "idle", result.dig("summary", "overall_state")
  end

  def test_daemon_enabled_project_without_observation_is_partial_not_idle
    result = project(
      status_payload(task(action: "ready_to_plan", slug: "queued")),
      project_context: { "demo" => { "daemon_enabled" => true } }
    )

    assert_equal "partial", result.fetch("completeness")
    assert_equal "unavailable", result.dig("scheduler", "status")
    assert_equal "unknown", result.dig("summary", "overall_state")
    assert_includes result.fetch("issues").map { |issue| issue.fetch("code") }, "scheduler_unavailable"
  end

  def test_attempt_storage_health_is_projected_and_degraded_once
    source = task(action: "ready_to_plan", slug: "queued")
    snapshot = scheduler_snapshot_for(
      source, decision: "not_evaluated", reason: "no dispatch decision was required"
    )
    snapshot["attempt_storage"] = {
      "status" => "degraded",
      "layout" => {
        "generation" => 4, "migration" => "failed",
        "last_migrated_at" => nil, "last_result" => nil
      },
      "hot" => { "records" => 1, "invalid" => 0 },
      "maintenance" => {
        "last_started_at" => "2026-07-20T09:00:00.000000Z",
        "last_completed_at" => nil,
        "last_result" => nil
      },
      "last_error" => {
        "operation" => "maintenance", "class" => "Hive::Attempts::RepositoryError",
        "observed_at" => "2026-07-20T09:00:01.000000Z"
      },
      "degraded_reason" => "maintenance_failed"
    }

    result = project(
      status_payload(source),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal snapshot.fetch("attempt_storage"), result.fetch("attempt_storage")
    assert_equal "degraded", result.dig("daemon", "status")
    warnings = result.fetch("issues").select do |issue|
      issue.fetch("code") == "attempt_storage_degraded"
    end
    assert_equal 1, warnings.size
    assert_equal "inspect the daemon log, then retry the failed storage operation",
                 warnings.first.fetch("remediation")
  end

  def test_rejects_an_unsuccessful_status_payload
    payload = status_payload
    payload["ok"] = false

    error = assert_raises(ArgumentError) { project(payload) }

    assert_equal "operational status requires a successful hive-status v9 payload", error.message
  end

  def test_rejects_an_older_status_schema
    payload = status_payload
    payload["schema_version"] = 6

    error = assert_raises(ArgumentError) { project(payload) }

    assert_equal "operational status requires a successful hive-status v9 payload", error.message
  end

  def test_noncurrent_scheduler_snapshot_propagates_its_freshness
    source_task = task(action: "ready_to_plan", slug: "stale-scheduler")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    ).merge("status" => "stale", "reason" => "observation expired")

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "partial", result.fetch("completeness")
    assert_equal "stale", result.dig("tasks", 0, "freshness", "scheduler_status")
    assert_includes result.fetch("issues").map { |issue| issue.fetch("code") }, "scheduler_stale"
  end

  def test_expired_scheduler_snapshot_names_the_tick_failure_that_blocked_publication
    source_task = task(action: "ready_to_plan", slug: "expired-scheduler")
    reason = "duplicate_task_identity: demo:x in 1-inbox (/p/stages/1-inbox/x), " \
             "3-generate (/p/stages/3-generate/x); keep exactly one stage folder per task slug"
    snapshot = scheduler_snapshot_for(
      source_task, decision: "global_cap", reason: "global dispatch capacity is exhausted"
    ).merge(
      "status" => "stale", "reason" => "snapshot_expired",
      "last_failure" => {
        "reason" => reason, "since" => "2026-07-20T09:58:00.000000Z", "tick_sequence" => 7
      }
    )

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    stale = result.fetch("issues").find { |issue| issue.fetch("code") == "scheduler_stale" }
    assert_includes stale.fetch("message"), "snapshot_expired; no complete scheduler snapshot " \
                                            "published since 2026-07-20T09:58:00.000000Z (tick 7)"
    assert_includes stale.fetch("message"), "demo:x in 1-inbox (/p/stages/1-inbox/x)"
    assert_match(/exactly one <project>\/\.hive-state\/stages\/<stage>\/ folder/,
                 stale.fetch("remediation"))
    assert_equal "snapshot_expired", result.dig("scheduler", "reason")
  end

  def test_current_scheduler_snapshot_warns_while_later_ticks_fail
    source_task = task(action: "ready_to_plan", slug: "retained-scheduler")
    snapshot = scheduler_snapshot_for(
      source_task, decision: "global_cap", reason: "global dispatch capacity is exhausted"
    ).merge(
      "last_failure" => {
        "reason" => "status_failure", "since" => "2026-07-20T09:59:30.000000Z", "tick_sequence" => 2
      }
    )

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "current", result.dig("scheduler", "status")
    warning = result.fetch("issues").find { |issue| issue.fetch("code") == "scheduler_tick_failed" }
    refute_nil warning
    assert_equal "warning", warning.fetch("severity")
    assert_includes warning.fetch("message"), "stays authoritative only until #{snapshot.fetch('valid_until')}"
    assert_includes warning.fetch("message"), "(tick 2): status_failure"
    assert_includes warning.fetch("remediation"), "operational_snapshot_incomplete"
  end

  def test_task_graph_sampled_before_snapshot_completion_rejects_scheduler_dispositions
    source_task = task(action: "ready_to_plan", slug: "older-task-graph")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot["source_window"] = {
      "started_at" => "2026-07-20T09:59:59Z",
      "completed_at" => "2026-07-20T10:00:01Z"
    }

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "partial", result.fetch("completeness")
    assert_equal "unavailable", result.dig("scheduler", "status")
    assert_equal "task_graph_predates_scheduler_snapshot",
                 result.dig("scheduler", "reason")
    assert_equal "unavailable", result.dig("tasks", 0, "freshness", "scheduler_status")
  end

  def test_status_cache_from_the_same_tick_accepts_its_scheduler_dispositions
    source_task = task(action: "ready_to_plan", slug: "cached-task-graph")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot["source_window"] = {
      "started_at" => "2026-07-20T09:59:59Z",
      "completed_at" => "2026-07-20T10:00:01Z"
    }
    cached_payload = status_payload(source_task)

    result = Hive::OperationalStatus.new(
      status_payload: cached_payload,
      status_payload_tick_sequence: snapshot.fetch("tick_sequence"),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot,
      now: Time.utc(2026, 7, 20, 10, 0, 2)
    ).to_h

    assert_equal "complete", result.fetch("completeness")
    assert_equal "current", result.dig("scheduler", "status")
    assert_equal "global_cap", result.dig("tasks", 0, "reasons", 0, "code")
  end

  def test_task_graph_sampled_after_snapshot_completion_accepts_scheduler_dispositions
    source_task = task(action: "ready_to_plan", slug: "newer-task-graph")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot["source_window"] = {
      "started_at" => "2026-07-20T09:59:58Z",
      "completed_at" => "2026-07-20T09:59:59Z"
    }

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "complete", result.fetch("completeness")
    assert_equal "current", result.dig("scheduler", "status")
    assert_equal "global_cap", result.dig("tasks", 0, "reasons", 0, "code")
  end

  def test_malformed_snapshot_completion_time_fails_the_temporal_fence_closed
    source_task = task(action: "ready_to_plan", slug: "invalid-source-window")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot["source_window"] = {
      "started_at" => "2026-07-20T09:59:59Z",
      "completed_at" => "not-a-time"
    }

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "unavailable", result.dig("scheduler", "status")
    assert_equal "task_graph_predates_scheduler_snapshot",
                 result.dig("scheduler", "reason")
  end

  def test_missing_snapshot_source_window_fails_the_temporal_fence_closed
    source_task = task(action: "ready_to_plan", slug: "missing-source-window")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot.delete("source_window")

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "unavailable", result.dig("scheduler", "status")
    assert_equal "task_graph_predates_scheduler_snapshot",
                 result.dig("scheduler", "reason")
  end

  def test_same_second_task_graph_sampled_after_completion_passes_the_temporal_fence
    source_task = task(action: "ready_to_plan", slug: "same-second-ordering")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot["source_window"] = {
      "started_at" => "2026-07-20T10:00:00.100000Z",
      "completed_at" => "2026-07-20T10:00:00.800000Z"
    }
    payload = status_payload(source_task)
    payload["generated_at"] = "2026-07-20T10:00:00.900000Z"

    result = project(
      payload,
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "complete", result.fetch("completeness")
    assert_equal "current", result.dig("scheduler", "status")
    assert_equal "global_cap", result.dig("tasks", 0, "reasons", 0, "code")
  end

  def test_current_scheduler_snapshot_reports_a_missing_task
    source_task = task(action: "ready_to_plan", slug: "missing-from-snapshot")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot["tasks"] = []

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "partial", result.fetch("completeness")
    assert_equal "unavailable", result.dig("tasks", 0, "freshness", "scheduler_status")
    assert_includes result.fetch("issues").map { |issue| issue.fetch("code") }, "scheduler_task_missing"
  end

  def test_current_scheduler_snapshot_reports_an_incomplete_disposition
    source_task = task(action: "ready_to_plan", slug: "changed-during-tick")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot.dig("tasks", 0, "disposition")["status"] = "unavailable"

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "partial", result.fetch("completeness")
    assert_equal "unavailable", result.dig("tasks", 0, "freshness", "scheduler_status")
    assert_includes result.fetch("issues").map { |issue| issue.fetch("code") }, "scheduler_task_changed"
  end

  def test_scheduler_match_canonicalizes_symbol_keys_inside_arrays
    source_task = task(
      action: "ready_to_plan",
      slug: "canonical-policy",
      attrs: { "policy" => [ { "provider" => "codex" } ] }
    )
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot.dig("tasks", 0)["marker_attrs"] = { policy: [ { provider: "codex" } ] }

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "complete", result.fetch("completeness")
    assert_equal "current", result.dig("tasks", 0, "freshness", "scheduler_status")
  end

  def test_scheduler_match_accepts_unicode_marker_attrs_from_binary_task_scan
    message = "Claude stopped — retry cafe\u0301"
    source_task = task(
      action: "error",
      slug: "unicode-marker",
      marker: "error",
      attrs: { "message" => message.b }
    )
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot.dig("tasks", 0)["marker_attrs"] = {
      "message" => message.unicode_normalize(:nfc),
      "marker_id" => "marker-unicode-marker"
    }

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "complete", result.fetch("completeness")
    assert_equal "current", result.dig("tasks", 0, "freshness", "scheduler_status")
  end

  def test_scheduler_dispositions_map_to_closed_operational_states
    expectations = {
      "provider_hold" => [ "waiting_on_provider_or_scheduler", "provider" ],
      "dispatched" => [ "waiting_on_provider_or_scheduler", "scheduler" ],
      "attempt_capacity" => [ "waiting_on_provider_or_scheduler", "scheduler" ],
      "attempt_transient_retry" => [ "waiting_on_provider_or_scheduler", "scheduler" ],
      "retry_cooldown" => [ "waiting_on_provider_or_scheduler", "scheduler" ],
      "retry_in_flight" => [ "running", "agent" ],
      "retry_safety_blocked" => [ "needs_repair", "scheduler" ],
      "retry_pending" => [ "waiting_on_provider_or_scheduler", "scheduler" ],
      "retry_dispatch_disabled" => [ "needs_repair", "operator" ],
      "semantic_terminal_error" => [ "needs_repair", "operator" ],
      "model_unsupported" => [ "needs_repair", "operator" ],
      "plan_review_blocked" => [ "needs_repair", "operator" ],
      "wait_for_answers" => [ "waiting_on_you", "operator" ],
      "pull_request_merged" => [ "waiting_on_you", "operator" ],
      "pull_request_closed_unmerged" => [ "waiting_on_you", "operator" ],
      "quarantined" => [ "needs_repair", "scheduler" ],
      "skip" => [ "idle", "scheduler" ]
    }

    expectations.each do |decision, (state, owner)|
      source_task = task(action: "ready_to_plan", slug: decision)
      snapshot = scheduler_snapshot_for(
        source_task,
        decision: decision,
        reason: "scheduler chose #{decision}"
      )
      projected = project(
        status_payload(source_task),
        project_context: { "demo" => { "daemon_enabled" => true } },
        scheduler_snapshot: snapshot
      ).fetch("tasks").first

      assert_equal state, projected.fetch("state"), decision
      assert_equal owner, projected.fetch("blocker_owner"), decision
    end
  end

  def test_queued_retry_behind_terminal_attempt_is_not_running
    {
      [ "retry_pending", "retry_awaiting_dispatch", "scheduler" ] =>
        [ "waiting_on_provider_or_scheduler", "scheduler" ],
      [ "retry_dispatch_disabled", "project_dispatch_disabled", "operator" ] =>
        [ "needs_repair", "operator" ]
    }.each do |(decision, reason, receipt_owner), (state, owner)|
      source_task = task(action: "ready_to_run", slug: "queued-retry")
      snapshot = scheduler_snapshot_for(source_task, decision: decision, reason: reason)
      snapshot.dig("tasks", 0, "disposition")["recovery"] = {
        "status" => "queued", "request_id" => "69d2202b", "attempt_id" => "0595da53",
        "phase" => "dispatched", "failure_origin" => "agent_exited_without_terminal_marker",
        "owner" => receipt_owner, "reason" => reason, "retry_count" => 3,
        "identical_failure_count" => 3, "escalation_tier" => "degraded"
      }
      result = project(
        status_payload(source_task),
        project_context: { "demo" => { "daemon_enabled" => true } },
        scheduler_snapshot: snapshot
      )
      projected = result.fetch("tasks").first

      assert_equal [ state, owner ], [ projected.fetch("state"), projected.fetch("blocker_owner") ]
      assert_equal 0, result.dig("summary", "states", "running").to_i
      assert_equal decision, projected.dig("reasons", 0, "code")
      assert_equal reason, projected.fetch("reason")
      recovery = projected.fetch("recovery")
      assert_equal [ "queued", receipt_owner, "degraded", 3 ],
                   recovery.values_at("status", "owner", "escalation_tier", "retry_count")
    end
  end

  def test_plan_review_failure_limit_is_operator_owned_repair_not_scheduler_wait
    source_task = task(action: "plan_reviewing", slug: "stuck-review")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "attempt_failure_limit",
      reason: "hive plan-review-run failed 3 times in a row with exit 4"
    )
    projected = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    ).fetch("tasks").first

    assert_equal "needs_repair", projected.fetch("state")
    assert_equal "operator", projected.fetch("blocker_owner")
    assert_includes projected.fetch("reasons").map { |reason| reason.fetch("message") },
                    "hive plan-review-run failed 3 times in a row with exit 4"
  end

  def patrol_fix_failure_task(owner:, code:)
    task(action: "ready_to_run", slug: "patrol-fix-retry", marker: "none").merge(
      "workflow" => "patrol-fix",
      "diagnostic" => { "source" => "artifact", "code" => code, "owner" => owner,
                        "detail" => "fix report command is invalid" }
    )
  end

  def test_pending_agent_failure_retry_is_a_scheduler_wait_with_the_retry_time
    source_task = patrol_fix_failure_task(owner: "agent", code: "fix_report_invalid")
    snapshot = scheduler_snapshot_for(
      source_task, decision: "retry_cooldown",
      reason: "automatic retry after the agent failure fix_report_invalid is scheduled"
    )
    snapshot.dig("tasks", 0, "disposition").merge!(
      "owner" => "scheduler", "retry_at" => "2026-11-14T16:50:08.000000Z",
      "retry_due" => false, "retry_safe" => true, "safety_reason" => nil
    )
    projected = project(
      status_payload(source_task), scheduler_snapshot: snapshot,
      project_context: { "demo" => { "daemon_enabled" => true } }
    ).fetch("tasks").first

    assert_equal "waiting_on_provider_or_scheduler", projected.fetch("state")
    assert_equal "scheduler", projected.fetch("blocker_owner")
    assert_equal "retry_cooldown", projected.dig("reasons", 0, "code")
    assert_equal "fix_report_invalid", projected.dig("reasons", 1, "code")
    assert_equal({ "due" => false, "retry_at" => "2026-11-14T16:50:08.000000Z",
                   "safe" => true, "safety_reason" => nil }, projected.fetch("retry"))
  end

  def test_exhausted_agent_failure_retry_and_integrity_holds_are_operator_repairs
    {
      [ "agent", "fix_report_invalid", "attempt_failure_limit" ] =>
        "hive run patrol-fix-retry --project demo failed 3 times in a row; " \
        "then rerun: hive run patrol-fix-retry --project demo",
      [ "hive", "worktree_head_custody_mismatch", "attempt_integrity_hold" ] =>
        "Hive never retries integrity failures automatically. " \
        "Inspect the task, then rerun: hive run patrol-fix-retry --project demo"
    }.each do |(owner, code, decision), message|
      source_task = patrol_fix_failure_task(owner: owner, code: code)
      snapshot = scheduler_snapshot_for(source_task, decision: decision, reason: message)
      projected = project(
        status_payload(source_task), scheduler_snapshot: snapshot,
        project_context: { "demo" => { "daemon_enabled" => true } }
      ).fetch("tasks").first

      assert_equal [ "needs_repair", "operator" ],
                   projected.values_at("state", "blocker_owner"), decision
      assert_equal decision, projected.dig("reasons", 0, "code")
      assert_equal message, projected.fetch("reason")
      assert_equal code, projected.dig("reasons", 1, "code")
    end
  end

  def test_recovery_specific_scheduler_states_have_closed_classifications
    status = Hive::OperationalStatus.new(status_payload: status_payload)

    assert_equal(
      [ "unknown", "hive" ],
      status.send(
        :classify_scheduler_disposition,
        { "decision" => "recovery_unavailable" }
      )
    )
  end

  def test_retry_projection_exposes_exact_deadline_and_safety_owner
    source_task = task(
      action: "error",
      slug: "guarded-retry",
      stage: "4-execute",
      marker: "error",
      attrs: { "reason" => "implementer_failed" }
    )
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "retry_safety_blocked",
      reason: "automatic retry is safety-blocked: worktree dirty"
    )
    snapshot.dig("tasks", 0, "disposition").merge!(
      "owner" => "operator",
      "retry_due" => true,
      "retry_at" => "2026-07-20T11:00:00.000000Z",
      "retry_safe" => false,
      "safety_reason" => "worktree dirty"
    )

    projected = project(
      status_payload(source_task),
      project_context: {
        "demo" => { "daemon_enabled" => true }
      },
      scheduler_snapshot: snapshot
    ).fetch("tasks").first

    assert_equal "needs_repair", projected.fetch("state")
    assert_equal "operator", projected.fetch("blocker_owner")
    assert_equal({
      "due" => true,
      "retry_at" => "2026-07-20T11:00:00.000000Z",
      "safe" => false,
      "safety_reason" => "worktree dirty"
    }, projected.fetch("retry"))
    assert_equal "blocked", projected.dig("recovery", "status")
  end

  def test_durable_recovery_receipt_projects_across_marker_clear_and_terminal
    cases = {
      "queued" => [ "error", "error", "retry_pending", "admitted" ],
      "running" => [ "agent_running", "agent_working", "retry_in_flight", "dispatched" ],
      "terminal" => [ "ready_to_plan", "complete", "attempt_terminal_replay", "terminal" ]
    }

    cases.each do |status, (action, marker, decision, phase)|
      source_task = task(
        action: action,
        slug: "recovery-#{status}",
        stage: "4-execute",
        marker: marker,
        attrs: status == "queued" ? { "reason" => "implementer_failed" } : {}
      )
      snapshot = scheduler_snapshot_for(
        source_task,
        decision: decision,
        reason: "recovery is #{status}"
      )
      snapshot.dig("tasks", 0, "disposition")["recovery"] = {
        "status" => status,
        "request_id" => "request-1",
        "attempt_id" => status == "queued" ? nil : "attempt-1",
        "phase" => phase,
        "failure_origin" => "implementer_failed",
        "next_eligible_at" => "2026-07-20T10:00:00.000000Z",
        "owner" => status == "running" ? "agent" : "scheduler",
        "reason" => nil,
        "remediation" => nil,
        "retry_count" => 1,
        "failure_fingerprint" => "f" * 64,
        "identical_failure_count" => 2,
        "escalation_tier" => "degraded",
        "provider_hint" => nil,
        "terminal_outcome" => nil,
        "terminal_at" => nil
      }

      projected = project(
        status_payload(source_task),
        project_context: {
          "demo" => { "daemon_enabled" => true }
        },
        scheduler_snapshot: snapshot
      ).fetch("tasks").first

      assert_equal status, projected.dig("recovery", "status"), status
      assert_equal "request-1", projected.dig("recovery", "request_id"), status
      assert_equal phase, projected.dig("recovery", "phase"), status
      assert_equal "degraded", projected.dig("recovery", "escalation_tier"), status
      assert_equal 2, projected.dig("recovery", "identical_failure_count"), status
    end
  end

  def test_terminal_recovery_history_preserves_current_workflow_state_and_reason
    rows = [ "Escalated (parked)", "Rejected (parked)" ].map.with_index do |label, index|
      task(action: "needs_input", slug: "writero-parked-#{index}", stage: "4-review", marker: "none").merge(
        "workflow" => "patrol-fix", "action_label" => label, "suggested_command" => nil
      )
    end
    rows << task(action: "needs_input", slug: "question", stage: "2-brainstorm",
                 marker: "waiting", unanswered_questions: 2)
    rows.each do |row|
      expected = project(status_payload(row)).fetch("tasks").first
      snapshot = scheduler_snapshot_for(row, decision: "attempt_terminal_replay", reason: "terminal")
      snapshot.dig("tasks", 0, "disposition")["recovery"] = {
        "status" => "terminal", "phase" => "terminal", "request_id" => "old-request",
        "attempt_id" => "old-attempt", "terminal_outcome" => "succeeded"
      }
      actual = project(status_payload(row), project_context: { "demo" => { "daemon_enabled" => true } },
                       scheduler_snapshot: snapshot).fetch("tasks").first
      %w[state blocker_owner reason].each { |key| assert_equal expected[key], actual[key], "#{row['slug']}: #{key}" }
      assert_equal expected.fetch("reasons").first.fetch("code"), actual.fetch("reasons").first.fetch("code")
      assert_equal "terminal", actual.dig("recovery", "status")
      assert_equal "succeeded", actual.dig("recovery", "terminal_outcome")
    end
  end

  def test_recovery_projection_derives_running_terminal_and_provider_hint_without_a_receipt
    row = task(
      action: "error", slug: "derived-recovery", stage: "4-execute",
      marker: "error",
      attrs: {
        "reason" => "limits_reached",
        "marker_id" => "marker-1",
        "retry_after" => "2026-07-20T11:00:00Z"
      }
    )
    status = Hive::OperationalStatus.new(status_payload: status_payload(row))

    running = status.send(
      :recovery_payload, row, { "decision" => "dispatched" }, "current"
    )
    terminal = status.send(
      :recovery_payload, row,
      { "decision" => "attempt_terminal_replay" },
      "current"
    )

    assert_equal "running", running.fetch("status")
    assert_equal "terminal", terminal.fetch("status")
    assert_equal(
      {
        "retry_after" => "2026-07-20T11:00:00Z",
        "display_only" => true
      },
      running.fetch("provider_hint")
    )
  end

  def test_retry_eligibility_without_a_durable_request_does_not_claim_queued
    source_task = task(
      action: "error", slug: "eligible", stage: "4-execute",
      marker: "error", attrs: {
        "reason" => "implementer_failed", "marker_id" => "marker-1"
      }
    )
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "retry_pending",
      reason: "eligible for guarded transition"
    )

    projected = project(
      status_payload(source_task),
      project_context: {
        "demo" => { "daemon_enabled" => true }
      },
      scheduler_snapshot: snapshot
    ).fetch("tasks").first

    assert_nil projected.fetch("recovery")
    assert_equal "workflow.retry", projected.dig("action", "action_id")
  end

  def test_malformed_queued_projection_without_request_id_stays_actionable
    source_task = task(
      action: "error", slug: "eligible-canonical", stage: "4-execute",
      marker: "error", attrs: {
        "reason" => "implementer_failed", "marker_id" => "marker-1"
      }
    )
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "retry_pending",
      reason: "eligible for guarded transition"
    )
    snapshot.dig("tasks", 0, "disposition")["recovery"] = {
      "status" => "queued", "request_id" => nil
    }

    projected = project(
      status_payload(source_task),
      project_context: {
        "demo" => { "daemon_enabled" => true }
      },
      scheduler_snapshot: snapshot
    ).fetch("tasks").first

    assert_nil projected.fetch("recovery")
    assert_equal "workflow.retry", projected.dig("action", "action_id")
  end

  def test_idless_recovery_marker_projects_the_one_off_migration_blocker
    source_task = task(
      action: "error", slug: "legacy", stage: "4-execute",
      marker: "error", attrs: { "reason" => "implementer_failed", "marker_id" => nil }
    )

    projected = project(status_payload(source_task)).fetch("tasks").first

    assert_equal "blocked", projected.dig("recovery", "status")
    assert_equal "recovery_migration_required", projected.dig("recovery", "reason")
    assert_includes projected.dig("recovery", "remediation"), "https://github.com/ivankuznetsov/hive/blob/main/docs/guides/current-format-migration.md"
  end

  def test_manual_recovery_does_not_require_a_scheduler_snapshot
    row = task(action: "error", slug: "manual-failure", stage: "6-review", marker: "review_error",
      attrs: { "reason" => "review_orphaned", "marker_id" => "failure-1" })
    actual = project(status_payload(row)).fetch("tasks").first
    assert_equal "operator", actual.fetch("blocker_owner")
    assert_equal "operator", actual.dig("recovery", "owner")
    assert_equal "blocked", actual.dig("recovery", "status")
    assert_equal "project_dispatch_disabled", actual.dig("recovery", "reason")
    assert_equal "workflow.retry", actual.dig("action", "action_id")
    assert_includes actual.dig("recovery", "remediation"), "hive status --operational --json"
  end

  def test_mixed_fleet_keeps_scheduler_and_operator_recovery_ownership_and_reuses_manual_evidence
    automated = task(action: "error", slug: "scheduled", stage: "6-review", marker: "review_error")
    manual = task(action: "ready_for_review", slug: "manual", stage: "6-review", marker: "none")
    payload = status_payload(automated)
    payload.fetch("projects") << payload.fetch("projects").first.merge("name" => "manual-project", "tasks" => [ manual ])
    snapshot = scheduler_snapshot_for(automated, decision: "retry_pending", reason: "awaiting dispatch")
    snapshot.dig("tasks", 0, "disposition")["recovery"] = {
      "status" => "queued", "phase" => "cleared", "owner" => "scheduler", "request_id" => "scheduled-request"
    }
    calls = []
    coordinator = Object.new
    coordinator.define_singleton_method(:manual_evidence_for) do |project:, rows:|
      calls << [ project, rows.map { |row| row.fetch("slug") } ]
      { "manual" => { "binding" => { "request_id" => "manual-request", "revision" => 3 },
        "receipt" => Hive::Daemon::RecoveryCoordinator::Receipt.from_h({
          "status" => "blocked", "phase" => "cleared", "owner" => "operator", "request_id" => "manual-request",
          "reason" => "project_dispatch_disabled", "retry_count" => 1 }).to_h } }
    end
    projection = Hive::OperationalStatus.new(status_payload: payload, scheduler_snapshot: snapshot,
      project_context: { "demo" => { "daemon_enabled" => true }, "manual-project" => { "daemon_enabled" => false } },
      recovery_coordinator: coordinator, now: Time.utc(2026, 7, 20, 10, 0, 2))
    projected = projection.to_h.fetch("tasks")
    assert_equal %w[scheduler operator], projected.map { |row| row.dig("recovery", "owner") }
    assert_equal %w[queued blocked], projected.map { |row| row.dig("recovery", "status") }
    assert_equal %w[scheduler operator], projected.map { |row| row.fetch("blocker_owner") }
    assert_equal %w[scheduled-request manual-request], projected.map { |row| row.dig("recovery", "request_id") }
    assert_equal [ "workflow.retry", "workflow.retry" ], projected.map { |row| row.dig("action", "action_id") }
    assert_equal projected.map { |row| row.fetch("recovery") }, projection.recovery_rows.map { |row| row.fetch("recovery") }
    assert_equal [ [ "manual-project", [ "manual" ] ] ], calls
  end

  def test_manual_recovery_projects_a_live_failed_task_as_in_flight
    row = task(action: "error", slug: "manual-running", stage: "6-review", marker: "review_error",
      attrs: { "reason" => "review_orphaned", "marker_id" => "failure-1" }, live_task_lock: true)
    actual = project(status_payload(row)).fetch("tasks").first
    assert_equal "running", actual.dig("recovery", "status")
    assert_equal "agent", actual.dig("recovery", "owner")
    assert_equal "existing_live", actual.dig("recovery", "reason")
    assert_nil actual["action"]
    assert_includes actual.dig("recovery", "remediation"), "hive task manual-running --project demo --json"
  end

  def test_manual_recovery_projects_unavailable_evidence_as_hive_owned
    row = task(action: "error", slug: "manual-unavailable", stage: "6-review", marker: "review_error",
      attrs: { "reason" => "review_orphaned", "marker_id" => "failure-1" })
    coordinator = Object.new
    coordinator.define_singleton_method(:manual_evidence_for) do |project:, rows:|
      rows.to_h { |row| [ row.fetch("slug"), { "binding" => nil, "receipt" => Hive::Daemon::RecoveryCoordinator::Receipt.from_h({
        "status" => "unavailable", "owner" => "hive", "reason" => "recovery_observation_unavailable",
        "remediation" => "hive status --operational --json" }).to_h } ] }
    end
    actual = Hive::OperationalStatus.new(status_payload: status_payload(row),
      recovery_coordinator: coordinator, now: Time.utc(2026, 7, 20, 10, 0, 2)).to_h.fetch("tasks").first
    assert_equal "hive", actual.fetch("blocker_owner")
    assert_equal "unavailable", actual.dig("recovery", "status")
    assert_equal "recovery_observation_unavailable", actual.dig("recovery", "reason")
  end

  def test_idless_recovery_marker_projects_migration_without_a_daemon_snapshot
    source_task = task(
      action: "error", slug: "legacy", stage: "4-execute",
      marker: "error", attrs: { "reason" => "implementer_failed", "marker_id" => nil }
    )

    projected = project(
      status_payload(source_task), project_context: { "demo" => { "daemon_enabled" => true } }
    ).fetch("tasks").first

    assert_equal "blocked", projected.dig("recovery", "status")
    assert_equal "recovery_migration_required", projected.dig("recovery", "reason")
  end

  def test_lean_recovery_projection_only_joins_recovery_candidates
    ordinary = 20.times.map do |index|
      task(action: "ready_to_plan", slug: "ordinary-#{index}", marker: "complete")
    end
    failure = task(
      action: "error", slug: "failure", stage: "4-execute",
      marker: "error", attrs: { "reason" => "timeout", "marker_id" => "marker-1" }
    )
    snapshot_tasks = (ordinary + [ failure ]).map do |row|
      scheduler_snapshot_for(
        row, decision: row.equal?(failure) ? "retry_cooldown" : "global_cap",
        reason: "observed"
      ).fetch("tasks").first
    end
    snapshot = scheduler_snapshot_for(
      failure, decision: "retry_cooldown", reason: "observed"
    ).merge("tasks" => snapshot_tasks)
    status = Hive::OperationalStatus.new(
      status_payload: status_payload(*(ordinary + [ failure ])),
      project_context: {
        "demo" => { "daemon_enabled" => true }
      },
      scheduler_snapshot: snapshot
    )
    matches = 0
    original = status.method(:scheduler_task_matches?)
    status.define_singleton_method(:scheduler_task_matches?) do |observed, row|
      matches += 1
      original.call(observed, row)
    end

    rows = status.recovery_rows

    assert_equal 1, matches
    assert_equal [ "failure" ], rows.map { |row| row.dig("identity", "slug") }
  end

  def test_matching_complete_daemon_observation_explains_scheduler_gate
    source_task = task(action: "ready_to_plan", slug: "capacity-wait")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )
    projected = result.fetch("tasks").first

    assert_equal "complete", result.fetch("completeness")
    assert_equal "waiting_on_provider_or_scheduler", projected.fetch("state")
    assert_equal "scheduler", projected.fetch("blocker_owner")
    assert_equal "global_cap", projected.dig("reasons", 0, "code")
    assert_equal "current", projected.dig("freshness", "scheduler_status")
    assert_nil projected.fetch("action"), "daemon-owned work must not offer a bypass action"
    assert_equal "daemon-generation-1", result.dig("daemon", "generation")
  end

  def test_mismatched_daemon_observation_is_warning_not_definitive_blocker
    source_task = task(action: "ready_to_plan", slug: "moved")
    snapshot = scheduler_snapshot_for(
      source_task.merge("stage" => "2-brainstorm"),
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )
    projected = result.fetch("tasks").first

    assert_equal "partial", result.fetch("completeness")
    assert_equal "unavailable", projected.dig("freshness", "scheduler_status")
    refute_includes projected.fetch("reasons").map { |reason| reason.fetch("code") }, "global_cap"
    assert_includes result.fetch("issues").map { |issue| issue.fetch("code") }, "scheduler_task_mismatch"
  end

  def test_controller_state_file_mtime_does_not_invalidate_payload_identity
    source_task = task(action: "ready_to_plan", slug: "patrol-controller").merge(
      "workflow" => "patrol-fix"
    )
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot.dig("tasks", 0)["state_file_mtime"] = "2026-07-20T09:55:00.000000Z"

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "complete", result.fetch("completeness")
    refute_includes result.fetch("issues").map { |issue| issue.fetch("code") },
                    "scheduler_task_mismatch"
  end

  def test_same_tick_legacy_controller_snapshot_treats_payload_mtime_as_unknown
    source_task = task(action: "ready_to_plan", slug: "legacy-patrol-controller").merge(
      "workflow" => "patrol-fix"
    )
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    observed = snapshot.dig("tasks", 0)
    observed.delete("status_payload_mtime")
    observed["state_file_mtime"] = "2026-07-20T09:55:00.000000Z"

    result = Hive::OperationalStatus.new(
      status_payload: status_payload(source_task),
      status_payload_tick_sequence: snapshot.fetch("tick_sequence"),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot,
      now: Time.utc(2026, 7, 20, 10, 0, 2)
    ).to_h

    assert_equal "complete", result.fetch("completeness")
    assert_equal "current", result.dig("tasks", 0, "freshness", "scheduler_status")
    refute_includes result.fetch("issues").map { |issue| issue.fetch("code") },
                    "scheduler_task_mismatch"
  end

  def test_fresh_graph_keeps_legacy_controller_mtime_guard
    source_task = task(action: "ready_to_plan", slug: "stale-legacy-patrol").merge(
      "workflow" => "patrol-fix"
    )
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    observed = snapshot.dig("tasks", 0)
    observed.delete("status_payload_mtime")
    observed["state_file_mtime"] = "2026-07-20T09:55:00.000000Z"

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "partial", result.fetch("completeness")
    assert_includes result.fetch("issues").map { |issue| issue.fetch("code") },
                    "scheduler_task_mismatch"
  end

  def test_legacy_snapshot_mtime_fallback_accepts_ordinary_rows
    source_task = task(action: "ready_to_plan", slug: "legacy-coding")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot.dig("tasks", 0).delete("status_payload_mtime")

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "complete", result.fetch("completeness")
    refute_includes result.fetch("issues").map { |issue| issue.fetch("code") },
                    "scheduler_task_mismatch"
  end

  def test_current_payload_mtime_change_invalidates_scheduler_decision
    source_task = task(action: "ready_to_plan", slug: "changed-payload-mtime")
    snapshot = scheduler_snapshot_for(
      source_task,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    snapshot.dig("tasks", 0)["status_payload_mtime"] = "2026-07-20T09:55:00.000000Z"

    result = project(
      status_payload(source_task),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "partial", result.fetch("completeness")
    assert_includes result.fetch("issues").map { |issue| issue.fetch("code") },
                    "scheduler_task_mismatch"
  end

  def test_policy_change_after_daemon_observation_invalidates_scheduler_decision
    observed = task(action: "ready_to_plan", slug: "policy-drift")
    snapshot = scheduler_snapshot_for(
      observed,
      decision: "global_cap",
      reason: "global dispatch capacity is exhausted"
    )
    current = observed.merge(
      "attrs" => { "marker_id" => "rotated" },
      "action" => "ready_to_run",
      "blocked" => true,
      "blocked_by" => "demo:base"
    )

    result = project(
      status_payload(current),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: snapshot
    )

    assert_equal "partial", result.fetch("completeness")
    assert_equal "unavailable", result.dig("tasks", 0, "freshness", "scheduler_status")
    refute_includes result.dig("tasks", 0, "reasons").map { |reason| reason.fetch("code") }, "global_cap"
    assert_includes result.fetch("issues").map { |issue| issue.fetch("code") }, "scheduler_task_mismatch"
  end

  def test_routine_action_is_closed_freshness_bound_and_contains_no_argv
    row = task(action: "ready_to_plan", slug: "advance", marker: "complete")
    action = project(status_payload(row)).fetch("tasks").first.fetch("action")

    assert_equal "workflow.advance", action.fetch("action_id")
    assert_equal "demo:advance", action.fetch("target")
    assert_equal false, action.fetch("confirmation_required")
    assert_equal "routine_idempotent", action.fetch("risk_class")
    assert_match(/\A[0-9a-f]{64}\z/, action.fetch("observation_token"))
    refute action.key?("argv")
    refute_includes JSON.generate(action), "hive plan"

    changed = row.merge("mtime" => "2026-07-20T10:00:01.000000Z")
    changed_action = project(status_payload(changed)).fetch("tasks").first.fetch("action")
    refute_equal action.fetch("observation_token"), changed_action.fetch("observation_token")
  end

  def test_human_and_nonrecoverable_elevated_states_have_no_action_but_error_has_retry
    rows = [
      task(action: "needs_input", slug: "human"),
      task(action: "error", slug: "error", marker: "error"),
      task(action: "review_parked", slug: "parked", stage: "6-review")
    ]

    projected = project(status_payload(*rows)).fetch("tasks").to_h do |row|
      [ row.dig("identity", "slug"), row ]
    end

    assert_nil projected.fetch("human").fetch("action")
    assert_nil projected.fetch("parked").fetch("action")
    assert_equal "workflow.retry", projected.dig("error", "action", "action_id")
    assert_equal "blocked", projected.dig("error", "recovery", "status")
  end

  def test_human_outcomes_are_preserved_in_operational_position
    human = task(action: "needs_input", slug: "approval", stage: "3-approval")
    human["workflow"] = "editorial"
    human["outcomes"] = [
      { "name" => "approve", "complete" => true, "artifact" => "draft.md", "to" => nil },
      { "name" => "reject", "complete" => false, "artifact" => nil, "to" => "draft" }
    ]

    projected = project(status_payload(human)).fetch("tasks").first

    assert_equal human.fetch("outcomes"), projected.dig("position", "allowed_outcomes")
    assert_equal "waiting_on_you", projected.fetch("state")
    assert_nil projected.fetch("action")
  end

  def test_completed_human_stage_is_archived
    human = task(
      action: "archived", slug: "approved", stage: "3-approval", marker: "complete"
    )
    result = project(status_payload(human))

    assert_equal 0, result.dig("summary", "active")
    assert_equal 1, result.dig("summary", "archived")
    assert_equal 1, result.dig("archive", "count")
    assert_empty result.fetch("tasks")
  end

  def test_payload_validates_against_published_schema
    result = project(status_payload(task(action: "ready_to_plan", slug: "valid")))
    schema = JSONSchemer.schema(JSON.parse(File.read(Hive::Schemas.schema_path("hive-operational-status"))))

    assert schema.valid?(result), schema.validate(result).map { |error| error.fetch("error") }.inspect
  end

  def test_exact_daemon_routing_decision_projects_without_reselection
    source = task(action: "ready_to_run", slug: "routed", stage: "4-execute")
    source["task_generation"] = "generation-1"
    scheduler = scheduler_snapshot_for(
      source, decision: "dispatched", reason: "child dispatch was accepted"
    )
    scheduler.dig("tasks", 0, "disposition")["routing"] = routing_decision

    result = project(
      status_payload(source),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: scheduler
    )
    routing = result.dig("tasks", 0, "routing")

    assert_equal "decision-1", routing.fetch("decision_id")
    assert_equal "account-a/model-a", routing.fetch("selected_route")
    assert_equal "attempt", routing.fetch("next_action_owner")
    assert_equal({ "observed" => 1, "max" => 2 }, routing.dig("candidates", 0, "capacity"))
    schema = JSONSchemer.schema(
      JSON.parse(File.read(Hive::Schemas.schema_path("hive-operational-status")))
    )
    assert_empty schema.validate(result).to_a
  end

  def test_untyped_or_raw_routing_metadata_is_dropped_without_leaking
    source = task(action: "ready_to_run", slug: "routed", stage: "4-execute")
    scheduler = scheduler_snapshot_for(
      source, decision: "dispatched", reason: "child dispatch was accepted"
    )
    unsafe = routing_decision.merge("stdout" => "secret-canary")
    scheduler.dig("tasks", 0, "disposition")["routing"] = unsafe

    result = project(
      status_payload(source),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: scheduler
    )

    assert_nil result.dig("tasks", 0, "routing")
    issue = result.fetch("issues").find { |entry| entry["code"] == "routing_projection_invalid" }
    refute_nil issue
    assert_equal "demo", issue.fetch("project")
    assert_equal "routed", issue.fetch("task")
    refute_includes JSON.generate(result), "secret-canary"
  end

  def test_non_object_routing_metadata_is_reported_as_degraded
    source = task(action: "ready_to_run", slug: "routed", stage: "4-execute")
    scheduler = scheduler_snapshot_for(
      source, decision: "dispatched", reason: "child dispatch was accepted"
    )
    scheduler.dig("tasks", 0, "disposition")["routing"] = "version-skewed"

    result = project(
      status_payload(source),
      project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: scheduler
    )

    assert_nil result.dig("tasks", 0, "routing")
    issue = result.fetch("issues").find { |entry| entry["code"] == "routing_projection_invalid" }
    refute_nil issue
    assert_equal "routed", issue.fetch("task")
  end

  def test_routing_projection_fails_closed_on_missing_fetch_and_unknown_values
    raw = routing_decision
    raw.define_singleton_method(:fetch) do |key, *defaults|
      raise KeyError, key if key == "decision_id"

      super(key, *defaults)
    end
    status = Hive::OperationalStatus.new(status_payload: status_payload)
    status.instance_variable_set(:@routing_issues, [])

    assert_nil status.send(
      :routing_payload,
      { "routing" => raw },
      { "slug" => "routed" },
      project_name: "demo"
    )
    refute status.send(:routing_value_safe?, Object.new)
  end

  def test_invalid_hidden_archive_count_is_rejected_at_the_projection_boundary
    payload = status_payload(
      task(action: "ready_to_plan", slug: "invalid-hidden"),
      hidden_count: "not-an-integer"
    )

    error = assert_raises(ArgumentError) { project(payload) }

    assert_includes error.message, "invalid hidden_archived_task_count"
    assert_includes error.message, "not-an-integer"
  end

  def test_plan_review_wait_actions_defer_to_the_scheduler_only_when_the_daemon_is_enabled
    row = task(action: "plan_reviewing", slug: "reviewing", stage: "3-plan",
               plan_review: { "blocker_owner" => "provider" })

    assert_equal [ "waiting_on_provider_or_scheduler", "provider" ],
                 classify_row(row)
    assert_equal [ "waiting_on_provider_or_scheduler", "scheduler" ],
                 classify_row(row, daemon_enabled: true)
  end

  # 2026-11-14 dogfood: 42 stale plan reviews in paused projects (daemon
  # disabled) claimed "Hive will start a linked plan review" as a
  # provider/scheduler wait, although nothing dispatches plan-review-run there.
  def test_hive_owned_plan_review_wait_in_a_paused_project_is_idle_with_the_manual_command
    stale = { "state" => "blocked", "blocker_owner" => "hive",
              "required_action" => "start a linked plan review from the current plan" }
    row = task(action: "plan_reviewing", slug: "stale-review", stage: "3-plan", plan_review: stale)

    assert_equal [ "idle", "none" ], classify_row(row)
    assert_equal [ "idle", "none" ],
                 classify_row(row.merge("plan_review" => stale.merge("blocker_owner" => "scheduler")))
    assert_equal [ "waiting_on_provider_or_scheduler", "scheduler" ], classify_row(row, daemon_enabled: true)

    reasons = Hive::OperationalStatus.new(
      status_payload: status_payload, project_context: {}, scheduler_snapshot: nil,
      now: Time.utc(2026, 7, 20, 10, 0, 2)
    ).send(:reasons_for, { "name" => "demo" }, row)
    assert_equal [ "plan_review_dispatch_disabled", "scheduler" ], reasons.first.values_at("code", "source")
    assert_includes reasons.first.fetch("message"), "start a linked plan review from the current plan"
    assert_includes reasons.first.fetch("message"), "`hive plan-review-run stale-review --project demo`"

    enabled_reasons = Hive::OperationalStatus.new(
      status_payload: status_payload, project_context: { "demo" => { "daemon_enabled" => true } },
      scheduler_snapshot: nil, now: Time.utc(2026, 7, 20, 10, 0, 2)
    ).send(:reasons_for, { "name" => "demo" }, row)
    assert_equal "plan_review_blocked", enabled_reasons.first.fetch("code")
  end

  # A review that spent its revision rounds offers only closure as an
  # operational action; its reason must name the replan that carries the
  # operator's decisions forward.
  def test_revision_round_limit_reason_names_the_replan_command
    action = "start a new linked plan: hive run capped-review --project demo (operator decisions carry forward)"
    review = { "state" => "blocked", "blocker_owner" => "planner", "blocker_reason" => "revision_round_limit",
               "required_action" => action }
    row = task(action: "plan_review_blocked", slug: "capped-review", stage: "3-plan", plan_review: review)

    assert_equal "needs_repair", classify_row(row).first
    reasons = Hive::OperationalStatus.new(
      status_payload: status_payload, project_context: {}, scheduler_snapshot: nil,
      now: Time.utc(2026, 7, 20, 10, 0, 2)
    ).send(:reasons_for, { "name" => "demo" }, row)
    assert_equal [ "plan_review_blocked", action ], reasons.first.values_at("code", "message")
  end

  def test_paused_project_plan_review_projection_counts_as_idle_not_scheduler_wait
    stale = { "state" => "blocked", "blocker_owner" => "hive",
              "required_action" => "start a linked plan review from the current plan" }
    projected = project(
      status_payload(task(action: "plan_reviewing", slug: "stale-review", stage: "3-plan", plan_review: stale))
    )
    row = projected.fetch("tasks").first

    assert_equal [ "idle", "none" ], row.values_at("state", "blocker_owner")
    assert_equal 1, projected.dig("summary", "states", "idle").to_i
    assert_equal 0, projected.dig("summary", "states", "waiting_on_provider_or_scheduler").to_i
  end

  # hivedev C11: a retry_scheduled review sat 3+ days past its retry_at as
  # an ordinary scheduler wait.
  def test_overdue_plan_review_retry_is_reported_as_repair_unless_a_dependency_holds_it
    overdue = { "state" => "retry_scheduled", "retry_at" => "2026-07-20T08:59:00Z",
                "blocker_owner" => "provider" }
    row = task(action: "plan_review_retry", slug: "overdue", stage: "3-plan", plan_review: overdue)

    assert_equal [ "needs_repair", "hive" ], classify_row(row, daemon_enabled: true)
    reasons = Hive::OperationalStatus.new(
      status_payload: status_payload, project_context: {}, scheduler_snapshot: nil,
      now: Time.utc(2026, 7, 20, 10, 0, 2)
    ).send(:reasons_for, { "name" => "demo" }, row)
    assert_equal "plan_review_retry_overdue", reasons.first.fetch("code")
    assert_includes reasons.first.fetch("message"), "due at 2026-07-20T08:59:00Z"
    assert_includes reasons.first.fetch("message"), "hive plan-review-run overdue"

    recent = row.merge("plan_review" => overdue.merge("retry_at" => "2026-07-20T09:30:00Z"))
    assert_equal [ "waiting_on_provider_or_scheduler", "scheduler" ], classify_row(recent, daemon_enabled: true)
    held = row.merge("blocked" => true)
    assert_equal [ "waiting_on_provider_or_scheduler", "scheduler" ], classify_row(held, daemon_enabled: true)
    reviewing = row.merge("plan_review" => overdue.merge("state" => "reviewing"))
    assert_equal [ "waiting_on_provider_or_scheduler", "scheduler" ], classify_row(reviewing, daemon_enabled: true)
    malformed = row.merge("plan_review" => overdue.merge("retry_at" => "soon"))
    assert_equal [ "waiting_on_provider_or_scheduler", "scheduler" ], classify_row(malformed, daemon_enabled: true)
  end

  def test_execution_repair_stays_operator_owned_with_daemon_enabled
    row = task(action: "recover_execute", slug: "execute-repair", stage: "4-execute")

    assert_equal [ "needs_repair", "operator" ], classify_row(row)
    assert_equal [ "needs_repair", "operator" ], classify_row(row, daemon_enabled: true)
  end

  def test_plan_review_repair_actions_report_the_review_blocker_owner
    Hive::OperationalStatus::PLAN_REVIEW_REPAIR_ACTIONS.each do |action|
      row = task(action:, slug: "repair", stage: "3-plan",
                 plan_review: { "blocker_owner" => "operator" })

      assert_equal [ "needs_repair", "operator" ], classify_row(row), action
    end
  end

  def test_review_blocker_owner_collapses_agent_roles_and_rejects_unknown_owners
    subject = Hive::OperationalStatus.new(
      status_payload: status_payload, project_context: {}, scheduler_snapshot: nil,
      now: Time.utc(2026, 7, 20, 10, 0, 2)
    )
    owner_for = lambda do |owner|
      subject.send(:operational_review_owner, { "plan_review" => { "blocker_owner" => owner } })
    end

    %w[operator provider scheduler hive none unknown].each do |owner|
      assert_equal owner, owner_for.call(owner)
    end
    # Reviewer-side roles are internal detail; operators only need "an agent".
    %w[agent reviewer planner].each do |owner|
      assert_equal "agent", owner_for.call(owner)
    end
    assert_equal "unknown", owner_for.call("bogus-role")
    assert_equal "unknown", owner_for.call(nil)
  end

  private

  def review_grant_source(task)
    project = { "name" => task.project_name, "path" => task.project_root, "hive_state_path" => task.hive_state_path }
    Hive::Commands::Status.new(json: true).json_payload([ project ]).merge("generated_at" => "2026-07-20T10:00:00Z")
  end

  def review_grant_projection(task, source: nil, daemon_enabled: false, scheduler: nil)
    project(source || review_grant_source(task),
      project_context: { task.project_name => { "daemon_enabled" => daemon_enabled } }, scheduler_snapshot: scheduler)
  end

  def record_review_grant(task, passes:)
    budget = Hive::ReviewBudget.new(task: task, project: task.project_name)
    receipt = Hive::Lock.with_task_lock(task.folder) do
      budget.record_grant!(snapshot: budget.observe, passes: passes, reason: "Complete the accepted fixes", caller: "test-operator", source: "operator")
    end
    [ budget, receipt ]
  end

  def review_grant_files(task)
    Dir[File.join(task.folder, "**", "*")].to_h do |path|
      [ path.delete_prefix(task.folder), File.file?(path) ? File.binread(path) : :directory ]
    end
  end

  def assert_review_grant_schema(payload)
    schema = JSONSchemer.schema(JSON.parse(File.read(Hive::Schemas.schema_path("hive-operational-status"))))
    assert_empty schema.validate(payload).to_a
  end

  def live_lock_with_stale_agent
    task(
      action: "agent_running", slug: "mixed-lock", live_task_lock: true, task_lock_pid: 4242
    ).merge("claude_pid" => 99_999, "claude_pid_alive" => false)
  end

  # Synthetic projector invariant: the producer retains only a live lock holder.
  def live_agent_with_stale_lock
    task(action: "agent_running", slug: "mixed-agent", task_lock_pid: 4242).merge(
      "claude_pid" => 777, "claude_pid_alive" => true
    )
  end

  def assert_operational_schema(result, label: nil)
    schema = JSONSchemer.schema(
      JSON.parse(File.read(Hive::Schemas.schema_path("hive-operational-status")))
    )
    assert_empty schema.validate(result).to_a, label
  end

  def assert_live_liveness(result, pid:, message:, label: nil)
    assert_operational_schema(result, label: label)
    projected = result.fetch("tasks").first
    assert_equal "running", projected.fetch("state"), label
    assert_equal "agent", projected.fetch("blocker_owner"), label
    assert_equal "running", projected.dig("liveness", "status"), label
    if pid.nil?
      assert_nil projected.dig("liveness", "pid"), label
    else
      assert_equal pid, projected.dig("liveness", "pid"), label
    end
    live_reason = projected.fetch("reasons").find { |entry| entry.fetch("source") == "liveness" }
    refute_nil live_reason, label
    assert_equal "live_runner", live_reason.fetch("code"), label
    assert_equal message, live_reason.fetch("message"), label
    refute_includes projected.fetch("reasons").map { |entry| entry.fetch("code") }, "stale_runner", label
    projected
  end

  def classify_row(row, daemon_enabled: false)
    context = daemon_enabled ? { "demo" => { "daemon_enabled" => true } } : {}
    Hive::OperationalStatus.new(
      status_payload: status_payload, project_context: context, scheduler_snapshot: nil,
      now: Time.utc(2026, 7, 20, 10, 0, 2)
    ).send(:classify, { "name" => "demo" }, row)
  end

  def project(payload, project_context: {}, scheduler_snapshot: nil, project_scope: nil)
    Hive::OperationalStatus.new(
      status_payload: payload,
      project_context: project_context,
      scheduler_snapshot: scheduler_snapshot,
      project_scope: project_scope,
      now: Time.utc(2026, 7, 20, 10, 0, 2)
    ).to_h
  end

  # "other" carries a legacy stage dir so its project-scoped issue and the
  # fleet's partial completeness are observable from the scoped view.
  def two_project_status_payload(demo:, other:)
    payload = status_payload
    payload["projects"] = [
      {
        "name" => "demo", "path" => "/tmp/demo", "hive_state_path" => "/tmp/demo/.hive-state",
        "tasks" => demo, "legacy_stage_dirs" => [], "legacy_state_guide" => nil,
        "hidden_archived_task_count" => 2
      },
      {
        "name" => "other", "path" => "/tmp/other", "hive_state_path" => "/tmp/other/.hive-state",
        "tasks" => other, "legacy_stage_dirs" => [ { "stage_dir" => "3-plan", "task_count" => 1 } ],
        "legacy_state_guide" => nil, "hidden_archived_task_count" => 5
      }
    ]
    payload
  end

  def scheduler_snapshot_for(source_task, decision:, reason:)
    {
      "status" => "current",
      "phase" => "complete",
      "observed_at" => "2026-07-20T09:59:59.500000Z",
      "valid_until" => "2026-07-20T10:01:31Z",
      "source_window" => {
        "started_at" => "2026-07-20T09:59:58.000000Z",
        "completed_at" => "2026-07-20T09:59:59.500000Z"
      },
      "tick_sequence" => 7,
      "daemon" => {
        "generation" => "daemon-generation-1",
        "pid" => 1234,
        "process_start_time" => "process-start-1"
      },
      "capacity" => { "global" => { "used" => 2, "available" => 0 } },
      "queue" => { "pending" => 1 },
      "provider_holds" => [],
      "tasks" => [ {
        "identity" => {
          "project" => "demo", "slug" => source_task.fetch("slug"),
          "folder" => source_task.fetch("folder")
        },
        "workflow" => source_task["workflow"],
        "stage" => source_task["stage"],
        "marker" => source_task["marker"],
        "marker_attrs" => source_task["attrs"] || {},
        "task_generation" => source_task["task_generation"],
        "condition_task_generation" => source_task["condition_task_generation"],
        "commit_generation" => source_task["commit_generation"],
        "attempt_id" => source_task["attempt_id"],
        "status_payload_mtime" => source_task["mtime"],
        "state_file_mtime" => source_task["mtime"],
        "action" => source_task["action"],
        "depends_on" => source_task["depends_on"],
        "blocked_by" => source_task["blocked_by"],
        "dependency_stage" => source_task["dependency_stage"],
        "blocked" => source_task["blocked"] == true,
        "admission_error" => source_task["admission_error"],
        "disposition" => {
          "status" => "available", "decision" => decision,
          "owner" => "scheduler", "reason" => reason
        }
      } ]
    }
  end

  def routing_decision
    {
      "decision_id" => "decision-1",
      "decided_at" => "2026-07-20T10:00:01.000000Z",
      "task_generation" => "generation-1",
      "policy_digest" => "d" * 64,
      "status" => "selected",
      "reason" => "selected",
      "next_action_owner" => "attempt",
      "policy" => {
        "stage" => "execute", "pin" => nil,
        "requirements" => { "context" => nil, "quality" => nil, "tools" => [], "permissions" => [] }
      },
      "selected_route" => "account-a/model-a",
      "candidates" => [ {
        "route_id" => "account-a/model-a", "provider_account_id" => "account-a",
        "adapter" => "codex", "model" => "model-a", "effort" => "high",
        "eligible" => true, "exclusions" => [],
        "capacity" => { "observed" => 1, "max" => 2 }
      } ],
      "exclusions" => []
    }
  end

  def status_payload(*tasks, hidden_count: 0)
    projects = if tasks.empty?
      []
    else
      [ {
        "name" => "demo", "path" => "/tmp/demo", "hive_state_path" => "/tmp/demo/.hive-state",
        "tasks" => tasks, "legacy_stage_dirs" => [], "legacy_state_guide" => nil,
        "hidden_archived_task_count" => hidden_count
      } ]
    end
    {
      "schema" => "hive-status",
      "schema_version" => Hive::Schemas::SCHEMA_VERSIONS.fetch("hive-status"),
      "ok" => true,
      "generated_at" => "2026-07-20T10:00:00Z", "projects" => projects
    }
  end

  def task(action:, slug:, stage: "1-inbox", marker: "waiting", attrs: {}, held: nil,
           live_task_lock: false, task_lock_pid: nil, unanswered_questions: 0,
           blocked: false, depends_on: nil, blocked_by: nil, dependency_stage: nil,
           unmet_dependencies: [], dependency_base_mode: "default",
           admission_error: nil, closure: nil, plan_review: nil,
           task_history_invalid: false)
    attrs = attrs.dup
    if Hive::Recovery.recoverable_marker?(marker) && !attrs.key?("marker_id")
      attrs["marker_id"] = "marker-#{slug}"
    end
    row = {
      "stage" => stage,
      "slug" => slug,
      "id" => nil,
      "display_name" => slug.capitalize,
      "workflow" => "coding",
      "depends_on" => depends_on,
      "blocked_by" => blocked_by,
      "dependency_stage" => dependency_stage,
      "unmet_dependencies" => unmet_dependencies,
      "dependency_base_mode" => dependency_base_mode,
      "blocked" => blocked,
      "admission_error" => admission_error,
      "folder" => "/tmp/demo/.hive-state/stages/#{stage}/#{slug}",
      "state_file" => "/tmp/demo/.hive-state/stages/#{stage}/#{slug}/task.md",
      "worktree_path" => nil,
      "pr_url" => nil,
      "marker" => marker,
      "attrs" => attrs,
      "task_history_invalid" => task_history_invalid,
      "mtime" => "2026-07-20T10:00:00.000000Z",
      "folder_mtime" => "2026-07-20T10:00:00.000000Z",
      "age_seconds" => 2,
      "claude_pid" => nil,
      "claude_pid_alive" => nil,
      "live_task_lock" => live_task_lock,
      "attempt_id" => nil,
      "task_generation" => nil,
      "task_lock_pid" => task_lock_pid,
      "task_lock_process_start_time" => nil,
      "task_lock_id" => nil,
      "condition_task_generation" => nil,
      "commit_generation" => nil,
      "current_attempt" => nil,
      "conditions" => [],
      "condition_history" => [],
      "evidence" => [],
      "closure" => closure,
      "condition_overrides" => [],
      "condition_gate" => nil,
      "condition_migration" => nil,
      "condition_provenance" => {},
      "shadow_audit" => {},
      "condition_warning" => nil,
      "plan_review" => plan_review,
      "unanswered_questions" => unanswered_questions,
      "action" => action,
      "action_label" => action.tr("_", " "),
      "suggested_command" => "hive ignored #{slug}",
      "next_action" => nil,
      "diagnostic" => nil
    }
    row["held"] = held if held
    row
  end
end
