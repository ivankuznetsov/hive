require "test_helper"
require "digest"
require "json"
require "hive/commands/init"
require "hive/commands/new"
require "hive/commands/run"
require "hive/plan_review/orchestrator"
require "hive/stages/plan"

class RunPlanTest < Minitest::Test
  include HiveTestHelper

  FAKE_BIN = File.expand_path("../fixtures/fake-claude", __dir__)

  class ReviewAdapter
    attr_reader :calls

    def initialize(finding)
      @finding = finding
      @calls = []
    end

    def call(request)
      @calls << request
      findings = request.kind == "primary" ? [ @finding ] : []
      evidence = request.kind == "verification" ? request.verification_findings.map do |entry|
        {
          "finding_fingerprint" => entry.fetch("fingerprint"),
          "status" => "verified", "evidence" => "candidate contains the accepted disposition"
        }
      end : []
      Hive::PlanReview::Adapters::Base::Result.new(
        outcome: "success", findings:, residual_evidence: evidence,
        coverage: request.required_coverage.map do |name|
          { "name" => name, "required" => true, "status" => "completed" }
        end,
        route_receipt: {
          "role" => request.kind, "requested" => request.reviewer,
          "actual" => request.reviewer, "capability_result" => "present",
          "independence_verified" => true,
          "independence_reason" => "different_model_family"
        }
      )
    end
  end

  class ReviewRevision
    attr_reader :calls

    def initialize(candidate)
      @candidate = candidate
      @calls = []
    end

    def call(**arguments)
      @calls << arguments
      Hive::PlanReview::PlannerRevision::Result.new(
        outcome: "success", candidate_bytes: @candidate,
        candidate_digest: Digest::SHA256.hexdigest(@candidate),
        route_receipt: arguments.fetch(:planner_identity), diagnostic: ""
      )
    end
  end

  class UnavailableAdversarialAdapter
    attr_reader :calls

    def initialize
      @calls = []
    end

    def call(request)
      @calls << request
      return Hive::PlanReview::Adapters::Base::Result.new(outcome: "unsupported") if
        request.kind == "adversarial"

      Hive::PlanReview::Adapters::Base::Result.new(
        outcome: "success",
        coverage: request.required_coverage.map do |name|
          { "name" => name, "required" => true, "status" => "completed" }
        end,
        route_receipt: {
          "role" => request.kind, "requested" => request.reviewer,
          "actual" => request.reviewer, "capability_result" => "present",
          "independence_verified" => true,
          "independence_reason" => "different_model_family"
        }
      )
    end
  end

  def setup
    @prev_bin = ENV["HIVE_CLAUDE_BIN"]
    ENV["HIVE_CLAUDE_BIN"] = FAKE_BIN
  end

  def teardown
    ENV["HIVE_CLAUDE_BIN"] = @prev_bin
    %w[HIVE_FAKE_CLAUDE_WRITE_FILE HIVE_FAKE_CLAUDE_WRITE_CONTENT].each { |k| ENV.delete(k) }
  end

  def test_plan_stage_writes_plan_md
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        capture_io do
          Hive::Commands::Init.new(dir).call
          Hive::Commands::New.new(File.basename(dir), "plan stage test").call
        end
        inbox = Dir[File.join(dir, ".hive-state", "stages", "1-inbox", "*")].first
        slug = File.basename(inbox)
        plan_dir = File.join(dir, ".hive-state", "stages", "3-plan", slug)
        FileUtils.mkdir_p(File.dirname(plan_dir))
        FileUtils.mv(inbox, plan_dir)
        File.write(File.join(plan_dir, "brainstorm.md"), "## Requirements\n- x\n<!-- COMPLETE -->\n")

        plan_md = File.join(plan_dir, "plan.md")
        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = plan_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
          ---
          files:
            - lib/demo.rb
            - test/demo_test.rb
          ---
          ## Overview
          test

          ## Test scenarios
          - The focused test passes.

          ## Rollback
          Revert the local change; it is reversible.

          ## Implementation Units
          - U1: foo
          <!-- COMPLETE -->
        MD
        capture_io { Hive::Commands::Run.new(plan_dir).call }
        assert_equal :complete, Hive::Markers.current(plan_md).name
        review = JSON.parse(File.read(File.join(plan_dir, "plan-review", "current.json")))
        assert_equal "skipped", review.fetch("state")
        assert_equal true, review.fetch("execution_allowed")
        events = File.readlines(File.join(plan_dir, "events.jsonl"), chomp: true).map { |line| JSON.parse(line) }
        event_types = events.map { |event| event.fetch("event_type") }
        assert_includes event_types, "round_complete",
                        "plan stage must emit round_complete on COMPLETE markers (symmetry with brainstorm)"
        assert_operator event_types.index("stage_enter"), :<, event_types.index("round_complete")
        assert_operator event_types.index("round_complete"), :<, event_types.index("stage_exit")
        assert_equal "3-plan", events.first.fetch("stage")
      end
    end
  end

  def test_plan_stage_waiting_emits_round_waiting
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        capture_io do
          Hive::Commands::Init.new(dir).call
          Hive::Commands::New.new(File.basename(dir), "plan stage waiting").call
        end
        inbox = Dir[File.join(dir, ".hive-state", "stages", "1-inbox", "*")].first
        slug = File.basename(inbox)
        plan_dir = File.join(dir, ".hive-state", "stages", "3-plan", slug)
        FileUtils.mkdir_p(File.dirname(plan_dir))
        FileUtils.mv(inbox, plan_dir)
        File.write(File.join(plan_dir, "brainstorm.md"), "## Requirements\n- x\n<!-- COMPLETE -->\n")

        plan_md = File.join(plan_dir, "plan.md")
        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = plan_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = low_risk_plan("WAITING")
        capture_io { Hive::Commands::Run.new(plan_dir).call }
        assert_equal :waiting, Hive::Markers.current(plan_md).name
        review = JSON.parse(File.read(File.join(plan_dir, "plan-review", "current.json")))
        assert_equal "skipped", review.fetch("state")
        events = File.readlines(File.join(plan_dir, "events.jsonl"), chomp: true).map { |line| JSON.parse(line) }
        event_types = events.map { |event| event.fetch("event_type") }
        assert_includes event_types, "round_waiting",
                        "plan stage must emit round_waiting on WAITING markers (symmetry with brainstorm)"
      end
    end
  end

  def test_plan_checkpoint_is_seeded_atomically_and_survives_marker_changes
    with_tmp_dir do |dir|
      task = make_plan_task(dir)

      assert Hive::Stages::Plan.ensure_durable_checkpoint!(task)
      checkpoint = File.binread(task.state_file)
      assert_includes checkpoint, "## Requirements Trace"
      assert_includes checkpoint, "## Implementation Units"
      refute_match(/<!-- (?:WAITING|COMPLETE) -->/, checkpoint)

      Hive::Markers.set(task.state_file, :agent_working, pid: 123)
      Hive::Markers.set(task.state_file, :error, reason: "provider_error")
      preserved = Hive::Markers.without_markers(File.binread(task.state_file))
      assert_equal checkpoint.rstrip, preserved.rstrip

      refute Hive::Stages::Plan.ensure_durable_checkpoint!(task)
      assert_equal :error, Hive::Markers.current(task.state_file).name
    end
  end

  def test_plan_checkpoint_never_replaces_existing_plan_or_feedback
    with_tmp_dir do |dir|
      task = make_plan_task(dir)
      existing = "# Existing plan\n\n- user feedback\n<!-- ERROR reason=provider_error -->\n"
      File.binwrite(task.state_file, existing)

      refute Hive::Stages::Plan.ensure_durable_checkpoint!(task)
      assert_equal existing, File.binread(task.state_file)
    end
  end

  def test_public_plan_stage_runs_standard_and_mandatory_revision_and_verification
    {
      "standard" => standard_review_plan,
      "mandatory" => mandatory_review_plan
    }.each do |expected_level, plan|
      with_tmp_global_config do
        with_tmp_git_repo do |dir|
          capture_io do
            Hive::Commands::Init.new(dir).call
            Hive::Commands::New.new(File.basename(dir), "#{expected_level} review hook").call
          end
          inbox = Dir[File.join(dir, ".hive-state", "stages", "1-inbox", "*")].first
          slug = File.basename(inbox)
          plan_dir = File.join(dir, ".hive-state", "stages", "3-plan", slug)
          FileUtils.mkdir_p(File.dirname(plan_dir))
          FileUtils.mv(inbox, plan_dir)
          File.write(File.join(plan_dir, "brainstorm.md"), "## Requirements\n- x\n<!-- COMPLETE -->\n")

          plan_md = File.join(plan_dir, "plan.md")
          ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = plan_md
          ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = plan
          finding = review_finding
          adapter = ReviewAdapter.new(finding)
          candidate = plan.sub("# Plan", "# Plan\n\nAccepted: add the bounded compatibility guard.")
          revision = ReviewRevision.new(candidate)
          route_resolver = method(:review_route)
          replacement = lambda do |task:, cfg:, planner_identity:, **|
            Hive::PlanReview::Orchestrator.new(
              task:, cfg:, planner_identity:, adapter:, planner_revision: revision,
              route_resolver:,
              clock: -> { Time.utc(2026, 8, 12, 12) }
            ).advance!
          end

          with_replaced_singleton_method(
            Hive::PlanReview::Orchestrator, :run!, replacement
          ) do
            capture_io { Hive::Commands::Run.new(plan_dir).call }
          end

          review = JSON.parse(File.read(File.join(plan_dir, "plan-review", "current.json")))
          assert_equal expected_level, review.fetch("effective_level")
          assert_equal "cleared", review.fetch("state")
          assert review.fetch("execution_allowed")
          # The adversarial leg runs only at plan_review.adversarial_min_level
          # (default mandatory).
          expected_legs = expected_level == "mandatory" ? %w[primary adversarial verification] : %w[primary verification]
          assert_equal expected_legs, adapter.calls.map(&:kind)
          assert_equal 1, revision.calls.length
          assert_equal candidate, File.read(plan_md)
        end
      end
    end
  end

  def test_required_review_keeps_an_agent_complete_plan_at_waiting_until_clearance
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        capture_io do
          Hive::Commands::Init.new(dir).call
          Hive::Commands::New.new(File.basename(dir), "required review marker").call
        end
        inbox = Dir[File.join(dir, ".hive-state", "stages", "1-inbox", "*")].first
        slug = File.basename(inbox)
        plan_dir = File.join(dir, ".hive-state", "stages", "3-plan", slug)
        FileUtils.mkdir_p(File.dirname(plan_dir))
        FileUtils.mv(inbox, plan_dir)
        File.write(File.join(plan_dir, "brainstorm.md"), "## Requirements\n- x\n<!-- COMPLETE -->\n")

        plan_md = File.join(plan_dir, "plan.md")
        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = plan_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = mandatory_review_plan
        adapter = UnavailableAdversarialAdapter.new
        route_resolver = method(:review_route)
        replacement = lambda do |task:, cfg:, planner_identity:, **|
          Hive::PlanReview::Orchestrator.new(
            task:, cfg:, planner_identity:, adapter:,
            route_resolver:,
            clock: -> { Time.utc(2026, 8, 12, 12) }
          ).advance!
        end

        with_replaced_singleton_method(
          Hive::PlanReview::Orchestrator, :run!, replacement
        ) do
          capture_io { Hive::Commands::Run.new(plan_dir).call }
        end

        assert_equal :waiting, Hive::Markers.current(plan_md).name
        review = JSON.parse(File.read(File.join(plan_dir, "plan-review", "current.json")))
        assert_equal "mandatory", review.fetch("effective_level")
        assert_equal "reviewing", review.fetch("state")
        refute review.fetch("execution_allowed")
        assert_equal %w[primary adversarial], adapter.calls.map(&:kind)
        events = File.readlines(File.join(plan_dir, "events.jsonl"), chomp: true)
          .map { |line| JSON.parse(line) }
        assert_includes events.map { |event| event.fetch("event_type") }, "round_waiting"
      end
    end
  end

  def test_conflicted_plan_waits_for_identified_feedback_then_carries_its_provenance
    with_tmp_dir do |dir|
      task = make_plan_task(dir)
      prepare_test_task_lease_repository(task.folder)
      original = "# Plan\nKeep the existing reader online.\n<!-- COMPLETE -->\n"
      File.write(task.state_file, original)
      store, decision = seed_decline_conflict(task)
      projection_bytes = File.binread(store.current_path)
      decision_id = decision.decision_id
      receipt_ref = store.current["artifacts"].fetch("decision_#{decision_id}")
      receipt_bytes = store.read_reference(receipt_ref)
      config = Marshal.load(Marshal.dump(Hive::Config::DEFAULTS))
      planner = Hive::Stages::Plan
      with_replaced_singleton_method(planner, :spawn_plan_agent, ->(*) { raise "missing feedback launched planner" }) do
        result = nil
        _, err = capture_io { result = planner.run_with_source!(task, config, dir, observation: nil) }
        assert_equal :waiting, result.fetch(:status)
        assert_includes err, decision_id
        assert_equal Hive::Markers.without_markers(original).strip,
                     Hive::Markers.without_markers(File.read(task.state_file)).strip
        assert_equal projection_bytes, File.binread(store.current_path)
      end

      replacement = "Record sidecar sizes after a nonblocking checkpoint."
      feedback = "# Plan\nKeep the existing reader online.\n- Replace #{decision_id}: #{replacement}\n<!-- WAITING -->\n"
      File.write(task.state_file, feedback)
      revised = low_risk_plan("COMPLETE").sub("stub", replacement)
      captured_prompt = nil
      spawn = lambda do |_task, _cfg, prompt, _profile, **|
        captured_prompt = prompt
        File.write(task.state_file, revised)
        {}
      end
      with_replaced_singleton_method(planner, :spawn_plan_agent, spawn) do
        Hive::TaskMeta.with_observation(task.folder) do |observation|
          planner.run_with_source!(task, config, dir, observation:)
        end
      end
      linked = store.current_validated
      assert_equal decision["review_id"], linked.prior_review_id
      refute_equal decision["review_id"], linked.review_id
      captured = JSON.parse(store.read_reference(linked["artifacts"].fetch("decline_replacement")))
      assert_includes captured_prompt, decision["reason"]
      assert_includes captured_prompt, decision.value.fetch("alternative")
      assert_includes captured_prompt, "Keep the reader online at all times"
      assert_includes captured_prompt, "incompatible"
      assert_includes captured_prompt, replacement
      assert_equal replacement, captured.fetch("replacement")
      assert_equal decision_id, captured.fetch("decision_id")
      assert_equal decision["review_id"], captured.fetch("prior_review_id")
      assert_equal Digest::SHA256.hexdigest(feedback), captured.fetch("feedback_plan_digest")
      assert_equal "plan.md", captured.fetch("source")
      assert_equal receipt_bytes, store.read_reference(receipt_ref)
      assert_empty linked["decisions"]
      assert_includes File.read(task.state_file), replacement
    end
  end

  private

  def seed_decline_conflict(task)
    store = Hive::PlanReview::Store.new(task_folder: task.folder)
    manifest = store.create_review!(
      "schema" => "hive-plan-review", "schema_version" => 1, "kind" => "manifest",
      "task_id" => "42", "task_generation" => "generation", "review_id" => "pr-#{'a' * 64}",
      "prior_review_id" => nil, "plan_digest" => Digest::SHA256.file(task.state_file).hexdigest,
      "policy_fingerprint" => "b" * 64, "computed_level" => "standard", "effective_level" => "standard",
      "created_at" => "2026-08-12T12:00:00Z"
    )
    finding = Hive::PlanReview::Finding.new(review_finding.to_h.except("fingerprint").merge("classification" => "gated_auto"))
    decision = Hive::PlanReview::Decision.new(
      "schema" => "hive-plan-review-decision", "schema_version" => 1, "review_id" => manifest.review_id,
      "task_generation" => manifest.task_generation, "policy_fingerprint" => manifest.policy_fingerprint,
      "target_fingerprint" => finding.fingerprint, "expected_artifact_digest" => "d" * 64,
      "action" => "decline_finding", "value" => { "alternative" => "Close every reader." },
      "reason" => "Bound quiesce time.", "origin" => "cli", "operator" => "alice", "decided_at" => manifest["created_at"]
    )
    reference = store.write_decision!(
      review_id: manifest.review_id, target_fingerprint: finding.fingerprint, decision_id: decision.decision_id, data: decision.to_h
    )
    store.publish_current!(manifest.to_h.merge(
      "kind" => "projection", "version" => 1, "candidate_plan_digest" => nil, "state" => "blocked", "outcome" => "blocked",
      "attempt_ids" => [], "current_attempt_id" => nil, "coverage" => [], "routes" => [],
      "findings" => [ finding.to_h.merge("lifecycle" => "declined", "decision_id" => decision.decision_id) ],
      "decisions" => [ decision.to_h ], "artifacts" => { "decision_#{decision.decision_id}" => reference },
      "blockers" => [ { "owner" => "operator", "reason" => "decline_alternative_conflict", "finding_fingerprint" => finding.fingerprint,
                        "diagnostic" => "Keep the reader online at all times — closing every reader interrupts access." } ],
      "required_action" => "Supply a replacement for #{decision.decision_id} in plan.md.",
      "degradation_reason" => nil, "execution_allowed" => false, "updated_at" => manifest["created_at"]
    ), expected_version: nil)
    [ store, decision ]
  end

  def make_plan_task(dir)
    folder = File.join(
      dir, ".hive-state", "stages", "3-plan", "checkpoint-260821-abcd"
    )
    FileUtils.mkdir_p(folder)
    Hive::Task.new(folder)
  end

  def low_risk_plan(marker)
    <<~MD
      ---
      files:
        - lib/demo.rb
        - test/demo_test.rb
      ---
      ## Overview
      stub
      ## Test scenarios
      - The focused test passes.
      ## Rollback
      Revert the local change; it is reversible.
      <!-- #{marker} -->
    MD
  end

  def standard_review_plan
    <<~MD
      ---
      files:
        - lib/demo.rb
        - test/demo_test.rb
      ---
      # Plan
      ## Test scenarios
      - Run the focused test.
      <!-- COMPLETE -->
    MD
  end

  def mandatory_review_plan
    <<~MD
      ---
      files:
        - config/authentication.rb
        - test/authentication_test.rb
      ---
      # Plan
      ## Test scenarios
      - Verify authentication permissions.
      ## Rollback
      Revert the authentication change before deployment.
      <!-- COMPLETE -->
    MD
  end

  def review_finding
    Hive::PlanReview::Finding.new(
      "source" => "whole_document", "classification" => "safe_auto",
      "risk" => "low", "title" => "Add a bounded compatibility guard",
      "description" => "The plan should name the bounded compatibility guard.",
      "evidence" => {
        "path" => "plan.md", "start_line" => 1, "end_line" => 1,
        "anchor_digest" => Digest::SHA256.hexdigest("plan")
      },
      "lifecycle" => "open", "display_order" => 1
    )
  end

  def review_route(role:, **)
    candidate = {
      "provider" => role == "adversarial" ? "grok" : "codex",
      "model" => role == "adversarial" ? "grok-4.6" : "gpt-5.6-sol",
      "family" => role == "adversarial" ? "grok" : "openai",
      "effort" => "high", "route" => "native_#{role}"
    }
    Hive::PlanReview::RouteResolver::Resolution.new(
      status: "resolved", candidate:,
      receipt: {
        "role" => role, "requested" => candidate, "actual" => candidate,
        "capability_result" => "present", "independence_verified" => true,
        "independence_reason" => "different_model_family"
      }
    )
  end
end
