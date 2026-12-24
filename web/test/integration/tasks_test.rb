require "test_helper"
require "open3"
require "tmpdir"
require "hive/commands/task"
require_relative "../../../test/support/workflow_helpers"
require_relative "../support/outcome_evidence_helper"

class TasksTest < ActionDispatch::IntegrationTest
  include HiveWorkflowTestHelper
  include OutcomeEvidenceHelper

  setup do
    @project = create_hive_project!
    @slug = create_task!(@project, "actions probe")
    refresh_status_feed!
    sign_in!
  end

  test "review publication recovery retains usable commands and escapes hostile paths" do
    FileUtils.mv(stage_dir(@project, "1-inbox").join(@slug), stage_dir(@project, "6-review").join(@slug))
    path = stage_dir(@project, "6-review").join(@slug, "task.md")
    path.write("# Review\n")
    Hive::Markers.set(path, :review_stale, reason: "final_fix_unverified", pass: 3, accepted: 1, escalations: 0,
      **Hive::ReviewPublicationRecovery.encode("publication" => "published", "verification" => "pending",
        "worktree" => "/owned/a b<script>alert(1)</script>", "branch" => "fix", "is_draft" => true,
        "pr_state" => "OPEN", "ready_command" => "gh pr ready 42", "local_head" => "a" * 40))
    refresh_status_feed!
    get task_path(@project, @slug)
    assert_response :success
    assert_includes response.body, "Review publication and verification"
    assert_includes response.body, "/owned/a b&lt;script&gt;"
    assert_includes response.body, "Commit fixes locally"
    assert_includes response.body, "gh pr ready 42"
    assert_includes response.body, "successful current secret scan"
    assert_includes response.body, "normal finalize"
    assert_select "dd script", 0
  end

  test "status grid lists the task" do
    get "/grid"
    assert_response :success
    assert_match @slug, response.body
    assert_select "#status-grid", 1
  end

  test "task HTML does not build hidden provenance or timeline panels" do
    audit_reads = 0
    audit_reader = lambda do |**|
      audit_reads += 1
      Hive::TaskWorkspace.unavailable_panel("provenance")
    end

    with_replaced_instance_method(Hive::TaskWorkspace::Provenance, :call, audit_reader) do
      with_replaced_instance_method(Hive::TaskWorkspace::Timeline, :call, audit_reader) do
        get "/tasks/#{@project}/#{@slug}"

        assert_response :success
        assert_select "#task-state", 1
        assert_match "actions probe", response.body
      end
    end

    assert_equal 0, audit_reads, "ordinary task navigation must not read hidden audit panels"
  end

  test "closure blocker renders full retained commit details" do
    sha = "a" * 40
    entry = { "code" => "unique_worktree_changes", "message" => "PR already merged; unique commits retained", "owner" => "operator",
      "details" => { "worktree" => "/owned/path with spaces", "branch" => "task", "reference_head" => "b" * 40,
        "publication" => "unpublished", "local_fix_shas" => [ sha ], "candidate_shas" => [],
        "classification" => "ahead", "delivery" => "content_absent_from_default", "guidance" => "Deliver through a new change." } }
    preview = Hive::TaskClosure::Preview.new(input: { "reason" => "already_delivered", "evidence" => [] }, task: {},
      task_repository: nil, evidence: [], successor: nil, authority: "remote_merge", evidence_digest: "c" * 64,
      preview_digest: "d" * 64, errors: [], blockers: [ entry ])
    with_replaced_singleton_method(Hive::TaskClosure, :preview, ->(**) { preview }) do
      post "/tasks/#{@project}/#{@slug}/closure", params: { reason: "already_delivered", evidence: [] }
    end
    assert_response :unprocessable_entity
    assert_includes response.body, sha
    assert_includes response.body, "/owned/path with spaces"
    assert_includes response.body, "new change"
  end

  test "closure entry requires authentication" do
    post "/logout"

    get "/tasks/#{@project}/#{@slug}/closure"

    assert_redirected_to "/login"
  end

  test "closure preview normalizes evidence and renders exact verified facts" do
    input = {
      "reason" => "already_delivered",
      "evidence" => [ "acme/app#42", "b" * 40 ],
      "successor" => nil,
      "attestation" => nil
    }
    preview = Hive::TaskClosure::Preview.new(
      input: input,
      task: { "project" => @project, "slug" => @slug },
      task_repository: {
        "identity" => "github.com/acme/app",
        "host" => "github.com",
        "repository" => "acme/app",
        "default_branch" => "main"
      },
      evidence: [
        {
          "kind" => "pull_request",
          "repository" => "acme/app",
          "number" => 42,
          "oid" => "a" * 40,
          "url" => "https://github.com/acme/app/pull/42"
        }
      ],
      successor: nil,
      authority: "remote_merge",
      evidence_digest: "e" * 64,
      preview_digest: "d" * 64,
      errors: [],
      blockers: []
    )
    calls = []

    with_replaced_singleton_method(
      Hive::TaskClosure, :preview, lambda { |**kwargs|
        calls << kwargs
        preview
      }
    ) do
      post "/tasks/#{@project}/#{@slug}/closure", params: {
        reason: "already_delivered",
        evidence: [ "acme/app#42\n#{'b' * 40}\n" ]
      }
    end

    assert_response :success
    assert_select ".closure-preview", 1
    assert_select "form input[name=preview_digest][value=?]", "d" * 64
    assert_select "a[href='https://github.com/acme/app/pull/42']", text: /42/
    assert_equal input, calls.first.fetch(:input)
  end

  test "cancellation previews without delivery evidence and offers confirmation" do
    get "/tasks/#{@project}/#{@slug}/closure"
    assert_response :success
    assert_select "option[value=cancelled]", text: "Cancelled"
    assert_select "textarea[required]", 0

    post "/tasks/#{@project}/#{@slug}/closure", params: {
      reason: "cancelled", attestation: "No longer wanted", evidence: [ "" ]
    }
    assert_response :success
    assert_select ".closure-preview", text: /cancelled/
    assert_select "form input[name=preview_digest]", 1
    assert_select "form input[name=reason][value=cancelled]", 1
    assert_select ".closure-evidence li", 0
  end

  test "supersession by a successor task previews without delivery evidence" do
    input = {
      "reason" => "superseded",
      "evidence" => [],
      "successor" => "#{@project}:rails-port",
      "attestation" => "The Rails port replaces this task"
    }
    preview = Hive::TaskClosure::Preview.new(
      input: input, task: { "project" => @project, "slug" => @slug },
      task_repository: { "path" => "/checkout/app" }, evidence: [],
      successor: { "project" => @project, "slug" => "rails-port", "id" => 7, "stage" => "4-execute" },
      authority: "operator_attestation", evidence_digest: "e" * 64,
      preview_digest: "d" * 64, errors: [], blockers: []
    )

    with_replaced_singleton_method(Hive::TaskClosure, :preview, ->(**) { preview }) do
      post "/tasks/#{@project}/#{@slug}/closure", params: input.merge("evidence" => [ "" ])
    end

    assert_response :success
    assert_select ".closure-preview dd", text: "#{@project}:rails-port (4-execute)"
    assert_select ".closure-evidence li", 0
    assert_select "form input[name=successor][value=?]", "#{@project}:rails-port"
    assert_select "form input[name=preview_digest][value=?]", "d" * 64
  end

  test "closure confirmation uses the authenticated web operator" do
    calls = []
    confirmer = lambda do |**kwargs|
      calls << kwargs
      { "reason" => "already_delivered", "receipt_digest" => "e" * 64 }
    end

    with_replaced_singleton_method(Hive::TaskClosure, :confirm!, confirmer) do
      post "/tasks/#{@project}/#{@slug}/closure", params: {
        reason: "already_delivered",
        evidence: [ "acme/app#42" ],
        preview_digest: "d" * 64
      }
    end

    assert_redirected_to "/tasks/#{@project}/#{@slug}"
    assert_equal true, calls.first.fetch(:authorized)
    assert_equal "web", calls.first.fetch(:channel)
    assert_equal "alice", calls.first.fetch(:operator)
    assert_equal "d" * 64, calls.first.fetch(:preview_digest)
  end

  test "closure confirmation is CSRF protected" do
    previous = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true

    post "/tasks/#{@project}/#{@slug}/closure", params: {
      reason: "already_delivered",
      evidence: [ "acme/app#42" ],
      preview_digest: "d" * 64
    }

    assert_response :unprocessable_entity
  ensure
    ActionController::Base.allow_forgery_protection = previous
  end

  test "task detail renders canonical closure evidence" do
    receipt = {
      "schema" => Hive::TaskClosure::SCHEMA,
      "schema_version" => 1,
      "reason" => "already_delivered",
      "authority" => "remote_merge",
      "receipt_digest" => "d" * 64,
      "evidence" => [
        {
          "repository" => "acme/app",
          "number" => 42,
          "oid" => "a" * 40,
          "url" => "https://github.com/acme/app/pull/42"
        }
      ]
    }

    with_replaced_singleton_method(Hive::TaskClosure, :projection, ->(*, **) { receipt }) do
      get "/tasks/#{@project}/#{@slug}"
    end

    assert_response :success
    assert_select ".task-closure", text: /already delivered/
    assert_select ".task-closure a[href='https://github.com/acme/app/pull/42']",
                  text: /42/
    assert_select ".task-closure code", count: 0
  end

  test "task detail names the successor of a superseded closure" do
    receipt = {
      "schema" => Hive::TaskClosure::SCHEMA,
      "schema_version" => 1,
      "reason" => "superseded",
      "authority" => "operator_attestation",
      "receipt_digest" => "d" * 64,
      "evidence" => [],
      "successor" => { "project" => @project, "slug" => "rails-port", "id" => 7, "stage" => "4-execute" }
    }

    with_replaced_singleton_method(Hive::TaskClosure, :projection, ->(*, **) { receipt }) do
      get "/tasks/#{@project}/#{@slug}"
    end

    assert_response :success
    assert_select ".task-closure", text: /Superseded by #{@project}:rails-port\./
    assert_select ".task-closure li", 0
  end

  test "an archive link resolves a task omitted from the ordinary snapshot" do
    folder = stage_dir(@project, "9-done").join(@slug)
    FileUtils.mv(stage_dir(@project, "1-inbox").join(@slug), folder)
    Hive::TaskMeta.rewrite(
      folder.to_s,
      completed_at: Time.now.utc - (10 * 86_400)
    )
    media_fixture!(folder)
    ordinary = {
      "projects" => [
        { "name" => @project, "tasks" => [], "hidden_archived_task_count" => 1 }
      ]
    }
    ordinary_snapshot = lambda do
      StatusBroadcaster::PageSnapshot.new(payload: ordinary, version: "ordinary-version")
    end
    fleet_archive_snapshot = -> { raise "archive task route attempted a fleet scan" }

    with_replaced_singleton_method(StatusBroadcaster, :current_page_snapshot, ordinary_snapshot) do
      with_replaced_singleton_method(
        StatusBroadcaster, :archive_snapshot, fleet_archive_snapshot
      ) do
        get task_path(@project, @slug)
        assert_response :not_found

        get task_path(@project, @slug, source: "archive")
        assert_response :success
        assert_select "#status-stream-owner[data-status-version='ordinary-version']"
        assert_select ".task-header", text: /#{Regexp.escape(@slug.sub(/-\d{6}-\h{4}\z/, "").tr("-", " "))}/i
        assert_select "img[src*='source=archive']", minimum: 1
        assert_select "form[action*='source=archive']", minimum: 1
        assert_select "form[action*='source=archive'] button:not([disabled])", count: 0,
                      message: "archived task mutation controls must fail closed"
        assert_select(
          "turbo-frame[id^='task-log-'][data-controller='poll']",
          { count: 0 },
          "an archived task log is immutable and must not trigger status work every 3 seconds"
        )

        get task_log_path(@project, @slug)
        assert_response :not_found
        get task_log_path(@project, @slug, source: "archive")
        assert_response :success

        get task_media_path(@project, @slug, "01-home.png")
        assert_response :not_found
        get task_media_path(@project, @slug, "01-home.png", source: "archive")
        assert_response :success

        get task_diff_path(@project, @slug, source: "archive")
        assert_response :conflict
        assert_match(/worktree unavailable/i, response.body)
      end
    end
  end

  test "every archived task mutation endpoint is read-only" do
    folder = stage_dir(@project, "9-done").join(@slug)
    FileUtils.mv(stage_dir(@project, "1-inbox").join(@slug), folder)
    Hive::TaskMeta.rewrite(folder.to_s, completed_at: Time.now.utc - (10 * 86_400))

    mutation_requests = {
      "approval" => [ task_approve_path(@project, @slug, source: "archive"),
                      { from: "9-done", force: "1" } ],
      "rejection" => [ task_reject_path(@project, @slug, source: "archive"),
                       { from: "9-done" } ],
      "drop" => [ task_drop_path(@project, @slug, source: "archive"),
                  { from: "9-done" } ],
      "run" => [ task_run_path(@project, @slug, source: "archive"),
                 { action_name: "run", stage: "9-done" } ],
      "recovery" => [ task_recover_path(@project, @slug, source: "archive"), {} ],
      "closure" => [ task_closure_path(@project, @slug, source: "archive"),
                     { reason: "already_delivered" } ],
      "intervention" => [ task_intervene_path(@project, @slug, source: "archive"),
                          { message: "No mutation", binding: "slot" } ],
      "answers" => [ task_answers_path(@project, @slug, source: "archive"),
                     { answers: { "slot" => "No mutation" } } ],
      "publication" => [ task_publication_path(@project, @slug, source: "archive"), {} ]
    }

    mutation_requests.each do |name, (path, params)|
      post path, params: params
      assert_response :unprocessable_entity, "#{name} must reject archived tasks"
      assert_match(/archived tasks are read-only/i, response.body, name)
      assert folder.directory?, "#{name} must leave the archived task intact"
    end
  end

  test "task state keeps implementation lifecycle evidence out of normal HTML without mutating state" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    projection_files = %w[task-journal.jsonl task-projection.json task-projection.checkpoint.json]
    before = projection_files.to_h do |name|
      path = folder.join(name)
      [ name, path.file? ? path.binread : nil ]
    end

    get "/tasks/#{@project}/#{@slug}"

    assert_response :success
    assert_select "details.implementation-identity", 0
    assert_equal before, projection_files.to_h { |name|
      path = folder.join(name)
      [ name, path.file? ? path.binread : nil ]
    }
  end

  test "an unpassable stage offers Force approve, never a doomed Approve" do
    get "/tasks/#{@project}/#{@slug}"
    assert_response :success
    assert_match "idea.md", response.body
    assert_select ".advanced form[action=?] button", "/tasks/#{@project}/#{@slug}/approve",
                  text: "Force approve", count: 1
    assert_select ".task-actions > form[action=?]", "/tasks/#{@project}/#{@slug}/approve",
                  count: 0
  end

  test "task detail renders one plan review projection with exact decision forms" do
    move_task_to_plan!
    details = plan_review_details_fixture

    with_replaced_instance_method(Task, :plan_review_details, -> { details }) do
      get "/tasks/#{@project}/#{@slug}"
    end

    assert_response :success
    assert_select "section.plan-review[data-review-id=?]", "pr-#{'a' * 64}", count: 1
    assert_select ".plan-review", text: /mandatory.*awaiting decision/m
    assert_select ".plan-review", text: /2 complete.*1 failed/m
    assert_select ".plan-review", text: /grok-build|grok-4\.6/, count: 0
    assert_select "details[data-workspace-disclosure-key='review-details']:not([open]) .plan-review-summary"
    assert_select "details[data-workspace-disclosure-key='review-routes']", count: 0
    assert_select "details[data-workspace-disclosure-key='review-audit']:not([open]) .plan-review-artifact"
    assert_select ".plan-review-findings > li", 2
    assert_select "form[action=?] input[name=expected_artifact_digest][value=?]",
                  "/tasks/#{@project}/#{@slug}/plan-review", "e" * 64, minimum: 4
    assert_select "form[action=?] input[name=review_id][value=?]",
                  "/tasks/#{@project}/#{@slug}/plan-review", "pr-#{'a' * 64}", minimum: 4
    assert_select "input[name=review_action][value=approve_finding]", 1
    assert_select "input[name=review_action][value=decline_finding]", 1
    assert_select "input[name=review_action][value=answer_finding]", 1
    assert_select "input[name=review_action][value=waive_coverage]", 1
    assert_select "input[name=review_action][value=downgrade_level]", 1
    assert_select ".plan-review-artifact", text: /current critique/
    assert_select ".advanced form[action=?] button",
                  "/tasks/#{@project}/#{@slug}/approve", text: "Force approve", count: 0
  end

  test "a guarded web decline persists its reason and alternative and rejects stale or competing posts" do
    move_task_to_plan!
    store = seed_gated_review!
    task_url = task_path(@project, @slug)
    path = task_plan_review_action_path(@project, @slug)
    get task_url
    form = css_select("form:has(input[value=decline_finding])").first
    assert form, "an open gated finding offers a decline"
    assert_select ".plan-review-required-action", text: /approve or decline gated plan finding/
    assert_select form, "textarea[name=reason][required]"
    assert_select form, "textarea[name=alternative]:not([required])"
    fields = form.css("input[type=hidden][name]").to_h { |node| [ node["name"], node["value"] ] }.except("authenticity_token")
    assert_equal %w[expected_artifact_digest policy_fingerprint review_action review_id target_fingerprint task_generation],
                 fields.keys.sort
    before = File.binread(store.current_path)
    post path, params: fields.merge(reason: " ")
    assert_response :unprocessable_entity
    assert_match(/nonblank text reason/, response.body)
    assert_equal before, File.binread(store.current_path)

    reason = "A long-lived <reader> can block quiesce indefinitely."
    alternative = "Run a TRUNCATE checkpoint & record the sidecar state."
    post path, params: fields.merge(reason:, alternative:, expected_artifact_digest: "0" * 64)
    assert_redirected_to task_url
    assert_match(/review changed/i, flash[:alert])
    assert_equal before, File.binread(store.current_path)

    with_replaced_singleton_method(Hive::PlanReview::Automation, :run!, ->(task:) {
      Hive::PlanReview::Projection.load(task_folder: task.folder)
    }) do
      post path, params: fields.merge(reason:, alternative:)
    end
    assert_redirected_to task_url
    follow_redirect!
    assert_response :success
    current = store.current_validated
    assert_equal "declined", current["findings"].first["lifecycle"]
    decision = current["decisions"].sole
    assert_equal "web", decision["origin"]
    assert_equal "alice", decision["operator"]
    assert_equal reason, decision["reason"]
    assert_equal alternative, decision.dig("value", "alternative")
    assert_select ".plan-review-findings li", text: /declined/
    assert_select ".plan-review-findings dd", text: reason
    assert_select ".plan-review-findings dd", text: alternative
    assert_includes response.body, "&lt;reader&gt;"
    assert_select ".plan-review-findings reader", 0
    assert_select "input[value=decline_finding]", count: 0
    unchanged = File.binread(store.current_path)
    post path, params: fields.merge(reason: "A different decision", alternative:)
    assert_redirected_to task_url
    assert_match(/review changed/i, flash[:alert])
    assert_equal unchanged, File.binread(store.current_path)

    post "/logout"
    post path, params: fields.merge(reason:, alternative:)
    assert_redirected_to "/login"
    assert_equal unchanged, File.binread(store.current_path)
  end

  test "an actionable plan critique precedes the long plan; settled critique stays below" do
    move_task_to_plan!
    plan = stage_dir(@project, "3-plan").join(@slug, "plan.md")
    plan.write("# Plan\n\n#{(1..8).map { |n| "## Section #{n}\n\n#{'Long plan prose. ' * 60}\n\n" }.join}<!-- WAITING -->\n")
    order = lambda do |mutate|
      details = plan_review_details_fixture
      mutate.call(details.fetch("summary"))
      with_replaced_instance_method(Task, :plan_review_details, -> { details }) do
        get "/tasks/#{@project}/#{@slug}"
      end
      assert_response :success
      assert_select "section.plan-review", 1, "the critique must render exactly once"
      assert_select "#plan-review-title", 1
      response.body.index('id="plan-review-title"') <=> response.body.index('id="workspace-primary-result"')
    end

    assert_equal(-1, order.call(->(_summary) { }), "awaiting decision: critique before plan")
    assert_select "input[name=review_action][value=answer_finding]", 1
    assert_operator response.body.index("value=\"answer_finding\""), :<, response.body.index("Long plan prose.")

    assert_equal(-1, order.call(->(summary) { summary["freshness"] = { "status" => "stale", "reason" => "plan changed" } }),
                 "stale awaiting decision keeps its reload warning above the plan")
    assert_select "input[name=review_action][value=answer_finding]", 0
    assert_select "input[name=review_action][value=decline_finding]", 0

    assert_equal(1, order.call(lambda do |summary|
      summary["state"] = "running"
      summary["required_action"] = nil
    end), "a running critique without an operator action stays secondary")

    assert_equal(1, order.call(lambda do |summary|
      summary["state"] = "passed"
      summary["required_action"] = nil
      summary["execution_allowed"] = true
    end), "settled historical critique stays secondary")
  end

  test "verification blockers do not expose futile finding decisions" do
    move_task_to_plan!
    details = plan_review_details_fixture
    details.fetch("summary")["state"] = "blocked"
    details.fetch("summary")["required_action"] = "start a new linked plan"

    with_replaced_instance_method(Task, :plan_review_details, -> { details }) do
      get "/tasks/#{@project}/#{@slug}"
    end

    assert_response :success
    assert_select "input[name=review_action][value=approve_finding]", 0
    assert_select "input[name=review_action][value=decline_finding]", 0
    assert_select "input[name=review_action][value=answer_finding]", 0
    assert_select ".plan-review-required-action", text: /start a new linked plan/
  end

  test "decline conflict displays its escaped requirement and linked-plan remedy together" do
    move_task_to_plan!
    details = plan_review_details_fixture
    id = "prd-#{'5' * 64}"
    instruction = Hive::PlanReview::DeclineRecovery.required_action(id, "hive run #{@slug} --project #{@project}")
    diagnostic = "The <reviewer> requirement conflicts with this alternative."
    details.fetch("summary").merge!(
      "state" => "blocked", "required_action" => instruction,
      "blockers" => [ { "owner" => "operator", "reason" => "decline_alternative_conflict", "diagnostic" => diagnostic } ]
    )
    with_replaced_instance_method(Task, :plan_review_details, -> { details }) do
      get task_path(@project, @slug)
    end
    assert_response :success
    assert_select ".plan-review-required-action" do
      assert_select "p", text: diagnostic
      assert_select "span", text: instruction
      assert_select "reviewer", 0
    end
    assert_select ".plan-review form", 0
  end

  test "review retry uses the current attempt identity without historical routes" do
    move_task_to_plan!
    details = plan_review_details_fixture
    details.delete("routes")
    summary = details.fetch("summary")
    summary.delete("routes")
    summary["state"] = "retry_scheduled"
    summary["retry_attempt_id"] = "pra-#{'9' * 64}"

    with_replaced_instance_method(Task, :plan_review_details, -> { details }) do
      get "/tasks/#{@project}/#{@slug}"
      assert_response :success
      assert_select "form:has(input[name=review_action][value=retry])" do
        assert_select "input[name=target_fingerprint][value=?]", summary["retry_attempt_id"], count: 1
        assert_select "input[name=expected_artifact_digest][value=?]", summary["observation_digest"], count: 1
      end
      assert_select "details[data-workspace-disclosure-key='review-routes']", count: 0

      summary["state"] = "blocked"
      get "/tasks/#{@project}/#{@slug}"
      assert_select "input[name=review_action][value=retry]", count: 0
    end
  end

  test "plan review action delegates the exact observation to the shared task mutation" do
    captured = nil
    projection = Struct.new(:record).new(Struct.new(:state).new("revising"))
    replacement = proc do |**arguments|
      captured = arguments
      { applied: true, decision: Object.new, projection: projection }
    end

    with_replaced_instance_method(Task, :plan_review_action!, replacement) do
      post "/tasks/#{@project}/#{@slug}/plan-review", params: {
        review_action: "answer_finding", review_id: "pr-#{'a' * 64}",
        task_generation: "generation-1", policy_fingerprint: "b" * 64,
        expected_artifact_digest: "e" * 64, target_fingerprint: "prf-#{'d' * 64}",
        answer: "Use the reversible path."
      }
    end

    assert_redirected_to "/tasks/#{@project}/#{@slug}"
    assert_equal "answer_finding", captured.fetch(:action)
    assert_equal "prf-#{'d' * 64}", captured.fetch(:target_fingerprint)
    assert_equal "Use the reversible path.", captured.fetch(:answer)
    assert_equal "alice", captured.fetch(:operator)
    assert captured.fetch(:authorized)
  end

  test "stale plan review submission refreshes without applying an action" do
    calls = 0
    replacement = proc do |**|
      calls += 1
      raise Hive::PlanReview::StaleDecision, "projection changed"
    end

    with_replaced_instance_method(Task, :plan_review_action!, replacement) do
      post "/tasks/#{@project}/#{@slug}/plan-review", params: {
        review_action: "approve_finding", review_id: "pr-#{'a' * 64}",
        task_generation: "generation-1", policy_fingerprint: "b" * 64,
        expected_artifact_digest: "e" * 64, target_fingerprint: "prf-#{'d' * 64}"
      }
    end

    assert_equal 1, calls
    assert_redirected_to "/tasks/#{@project}/#{@slug}"
    assert_equal "Plan review changed. Refreshed the current review; no action was applied.",
                 flash[:alert]
  end

  test "Advanced offers Drop, and dropping deletes the task for good" do
    get "/tasks/#{@project}/#{@slug}"
    assert_select ".advanced form[action=?] button", "/tasks/#{@project}/#{@slug}/drop",
                  text: "Drop", count: 1, message: "Drop must live in Advanced, not among primary actions"
    assert_select ".task-actions > form[action=?]", "/tasks/#{@project}/#{@slug}/drop", count: 0

    post "/tasks/#{@project}/#{@slug}/drop", params: { from: "1-inbox" }
    assert_redirected_to "/"
    refute stage_dir(@project, "1-inbox").join(@slug).directory?,
           "drop must hard-delete the task folder — Shift+X parity, no archive"
  end

  test "drop from a stale page is a readable error, not a deletion" do
    # The page rendered while the task sat in 1-inbox; by submit time it
    # moved on. The stage-scoped resolve must refuse rather than delete a
    # task whose state the operator never saw.
    FileUtils.mv(stage_dir(@project, "1-inbox").join(@slug),
                 stage_dir(@project, "2-brainstorm").join(@slug))

    post "/tasks/#{@project}/#{@slug}/drop", params: { from: "1-inbox" }
    assert_response :unprocessable_entity
    assert stage_dir(@project, "2-brainstorm").join(@slug).directory?,
           "a stale drop must leave the moved task untouched"
  end

  test "finalize leads with the deliverable: artifact.md first and open" do
    FileUtils.mv(stage_dir(@project, "1-inbox").join(@slug),
                 stage_dir(@project, "8-finalize").join(@slug))
    folder = stage_dir(@project, "8-finalize").join(@slug)
    folder.join("artifact.md").write("# Deliverable\n\nDone.\n")

    get "/tasks/#{@project}/#{@slug}"
    assert_response :success
    assert_select "#workspace-primary-result[data-primary-artifact='artifact.md']", 1
    assert_select "#workspace-primary-result .markdown h1", text: "Deliverable"
    assert_select "#workspace-supporting-artifacts details[data-artifact-name='idea.md']", 1
    assert_select "#workspace-supporting-artifacts details[open]", 0,
                  "supporting evidence stays collapsed"
  end

  test "a non-coding workflow renders its own stage artifacts, derived from the descriptor" do
    with_registered_workflow(content_workflow) do
      project = create_hive_project!("content-app")
      slug = "content-piece-260620-aaaa"
      folder = stage_dir(project, "2-research").join(slug)
      folder.mkpath
      folder.join("idea.md").write("---\ncreated_at: 2026-06-20\n---\nWrite about hive\n")
      folder.join("research.md").write("# Research\n\nFindings here.\n")
      Hive::TaskMeta.write(folder.to_s, id: 1, slug: slug, display_name: nil, workflow: "content_fixture")

      get "/tasks/#{project}/#{slug}"
      assert_response :success
      assert_select "#workspace-primary-result[data-primary-artifact='research.md']", 1,
                    "the current stage artifact is primary before the final deliverable exists"
      assert_select "#workspace-supporting-artifacts details[data-artifact-name='idea.md']", 1
      assert_select "#workspace-diff", 0
      assert_select "#workspace-publication", 0
      assert_select "#workspace-dependencies", 0
    end
  end

  test "a declared primary outside stage state files leads the task page" do
    project = create_hive_project!("declared-primary-app")
    project_root = File.join(ENV.fetch("HIVE_TEST_HOME_ROOT"), "repos", project)
    workflows = File.join(project_root, ".hive-state", "workflows")
    FileUtils.mkdir_p(File.join(workflows, "declared-primary-fixture"))
    File.write(
      File.join(workflows, "declared-primary-fixture", "research.md"),
      "Research the task.\n"
    )
    File.write(
      File.join(workflows, "declared-primary-fixture", "done.md"),
      "Write the final article.\n"
    )
    File.write(File.join(workflows, "declared-primary-fixture.yml"), <<~YAML)
      id: declared-primary-fixture
      result:
        kind: document
        primary_artifact: article.md
        capabilities: [supporting_artifacts]
      stages:
        - name: inbox
          kind: terminal
          state_file: idea.md
        - name: research
          kind: agent
          state_file: research.md
          instruction: declared-primary-fixture/research.md
        - name: done
          kind: agent
          state_file: done.md
          instruction: declared-primary-fixture/done.md
          deliverable: article.md
    YAML
    Hive::Workflows::Project.reset!

    slug = "declared-primary-260816-aaaa"
    folder = stage_dir(project, "2-research").join(slug)
    folder.mkpath
    folder.join("idea.md").write("# Idea\n")
    folder.join("research.md").write("# Research\n")
    folder.join("article.md").write("# Final article\n")
    Hive::TaskMeta.write(
      folder.to_s, id: 1, slug: slug, display_name: nil,
      workflow: "declared-primary-fixture"
    )

    get task_path(project, slug)

    assert_response :success
    assert_select "#workspace-primary-result[data-primary-artifact='article.md']", 1
    assert_select "#workspace-primary-result .markdown h1", text: "Final article"
  ensure
    Hive::Workflows::Project.reset!
  end

  test "earlier stages keep the chronological order, idea first" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    folder.join("artifact.md").write("# Early\n")

    get "/tasks/#{@project}/#{@slug}"
    assert_select "#workspace-primary-result[data-primary-artifact='idea.md']", 1
    assert_select "#workspace-supporting-artifacts details[data-artifact-name='artifact.md']", 1
  end

  test "normal tasks do not render an unrelated newest log" do
    log_dir = stage_dir(@project, "1-inbox").join("..", "..", "logs", @slug)
    log_dir.mkpath
    log_dir.join("stage-20260611T000000Z.log").write("one line\n")

    get "/tasks/#{@project}/#{@slug}"
    assert_response :success
    assert_select "#workspace-primary-result", 1
    assert_select "#workspace-diagnostic", 0
    assert_select "turbo-frame[id^='task-log-']", 0
    refute_includes response.body, "stage-20260611T000000Z.log"
  end

  test "diagnostic log affordance reads only the receipt-correlated reference" do
    store = Hive::Attempts::Repository.open_default
    attempt_id = "receipt-attempt-#{SecureRandom.hex(4)}"
    writer = store.log_archive.open_writer(attempt_id)
    writer.append("stderr", "exact receipt failure\n")
    writer.close
    reference = Hive::OutputReference.build(
      store.log_archive.hot_path(attempt_id), root: store.root
    )
    newest_dir = stage_dir(@project, "1-inbox").join("..", "..", "logs", @slug)
    newest_dir.mkpath
    newest_dir.join("newer-unrelated.log").write("wrong newest failure\n")
    original = Hive::TaskWorkspace::Builder.instance_method(:semantic)
    replacement = lambda do
      original.bind_call(self).tap do |value|
        value["headline"] = {
          "state" => "needs_attention", "label" => "Needs recovery",
          "explanation" => "Execution failed"
        }
        value["diagnostic"] = {
          "state" => "current", "summary" => "Execution failed",
          "log" => {
            "state" => "current", "quality" => "receipt_correlated",
            "reference" => reference
          }
        }
      end
    end

    with_replaced_instance_method(Hive::TaskWorkspace::Builder, :semantic, replacement) do
      get task_path(@project, @slug)
      assert_response :success
      assert_select "#workspace-diagnostic", text: /Execution failed/
      assert_select "details[data-workspace-disclosure-key='diagnostic-log']", 1
      assert_select "turbo-frame[data-diagnostic-log-src*='reference_sha256=#{reference.fetch('sha256')}']", 1
      assert_select "turbo-frame[data-diagnostic-log-src][src]", 0,
                    "the normal page must not load raw log content before disclosure"
      first_frame_id = css_select("turbo-frame[data-diagnostic-log-src]").sole["id"]

      get task_log_path(
        @project, @slug, reference_sha256: reference.fetch("sha256")
      )
      assert_response :success
      assert_select "turbo-frame##{first_frame_id}", 1,
                    "the lazy response must target the digest-bound frame"
      assert_includes response.body, "exact receipt failure"
      refute_includes response.body, "wrong newest failure"

      replacement_reference = reference.merge("sha256" => "b" * 64)
      later = lambda do
        original.bind_call(self).tap do |value|
          value["diagnostic"] = {
            "state" => "current", "summary" => "A later failure",
            "log" => {
              "state" => "current", "quality" => "receipt_correlated",
              "reference" => replacement_reference
            }
          }
        end
      end
      with_replaced_instance_method(Hive::TaskWorkspace::Builder, :semantic, later) do
        get task_path(@project, @slug)
        replacement_frame_id = css_select(
          "turbo-frame[data-diagnostic-log-src]"
        ).sole["id"]
        refute_equal first_frame_id, replacement_frame_id,
                     "a new receipt digest must replace the permanent log frame"
      end

      get task_log_path(@project, @slug, reference_sha256: "0" * 64)
      assert_response :success
      assert_includes response.body, "No log yet"
      refute_includes response.body, "wrong newest failure"
    end
  ensure
    writer&.close unless writer&.closed?
  end

  test "usage summary and one stable disclosure render semantic coverage without provider cost" do
    original = Hive::TaskWorkspace::Builder.instance_method(:semantic)
    replacement = lambda do
      original.bind_call(self).tap do |value|
        value["usage"] = {
          "coverage" => "partial", "observed_subtotal" => true,
          # Two technical retries (no metered usage) are counted but not listed.
          "sessions_count" => 3, "metered_sessions_count" => 1,
          "unmetered_sessions_count" => 2, "live_sessions_count" => 0,
          "excluded_attributed_sessions_count" => 0, "unattributed_legacy_count" => nil,
          "tokens" => {
            "input" => 1200, "output" => 300, "input_output" => 1500,
            "complete" => true
          },
          "harnesses" => [ "opencode" ], "actual_providers" => [ "openai" ],
          "actual_models" => [ "gpt-5.6-sol" ], "billing_routes" => [ "api" ],
          "billing_route" => "api",
          "api_equivalent" => {
            "coverage" => "partial", "subtotal_usd" => nil,
            "observed_subtotal_usd" => "0.0123", "priced_sessions_count" => 1,
            "unpriced_sessions_count" => 0, "missing_dimensions" => [ "context_tokens" ],
            "currency" => "USD"
          },
          "groups" => [
            {
              "stage" => "4-execute", "outcome" => "succeeded",
              "sessions" => [
                {
                  "session_id" => "private-session-id", "attempt_id" => "private-attempt-id",
                  "harness" => "opencode", "actual_provider" => "openai",
                  "actual_model" => "gpt-5.6-sol", "billing_route" => "api",
                  "billing_evidence_source" => "configured_provider_account",
                  "input" => 1200, "output" => 300, "cache_read" => 200,
                  "cache_write" => 0, "reasoning" => 25,
                  "api_equivalent" => {
                    "coverage" => "partial", "subtotal_usd" => nil,
                    "observed_subtotal_usd" => "0.0123",
                    "missing_dimensions" => [ "context_tokens" ],
                    "rate_basis" => {
                      "source_url" => "https://developers.openai.com/api/docs/models/gpt-5.6-sol",
                      "checked_at" => "2026-08-16"
                    }
                  }
                }
              ]
            }
          ]
        }
      end
    end

    with_replaced_instance_method(Hive::TaskWorkspace::Builder, :semantic, replacement) do
      get task_path(@project, @slug)
    end

    assert_response :success
    assert_select "#workspace-usage", text: /1,500 known input \+ output tokens/
    assert_select "#workspace-usage", text: /\$0\.0123 observed.*Partial coverage/m
    assert_select "#workspace-usage", text: /opencode.*openai.*gpt-5\.6-sol.*API/m
    assert_select "details[data-workspace-disclosure-key='usage-details']", 1
    assert_select ".usage-group", text: /Execute.*Succeeded.*Cache read \/ write.*200 \/ 0/m
    assert_select ".usage-session-list > li", 1
    assert_select ".usage-hidden-sessions", text: "2 technical retries with no metered usage hidden"
    assert_select "a[href='https://developers.openai.com/api/docs/models/gpt-5.6-sol']", 1
    refute_includes response.body, "private-session-id"
    refute_includes response.body, "private-attempt-id"
    %w[Canonical\ action Action\ availability State\ quality].each { |label| refute_includes response.body, label }
    assert_select "#workspace-dependencies", 0
    refute_includes response.body, "provider_reported_cost"
  end

  test "md artifacts render as sanitized markdown, not raw text" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    folder.join("plan.md").write(<<~MD)
      ---
      created_at: 2026-06-11
      ---
      ## The Plan

      | step | what |
      |------|------|
      | 1    | ship |

      **bold move** and <script>alert(1)</script> stays inert.

      ```
      a code sample documenting <!-- COMPLETE --> markers
      ```

      <!-- a plain html comment -->

      <!-- COMPLETE -->
    MD

    get "/tasks/#{@project}/#{@slug}"
    assert_response :success
    plan = css_select("details[data-artifact-name='plan.md'] .markdown").first.to_s
    assert_includes plan, "<h2>The Plan</h2>", "headings must render as headings"
    assert_includes plan, "<td>ship</td>", "GFM tables must render as tables"
    assert_includes plan, "<strong>bold move</strong>"
    refute_includes plan, "<script>", "agent-written HTML must never execute"
    refute_includes plan, "created_at", "front matter is metadata, not prose"
    assert_includes plan, "a code sample documenting &lt;!-- COMPLETE --&gt; markers",
                     "a fenced example mentioning a marker is CONTENT, not machinery"
    assert_includes plan, "a plain html comment",
                     "escape_html renders non-marker comments as text — only real markers vanish"
    refute_match(/^<p>.*<!-- COMPLETE -->.*<\/p>/, plan,
                 "real marker lines are machinery — the stage badge owns that state")
    refute_includes plan.gsub(/a code sample[^<]*/, ""), "&lt;!-- COMPLETE",
                    "the standalone marker line must be stripped"
  end

  test "media route streams committed stills and gifs inline" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    media_fixture!(folder)

    get "/tasks/#{@project}/#{@slug}/media/01-home.png"
    assert_response :success
    assert_equal "image/png", response.media_type
    assert_equal png_bytes, response.body.b

    get "/tasks/#{@project}/#{@slug}/media/demo.gif"
    assert_response :success
    assert_equal "image/gif", response.media_type
    assert_equal gif_bytes, response.body.b
  end

  test "media route streams committed jpeg stills inline" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    media_dir = folder.join("media")
    media_dir.mkpath
    File.binwrite(media_dir.join("02-state.jpg"), jpg_bytes)

    get "/tasks/#{@project}/#{@slug}/media/02-state.jpg"
    assert_response :success
    assert_equal "image/jpeg", response.media_type
    assert_equal jpg_bytes, response.body.b
  end

  test "media route streams retained webm demos inline" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    media_dir = folder.join("media")
    media_dir.mkpath
    bytes = "synthetic-webm".b
    File.binwrite(media_dir.join("demo.webm"), bytes)

    get "/tasks/#{@project}/#{@slug}/media/demo.webm"

    assert_response :success
    assert_equal "video/webm", response.media_type
    assert_equal bytes, response.body.b
  end

  test "media responses are privately cached, never shared-proxy cacheable" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    media_fixture!(folder)

    get "/tasks/#{@project}/#{@slug}/media/01-home.png"
    assert_response :success
    cache_control = response.headers["Cache-Control"].to_s
    assert_includes cache_control, "max-age=60", "the media response must carry the 60s freshness window"
    assert_includes cache_control, "private",
                    "a user's task screenshots must not be cacheable by a shared proxy"
    refute_includes cache_control, "public",
                    "a regression to public:true would leak authenticated screenshots into shared caches"
  end

  test "a manifest with an unknown schema version hides the demo section" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    media_fixture!(folder)
    # Bump the on-disk manifest to a future schema the reader must not render.
    manifest = JSON.parse(folder.join("media", "manifest.json").read)
    manifest["schema"] = 2
    folder.join("media", "manifest.json").write("#{JSON.pretty_generate(manifest)}\n")

    get "/tasks/#{@project}/#{@slug}"
    assert_response :success
    assert_select "section.demo", count: 0,
                  message: "a future-schema manifest must be ignored, not rendered as garbage v1 items"
  end

  test "media route refuses traversal disallowed extensions and missing files" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    media_fixture!(folder)
    folder.join("media", "secret.rb").write("puts :nope")

    get "/tasks/#{@project}/#{@slug}/media/..%2f..%2fconfig.yml"
    assert_response :not_found

    get "/tasks/#{@project}/#{@slug}/media/secret.rb"
    assert_response :not_found

    get "/tasks/#{@project}/#{@slug}/media/missing.png"
    assert_response :not_found
  end

  test "media route refuses a symlinked media directory" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    media_fixture!(folder)
    outside = Pathname.new(Dir.mktmpdir("hive-media-escape"))
    File.binwrite(outside.join("01-home.png"), png_bytes)
    FileUtils.rm_rf(folder.join("media"))
    File.symlink(outside, folder.join("media"))

    get "/tasks/#{@project}/#{@slug}/media/01-home.png"
    assert_response :not_found
  ensure
    FileUtils.rm_rf(outside) if outside
  end

  test "media route 404s a valid-shape slug that names no task" do
    # A slug that satisfies the route constraint but matches no task row hits
    # the shared Task.find! -> InvalidTaskPath -> 404 path, the same handling
    # every other action gets for an unknown task (plan U3/U5).
    get "/tasks/#{@project}/ghost-task-260101-zzzz/media/01-home.png"
    assert_response :not_found
  end

  test "task page renders captured media gallery and screenote links" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    media_fixture!(folder)

    get "/tasks/#{@project}/#{@slug}"

    assert_response :success
    assert_select "section.demo h2", text: /Demo/, count: 1
    assert_select ".legacy-label", text: "Legacy diagnostic", count: 1
    assert_select "img[src=?][alt=?]", "/tasks/#{@project}/#{@slug}/media/01-home.png", "Home page after load", count: 1
    assert_select "img[src=?][alt=?]", "/tasks/#{@project}/#{@slug}/media/demo.gif", "Dark mode toggle", count: 1
    assert_select "figcaption", text: /Home page after load/
    assert_select "a[href='https://screenote.test/shot']", text: "View / annotate on screenote", count: 1
  end

  test "task page leads with accepted claim evidence and serves admitted representations" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    result = write_accepted_outcome_evidence(
      folder, slug: @slug, project: @project, project_root: folder.join("..", "..", "..", "..").cleanpath
    )
    refresh_status_feed!

    get "/tasks/#{@project}/#{@slug}"

    assert_response :success
    assert_select "section.outcome-evidence h2", text: "Outcome evidence", count: 1
    assert_select ".evidence-status--accepted", text: "accepted", count: 1
    assert_select ".evidence-claim h3", text: /checkout confirmation/, count: 1
    assert_select ".evidence-verdict--accepted", text: /directly explains/, count: 1
    assert_select "details.evidence-audit summary", text: "Review history and provenance", count: 1
    assert_operator response.body.index("Outcome evidence"), :<, response.body.index("Artifacts")

    representation = result.fetch(:evidence).fetch("representations").last
    get task_evidence_path(@project, @slug, "attempt-01-web", representation.fetch("sha256"))
    assert_response :success
    assert_equal "text/plain", response.media_type
    assert_equal representation.fetch("bytes").to_s, response.headers.fetch("Content-Length")
    assert_includes response.body, "Checkout outcome"

    rejected_digest = representation.fetch("sha256") == "0" * 64 ? "1" * 64 : "0" * 64
    get task_evidence_path(@project, @slug, "attempt-01-web", rejected_digest)
    assert_response :not_found
    assert_empty response.body
  end

  test "task page explains blocked evidence and prints its exact recovery command" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    result = write_blocked_outcome_evidence(
      folder, slug: @slug, project: @project,
      project_root: folder.join("..", "..", "..", "..").cleanpath
    )
    refresh_status_feed!

    get "/tasks/#{@project}/#{@slug}"

    assert_response :success
    assert_select ".evidence-status--blocked", text: "blocked", count: 1
    assert_select ".evidence-verdict--revise", text: /final confirmation/, count: 1
    assert_select ".evidence-blocker h3", text: "Operator recovery required", count: 1
    command = css_select(".evidence-blocker code").first.text
    assert_includes command, result.dig(:pointer, "generation")
    assert_includes command, result.dig(:pointer, "recovery_digest")
    assert_includes command, "hive evidence recover #{@project}:#{@slug}"
  end

  test "task page renders capture failed banner without broken images" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    write_media_manifest(folder, {
      "schema" => 1,
      "status" => "failed",
      "reason" => "dev server did not boot",
      "surface" => "ui",
      "items" => []
    })

    get "/tasks/#{@project}/#{@slug}"

    assert_response :success
    assert_select ".demo-banner", text: /Demo capture failed/
    assert_select ".demo-banner", text: /dev server did not boot/
    assert_select "section.demo img", count: 0
  end

  test "task page hides demo section for skipped or absent manifest" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    write_media_manifest(folder, {
      "schema" => 1,
      "status" => "skipped",
      "reason" => "no observable surface",
      "surface" => "none",
      "items" => []
    })

    get "/tasks/#{@project}/#{@slug}"
    assert_response :success
    assert_select "section.demo", count: 0

    FileUtils.rm_rf(folder.join("media"))
    get "/tasks/#{@project}/#{@slug}"
    assert_response :success
    assert_select "section.demo", count: 0
    assert_match "idea.md", response.body
  end

  test "a valid-JSON manifest with a non-object top level does not 500 the page" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    media_dir = folder.join("media")
    media_dir.mkpath

    [ "[]", "42", "null" ].each do |body|
      media_dir.join("manifest.json").write(body)
      get "/tasks/#{@project}/#{@slug}"
      assert_response :success, "a #{body.inspect} manifest must render the page, not raise"
      assert_select "section.demo", count: 0
    end
  end

  test "a captured manifest with only malformed items renders no empty demo section" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    write_media_manifest(folder, {
      "schema" => 1,
      "status" => "captured",
      "surface" => "ui",
      "items" => [
        "not-a-hash",
        { "file" => "../../etc/passwd.png", "type" => "still", "caption" => "traversal" },
        { "file" => "missing.png", "type" => "still", "caption" => "no file on disk" }
      ]
    })

    get "/tasks/#{@project}/#{@slug}"
    assert_response :success
    assert_select "section.demo", count: 0,
                  message: "all items filtered out → no bare Demo heading"
  end

  test "a captured manifest with a literal empty items list renders no demo section" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    write_media_manifest(folder, {
      "schema" => 1,
      "status" => "captured",
      "surface" => "ui",
      "items" => []
    })

    get "/tasks/#{@project}/#{@slug}"
    assert_response :success
    assert_select "section.demo", count: 0,
                  message: "a captured manifest with no items must not render a bare Demo heading"
  end

  test "a red task offers Retry which queues one identity-bound recovery request" do
    FileUtils.mv(stage_dir(@project, "1-inbox").join(@slug),
                 stage_dir(@project, "6-review").join(@slug))
    folder = stage_dir(@project, "6-review").join(@slug)
    state_file = folder.join("task.md")
    state_file.write("# t\n")
    Hive::Markers.set(
      state_file,
      :review_error,
      phase: "triage",
      reason: "merge_conflict",
      pass: 1
    )
    marker_id = Hive::Markers.current(state_file).attrs.fetch("marker_id")
    File.utime(Time.now - 3600, Time.now - 3600, state_file)

    get "/tasks/#{@project}/#{@slug}"
    assert_response :success
    assert_select "#workspace-diagnostic", { count: 1, text: /REVIEW_ERROR|triage/ },
                  "the red state must say WHY, not just need recovery"
    assert_select ".task-actions form[action=?] button", "/tasks/#{@project}/#{@slug}/recover",
                  text: "Retry stage", count: 1

    post "/tasks/#{@project}/#{@slug}/recover"
    assert_redirected_to "/tasks/#{@project}/#{@slug}"
    assert_match(/\ARecovery queued — request /, flash[:notice])
    request = runtime_dispatch_repository.recovery_requests.find { |entry| entry.slug == @slug }
    refute_nil request
    assert_equal "web", request.requestor
    assert_equal "admitted", request.recovery.fetch("phase")
    assert_equal marker_id, request.expected_marker_id
    refute_equal "markers", request.argv[1],
                 "the web surface must not recreate marker-clear authority"
  end

  test "recovery lifecycle renders an accessible status and disables duplicate actions" do
    FileUtils.mv(stage_dir(@project, "1-inbox").join(@slug),
                 stage_dir(@project, "6-review").join(@slug))
    state_file = stage_dir(@project, "6-review").join(@slug, "task.md")
    state_file.write("# t\n\n<!-- REVIEW_ERROR phase=triage reason=merge_conflict pass=1 -->\n")
    snapshot = refresh_status_feed!
    row = snapshot.fetch("projects")
                  .find { |project| project["name"] == @project }
                  .fetch("tasks")
                  .find { |task| task["slug"] == @slug }
    row["recovery"] = {
      "status" => "queued",
      "request_id" => "recovery-1",
      "attempt_id" => nil,
      "phase" => "admitted",
      "failure_origin" => "merge_conflict",
      "next_eligible_at" => nil,
      "owner" => "scheduler",
      "reason" => nil,
      "remediation" => nil,
      "retry_count" => 1,
      "provider_hint" => nil,
      "terminal_outcome" => nil,
      "terminal_at" => nil
    }
    replacement = proc do
      StatusBroadcaster::PageSnapshot.new(payload: snapshot, version: "test-recovery")
    end

    with_replaced_singleton_method(StatusBroadcaster, :snapshot_with_version, replacement) do
      get "/tasks/#{@project}/#{@slug}"
      assert_response :success
      assert_select "#workspace-diagnostic", text: /REVIEW_ERROR|triage/
      assert_select ".recovery-lifecycle", 0
      refute_includes response.body, "request recovery-1"
      assert_select ".task-actions form[action=?] button[disabled]",
                    "/tasks/#{@project}/#{@slug}/recover",
                    text: "Retry stage",
                    count: 1

      row["recovery"] = row.fetch("recovery").merge(
        "status" => "terminal",
        "phase" => "terminal",
        "attempt_id" => "attempt-1",
        "terminal_outcome" => "succeeded",
        "terminal_at" => "2026-07-25T12:00:00.000000Z"
      )
      get "/tasks/#{@project}/#{@slug}"
      assert_response :success
      assert_select ".recovery-lifecycle", 0
      refute_includes response.body, "attempt attempt-1"
      assert_select ".task-actions form[action=?]",
                    "/tasks/#{@project}/#{@slug}/recover",
                    count: 0
    end
  end

  test "recover on a healthy task is a readable 422, not a hidden run" do
    post "/tasks/#{@project}/#{@slug}/recover"
    assert_response :unprocessable_entity
    queue = Dir.glob(File.join(ENV["HIVE_HOME"], "**", "dispatch_request*", "**", "*"))
               .select { |f| File.file?(f) }
    assert queue.none? { |f| File.read(f).include?(@slug) },
           "a refused recover must queue NOTHING — a bare rerun behind a flash would be a hidden Run"
  end

  test "a healthy task shows no Retry button" do
    get "/tasks/#{@project}/#{@slug}"
    assert_select ".task-actions form[action=?]", "/tasks/#{@project}/#{@slug}/recover", count: 0
  end

  test "a complete stage offers Approve and hides the force override" do
    # Stamp the marker Commands::Approve actually requires for a forward move.
    Hive::Markers.set(stage_dir(@project, "1-inbox").join(@slug, "idea.md").to_s, :complete)

    get "/tasks/#{@project}/#{@slug}"

    assert_select ".task-actions > form[action=?] button", "/tasks/#{@project}/#{@slug}/approve",
                  text: "Approve", count: 1
    assert_select ".advanced form[action=?]", "/tasks/#{@project}/#{@slug}/approve",
                  count: 0, message: "a passable gate needs no force override in Advanced"
  end

  test "approve with force moves the task to the next stage" do
    post "/tasks/#{@project}/#{@slug}/approve", params: { from: "1-inbox", force: "1" }

    assert_redirected_to "/"
    assert stage_dir(@project, "2-brainstorm").join(@slug).directory?,
           "approve must move the task folder to 2-brainstorm"
  end

  test "unforced approve without a completion marker renders the typed error page" do
    # Move the task to a gated stage first (1-inbox forward moves are free).
    post "/tasks/#{@project}/#{@slug}/approve", params: { from: "1-inbox", force: "1" }

    post "/tasks/#{@project}/#{@slug}/approve", params: { from: "2-brainstorm" }

    assert_response :unprocessable_entity
    assert_match "Action failed", response.body
    assert_match "forward approve requires", response.body,
                 "the real Approve refusal reason must reach the operator"
    assert stage_dir(@project, "2-brainstorm").join(@slug).directory?,
           "a refused approve must not move the task"
  end

  test "unknown project and traversal slugs are 404" do
    get "/tasks/nope/#{@slug}"
    assert_response :not_found

    # A traversal-shaped slug fails the route constraint outright.
    get "/tasks/#{@project}/..%2f..%2fetc"
    assert_response :not_found
  end

  test "log route rejects unknown registered state before reading a path" do
    get "/tasks/nope/#{@slug}/log"
    assert_response :not_found

    get "/tasks/#{@project}/ghost-task-260101-zzzz/log"
    assert_response :not_found
  end

  test "task-local show log diff media and mutation routes perform zero fleet scans" do
    feed = Object.new
    feed.define_singleton_method(:current_state) { nil }
    feed.define_singleton_method(:snapshot_state) { raise "task route triggered a fleet scan" }
    previous_feed = StatusBroadcaster.feed
    StatusBroadcaster.feed = feed
    folder = stage_dir(@project, "1-inbox").join(@slug)
    media = folder.join("media")
    media.mkpath
    File.binwrite(media.join("probe.png"), png_bytes)

    get "/tasks/#{@project}/#{@slug}"
    assert_response :success
    get "/tasks/#{@project}/#{@slug}.json"
    assert_response :success
    get "/tasks/#{@project}/#{@slug}/timeline.json"
    assert_response :success
    get "/tasks/#{@project}/#{@slug}/log"
    assert_response :success
    get "/tasks/#{@project}/#{@slug}/diff"
    assert_response :conflict
    get "/tasks/#{@project}/#{@slug}/media/probe.png"
    assert_response :success
    post "/tasks/#{@project}/#{@slug}/run",
         params: { action_name: "ready_to_brainstorm", stage: "1-inbox" }
    assert_redirected_to "/tasks/#{@project}/#{@slug}"
  ensure
    StatusBroadcaster.feed = previous_feed if previous_feed
  end

  test "intervene writes the answer into the task" do
    post "/tasks/#{@project}/#{@slug}/approve", params: { from: "1-inbox", force: "1" }
    folder = stage_dir(@project, "2-brainstorm").join(@slug)
    brainstorm = folder.join("brainstorm.md")
    brainstorm.write("### Q1. Which option?\n\n### A1.\n\n")
    binding = Hive::Commands::Answer.inventory(@slug, project: @project).dig("slots", 0, "binding")

    post "/tasks/#{@project}/#{@slug}/intervene",
         params: { message: "Prefer option B", binding: binding }

    assert_redirected_to "/tasks/#{@project}/#{@slug}"
    answer = Hive::Bot::BrainstormParser.parse(brainstorm).first.answer.to_s.strip
    assert_equal "Prefer option B", answer
  end

  test "intervene rejects a blank answer without changing the task" do
    post "/tasks/#{@project}/#{@slug}/approve", params: { from: "1-inbox", force: "1" }
    brainstorm = stage_dir(@project, "2-brainstorm").join(@slug, "brainstorm.md")
    brainstorm.write("### Q1. Which option?\n\n### A1.\n\n")
    before = brainstorm.read

    post "/tasks/#{@project}/#{@slug}/intervene", params: { message: "   " }

    assert_response :unprocessable_entity
    assert_match "intervene message is required", response.body
    assert_equal before, brainstorm.read
  end

  test "a degraded fleet cache cannot block exact server-side mutation revalidation" do
    snapshot = {
      "projects" => [
        { "name" => @project, "error" => "project_load_failed", "tasks" => [] }
      ]
    }
    replacement = proc do
      StatusBroadcaster::PageSnapshot.new(
        payload: snapshot, version: 1, availability: "degraded",
        last_success_at: "2026-07-25T12:00:00.000000Z",
        error: "Hive::ConfigError: project load failed"
      )
    end

    with_replaced_singleton_method(StatusBroadcaster, :current_page_snapshot, replacement) do
      post "/tasks/#{@project}/#{@slug}/run",
           params: { action_name: "ready_to_brainstorm", stage: "1-inbox" }
    end

    assert_redirected_to "/tasks/#{@project}/#{@slug}"
    assert runtime_dispatch_requests.any? { |request| request.slug == @slug },
           "the exact task resolver must revalidate the current row instead of trusting a degraded cache"
  end

  test "run stage dispatches the current stage's verb to the daemon queue" do
    post "/tasks/#{@project}/#{@slug}/run",
         params: { action_name: "ready_to_brainstorm", stage: "1-inbox" }

    assert_redirected_to "/tasks/#{@project}/#{@slug}",
                         "a queued dispatch returns to the task page"
    assert runtime_dispatch_requests.any? { |request| request.slug == @slug },
           "the dispatch request must land in the daemon queue"
  end

  test "run stage rejects a bogus action with a readable 422" do
    post "/tasks/#{@project}/#{@slug}/run",
         params: { action_name: "run", stage: "1-inbox" }

    assert_response :unprocessable_entity
    assert_match "unknown dispatch action", response.body
  end

  test "open brainstorm questions render as a per-question Q&A form" do
    post "/tasks/#{@project}/#{@slug}/approve", params: { from: "1-inbox", force: "1" }
    folder = stage_dir(@project, "2-brainstorm").join(@slug)
    folder.join("brainstorm.md").write("### Q1. Scope?\n\n### A1.\n\n### Q2. Acceptance?\n\n### A2.\n\n")

    operator_questions = Hive::Commands::Answer.inventory(@slug, project: @project)
                                              .fetch("slots")
                                              .reject { |slot| slot.fetch("answered") }
    assert_equal [ "Scope?", "Acceptance?" ], operator_questions.map { |row| row.fetch("text") }

    get "/tasks/#{@project}/#{@slug}"

    assert_response :success
    assert_select ".qa-item", 2, "each open question must get its own answer field"
    operator_questions.each do |question|
      assert_select ".qa-question", text: /#{Regexp.escape(question.fetch("text"))}/
      assert_select "textarea[data-question-number=?][name=?]:not([disabled])",
                    question.fetch("question_number").to_s, "answers[#{question.fetch('binding')}]", count: 1
    end
    assert_select "form[id^='qa-form-'] input[type='submit']:not([disabled])", 1
  end

  test "submitted answers land under the right question headers" do
    post "/tasks/#{@project}/#{@slug}/approve", params: { from: "1-inbox", force: "1" }
    folder = stage_dir(@project, "2-brainstorm").join(@slug)
    folder.join("brainstorm.md").write("### Q1. Scope?\n\n### A1.\n\n### Q2. Acceptance?\n\n### A2.\n\n")
    slots = Hive::Commands::Answer.inventory(@slug, project: @project).fetch("slots")
    answers = slots.to_h do |slot|
      [ slot.fetch("binding"), slot.fetch("question_number") == 1 ? "Header only" : "Green tests" ]
    end

    post "/tasks/#{@project}/#{@slug}/answers",
         params: { answers: answers }

    assert_redirected_to "/tasks/#{@project}/#{@slug}"
    content = folder.join("brainstorm.md").read
    answer_1_header = Regexp.escape(Hive::BrainstormParser.encoded_answer_header(1))
    answer_2_header = Regexp.escape(Hive::BrainstormParser.encoded_answer_header(2))
    assert_match(/#{answer_1_header}\nHeader only/, content, "answer 1 must land under its header")
    assert_match(/#{answer_2_header}\nGreen tests/, content, "answer 2 must land under its header")
  end

  test "answering an already-closed question is a readable 422" do
    post "/tasks/#{@project}/#{@slug}/approve", params: { from: "1-inbox", force: "1" }
    folder = stage_dir(@project, "2-brainstorm").join(@slug)
    folder.join("brainstorm.md").write("### Q1. Scope?\n\n### A1.\nDone\n\n")
    binding = Hive::Commands::Answer.inventory(@slug, project: @project).dig("slots", 0, "binding")

    post "/tasks/#{@project}/#{@slug}/answers", params: { answers: { binding => "again" } }

    assert_response :unprocessable_entity
    assert_match "reload the page", response.body
  end

  test "diff link renders only when the worktree exists" do
    get "/tasks/#{@project}/#{@slug}"
    assert_select "a", { text: "Diff", count: 0 }, "pre-execute stages have no worktree → no Diff link"

    # Worktrees first exist at 4-execute; move the task there (the mv IS the
    # pipeline's approval primitive) and materialize the derived path.
    FileUtils.mv(stage_dir(@project, "1-inbox").join(@slug),
                 stage_dir(@project, "4-execute").join(@slug))
    project_payload = refresh_status_feed!.fetch("projects", [])
                                        .find { |p| p["name"] == @project }
    row = project_payload.fetch("tasks", []).find { |t| t["slug"] == @slug }
    assert row["worktree_path"].present?, "an execute-stage task must derive a worktree path"
    FileUtils.mkdir_p(row["worktree_path"])

    get "/tasks/#{@project}/#{@slug}"
    assert_select "a", { text: "Diff", count: 1 }, "an existing worktree must expose the Diff link"
    assert_select "#workspace-publication", 1
    assert_select "#workspace-publication a", text: "View diff", count: 1
    assert_select "turbo-frame[id^='task-diff-']", 0
    assert_select ".workspace-change-grid", 0
    assert_match '"lib/diff_renderer"', response.body, "the diff renderer must stay importable on demand"
    assert_select "link[rel=modulepreload][href*='diff_renderer']", 0
  ensure
    FileUtils.rm_rf(row["worktree_path"]) if row && row["worktree_path"].present?
  end

  test "run stage appears only when the project daemon is disabled, labeled with the verb" do
    get "/tasks/#{@project}/#{@slug}"
    assert_select "form[action$='/run']", 0, "daemon-enabled projects must not offer manual runs"

    config_path = stage_dir(@project, "1-inbox").join("..", "..", "config.yml").to_s
    data = YAML.safe_load_file(config_path) || {}
    data["daemon"] = (data["daemon"] || {}).merge("enabled" => false)
    File.write(config_path, data.to_yaml)

    get "/tasks/#{@project}/#{@slug}"
    assert_select "form[action$='/run']", 1
    assert_select "form[action$='/run'] button", text: "Run brainstorm",
                  count: 1
  ensure
    if config_path && File.exist?(config_path)
      data = YAML.safe_load_file(config_path) || {}
      data["daemon"] = (data["daemon"] || {}).merge("enabled" => true)
      File.write(config_path, data.to_yaml)
    end
  end

  test "daemon-enabled task gives a recovery command when auto-advance is down" do
    get "/tasks/#{@project}/#{@slug}"

    assert_response :success
    assert_select ".daemon-blocker", text: /Auto-advance is paused/
    assert_select ".daemon-blocker code", text: "hive daemon start --detach"
    assert_select "form[action$='/run']", 0,
                  "web must not offer a queue button that a stopped daemon cannot consume"
  end

  test "running daemon does not show an auto-advance blocker" do
    report = Object.new
    report.define_singleton_method(:running_state) { { running: true } }
    original_new = Hive::Daemon::StatusReport.method(:new)
    Hive::Daemon::StatusReport.define_singleton_method(:new) { report }

    get "/tasks/#{@project}/#{@slug}"

    assert_response :success
    assert_select ".daemon-blocker", 0
  ensure
    Hive::Daemon::StatusReport.define_singleton_method(:new, original_new) if original_new
  end

  test "terminal stages from non-coding workflows do not show an auto-advance blocker" do
    with_registered_workflow(content_workflow) do
      project = create_hive_project!("completed-content-app")
      slug = "completed-content-260719-aaaa"
      folder = stage_dir(project, "4-done").join(slug)
      folder.mkpath
      folder.join("done.md").write("# Done\n")
      Hive::TaskMeta.write(folder.to_s, id: 1, slug: slug, display_name: nil, workflow: "content_fixture")

      get "/tasks/#{project}/#{slug}"

      assert_response :success
      assert_select ".daemon-blocker", 0
    end
  end

  test "all-answered brainstorm shows the waiting banner on a push-refreshed page" do
    post "/tasks/#{@project}/#{@slug}/approve", params: { from: "1-inbox", force: "1" }
    folder = stage_dir(@project, "2-brainstorm").join(@slug)
    folder.join("brainstorm.md").write("### Q1. Scope?\n\n### A1.\nDone\n\n<!-- WAITING -->\n")

    get "/tasks/#{@project}/#{@slug}"
    assert_select "hive-status-stream-source[channel='StatusChannel'][data-turbo-permanent]", { minimum: 1 },
                  "the task page must subscribe to the status channel for push refreshes"
    assert_select "#status-stream-owner[data-controller~='status-refresh'][data-status-version]", 1,
                  "task pages must version the render used by confirmed Cable catch-up"
    assert_select "#status-stream-owner .advanced form", { minimum: 1 },
                  "the refresh owner must wrap task mutations so a pushed refresh cannot beat their redirect"
    assert_select "meta[name='turbo-refresh-method'][content='morph']", 1,
                  "refreshes must morph so permanent forms survive"
    assert_select ".state-banner", text: /waiting for the daemon|agent is working/i,
                  count: 1
    assert_select ".qa-item", 0, "no open questions → no answer form"
  end

  test "the Q&A form is morph-managed by the answers controller, never permanent" do
    post "/tasks/#{@project}/#{@slug}/approve", params: { from: "1-inbox", force: "1" }
    folder = stage_dir(@project, "2-brainstorm").join(@slug)
    folder.join("brainstorm.md").write("### Q1. Scope?\n\n### A1.\n\n<!-- WAITING -->\n")

    get "/tasks/#{@project}/#{@slug}"
    assert_select "section#task-state[data-controller='answers']", 1,
                  "typed input survives morphs via snapshot/restore, not permanence"
    assert_select "form[data-turbo-permanent]", 0,
                  "permanent forms cannot be REMOVED by a morph — a new round would leave "                   "the old form lingering (pinned by the round-transition system test)"
    assert_select "form[id^='qa-form-']", 1
  end

  test "an oversized diff renders truncated with a notice, not a memory bomb" do
    FileUtils.mv(stage_dir(@project, "1-inbox").join(@slug),
                 stage_dir(@project, "4-execute").join(@slug))
    project_root = File.join(ENV.fetch("HIVE_TEST_HOME_ROOT"), "repos", @project)
    task_folder = stage_dir(@project, "4-execute").join(@slug)
    File.write(File.join(project_root, "big.txt"), "x\n")
    system("git", "-C", project_root, "add", "big.txt", exception: true)
    system("git", "-C", project_root, "commit", "-qm", "seed tracked diff fixture", exception: true)
    base, base_status = Open3.capture2("git", "-C", project_root, "rev-parse", "HEAD")
    assert base_status.success?
    base = base.strip
    owned = Hive::Worktree.new(project_root, @slug)
    owned.create!(@slug, default_branch: "master")
    owned.write_pointer!(task_folder, @slug, execute_base_head: base)
    worktree = owned.path
    big = File.join(worktree, "big.txt")
    # >512KB of uncommitted change must come back capped, flagged, and fast.
    File.write(big, "y#{SecureRandom.hex(16)}
" * 25_000)

    get "/tasks/#{@project}/#{@slug}/diff"

    assert_response :success
    assert_select "nav a.nav-link-active", text: "Status"
    assert_match "Partial diff", response.body
    assert response.body.bytesize < 700 * 1024,
           "the rendered diff must be capped (got #{response.body.bytesize} bytes)"
  ensure
    FileUtils.rm_rf(worktree) if worktree.present?
  end

  test "diff for a valid task without a worktree is a typed conflict" do
    get "/tasks/#{@project}/#{@slug}/diff"
    assert_response :conflict
    assert_match "Diff unavailable", response.body
    assert_match "Worktree unavailable", response.body
  end

  test "publication GET is authenticated cache-only HTML and JSON" do
    api_factory = ->(*) { flunk "ordinary publication GET must not construct a GitHub client" }

    with_replaced_singleton_method(GithubApi, :new, api_factory) do
      get task_publication_path(@project, @slug)
      assert_response :success
      assert_select "turbo-frame[id^='task-publication-']", 1
      assert_select ".publication-panel", text: /Worktree unavailable/i

      get task_publication_path(@project, @slug, format: :json)
      assert_response :success
      assert_equal "application/json", response.media_type
      assert_equal "worktree_unavailable", response.parsed_body.fetch("publication_state")
    end

    post "/logout"
    get task_publication_path(@project, @slug)
    assert_redirected_to "/login"
  end

  test "existing task route serves authenticated schema-valid workspace JSON" do
    get "/tasks/#{@project}/#{@slug}.json"

    assert_response :success
    assert_equal "application/json", response.media_type
    document = JSON.parse(response.body)
    schemer = JSONSchemer.schema(
      JSON.parse(File.read(Hive::Schemas.schema_path("hive-task-workspace")))
    )
    assert_empty schemer.validate(document).to_a
    assert_equal @project, document.dig("task", "project")
    assert_equal @slug, document.dig("task", "slug")
    assert_equal "hive-task-workspace", document.fetch("schema")
    refute document.key?("panels")
    assert document.key?("headline")
    refute_includes document.to_s, stage_dir(@project, "1-inbox").to_s
    refute document.to_s.include?("suggested_command")
    refute document.to_s.include?("observation_token")

    post "/logout"
    get "/tasks/#{@project}/#{@slug}.json"
    assert_redirected_to "/login"
  end


  test "both task JSON routes expose the current semantic workspace" do
    get "/tasks/#{@project}/#{@slug}/workspace.json"

    assert_response :success
    semantic = response.parsed_body
    v2 = JSONSchemer.schema(
      JSON.parse(File.read(Hive::Schemas.schema_path("hive-task-workspace", version: 2)))
    )
    assert_empty v2.validate(semantic).to_a
    assert_equal 2, semantic.fetch("schema_version")
    refute semantic.key?("panels")

    native_out, native_err = capture_io do
      Hive::Commands::Task.new(@slug, project: @project, json: true).call
    end
    assert_empty native_err
    native = JSON.parse(native_out)
    %w[task headline action result applicability usage evidence diagnostic].each do |key|
      assert_equal semantic.fetch(key), native.fetch(key),
                   "Web and native semantic projection drifted at #{key}"
    end

    get "/tasks/#{@project}/#{@slug}.json"
    assert_response :success
    assert_equal 2, response.parsed_body.fetch("schema_version")

    post "/logout"
    get "/tasks/#{@project}/#{@slug}/workspace.json"
    assert_redirected_to "/login"
  end

  test "task HTML composes semantic v2 first and omits raw lifecycle panels" do
    get task_workspace_path(@project, @slug, format: :json)
    semantic = response.parsed_body

    get task_path(@project, @slug)

    assert_response :success
    assert_select "#status-stream-owner[data-controller~='task-workspace']", 1
    assert_select "#workspace-summary-heading", text: "Ready"
    assert_select "#workspace-summary .task-stage", text: "Inbox"
    assert_select "#workspace-summary", text: /Current step/, count: 0
    assert_select "#workspace-usage", 0
    assert_select "#workspace-primary-result[data-primary-artifact=?]",
                  semantic.dig("result", "primary", "reference")
    %w[attempts provenance timeline artifacts].each do |panel|
      assert_select "#workspace-#{panel}", 0, "#{panel} must stay on v1/audit routes"
    end
    assert_select "turbo-frame[id^='task-diff-']", 0
    assert_select "turbo-frame[id^='task-publication-']", 0
    assert_select "turbo-frame[id^='task-publication-'][data-turbo-permanent]", count: 0
    assert_select "turbo-frame[id^='task-publication-'][src]", count: 0
    assert_select "turbo-frame[id^='task-timeline-inspection-']", 0
    assert_select "#task-workspace-announcement[role='status'][aria-live='polite']", 1
    assert_operator response.body.index('id="workspace-summary"'), :<,
                    response.body.index('id="workspace-primary-result"')
    %w[Canonical\ action Action\ availability State\ quality].each { |label| refute_includes response.body, label }
    assert_select "#workspace-dependencies", 0
    refute_includes response.body, "provider_reported_cost"
    refute_includes response.body, "agent_start"
    refute_includes response.body, "agent_end"
    refute_includes response.body, stage_dir(@project, "1-inbox").to_s
  end

  test "a failed publication source degrades only that panel" do
    original = Task.instance_method(:publication)
    Task.define_method(:publication) { |cache: nil| raise Errno::EIO, "publication unavailable" }

    get task_path(@project, @slug)

    assert_response :success
    assert_select "#workspace-publication", 0, "no publication panel without a worktree or PR"
    assert_select "#workspace-primary-result[data-primary-artifact='idea.md']", 1
    assert_select ".advanced form", minimum: 1
  ensure
    Task.define_method(:publication, original) if original
  end

  test "finished tasks lead with code changes while active tasks keep output first" do
    original_publication = Task.instance_method(:publication)
    original_worktree = Task.instance_method(:worktree?)
    panel = publication_fixture
    Task.define_method(:publication) { |cache: nil| panel }
    Task.define_method(:worktree?) { true }

    get task_path(@project, @slug)
    assert_response :success
    assert_select "#workspace-publication", 1
    body = response.body
    assert_operator body.index('id="workspace-primary-result"'), :<, body.index('id="workspace-publication"'),
                    "an active task shows its current output before code changes"
    assert_operator body.index('id="task-state"'), :<, body.index('id="workspace-primary-result"')

    folder = stage_dir(@project, "9-done").join(@slug)
    FileUtils.mv(stage_dir(@project, "1-inbox").join(@slug), folder)
    Hive::TaskMeta.rewrite(folder.to_s, completed_at: Time.now.utc)
    get task_path(@project, @slug, source: "archive")
    assert_response :success
    assert_select "#workspace-publication", 1
    assert_select "turbo-frame[id^='task-publication-'][refresh='morph']", 1
    body = response.body
    assert_operator body.index('id="workspace-publication"'), :<, body.index('id="workspace-primary-result"'),
                    "a finished task leads with its delivered changes"
    assert_select "#workspace-publication", text: /Open/, minimum: 1
    assert_select "#workspace-publication", text: /Merged/, count: 0
  ensure
    Task.define_method(:publication, original_publication) if original_publication
    Task.define_method(:worktree?, original_worktree) if original_worktree
  end

  test "timeline endpoint pages material events and expands bounded noise groups" do
    folder = stage_dir(@project, "1-inbox").join(@slug)
    records = 205.times.map do |index|
      {
        "event_id" => "material-#{index}", "event_type" => "stage_enter",
        "ts" => (Time.utc(2026, 8, 12, 12) + index).iso8601,
        "stage" => "1-inbox", "source" => "controller"
      }
    end
    records.concat(25.times.map do |index|
      {
        "event_id" => "noise-#{index}", "event_type" => "heartbeat",
        "ts" => (Time.utc(2026, 8, 12, 13) + index).iso8601,
        "stage" => "1-inbox", "source" => "runtime_receipt"
      }
    end)
    folder.join("events.jsonl").write(
      records.map { |record| JSON.generate(record) }.join("\n") + "\n"
    )

    get task_path(@project, @slug)
    assert_response :success
    assert_select "#workspace-timeline", 0,
                  "raw chronology belongs only to the audit endpoint"

    get "/tasks/#{@project}/#{@slug}/timeline.json"
    assert_response :success
    first = JSON.parse(response.body)
    assert_equal 200, first.fetch("records").length
    assert first.fetch("truncated")
    refute_nil first.fetch("older_cursor")
    assert_equal 25, first.dig("noise_groups", 0, "count")

    get "/tasks/#{@project}/#{@slug}/timeline.json",
        params: { cursor: first.fetch("older_cursor") }
    assert_response :success
    older = JSON.parse(response.body)
    assert_equal 5, older.fetch("records").length
    assert_nil older["older_cursor"]

    get "/tasks/#{@project}/#{@slug}/timeline.json",
        params: { raw_cursor: first.dig("noise_groups", 0, "raw_cursor") }
    assert_response :success
    raw = JSON.parse(response.body)
    assert_equal 20, raw.fetch("records").length
    assert raw.fetch("truncated")

    get task_timeline_path(@project, @slug), params: { cursor: first.fetch("older_cursor") }
    assert_response :success
    assert_select "turbo-frame[id^='task-timeline-inspection-']", 1
    assert_select ".timeline-inspection", 1
    assert_select "a[href='#workspace-timeline'][data-turbo-frame='_top']",
                  text: "Return to current timeline"

    get "/tasks/#{@project}/#{@slug}/timeline.json",
        params: { cursor: "#{first.fetch('older_cursor')}x" }
    assert_response :unprocessable_entity
  end

  test "publication refresh performs at most one fixed remote read" do
    sign_in!(token: "github-session-token")
    panel = publication_fixture
    original_publication = Task.instance_method(:publication)
    Task.define_method(:publication) { |cache: nil| panel }
    cache = Object.new
    refreshes = []
    cache.define_singleton_method(:refresh) do |identity, &block|
      refreshes << [ identity, block.call ]
    end
    api = Object.new
    remote_calls = []
    api.define_singleton_method(:pull_request) do |**kwargs|
      remote_calls << kwargs
      panel.dig("remote", "observation")
    end

    with_replaced_singleton_method(
      Hive::TaskWorkspace::PublicationCache, :new, ->(**) { cache }
    ) do
      with_replaced_singleton_method(GithubApi, :new, ->(*) { api }) do
        post task_publication_path(@project, @slug)
      end
    end

    assert_response :success
    assert_equal 1, refreshes.length
    assert_equal 1, remote_calls.length
    assert_equal "github.com/acme/demo", remote_calls.first.fetch(:repository)
    assert_select "turbo-frame[id^='task-publication-']", 1
    assert_select "form[data-turbo-frame^='task-publication-']", 1
    assert_select "a[href=?]", "https://github.com/acme/demo", text: "github.com/acme/demo"
    assert_select "a[href=?]", "https://github.com/acme/demo/tree/#{@slug}", text: @slug
    assert_select "a[href=?]", "https://github.com/acme/demo/commit/#{'a' * 40}", text: "a" * 12
  ensure
    Task.define_method(:publication, original_publication) if original_publication
  end

  test "publication refresh is CSRF protected and unavailable for archives" do
    previous = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true
    post task_publication_path(@project, @slug)
    assert_response :unprocessable_entity
    ActionController::Base.allow_forgery_protection = previous

    folder = stage_dir(@project, "9-done").join(@slug)
    FileUtils.mv(stage_dir(@project, "1-inbox").join(@slug), folder)
    Hive::TaskMeta.rewrite(folder.to_s, completed_at: Time.now.utc)
    post task_publication_path(@project, @slug, source: "archive")
    assert_response :unprocessable_entity
    assert_match(/read-only/, response.body)
  ensure
    ActionController::Base.allow_forgery_protection = previous if previous != nil
  end

  private

  def move_task_to_plan!
    source = stage_dir(@project, "1-inbox").join(@slug)
    destination = stage_dir(@project, "3-plan").join(@slug)
    destination.dirname.mkpath
    FileUtils.mv(source, destination)
    destination.join("plan.md").write("# Plan\n\n## Tests\n\nRun focused tests.\n\n<!-- WAITING -->\n")
  end

  def seed_gated_review!
    folder = stage_dir(@project, "3-plan").join(@slug)
    native = Hive::Task.new(folder.to_s)
    plan = File.read(native.state_file)
    store = Hive::PlanReview::Store.new(task_folder: native.folder)
    manifest = store.create_review!(Hive::PlanReview::Record.new(
      "schema" => "hive-plan-review", "schema_version" => 1, "kind" => "manifest",
      "review_id" => "pr-#{'a' * 64}", "prior_review_id" => nil, "task_id" => native.id.to_s,
      "task_generation" => Hive::PlanReview::Identity.task_generation(native),
      "plan_digest" => Digest::SHA256.hexdigest(plan), "policy_fingerprint" => "b" * 64,
      "computed_level" => "standard", "effective_level" => "standard", "created_at" => Time.current.iso8601
    ))
    cfg = Hive::Config.load(native.project_root)
    policy = store.write_review_artifact!(review_id: manifest.review_id, basename: "policy.json", json: true,
      content: { "configuration_fingerprint" => Hive::PlanReview::Policy.configuration_fingerprint(cfg) })
    input = store.write_review_artifact!(review_id: manifest.review_id, basename: "input-plan.md", content: plan)
    finding = Hive::PlanReview::Finding.new(plan_review_finding("gated_auto", "Require absent sidecars", 1, "1").except("fingerprint"))
    record = manifest.to_h.merge(
      "kind" => "projection", "version" => 1, "candidate_plan_digest" => nil,
      "state" => "awaiting_decision", "outcome" => nil, "attempt_ids" => [], "current_attempt_id" => nil,
      "coverage" => [], "findings" => [ finding.to_h ], "decisions" => [], "routes" => [], "blockers" => [],
      "artifacts" => { "policy" => policy, "primary_input" => input },
      "required_action" => Hive::PlanReview::Clearance.action_for(finding), "degradation_reason" => nil,
      "execution_allowed" => false, "updated_at" => manifest["created_at"]
    )
    store.publish_current!(record, expected_version: nil)
    store
  end

  def plan_review_details_fixture
    summary = {
      "applicable" => true, "review_id" => "pr-#{'a' * 64}", "version" => 4,
      "observation_digest" => "e" * 64, "task_generation" => "generation-1",
      "plan_digest" => "f" * 64, "policy_fingerprint" => "b" * 64,
      "computed_level" => "mandatory", "effective_level" => "mandatory",
      "state" => "awaiting_decision", "outcome" => nil, "degraded" => false,
      "degradation_reason" => nil, "attempt_count" => 2,
      "current_attempt_id" => "pra-#{'9' * 64}",
      "coverage_counts" => {
        "requested" => 0, "completed" => 2, "failed" => 1,
        "unsupported" => 0, "waived" => 0
      },
      "finding_counts" => {
        "open" => 2, "approved" => 0, "answered" => 0, "incorporated" => 0,
        "verified" => 0, "resolved" => 0, "waived" => 0, "declined" => 0, "total" => 2,
        "open_gated" => 1, "open_manual" => 1, "fyi" => 0
      },
      "blockers" => [ { "owner" => "operator", "reason" => "manual finding" } ],
      "blocker_owner" => "operator", "blocker_reason" => "manual finding",
      "required_action" => "answer manual plan finding", "retry_at" => nil,
      "routes" => [], "artifacts" => {},
      "freshness" => { "status" => "current", "reason" => nil },
      "execution_allowed" => false
    }
    findings = [
      plan_review_finding("gated_auto", "Approve the compatibility boundary", 1, "1"),
      plan_review_finding("manual", "Choose the rollback boundary", 2, "2")
    ]
    coverage = [
      plan_review_coverage("whole_document", "completed", "3"),
      plan_review_coverage("adversarial", "completed", "4"),
      plan_review_coverage("security", "failed", "5", required: false)
    ]
    routes = [
      {
        "role" => "adversarial",
        "requested" => {
          "provider" => "grok-build", "model" => "grok-4.6", "family" => "grok",
          "effort" => "high", "route" => "native"
        },
        "actual" => {
          "provider" => "grok-build", "model" => "grok-4.6", "family" => "grok",
          "effort" => "high", "route" => "native"
        },
        "outcome" => "success", "capability_result" => "present",
        "independence_verified" => true
      }
    ]
    {
      "summary" => summary.merge("routes" => routes), "coverage" => coverage,
      "findings" => findings, "routes" => routes,
      "artifacts" => [
        {
          "name" => "primary_result", "path" => "reviews/current/result.json",
          "sha256" => "6" * 64, "bytes" => 42, "format" => "json",
          "content" => "{\"summary\":\"current critique\"}\n"
        }
      ]
    }
  end

  def plan_review_finding(classification, title, order, digest_character)
    {
      "fingerprint" => "prf-#{digest_character * 64}", "source" => "whole_document",
      "classification" => classification, "risk" => "high", "title" => title,
      "description" => "Resolve this exact finding before execution.",
      "evidence" => {
        "path" => "plan.md", "start_line" => order, "end_line" => order,
        "anchor_digest" => digest_character * 64
      },
      "lifecycle" => "open", "display_order" => order
    }
  end

  def plan_review_coverage(name, status, digest_character, required: true)
    {
      "name" => name, "required" => required, "status" => status,
      "fingerprint" => "prc-#{digest_character * 64}",
      "reason" => status == "failed" ? "provider unavailable" : nil
    }
  end

  def with_replaced_instance_method(receiver, name, replacement)
    original = receiver.instance_method(name)
    visibility = if receiver.private_method_defined?(name)
      :private
    elsif receiver.protected_method_defined?(name)
      :protected
    else
      :public
    end
    receiver.define_method(name, replacement)
    receiver.send(visibility, name)
    yield
  ensure
    receiver.define_method(name, original)
    receiver.send(visibility, name)
  end

  def publication_fixture
    identity = {
      "repository" => "github.com/acme/demo", "number" => 42,
      "expected_head" => "a" * 40
    }
    observation = {
      "repository" => identity.fetch("repository"), "number" => 42,
      "url" => "https://github.com/acme/demo/pull/42", "state" => "OPEN",
      "is_draft" => false, "title" => "Ship", "body" => "Body",
      "base_branch" => "main", "head_oid" => "a" * 40,
      "head_matches" => true, "head_branch_present" => true,
      "checks" => [], "checks_truncated" => false
    }
    local = {
      "state" => "current", "repository" => identity.fetch("repository"),
      "branch" => @slug, "expected_branch" => @slug, "base_branch" => "main",
      "base_oid" => "b" * 40, "head_oid" => "a" * 40,
      "base_state" => "ancestor", "dirty" => false, "commits" => [],
      "commits_truncated" => false,
      "push" => { "state" => "pushed", "tracking_oid" => "a" * 40,
                  "ahead" => 0, "behind" => 0 }
    }
    pr = {
      "state" => "current", "reference" => "pr.md",
      "url" => observation.fetch("url"), "repository" => identity.fetch("repository"),
      "number" => 42, "declared_head_oid" => "a" * 40,
      "title" => "Ship", "body" => "Body", "truncated" => false, "conflicts" => []
    }
    remote = {
      "state" => "current", "cache_state" => "fresh", "refresh_state" => "idle",
      "observation" => observation, "observed_at" => "2026-08-12T12:00:00Z",
      "refreshed_at" => "2026-08-12T12:00:00Z", "retry_at" => nil,
      "diagnostics" => []
    }
    {
      "state" => "current", "records" => [], "local" => local,
      "pull_request" => pr, "remote" => remote,
      "publication_state" => "open",
      "refresh" => { "eligible" => true, "reason" => nil, "identity" => identity },
      "diagnostics" => [], "truncated" => false
    }
  end

  def media_fixture!(folder)
    media_dir = folder.join("media")
    media_dir.mkpath
    File.binwrite(media_dir.join("01-home.png"), png_bytes)
    File.binwrite(media_dir.join("demo.gif"), gif_bytes)
    write_media_manifest(folder, {
      "schema" => 1,
      "status" => "captured",
      "surface" => "ui",
      "items" => [
        {
          "file" => "01-home.png",
          "type" => "still",
          "caption" => "Home page after load",
          "screenote_url" => "https://screenote.test/shot"
        },
        {
          "file" => "demo.gif",
          "type" => "gif",
          "caption" => "Dark mode toggle",
          "screenote_url" => nil,
          "screenote_skipped_reason" => "Screenote is not connected; run `hive connect screenote`."
        }
      ]
    })
  end

  def write_media_manifest(folder, manifest)
    media_dir = folder.join("media")
    media_dir.mkpath
    media_dir.join("manifest.json").write("#{JSON.pretty_generate(manifest)}\n")
  end

  def png_bytes
    [ 137, 80, 78, 71, 13, 10, 26, 10 ].pack("C*") + "fake-png-body"
  end

  def jpg_bytes
    [ 0xFF, 0xD8, 0xFF, 0xE0 ].pack("C*") + "fake-jpg-body"
  end

  def gif_bytes
    "GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02D\x01\x00;".b
  end
end
