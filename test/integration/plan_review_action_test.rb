require "test_helper"
require "digest"
require "json"
require "json_schemer"
require "hive/cli"
require "hive/commands/init"
require "hive/commands/new"
require "hive/commands/plan_review"
require "hive/commands/plan_review_show"
require "hive/commands/plan_review_run"
require "hive/commands/approve"
require "hive/plan_review/orchestrator"

class PlanReviewActionIntegrationTest < Minitest::Test
  include HiveTestHelper

  FakeTask = Struct.new(
    :folder, :project_root, :hive_state_path, :slug, :id, :stage_index, :stage_name,
    keyword_init: true
  )

  class LifecycleAdapter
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
          "status" => "verified", "evidence" => "candidate addresses the approved finding"
        }
      end : []
      Hive::PlanReview::Adapters::Base::Result.new(
        outcome: "success", findings:, residual_evidence: evidence,
        decision_assessments: request.kind == "decision_triage" ? request.pending_findings.map { |f|
          { "sources" => [ f.fetch("fingerprint") ], "classification" => f.fetch("classification"),
            "title" => f.fetch("title"), "disposition" => f.fetch("description"),
            "rationale" => "The requirement explicitly leaves this choice to the operator",
            "boundary" => { "requirement" => "Unanswered compatibility choice", "change" => "Change public behavior",
                            "alternatives" => [ "Preserve", "Change" ] } }
        } : [],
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

  class LifecycleRevision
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

  def test_public_command_emits_schema_valid_action_and_idempotent_replay
    with_current_review do |task, store, current|
      arguments = command_arguments(current)
      first = command(task, store, **arguments)
      out, = capture_io { first.call }
      payload = JSON.parse(out)

      assert schema.valid?(payload), schema.validate(payload).to_a.inspect
      assert payload.fetch("applied")
      assert_equal "approved", store.current["findings"].first.fetch("lifecycle")

      replay = command(task, store, **arguments)
      replay_out, = capture_io { replay.call }
      replay_payload = JSON.parse(replay_out)
      assert schema.valid?(replay_payload), schema.validate(replay_payload).to_a.inspect
      refute replay_payload.fetch("applied")
      assert replay_payload.fetch("noop")
      assert_equal 1, store.current["decisions"].length
    end
  end

  def test_stale_observation_emits_typed_error_without_mutation
    with_current_review do |task, store, current|
      cmd = command(
        task, store, **command_arguments(current).merge(
          expected_artifact_digest: "0" * 64
        )
      )
      out, _err, status = with_captured_exit { cmd.call }
      payload = JSON.parse(out)

      assert_equal Hive::ExitCodes::TEMPFAIL, status
      assert schema.valid?(payload), schema.validate(payload).to_a.inspect
      assert_equal "stale_decision", payload.fetch("error_kind")
      assert_empty store.current["decisions"]
    end
  end

  def test_decline_returns_a_redacted_receipt_with_the_same_reload_and_replay
    with_current_review do |task, store, current|
      args = command_arguments(current)
      before = File.binread(store.current_path)
      [ [ { reason: " " }, "invalid_action" ],
        [ { reason: "test", expected_artifact_digest: "0" * 64 }, "stale_decision" ] ].each do |fields, kind|
        out, _, status = with_captured_exit { command(task, store, action: "decline-finding", **args.merge(fields)).call }
        refute_equal 0, status
        assert_equal kind, JSON.parse(out).fetch("error_kind")
        assert schema.valid?(JSON.parse(out))
        assert_equal before, File.binread(store.current_path)
      end

      reason = "Readers could hold quiesce indefinitely."
      secret = "sk-#{'x' * 30}"
      decline = -> { command(task, store, action: "decline-finding", **args, reason:, alternative: "checkpoint #{secret}").call }
      out, = capture_io { decline.call }
      payload = JSON.parse(out)
      assert schema.valid?(payload), schema.validate(payload).to_a.inspect
      decision = payload.fetch("decision")
      assert_equal store.current_validated["decisions"].first, decision
      assert_equal reason, decision.fetch("reason")
      assert_equal "checkpoint [REDACTED:openai_api_key]", decision.dig("value", "alternative")
      refute_includes out, secret
      replay, = capture_io { decline.call }
      assert_equal decision, JSON.parse(replay).fetch("decision")
      assert JSON.parse(replay).fetch("noop")
      show = ->(json) do
        Hive::Commands::PlanReviewShow.new(task.folder, json:, resolver: -> { task },
          freshness: ->(*) { { "status" => "current", "reason" => nil } }).call
      end
      read_back = JSON.parse(capture_io { show.call(true) }.first)
      assert schema("hive-plan-review-show").valid?(read_back), schema("hive-plan-review-show").validate(read_back).to_a.inspect
      assert_equal [ decision ], read_back.fetch("decisions")
      text = capture_io { show.call(false) }.first
      assert_includes text, decision.fetch("decision_id")
      assert_includes text, reason
      assert_includes text, decision.dig("value", "alternative")

      saved = File.binread(store.current_path)
      out, _, status = with_captured_exit { command(task, store, action: "approve-finding", **args).call }
      refute_equal 0, status
      assert_equal "conflicting_decision", JSON.parse(out).fetch("error_kind")
      assert_equal saved, File.binread(store.current_path)
    end
  end

  def test_cli_rejects_an_exact_decision_after_the_canonical_plan_drifts
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        capture_io do
          Hive::Commands::Init.new(dir).call
          Hive::Commands::New.new(File.basename(dir), "stale plan review decision").call
        end
        inbox = Dir[File.join(dir, ".hive-state", "stages", "1-inbox", "*")].first
        slug = File.basename(inbox)
        folder = File.join(dir, ".hive-state", "stages", "3-plan", slug)
        FileUtils.mkdir_p(File.dirname(folder))
        FileUtils.mv(inbox, folder)
        plan_path = File.join(folder, "plan.md")
        File.write(plan_path, lifecycle_plan)
        task = Hive::Task.new(folder)
        initial = Hive::PlanReview::Orchestrator.new(
          task:, cfg: Hive::Config.load(dir), planner_identity: planner_identity,
          adapter: LifecycleAdapter.new(lifecycle_finding),
          planner_revision: LifecycleRevision.new(lifecycle_plan),
          route_resolver: method(:lifecycle_route),
          clock: -> { Time.utc(2026, 8, 12, 12) }
        ).advance!
        assert_equal "awaiting_decision", initial.record.state
        File.open(plan_path, "a") { |file| file << "\nExternal edit.\n" }
        current = initial.record
        command = Hive::Commands::PlanReview.new(
          folder, "approve-finding", **command_arguments(current), json: true,
          resolver: -> { task },
          service_factory: lambda do |resolved|
            Hive::PlanReview::DecisionService.new(
              task: resolved,
              task_locker: ->(&block) { block.call },
              commit_locker: ->(&block) { block.call },
              committer: ->(*) { }
            )
          end
        )

        out, _err, status = with_captured_exit { command.call }
        payload = JSON.parse(out)

        assert_equal Hive::ExitCodes::TEMPFAIL, status
        assert_equal "stale_decision", payload.fetch("error_kind")
        assert_match(/plan review is stale \(canonical plan changed after plan review\); run `hive plan-review #{slug} restart`/,
                     payload.fetch("message"))
        assert_empty Hive::PlanReview::Store.new(task_folder: folder).current["decisions"]
      end
    end
  end

  # hivedev C11: a review made stale under it rejected every action copied
  # from `show`. `restart` is the supported exit: it records the operator's
  # decision on the stale review and starts a linked review for the current
  # task generation.
  def test_restart_supersedes_a_stale_review_with_a_linked_current_review
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        capture_io do
          Hive::Commands::Init.new(dir).call
          Hive::Commands::New.new(File.basename(dir), "restart stale plan review").call
        end
        inbox = Dir[File.join(dir, ".hive-state", "stages", "1-inbox", "*")].first
        folder = File.join(dir, ".hive-state", "stages", "3-plan", File.basename(inbox))
        FileUtils.mkdir_p(File.dirname(folder))
        FileUtils.mv(inbox, folder)
        File.write(File.join(folder, "plan.md"), lifecycle_plan)
        task = Hive::Task.new(folder)
        run_review = lambda do
          Hive::PlanReview::Orchestrator.new(
            task: Hive::Task.new(folder), cfg: Hive::Config.load(dir), planner_identity: planner_identity,
            adapter: LifecycleAdapter.new(lifecycle_finding),
            planner_revision: LifecycleRevision.new(lifecycle_plan),
            route_resolver: method(:lifecycle_route),
            clock: -> { Time.utc(2026, 8, 12, 12) }
          ).advance!
        end
        stale = run_review.call.record
        File.open(task.meta_yml_path, "a") { |file| file << "owner: platform\n" }
        build = lambda do |action, current|
          Hive::Commands::PlanReview.new(
            folder, action, **command_arguments(current), json: true,
            resolver: -> { task },
            service_factory: lambda do |resolved|
              Hive::PlanReview::DecisionService.new(
                task: resolved, task_locker: ->(&block) { block.call },
                commit_locker: ->(&block) { block.call }, committer: ->(*) { }
              )
            end,
            resumer: ->(_task) { run_review.call }
          )
        end

        out, = capture_io { build.call("restart", stale).call }
        payload = JSON.parse(out)

        assert schema.valid?(payload), schema.validate(payload).to_a.inspect
        assert_equal "restart", payload.fetch("action")
        assert_equal stale.review_id, payload.fetch("review_id")
        current = Hive::PlanReview::Store.new(task_folder: folder).current
        assert_equal payload.fetch("current_review_id"), current.review_id
        assert_equal stale.review_id, current.prior_review_id
        assert Hive::PlanReview::Identity.task_generation_current?(task, current.task_generation)

        error, = with_captured_exit { build.call("restart", current).call }
        assert_match(/restart applies only to a stale plan review; this review is current; use retry/,
                     JSON.parse(error).fetch("message"))
      end
    end
  end

  def test_public_command_resumes_revision_verification_and_candidate_promotion
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        capture_io do
          Hive::Commands::Init.new(dir).call
          Hive::Commands::New.new(File.basename(dir), "public plan review decision").call
        end
        inbox = Dir[File.join(dir, ".hive-state", "stages", "1-inbox", "*")].first
        slug = File.basename(inbox)
        folder = File.join(dir, ".hive-state", "stages", "3-plan", slug)
        FileUtils.mkdir_p(File.dirname(folder))
        FileUtils.mv(inbox, folder)
        original = lifecycle_plan
        candidate = original.sub("# Plan", "# Plan\n\nApproved: preserve the compatibility contract.")
        File.write(File.join(folder, "plan.md"), original)
        task = Hive::Task.new(folder)
        finding = lifecycle_finding
        adapter = LifecycleAdapter.new(finding)
        revision = LifecycleRevision.new(candidate)
        route_resolver = method(:lifecycle_route)
        options = {
          adapter:, planner_revision: revision, route_resolver:,
          clock: -> { Time.utc(2026, 8, 12, 12) }
        }
        initial = Hive::PlanReview::Orchestrator.new(
          task:, cfg: Hive::Config.load(dir), planner_identity: planner_identity,
          **options
        ).advance!
        assert_equal "awaiting_decision", initial.record.state

        replacement = lambda do |task:, cfg:, planner_identity:, **|
          Hive::PlanReview::Orchestrator.new(
            task:, cfg:, planner_identity:, **options
          ).advance!
        end
        current = initial.record
        arguments = {
          review_id: current.review_id, task_generation: current.task_generation,
          policy_fingerprint: current.policy_fingerprint,
          expected_artifact_digest: initial.observation_digest,
          target_fingerprint: current["findings"].find { |f| f["lifecycle"] == "open" }.fetch("fingerprint"),
          json: true
        }
        output = nil
        with_replaced_singleton_method(
          Hive::PlanReview::Orchestrator, :run!, replacement
        ) do
          output, = capture_io do
            Hive::Commands::PlanReview.new(folder, "approve-finding", **arguments).call
          end
        end

        payload = JSON.parse(output)
        assert schema.valid?(payload), schema.validate(payload).to_a.inspect
        assert_equal "cleared", payload.fetch("state")
        assert payload.fetch("execution_allowed")
        assert_equal 1, revision.calls.length
        assert_equal 1, adapter.calls.count { |request| request.kind == "verification" }
        assert_equal candidate, File.read(File.join(folder, "plan.md"))
        assert_equal "verified", Hive::PlanReview::Store.new(
          task_folder: folder
        ).current["findings"].last.fetch("lifecycle")
      end
    end
  end

  def test_conflicting_decline_keeps_automation_forward_approval_and_reviewer_recovery_parked
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        capture_io do
          Hive::Commands::Init.new(dir).call
          Hive::Commands::New.new(File.basename(dir), "decline sidecar requirement").call
        end
        inbox = Dir[File.join(dir, ".hive-state", "stages", "1-inbox", "*")].first
        folder = File.join(dir, ".hive-state", "stages", "3-plan", File.basename(inbox))
        FileUtils.mkdir_p(File.dirname(folder))
        FileUtils.mv(inbox, folder)
        task = Hive::Task.new(folder)
        requirement = "Existing read-only clients must remain connected."
        original = lifecycle_plan.sub("# Plan", "# Plan\n#{requirement}")
        File.write(task.state_file, original)
        adapter = LifecycleAdapter.new(lifecycle_finding)
        planner_calls = []
        revision = lambda do |findings:, planner_identity:, **|
          id = findings.first.fetch("fingerprint")
          planner_calls << id
          Hive::PlanReview::PlannerRevision::Result.new(
            outcome: "decline_alternative_conflict", candidate_bytes: nil, candidate_digest: nil,
            route_receipt: planner_identity, diagnostic: "", conflict: {
              "finding_fingerprint" => id, "requirement" => requirement,
              "explanation" => "Disconnecting every reader violates this requirement."
            }
          )
        end
        route_resolver = method(:lifecycle_route)
        orchestrate = lambda do |task:, cfg:, planner_identity:, **|
          Hive::PlanReview::Orchestrator.new(task:, cfg:, planner_identity:, adapter:,
            planner_revision: revision, route_resolver:).advance!
        end
        current = orchestrate.call(task:, cfg: Hive::Config.load(dir), planner_identity: planner_identity).record
        with_replaced_singleton_method(Hive::PlanReview::Orchestrator, :run!, orchestrate) do
          flags = command_arguments(current).flat_map { |key, value| [ "--#{key.to_s.tr('_', '-')}", value ] }
          out, = capture_io do
            Hive::CLI.start([ "plan-review", folder, "decline-finding", *flags, "--reason", "Keep the database online",
              "--alternative", "Disconnect all readers", "--json" ])
          end
          payload = JSON.parse(out)
          assert schema.valid?(payload), schema.validate(payload).to_a.inspect
          decision = Hive::PlanReview::Decision.new(payload.fetch("decision"))
          assert_equal "blocked", payload.fetch("state")
          assert_equal "Disconnect all readers", decision.value.fetch("alternative")
          show = capture_io { Hive::CLI.start([ "plan-review", folder, "show" ]) }.first
          assert_includes show, requirement
          assert_includes show, "Disconnecting every reader violates this requirement."
          assert_includes show, "Replace #{decision.decision_id}"
          run = -> { capture_io { Hive::Commands::PlanReviewRun.new(folder).call } }
          run.call
          store = Hive::PlanReview::Store.new(task_folder: folder)
          blocked = store.current_validated
          assert_equal "blocked", blocked.state
          assert_match requirement, blocked.decline_conflict.fetch("diagnostic")
          assert_includes blocked.required_action, decision.decision_id
          assert_equal [ decision.target_fingerprint ], planner_calls
          detail = JSON.parse(capture_io { Hive::CLI.start([ "plan-review", folder, "show", "--json" ]) }.first)
          assert_equal "stale", detail.dig("freshness", "status")
          assert_nil detail.fetch("next_action")
          assert_equal blocked.required_action, detail.fetch("required_action")
          before = File.binread(store.current_path)
          2.times do
            run.call
            assert_equal before, File.binread(store.current_path)
          end
          out, _, status = with_captured_exit { Hive::Commands::Approve.new(folder, force: true, json: true).call }
          refute_equal 0, status
          assert_equal "plan_review_blocked", JSON.parse(out).fetch("error_kind")
          assert_equal before, File.binread(store.current_path)

          args = {
            review_id: blocked.review_id, task_generation: blocked.task_generation,
            policy_fingerprint: blocked.policy_fingerprint,
            expected_artifact_digest: Hive::PlanReview::Projection.new(blocked).observation_digest
          }
          out, _, status = with_captured_exit { Hive::Commands::PlanReview.new(folder, "request-review", **args, json: true).call }
          assert_equal Hive::ExitCodes::USAGE, status
          assert_equal blocked.required_action, JSON.parse(out).fetch("message")
          assert_equal before, File.binread(store.current_path)
          assert_equal [ decision.target_fingerprint ], planner_calls
          assert_empty adapter.calls.select { |request| request.kind == "verification" }
          assert_equal original.sub("<!-- COMPLETE -->", "<!-- WAITING -->"), File.read(task.state_file)
        end
      end
    end
  end

  private

  def command(task, store, action: "approve-finding", **arguments)
    Hive::Commands::PlanReview.new(
      task.folder, action, **arguments, json: true,
      resolver: -> { task },
      service_factory: lambda do |resolved|
        Hive::PlanReview::DecisionService.new(
          task: resolved, clock: -> { Time.utc(2026, 8, 12, 12) },
          task_locker: ->(&block) { block.call },
          commit_locker: ->(&block) { block.call }, committer: ->(*) { },
          freshness_checker: ->(_current) { }
        )
      end,
      resumer: ->(_resolved) { Hive::PlanReview::Projection.new(store.current) }
    )
  end

  def command_arguments(current)
    {
      review_id: current.review_id, task_generation: current.task_generation,
      policy_fingerprint: current.policy_fingerprint,
      expected_artifact_digest: Hive::PlanReview::Projection.new(current).observation_digest,
      target_fingerprint: current["findings"].find { |f| f["lifecycle"] == "open" }.fetch("fingerprint")
    }
  end

  def with_current_review
    Dir.mktmpdir("hive-plan-review-command") do |root|
      folder = File.join(root, "task")
      FileUtils.mkdir_p(folder)
      task = FakeTask.new(
        folder:, project_root: root, hive_state_path: File.join(root, ".hive-state"),
        slug: "demo-task", id: "task-1", stage_index: 3, stage_name: "plan"
      )
      store = Hive::PlanReview::Store.new(task_folder: folder)
      manifest = Hive::PlanReview::Record.new(
        "schema" => "hive-plan-review", "schema_version" => 1, "kind" => "manifest",
        "review_id" => "pr-#{'a' * 64}", "prior_review_id" => nil,
        "task_id" => "task-1", "task_generation" => "generation-1",
        "plan_digest" => "b" * 64, "policy_fingerprint" => "c" * 64,
        "computed_level" => "standard", "effective_level" => "standard",
        "created_at" => "2026-08-12T12:00:00Z"
      )
      store.create_review!(manifest)
      finding = Hive::PlanReview::Finding.new(
        "source" => "whole_document", "classification" => "gated_auto",
        "risk" => "medium", "title" => "Confirm compatibility",
        "description" => "The response contract needs approval.",
        "evidence" => {
          "path" => "plan.md", "start_line" => 3, "end_line" => 4,
          "anchor_digest" => "d" * 64
        },
        "lifecycle" => "open", "display_order" => 1
      )
      projection = Hive::PlanReview::Record.new(
        manifest.to_h.merge(
          "kind" => "projection", "version" => 1, "candidate_plan_digest" => nil,
          "state" => "awaiting_decision", "outcome" => nil,
          "attempt_ids" => [], "current_attempt_id" => nil, "coverage" => [],
          "findings" => [ finding.to_h ], "decisions" => [], "routes" => [],
          "artifacts" => {}, "blockers" => [], "required_action" => "approve finding",
          "degradation_reason" => nil, "execution_allowed" => false,
          "updated_at" => "2026-08-12T12:00:00Z"
        )
      )
      store.publish_current!(projection, expected_version: nil)
      yield task, store, store.current
    end
  end

  def schema(name = "hive-plan-review-action")
    @schemas ||= {}
    @schemas[name] ||= begin
      review = JSON.parse(File.read(Hive::Schemas.schema_path("hive-plan-review")))
      documents = { review.fetch("$id") => review }
      JSONSchemer.schema(JSON.parse(File.read(Hive::Schemas.schema_path(name))),
        ref_resolver: ->(uri) { documents.fetch(uri.to_s) })
    end
  end

  def lifecycle_plan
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

  def lifecycle_finding
    Hive::PlanReview::Finding.new(
      "source" => "whole_document", "classification" => "gated_auto",
      "risk" => "medium", "title" => "Preserve compatibility",
      "description" => "The plan needs an explicit compatibility disposition.",
      "evidence" => {
        "path" => "plan.md", "start_line" => 1, "end_line" => 1,
        "anchor_digest" => Digest::SHA256.hexdigest("plan")
      },
      "lifecycle" => "open", "display_order" => 1
    )
  end

  def lifecycle_route(role:, **)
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
end
