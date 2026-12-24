require "test_helper"
require "json"
require "json_schemer"
require "hive/cli"
require "hive/commands/approve"
require "hive/commands/init"
require "hive/commands/new"
require "hive/commands/plan_review"
require "hive/commands/stage_action"
require "hive/plan_review/orchestrator"
require "hive/plan_review/transition_guard"
require "hive/task_action"

class PlanReviewLifecycleIntegrationTest < Minitest::Test
  include HiveTestHelper

  FAKE_BIN = File.expand_path("../fixtures/fake-claude", __dir__)

  class FakeAdapter
    attr_reader :calls

    def initialize(outcome)
      @outcome = outcome
      @calls = []
    end

    def call(request)
      @calls << request
      return Hive::PlanReview::Adapters::Base::Result.new(outcome: @outcome) unless
        @outcome == "success"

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

  # The provider fixture reads the immutable input for each round. Its
  # single-line anchors intentionally carry no excerpt.
  class SQLiteReviewer < FakeAdapter
    RECOMMENDATION = "Wait until the WAL sidecar disappears."
    REGRESSION = "Discard uncheckpointed pages."
    attr_accessor :linked_regression

    def initialize
      super("success")
    end

    def call(request)
      result = super
      plan = File.read(request.plan_path)
      case request.kind
      when "primary"
        decline = request.standing_declines.first
        gate = finding_at(plan, RECOMMENDATION, decline ? "Wait for absent sidecars" : "Require WAL-sidecar absence")
        if decline
          relation = { "finding_fingerprint" => decline.fetch("fingerprint") }
          gate["decline_relation"] = relation
          gate["source"] = "linked-reviewer"
          gate["risk"] = "critical"
          if linked_regression
            new_finding = finding_at(plan, REGRESSION, "Data loss before checkpoint")
            new_finding["decline_relation"] = relation.merge("evidence_delta" => REGRESSION)
            return result.with(findings: [ gate, new_finding ])
          end
        end
        result.with(findings: [ gate ])
      when "decision_triage"
        assessments = request.pending_findings.map do |finding|
          { "sources" => [ finding.fetch("fingerprint") ], "classification" => "gated_auto",
            "title" => finding.fetch("title"), "disposition" => finding.fetch("description"),
            "rationale" => "Operator must choose how readers quiesce.",
            "boundary" => { "requirement" => "Bound the wait", "change" => "Wait for all readers",
                            "alternatives" => [ "Require sidecar absence", "Record checkpoint state" ] } }
        end
        result.with(decision_assessments: assessments)
      when "verification"
        evidence = request.verification_findings.map do |row|
          decision = row.fetch("decision")
          note = plan.lines.find { |line| line.include?(decision.fetch("reason")) }.to_s.strip
          alternative = decision.dig("value", "alternative")
          followed = !note.empty? && (!alternative || plan.lines(chomp: true).include?(alternative))
          { "finding_fingerprint" => row.fetch("fingerprint"), "status" => followed ? "verified" : "not_followed",
            "evidence" => followed ? [ note, alternative ].compact.join(" ") : "The decision or required checkpoint step is missing." }
        end
        result.with(residual_evidence: evidence)
      else result
      end
    end

    private

    def finding_at(plan, text, title)
      line = plan.lines(chomp: true).index(text) + 1
      { "source" => "whole_document", "classification" => "gated_auto", "risk" => "high",
        "title" => title, "description" => text, "lifecycle" => "open", "display_order" => line,
        "evidence" => { "path" => "plan.md", "start_line" => line, "end_line" => line,
                        "anchor_digest" => Digest::SHA256.hexdigest(text) } }
    end
  end

  def setup
    @previous_claude = ENV["HIVE_CLAUDE_BIN"]
    @previous_codex = ENV["HIVE_CODEX_BIN"]
    ENV["HIVE_CLAUDE_BIN"] = FAKE_BIN
    ENV["HIVE_CODEX_BIN"] = FAKE_BIN
  end

  def teardown
    ENV["HIVE_CLAUDE_BIN"] = @previous_claude
    ENV["HIVE_CODEX_BIN"] = @previous_codex
  end

  def test_mandatory_block_denies_develop_until_exact_downgrade_receipt_clears_it
    with_plan_task(mandatory_plan) do |dir, task|
      unavailable = FakeAdapter.new("unsupported")
      blocked = orchestrator(task, unavailable).advance!

      # A mandatory review that could launch no reviewer resets and retries
      # rather than caching a verdict — but it still refuses to let execution
      # proceed, which is what this test is really about.
      assert_equal "mandatory", blocked.record.effective_level
      assert_equal "reviewing", blocked.record.state
      refute blocked.record.execution_allowed?

      _out, error, status = with_captured_exit do
        Hive::Commands::StageAction.new("develop", task.slug).call
      end
      assert_equal Hive::ExitCodes::WRONG_STAGE, status
      assert_includes error, "restore reviewer capability"
      assert File.directory?(task.folder), "denied transition must leave the task at plan"

      current = Hive::PlanReview::Store.new(task_folder: task.folder).current_validated
      command = Hive::Commands::PlanReview.new(
        task.folder, "downgrade-level", review_id: current.review_id,
        task_generation: current.task_generation,
        policy_fingerprint: current.policy_fingerprint,
        expected_artifact_digest: Hive::PlanReview::Projection.new(current).observation_digest,
        level: "standard", reason: "Operator accepts bounded review unavailability.",
        project: File.basename(dir), json: true,
        resumer: ->(resolved) { orchestrator(resolved, unavailable).advance! }
      )
      output, = capture_io { command.call }
      receipt = JSON.parse(output)

      assert receipt.fetch("applied")
      assert_equal "degraded_cleared", receipt.fetch("state")
      assert receipt.fetch("execution_allowed")
      projected = Hive::PlanReview::Store.new(task_folder: task.folder).current_validated
      assert_equal "standard", projected.effective_level
      assert_equal "degraded_cleared", projected.state
      assert_equal "review_unavailable", projected["degradation_reason"]
      assert_equal "downgrade_level", projected["decisions"].last.fetch("action")
      assert_equal "cli", projected["decisions"].last.fetch("origin")

      _develop_out, _develop_error, develop_status = with_captured_exit do
        Hive::Commands::StageAction.new("develop", task.slug).call
      end
      execute = File.join(dir, ".hive-state", "stages", "4-execute", task.slug)
      assert File.directory?(execute), "fresh degraded clearance must permit exactly one move"
      assert_includes [
        Hive::ExitCodes::SUCCESS, Hive::ExitCodes::SOFTWARE, Hive::ExitCodes::TASK_IN_ERROR
      ], develop_status
      refute File.directory?(task.folder)
    end
  end

  # hivedev f4 (2026-11-10): the operator edited plan.md in 6-review, moved the
  # task back to 4-execute, and every daemon `hive develop` refused execute
  # entry as a markerless exit that was healed into an endless generic retry.
  def test_plan_edited_after_review_is_refused_at_reentry_with_a_typed_operator_owned_stop
    with_plan_task(skip_plan) do |dir, task|
      assert_equal "skipped", orchestrator(task, FakeAdapter.new("success")).advance!.record.state
      stages = File.join(dir, ".hive-state", "stages")
      review = File.join(stages, "6-review", task.slug)
      FileUtils.mkdir_p(File.dirname(review))
      FileUtils.mv(task.folder, review)
      File.write(File.join(review, "plan.md"), skip_plan.sub("# Plan\n", "# Plan\nOperator decision: keep v1.\n"))

      # The backward approve now refuses up front and names the remedy.
      _out, approve_error, approve_status = with_captured_exit do
        Hive::Commands::Approve.new(task.slug, to: "4-execute", from: "6-review").call
      end
      assert_equal Hive::ExitCodes::WRONG_STAGE, approve_status
      assert_includes approve_error, "canonical plan changed after plan review"
      assert_includes approve_error, "hive approve #{task.slug} --to 3-plan --from 6-review"
      assert File.directory?(review), "a refused re-entry must leave the task in review"

      # A raw move (or a move made before this preflight existed) still reaches
      # execute entry, which now records the refusal instead of exiting markerless.
      execute = File.join(stages, "4-execute", task.slug)
      FileUtils.mkdir_p(File.dirname(execute))
      FileUtils.mv(review, execute)
      _out, develop_error, develop_status = with_captured_exit do
        Hive::Commands::StageAction.new("develop", task.slug, from: "4-execute").call
      end
      assert_equal Hive::ExitCodes::WRONG_STAGE, develop_status
      assert_includes develop_error, "hive approve #{task.slug} --to 3-plan --from 4-execute"
      refute File.exist?(File.join(execute, "worktree.yml")), "the refusal precedes worktree setup"

      executing = Hive::Task.new(execute)
      marker = Hive::Markers.current(executing.state_file)
      assert_equal [ :error, "plan_review_blocked" ], [ marker.name, marker.attrs["reason"] ]
      assert_equal "complete or resolve the plan review", marker.attrs["required_action"]
      assert_equal "canonical plan changed after plan review", marker.attrs["blocker"]
      action = Hive::TaskAction.for(
        executing, marker, config: Hive::Config.load(executing.project_root),
        project_name: File.basename(dir)
      )
      assert_equal [ "error", "Plan review blocks execution" ], [ action.key, action.label ]
      assert_includes action.diagnostic.fetch("detail"), "hive plan-review-run #{task.slug}"

      # The named remedy works: back to plan clears the stop, and the stale
      # review restarts into a fresh resolution for the edited plan.
      capture_io { Hive::Commands::Approve.new(task.slug, to: "3-plan", from: "4-execute").call }
      plan = Hive::Task.new(File.join(stages, "3-plan", task.slug))
      assert_equal :none, Hive::Markers.current(File.join(plan.folder, "task.md")).name
      stale = Hive::PlanReview::Store.new(task_folder: plan.folder).current_validated
      restart = Hive::Commands::PlanReview.new(
        plan.folder, "restart", review_id: stale.review_id,
        task_generation: stale.task_generation, policy_fingerprint: stale.policy_fingerprint,
        expected_artifact_digest: Hive::PlanReview::Projection.new(stale).observation_digest,
        project: File.basename(dir), json: true,
        resumer: ->(resolved) { orchestrator(resolved, FakeAdapter.new("success")).advance! }
      )
      output, = capture_io { restart.call }
      assert JSON.parse(output).fetch("applied")
      current = Hive::PlanReview::Store.new(task_folder: plan.folder).current_validated
      refute_equal stale.review_id, current.review_id
      assert_equal "current", Hive::PlanReview::TransitionGuard.freshness(
        task: plan, projection: Hive::PlanReview::Projection.new(current),
        config: Hive::Config.load(plan.project_root)
      ).fetch("status")
    end
  end

  # todero (2026-11-20): with Muse and Codex out of quota the operator moved
  # the plan-review reviewer routes in project config. Tasks whose reviews had
  # cleared and that were already executing were then refused at execute
  # entry and parked on `plan_review_blocked`. Rerouting reviewers must not
  # reopen a finished verdict; raising what a review must establish still does.
  def test_reviewer_reroute_in_project_config_keeps_an_executing_review_cleared
    with_plan_task(standard_plan) do |dir, task|
      assert_equal "cleared", orchestrator(task, FakeAdapter.new("success")).advance!.record.state
      execute = File.join(dir, ".hive-state", "stages", "4-execute", task.slug)
      FileUtils.mkdir_p(File.dirname(execute))
      FileUtils.mv(task.folder, execute)
      executing = Hive::Task.new(execute)
      assert Hive::PlanReview::TransitionGuard.validate_execute_entry!(task: executing)

      config_path = File.join(dir, ".hive-state", "config.yml")
      config = YAML.safe_load(File.read(config_path)) || {}
      grok = {
        "agent" => "grok", "model" => "grok-4.7", "family" => "grok",
        "effort" => "xhigh", "route" => "native_grok_build"
      }
      config["plan_review"] = (config["plan_review"] || {}).merge(
        "routes" => {
          "primary" => grok, "verification" => grok.dup, # no YAML aliases
          "adversarial" => {
            "agent" => "claude", "model" => "claude-opus-5-5", "family" => "anthropic",
            "effort" => "xhigh", "route" => "native_claude"
          }
        }
      )
      File.write(config_path, config.to_yaml)

      assert Hive::PlanReview::TransitionGuard.validate_execute_entry!(task: executing)
      projection = Hive::PlanReview::Projection.load(task_folder: execute)
      assert_equal "current", Hive::PlanReview::TransitionGuard.freshness(
        task: executing, projection:, config: Hive::Config.load(dir)
      ).fetch("status")

      config["plan_review"]["minimum_level"] = "mandatory"
      File.write(config_path, config.to_yaml)
      error = assert_raises(Hive::PlanReview::TransitionBlocked) do
        Hive::PlanReview::TransitionGuard.validate_execute_entry!(task: executing)
      end
      assert_equal "plan review policy changed after resolution", error.blocked_reason
    end
  end

  def test_external_plan_edit_creates_a_linked_review_and_keeps_prior_artifacts
    with_plan_task(skip_plan) do |_dir, task|
      first = orchestrator(task, FakeAdapter.new("success")).advance!
      assert_equal "skipped", first.record.state

      File.write(File.join(task.folder, "plan.md"), standard_plan)
      adapter = FakeAdapter.new("success")
      second = orchestrator(task, adapter).advance!

      refute_equal first.record.review_id, second.record.review_id
      assert_equal first.record.review_id, second.record.prior_review_id
      assert_equal "cleared", second.record.state
      # Standard-level reviews skip the adversarial leg by default.
      assert_equal %w[primary verification], adapter.calls.map(&:kind)
      review_root = File.join(task.folder, "plan-review", "reviews")
      assert File.file?(File.join(review_root, first.record.review_id, "manifest.json"))
      assert File.file?(File.join(review_root, second.record.review_id, "manifest.json"))
    end
  end

  def test_execute_task_without_review_root_gets_a_legacy_adoption_receipt
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        capture_io do
          Hive::Commands::Init.new(dir).call
          Hive::Commands::New.new(File.basename(dir), "legacy execute adoption").call
        end
        inbox = Dir[File.join(dir, ".hive-state", "stages", "1-inbox", "*")].first
        slug = File.basename(inbox)
        Hive::TaskMeta.rewrite(inbox, plan_review_required: nil)
        execute = File.join(dir, ".hive-state", "stages", "4-execute", slug)
        FileUtils.mkdir_p(File.dirname(execute))
        FileUtils.mv(inbox, execute)
        File.write(File.join(execute, "plan.md"), standard_plan)
        task = Hive::Task.new(execute)

        assert Hive::PlanReview::TransitionGuard.validate_execute_entry!(task:)

        receipt = JSON.parse(File.read(
          File.join(execute, "plan-review", "legacy-execute-adoption.json")
        ))
        assert_equal "hive-plan-review-adoption", receipt.fetch("schema")
        assert_equal "pre_feature_execute_task", receipt.fetch("reason")
        assert_equal "4-execute", receipt.fetch("stage")
      end
    end
  end

  def test_raw_move_cannot_adopt_a_new_task_after_required_review_evidence_is_removed
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        capture_io do
          Hive::Commands::Init.new(dir).call
          Hive::Commands::New.new(File.basename(dir), "required review raw move").call
        end
        inbox = Dir[File.join(dir, ".hive-state", "stages", "1-inbox", "*")].first
        slug = File.basename(inbox)
        execute = File.join(dir, ".hive-state", "stages", "4-execute", slug)
        FileUtils.mkdir_p(File.dirname(execute))
        FileUtils.mv(inbox, execute)
        File.write(File.join(execute, "plan.md"), standard_plan)

        error = assert_raises(Hive::PlanReview::TransitionBlocked) do
          Hive::PlanReview::TransitionGuard.validate_execute_entry!(
            task: Hive::Task.new(execute)
          )
        end
        assert_includes error.message, "required plan review evidence is missing"
        refute File.exist?(File.join(execute, "plan-review", "legacy-execute-adoption.json"))
      end
    end
  end

  def test_terminal_outcome_proof_snapshot_is_complete_and_surface_consistent
    fixture = JSON.parse(File.read(
      File.expand_path("../fixtures/plan_review/terminal_outcomes.json", __dir__)
    ))
    outcomes = fixture.fetch("outcomes").to_h { |entry| [ entry.fetch("name"), entry ] }

    assert_equal %w[blocked cleared degraded_cleared skipped], outcomes.keys.sort
    outcomes.each_value do |entry|
      assert_match(/\Apr-[0-9a-f]{64}\z/, entry.fetch("review_id"))
      assert_match(/\A[0-9a-f]{64}\z/, entry.dig("plan", "digest"))
      assert_match(/\A[0-9a-f]{64}\z/, entry.dig("policy", "fingerprint"))
      assert_equal 1, entry.dig("attempts", "current_artifact_sets")
      assert_equal 0, entry.dig("findings", "duplicate_actions")
      assert_equal 1, entry.fetch("surfaces").values.uniq.length
      assert_equal "denied", entry.dig("transition", "before_resolution")
      %w[provider model family effort route].each do |field|
        assert entry.fetch("planner").key?(field), "missing planner #{field}"
      end
    end

    %w[skipped cleared degraded_cleared].each do |name|
      assert outcomes.fetch(name).fetch("execution_allowed")
      assert_equal "allowed_once", outcomes.dig(name, "transition", "after_resolution")
    end
    refute outcomes.fetch("blocked").fetch("execution_allowed")
    assert_equal "still_denied", outcomes.dig("blocked", "transition", "after_resolution")
    assert_equal "review_unavailable", outcomes.dig("degraded_cleared", "degradation_reason")
  end

  def test_public_sqlite_decline_revises_verifies_and_reloads_with_and_without_an_alternative
    reason = "A long-lived read-only connection could block quiesce indefinitely."
    checkpoint = "Run a TRUNCATE checkpoint and record the resulting WAL and SHM sidecar state."
    previous_step = "Stop new writes, record the snapshot, then resume writes."
    proposal = "## Reviewer proposal\n#{SQLiteReviewer::RECOMMENDATION}"
    original = standard_plan.sub("## Test scenarios", "## Quiesce\n#{previous_step}\n#{proposal}\n## Test scenarios")
    [ checkpoint, nil ].each do |alternative|
      with_plan_task(original) do |_dir, task|
        reviewer = SQLiteReviewer.new
        plan_runner = lambda do |prompt:, workspace:, output_path:, planner_identity:, **|
          serialized = prompt[/content_type="standing_plan_declines_json">\n(.*?)\n<\/user_supplied_/m, 1]
          constraint = JSON.parse(serialized).fetch(0)
          decision = constraint.fetch("decision")
          assert_equal reason, decision.fetch("reason")
          assert_equal original, constraint.dig("baseline", "text")
          assert_equal original, File.read(File.join(workspace, "input-plan.md"))
          assert_includes constraint.fetch("receipt").fetch("path"), decision.fetch("decision_id")
          if alternative
            assert_equal alternative, decision.dig("value", "alternative")
          else
            assert_empty decision.fetch("value")
          end
          chosen_step = decision.dig("value", "alternative") || previous_step
          note = "## Operator decision\nDeclined #{decision.fetch('decision_id')}: #{decision.fetch('reason')}"
          note += "\nAlternative: #{chosen_step}" if decision.dig("value", "alternative")
          candidate = original.sub(previous_step, chosen_step).sub(proposal, note)
          File.write(output_path, candidate)
          { "status" => "success", "actual_route" => planner_identity }
        end
        planner = Hive::PlanReview::PlannerRevision.new(task:, cfg: Hive::Config.load(task.project_root), runner: plan_runner)
        runner = orchestrator(task, reviewer, planner_revision: planner)
        gate = runner.advance!
        assert_equal "awaiting_decision", gate.record.state
        cli = [ "plan-review", task.folder ]
        before = JSON.parse(capture_io { Hive::CLI.start([ *cli, "show", "--json" ]) }.first)
        target = before.fetch("open_findings").fetch(0).fetch("fingerprint")
        args = [ *cli, "decline-finding", "--review-id", before.fetch("review_id"),
                 "--task-generation", before.fetch("task_generation"), "--policy-fingerprint", before.fetch("policy_fingerprint"),
                 "--expected-artifact-digest", before.fetch("observation_digest"), "--target-fingerprint", target,
                 "--reason", reason, "--json" ]
        args.concat([ "--alternative", alternative ]) if alternative
        live_resume = lambda do |**|
          saved = Hive::PlanReview::Projection.load(task_folder: task.folder)
          raise "premature execution clearance" if saved.record.execution_allowed?
          raise "canonical plan changed before revision" unless File.read(task.state_file) == original
          runner.advance!
        end
        output = with_replaced_singleton_method(Hive::PlanReview::Orchestrator, :run!, live_resume) do
          capture_io { Hive::CLI.start(args) }.first
        end
        action = JSON.parse(output)
        assert action.fetch("applied")
        assert_equal "cleared", action.fetch("state")
        assert action.fetch("execution_allowed")
        decision = action.fetch("decision")
        assert_equal "cli", decision.fetch("origin")
        assert_equal "decline_finding", decision.fetch("action")
        assert_equal reason, decision.fetch("reason")
        assert_equal(alternative ? { "alternative" => alternative } : {}, decision.fetch("value"))
        assert_equal target, decision.fetch("target_fingerprint")
        after = JSON.parse(capture_io { Hive::CLI.start([ *cli, "show", "--json" ]) }.first)
        assert_equal [ decision ], after.fetch("decisions")
        assert_empty after.fetch("open_findings")

        current = Hive::PlanReview::Projection.load(task_folder: task.folder)
        review_schema = JSONSchemer.schema(Pathname.new(File.expand_path("../../schemas/hive-plan-review.v1.json", __dir__)))
        assert_empty review_schema.validate(current.record.to_h).map { |error| error.fetch("error") }
        row = current.record["findings"].find { |finding| finding["decision_id"] == decision.fetch("decision_id") }
        assert_equal "declined", row.fetch("lifecycle")
        assert_equal Digest::SHA256.file(task.state_file).hexdigest, row.fetch("verified_candidate_digest")
        assert_equal 1, current.summary.dig("finding_counts", "declined")
        assert_equal 0, current.summary.dig("finding_counts", "approved")
        %w[hive-status.v9 hive-operational-status.v5].each do |name|
          document = JSON.parse(File.read(File.expand_path("../../schemas/#{name}.json", __dir__)))
          schema = JSONSchemer.schema({ "$defs" => document.fetch("$defs"), "$ref" => "#/$defs/PlanReviewSummary" })
          errors = schema.validate(current.summary).map { |error| error.fetch("error") }
          assert_empty errors, "#{name} plan review summary"
        end
        receipt = current.record["artifacts"].fetch("decision_#{decision.fetch('decision_id')}")
        store = Hive::PlanReview::Store.new(task_folder: task.folder)
        assert_equal decision, JSON.parse(store.read_reference(receipt))
        assert_equal current.record.to_h, runner.advance!.record.to_h
        readback = File.read(task.state_file)
        assert_includes readback, "Declined #{decision.fetch('decision_id')}: #{reason}"
        assert_includes readback, "## Quiesce\n#{alternative || previous_step}\n"
        refute_includes readback, SQLiteReviewer::RECOMMENDATION
        if alternative
          assert_includes readback, "Alternative: #{alternative}"
        else
          refute_includes readback, checkpoint
        end
        evidence = reviewer.calls.find { |request| request.kind == "verification" }.verification_findings.first
        assert_equal original, evidence.dig("baseline", "text")
        assert_equal decision, evidence.fetch("decision")

        execute = File.join(task.hive_state_path, "stages", "4-execute", task.slug)
        FileUtils.mkdir_p(File.dirname(execute))
        FileUtils.mv(task.folder, execute)
        assert Hive::PlanReview::TransitionGuard.validate_execute_entry!(task: Hive::Task.new(execute))
      end
    end
  end

  def test_linked_reviews_keep_the_original_decline_baseline_and_admit_only_distinct_evidence
    [ false, true ].each do |regression|
      plan = standard_plan.sub("## Test scenarios", "#{SQLiteReviewer::RECOMMENDATION}\n## Test scenarios")
      with_plan_task(plan) do |_dir, task|
        adapter = SQLiteReviewer.new
        reason = "A long-lived read-only connection can block quiesce indefinitely."
        revision = lambda do |plan_bytes:, standing_declines:, planner_identity:, **|
          choice = standing_declines.fetch(0)
          candidate = plan_bytes.include?(reason) ? plan_bytes : plan_bytes.sub("# Plan", "# Plan\nDeclined: #{reason}")
          assert_equal plan, choice.dig("baseline", "text")
          Hive::PlanReview::PlannerRevision::Result.new(
            outcome: "success", candidate_bytes: candidate, candidate_digest: Digest::SHA256.hexdigest(candidate),
            route_receipt: planner_identity, diagnostic: nil
          )
        end
        runner = orchestrator(task, adapter, planner_revision: revision)
        first = runner.advance!
        target = first.record["findings"].find { |row| row["lifecycle"] == "open" }.fetch("fingerprint")
        decision = Hive::PlanReview::DecisionService.new(task:).apply(
          action: "decline_finding", review_id: first.record.review_id, task_generation: first.record.task_generation,
          policy_fingerprint: first.record.policy_fingerprint, expected_artifact_digest: first.observation_digest,
          target_fingerprint: target, reason:, origin: "cli", operator: "alice", authorized: true
        ).decision
        assert_equal "cleared", runner.advance!.record.state
        linked_plan = File.read(task.state_file).sub("# Plan", "# Plan\nLinked edition.\n#{SQLiteReviewer::REGRESSION}")
        File.write(task.state_file, linked_plan)
        adapter.linked_regression = regression
        linked = runner.advance!.record
        assert_equal first.record.review_id, linked.prior_review_id
        assert_equal regression ? "awaiting_decision" : "cleared", linked.state
        assert_equal [ decision.to_h ], linked["decisions"]
        decline = linked["findings"].find { |row| row["decision_id"] == decision.decision_id }
        assert_equal "declined", decline.fetch("lifecycle")
        primary = adapter.calls.select { |request| request.kind == "primary" }.last
        assert_equal plan, primary.standing_declines.first.dig("baseline", "text")
        assert_equal Digest::SHA256.hexdigest(plan), primary.standing_declines.first.dig("baseline", "sha256")
        open = linked["findings"].select { |row| row["lifecycle"] == "open" }
        assert_equal regression ? 1 : 0, open.length
        if regression
          refute_equal target, open.first.fetch("fingerprint")
          assert_equal target, open.first.dig("decline_relation", "finding_fingerprint")
        end
      end
    end
  end

  private

  def with_plan_task(plan)
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        capture_io do
          Hive::Commands::Init.new(dir).call
          Hive::Commands::New.new(File.basename(dir), "plan review lifecycle").call
        end
        inbox = Dir[File.join(dir, ".hive-state", "stages", "1-inbox", "*")].first
        slug = File.basename(inbox)
        folder = File.join(dir, ".hive-state", "stages", "3-plan", slug)
        FileUtils.mkdir_p(File.dirname(folder))
        FileUtils.mv(inbox, folder)
        File.write(File.join(folder, "plan.md"), plan)
        yield dir, Hive::Task.new(folder)
      end
    end
  end

  def orchestrator(task, adapter, **options)
    Hive::PlanReview::Orchestrator.new(
      task:, cfg: Hive::Config.load(task.project_root),
      planner_identity: planner_identity, adapter:,
      route_resolver: method(:resolve_route), **options,
      clock: -> { Time.utc(2026, 8, 12, 12) }
    )
  end

  def resolve_route(role:, **)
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

  def planner_identity
    {
      "provider" => "claude", "model" => "opus", "family" => "anthropic",
      "effort" => "high", "route" => "native_claude"
    }
  end

  def skip_plan
    <<~MD
      ---
      files:
        - lib/demo.rb
        - test/demo_test.rb
      ---
      # Plan
      ## Test scenarios
      - Run the focused unit test.
      ## Rollback
      Revert this local and reversible change.
      <!-- COMPLETE -->
    MD
  end

  def standard_plan
    <<~MD
      ---
      files:
        - lib/demo.rb
        - test/demo_test.rb
      ---
      # Plan
      ## Test scenarios
      - Run the focused unit test.
      <!-- COMPLETE -->
    MD
  end

  def mandatory_plan
    <<~MD
      ---
      files:
        - config/authentication.rb
        - test/authentication_test.rb
      ---
      # Authentication permissions plan
      ## Test scenarios
      - Verify denied and allowed authentication paths.
      ## Rollback
      Revert the permissions change before deployment.
      <!-- COMPLETE -->
    MD
  end
end
