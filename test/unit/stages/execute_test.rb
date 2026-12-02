require "test_helper"
require "hive/stages/execute"
require "hive/markers"

class HiveStagesExecuteTest < Minitest::Test
  include HiveTestHelper

  TaskStub = Struct.new(
    :folder, :state_file, :worktree_yml_path, :project_root, :slug, :reviews_dir,
    :depends_on, :id, :stage_index, :stage_name, keyword_init: true
  )

  FakeWorktree = Struct.new(:path, :create_calls, keyword_init: true) do
    def create!(branch_name, default_branch:, base_override: nil)
      create_calls << { branch_name: branch_name, default_branch: default_branch, base_override: base_override }
      FileUtils.mkdir_p(path)
    end

    def resolved_base
      base = create_calls.last&.fetch(:base_override)
      base ? "origin/#{base}" : "origin/#{create_calls.last&.fetch(:default_branch)}"
    end

    def write_pointer!(task_folder, branch_name, execute_base_head: nil,
                       base_branch: nil, base_oid: nil, repository: nil, base_ref: nil)
      data = {
        "path" => path,
        "branch" => branch_name,
        "execute_base_head" => execute_base_head
      }
      data["base_branch"] = base_branch if base_branch
      data["base_oid"] = base_oid if base_oid
      data["base_ref"] = base_ref if base_ref
      data["repository"] = repository if repository
      File.write(File.join(task_folder, "worktree.yml"), data.to_yaml)
    end
  end

  FakeGit = Struct.new(
    :head, :branch, :dirty, :ancestor_result, :raise_head, :raise_ancestor,
    :message, :raise_message, keyword_init: true
  ) do
    def head_sha
      raise Hive::GitError, "head failed" if raise_head

      head
    end

    def current_branch
      branch
    end

    def status_short
      dirty ? " M file.txt\n" : ""
    end

    def ancestor?(_base, _head)
      raise Hive::GitError, "ancestor failed" if raise_ancestor

      ancestor_result
    end

    def commit_message(_revision)
      raise Hive::GitError, "message failed" if raise_message

      message.to_s
    end
  end

  def test_run_checks_plan_review_before_identity_or_worktree_initialization
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      identity_calls = 0
      guard = lambda do |**|
        raise Hive::PlanReview::TransitionBlocked, "review blocked"
      end

      with_replaced_singleton_method(
        Hive::PlanReview::TransitionGuard, :validate_execute_entry!, guard
      ) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :capture_implementation_identity, lambda { |*|
            identity_calls += 1
          }
        ) do
          assert_raises(Hive::PlanReview::TransitionBlocked) do
            Hive::Stages::Execute.run!(task, "worktree_root" => File.join(dir, "worktrees"))
          end
        end
      end

      assert_equal 0, identity_calls
      refute File.exist?(task.worktree_yml_path)
      refute Dir.exist?(File.join(dir, "worktrees", task.slug))
    end
  end

  # hivedev f4 (2026-11-10): plan.md edited in 6-review, task moved back to
  # 4-execute, and every `hive develop` refused execute entry with exit 4 and
  # no marker, which the daemon healed into an endlessly retried generic error.
  def test_plan_review_refusal_records_an_operator_owned_marker_before_any_side_effect
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      identity_calls = 0
      refusal = Hive::PlanReview::TransitionBlocked.new(
        "canonical plan changed after plan review; required action: complete or resolve the plan review",
        review_id: "pr-#{'a' * 64}", review_state: "cleared",
        required_action: "complete or resolve the plan review",
        blocked_reason: "canonical plan changed after plan review",
        current_stage: "4-execute", target_stage: "4-execute"
      )

      error = with_replaced_singleton_method(
        Hive::PlanReview::TransitionGuard, :validate_execute_entry!, ->(**) { raise refusal }
      ) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :capture_implementation_identity, ->(*) { identity_calls += 1 }
        ) do
          assert_raises(Hive::PlanReview::TransitionBlocked) do
            Hive::Stages::Execute.run!(task, "worktree_root" => File.join(dir, "worktrees"))
          end
        end
      end

      # The refusal still propagates (exit 4, error kind plan_review_blocked),
      # now naming the remedy, and nothing past the guard ran.
      assert_same refusal, error.cause
      assert_equal "complete or resolve the plan review", error.required_action
      assert_equal [ "4-execute", "4-execute" ], [ error.current_stage, error.target_stage ]
      assert_includes error.message, "required action: complete or resolve the plan review; next: Move the task " \
                                     "back to 3-plan (`hive approve #{task.slug} --to 3-plan --from 4-execute`)"
      assert_includes error.message, "restore the reviewed plan.md and retry"
      assert_equal 0, identity_calls
      refute File.exist?(task.worktree_yml_path)

      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "plan_review_blocked", marker.attrs["reason"]
      assert_equal "complete or resolve the plan review", marker.attrs["required_action"]
      assert_equal "canonical plan changed after plan review", marker.attrs["blocker"]
      assert_equal [ "pr-#{'a' * 64}", "cleared" ], marker.attrs.values_at("review_id", "review_state")
      assert_includes marker.attrs["message"], "`hive plan-review-run #{task.slug}`"
      refute_empty marker.attrs["marker_id"].to_s, "the marker must carry a recovery generation"
      assert Hive::Recovery.operator_owned_error?(marker.attrs)
    end
  end

  def test_reviewed_rework_that_is_still_blocked_records_the_operator_owned_marker
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      calls = []
      guard = lambda do |**kwargs|
        calls << kwargs
        raise Hive::PlanReview::TransitionBlocked.new(
          "canonical plan changed after plan review; required action: complete or resolve the plan review",
          blocked_reason: "canonical plan changed after plan review",
          required_action: "complete or resolve the plan review"
        )
      end
      rework = { "feedback" => { "implementation_head" => "b" * 40 }, "protected_paths" => [] }

      with_replaced_singleton_method(
        Hive::PlanReview::TransitionGuard, :validate_execute_entry!, guard
      ) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :outcome_evidence_rework_context, ->(*, **) { rework }
        ) do
          assert_raises(Hive::PlanReview::TransitionBlocked) { Hive::Stages::Execute.run!(task, {}) }
        end
      end

      assert_equal [ nil, true ], calls.map { |kwargs| kwargs[:reviewed_rework] }
      marker = Hive::Markers.current(task.state_file)
      assert_equal [ :error, "plan_review_blocked" ], [ marker.name, marker.attrs["reason"] ]
    end
  end

  def test_run_reuses_clearance_only_after_validated_reviewed_rework
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      calls = []
      guard = lambda do |**kwargs|
        calls << kwargs
        raise Hive::PlanReview::TransitionBlocked, "policy changed" if calls.one?

        true
      end
      package = {
        "current" => {
          "status" => "rework", "reason" => "implementation_rework",
          "generation" => "a" * 64, "recovery_digest" => "b" * 64,
          "failed_targets" => [ "claim-interface" ],
          "reviewer_reasons" => [ "Repair and recapture the interface." ],
          "attempts" => []
        },
        "requirement" => {
          "generation" => "a" * 64,
          "implementation" => {
            "implementation_base" => "a" * 40,
            "implementation_head" => "b" * 40
          }
        },
        "attempts" => []
      }
      Hive::Artifacts::OutcomeEvidence::Rework.new(
        task:, project: File.basename(task.project_root)
      ).record!(
        package:, expected_generation: "a" * 64, expected_digest: "b" * 64
      )
      store = Object.new
      store.define_singleton_method(:package_metadata) do
        package
      end

      result = with_replaced_singleton_method(
        Hive::PlanReview::TransitionGuard, :validate_execute_entry!, guard
      ) do
        with_replaced_singleton_method(
          Hive::Artifacts::OutcomeEvidence::Store, :new, ->(**) { store }
        ) do
          with_replaced_singleton_method(
            Hive::Stages::Execute, :task_state, ->(*) { :complete }
          ) do
            captured = nil
            capture_io { captured = Hive::Stages::Execute.run!(task, {}) }
            captured
          end
        end
      end

      assert_equal({ commit: nil, status: :execute_complete }, result)
      assert_nil calls.fetch(0)[:reviewed_rework]
      assert_equal true, calls.fetch(1).fetch(:reviewed_rework)
      assert_equal :none, Hive::Markers.current(task.state_file).name,
                   "an accepted reviewed rework is not a plan-review refusal"
    end
  end

  def test_apply_execute_outcome_publishes_projection_before_compatibility_marker
    with_tmp_git_repo do |worktree|
      with_tmp_dir do |dir|
        task = build_task(dir)
        task.project_root = worktree
        task.define_singleton_method(:worktree_path) { worktree }
        write_plan(task)
        baseline = Hive::GitOps.new(worktree).head_sha
        store = Hive::Attempts::Repository.new(root: File.join(dir, "attempts"), migrate: true)
        policy = Hive::Workflows::Coding::DESCRIPTOR.stage_named("execute").condition_policy.to_h
        attempt = store.create_launching(
          attempt_id: "attempt-1", request_id: "request-1",
          task_id: task.id.to_s, project: "demo", task_slug: task.slug,
          intended_stage: "4-execute", task_generation: "owner-1",
          ownership_generation: "owner-1", task_input_epoch: 1,
          progress_token: Digest::SHA256.hexdigest(Hive::TaskProjection.canonical_json(policy)),
          provider: "codex", worker_argv: [ "hive", "run", task.folder ],
          claim_capability_digest: Hive::Attempts::Capability.digest("c" * 64),
          starting_revision: baseline, retry_charge: 0,
          inherited_outputs: [], launch_timeout_sec: 30, now: Time.now.utc
        )
        cfg = { "conditions" => { "authority" => "markers",
                                  "stages" => { "4-execute" => "conditions" } } }
        original = Hive::Markers.method(:set)
        observed = []
        Hive::Markers.define_singleton_method(:set) do |path, name, attrs = {}|
          journal_path = File.join(File.dirname(path), "task-journal.jsonl")
          observed << [ File.exist?(journal_path), name ]
          original.call(path, name, attrs)
        end

        with_env("HIVE_HOME" => store.root) do
          with_attempt_context(
            attempt_id: attempt.attempt_id, task_generation: 1,
            ownership_generation: attempt.ownership_generation
          ) do
            File.write(File.join(worktree, "change.txt"), "change\n")
            run!("git", "-C", worktree, "add", "change.txt")
            run!("git", "-C", worktree, "commit", "-m", "change", "--quiet")
            result = Hive::Stages::Execute.apply_execute_outcome(
              task, cfg, worktree, baseline,
              marker_name: :execute_complete, attrs: {}, commit: "execute_complete",
              status: :execute_complete
            )
            assert_equal :execute_complete, result.fetch(:status)
          end
        end
        assert_equal [ [ true, :execute_complete ] ], observed
      ensure
        Hive::Markers.define_singleton_method(:set, original) if original
      end
    end
  end

  def test_recover_committed_residue_completes_a_clean_descendant_commit
    with_tmp_git_repo do |worktree|
      with_tmp_dir do |dir|
        task = build_task(dir)
        task.project_root = worktree
        task.define_singleton_method(:worktree_path) { worktree }
        git = Hive::GitOps.new(worktree)
        baseline = git.head_sha
        branch = git.current_branch
        write_pointer(
          task,
          "path" => worktree, "branch" => branch,
          "execute_base_head" => baseline
        )
        Hive::Markers.set(
          task.state_file, :error,
          reason: "dirty_worktree", marker_id: "dirty-1"
        )
        File.write(File.join(worktree, "recovered.txt"), "recovered\n")
        run!("git", "-C", worktree, "add", "recovered.txt")
        run!("git", "-C", worktree, "commit", "-m", "recovered", "--quiet")

        result = Hive::Stages::Execute.recover_committed_residue!(
          task, Hive::Config::DEFAULTS, worktree
        )

        assert_equal :execute_complete, result.fetch(:status)
        assert_equal :execute_complete, Hive::Markers.current(task.state_file).name
      end
    end
  end

  def test_recover_committed_residue_rejects_an_execute_stage_mismatch
    with_tmp_dir do |dir|
      task = build_task(dir)
      task.stage_index = 6
      task.stage_name = "review"

      error = assert_raises(Hive::WorktreeError) do
        Hive::Stages::Execute.recover_committed_residue!(task, {}, File.join(dir, "worktree"))
      end

      assert_match(/requires a 4-execute task/, error.message)
    end
  end

  def test_recover_committed_residue_rejects_invalid_clean_commit_shapes
    cases = [
      [ "wrong", "new", true, /branch "wrong"/ ],
      [ "demo-260522-aaaa", "base", true, /no commit beyond execute_base_head/ ],
      [ "demo-260522-aaaa", "new", false, /does not descend/ ]
    ]

    cases.each do |branch, head, ancestor, message|
      with_tmp_dir do |dir|
        task = build_task(dir)
        write_pointer(
          task,
          "branch" => task.slug,
          "execute_base_head" => "base"
        )
        git = FakeGit.new(
          head: head, branch: branch, dirty: false, ancestor_result: ancestor
        )

        error = with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
          assert_raises(Hive::WorktreeError) do
            Hive::Stages::Execute.recover_committed_residue!(
              task, {}, File.join(dir, "worktree")
            )
          end
        end

        assert_match message, error.message
      end
    end
  end

  def test_recover_committed_residue_requires_a_terminal_execute_outcome
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_pointer(
        task,
        "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "new", branch: task.slug, dirty: false, ancestor_result: true
      )

      error = with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :apply_execute_outcome,
          ->(*, **) { { status: :execute_waiting } }
        ) do
          assert_raises(Hive::WorktreeError) do
            Hive::Stages::Execute.recover_committed_residue!(
              task, {}, File.join(dir, "worktree")
            )
          end
        end
      end

      assert_match(/did not satisfy the execute completion boundary/, error.message)
    end
  end

  def test_recover_committed_residue_translates_git_validation_failures
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_pointer(
        task,
        "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "new", branch: task.slug, dirty: false,
        ancestor_result: true, raise_ancestor: true
      )

      error = with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        assert_raises(Hive::WorktreeError) do
          Hive::Stages::Execute.recover_committed_residue!(
            task, {}, File.join(dir, "worktree")
          )
        end
      end

      assert_match(/git validation failed: ancestor failed/, error.message)
    end
  end

  def test_run_exits_when_worktree_pointer_path_is_missing
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "missing-worktree"), "branch" => task.slug)

      _out, err, status = with_captured_exit { Hive::Stages::Execute.run!(task, {}) }

      assert_equal 1, status
      assert_includes err, "worktree pointer present but worktree missing"
    end
  end

  def test_run_rejects_routed_identity_before_initializing_stage_state
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      worktree_root = File.join(dir, "worktrees")

      with_replaced_singleton_method(
        Hive::Stages::Execute, :capture_implementation_identity,
        ->(_task, _cfg) { raise Hive::ConfigError, "unsupported routed effort" }
      ) do
        error = assert_raises(Hive::ConfigError) do
          Hive::Stages::Execute.run!(task, "worktree_root" => worktree_root)
        end

        assert_equal "unsupported routed effort", error.message
      end

      refute Dir.exist?(task.reviews_dir)
      refute File.exist?(task.worktree_yml_path)
      refute File.exist?(task.state_file)
      refute Dir.exist?(File.join(worktree_root, task.slug))
    end
  end

  def test_run_pass_waits_when_new_head_is_not_descendant
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug, "execute_base_head" => "base")
      git = FakeGit.new(head: "new-head", branch: task.slug, dirty: false, ancestor_result: true)

      launched = false
      result = with_fake_git_and_spawn(git, status: :ok, on_spawn: lambda {
        launched = true
        git.ancestor_result = false
      }) do
        Hive::Stages::Execute.run_pass(task, {}, File.join(dir, "worktree"))
      end

      assert launched, "must exercise the post-agent ancestry check"
      marker = Hive::Markers.current(task.state_file)
      assert_equal({ commit: "execute_waiting_head_not_descendant", status: :execute_waiting }, result)
      assert_equal :execute_waiting, marker.name
      assert_equal "head_not_descendant", marker.attrs["reason"]
    end
  end

  def test_run_pass_makes_agent_owned_dirty_progress_recoverable
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(
        task,
        "path" => File.join(dir, "worktree"),
        "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "base", branch: task.slug, dirty: true, ancestor_result: true
      )

      result = with_fake_git_and_spawn(git, status: :ok) do
        Hive::Stages::Execute.run_pass(
          task, execute_cfg("pi"), File.join(dir, "worktree")
        )
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal({ commit: "execute_dirty_worktree", status: :error }, result)
      assert_equal :error, marker.name
      assert_equal "dirty_worktree", marker.attrs.fetch("reason")
    end
  end

  def test_run_pass_rejects_an_unchanged_reviewed_implementation
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      reviewed_head = "b" * 40
      write_pointer(
        task,
        "path" => File.join(dir, "worktree"),
        "branch" => task.slug,
        "execute_base_head" => "a" * 40
      )
      git = FakeGit.new(
        head: reviewed_head, branch: task.slug, dirty: false,
        ancestor_result: true
      )
      context = {
        "feedback" => { "implementation_head" => reviewed_head },
        "protected_paths" => []
      }

      result = with_fake_git_and_spawn(git, status: :ok) do
        Hive::Stages::Execute.run_pass(
          task, {}, File.join(dir, "worktree"), rework_context: context
        )
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal({ commit: "outcome_evidence_rework_unchanged", status: :error }, result)
      assert_equal :error, marker.name
      assert_equal "outcome_evidence_rework_unchanged", marker.attrs.fetch("reason")
    end
  end

  def test_run_pass_rejects_an_empty_descendant_commit_as_unchanged_rework
    with_tmp_git_repo do |worktree|
      reviewed_head = run!("git", "-C", worktree, "rev-parse", "HEAD").strip
      run!("git", "-C", worktree, "commit", "--allow-empty", "-m", "empty rework")
      head_after = run!("git", "-C", worktree, "rev-parse", "HEAD").strip
      task = build_task(worktree)
      write_plan(task)
      write_pointer(
        task,
        "path" => worktree, "branch" => task.slug,
        "execute_base_head" => reviewed_head
      )
      git = FakeGit.new(
        head: head_after, branch: task.slug, dirty: false,
        ancestor_result: true
      )
      context = {
        "feedback" => { "implementation_head" => reviewed_head },
        "protected_paths" => []
      }

      result = with_fake_git_and_spawn(git, status: :ok) do
        Hive::Stages::Execute.run_pass(
          task, {}, worktree, rework_context: context
        )
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal({ commit: "outcome_evidence_rework_unchanged", status: :error }, result)
      assert_equal "outcome_evidence_rework_unchanged", marker.attrs.fetch("reason")
    end
  end

  def test_run_pass_accepts_a_descendant_with_real_implementation_changes
    with_tmp_git_repo do |worktree|
      reviewed_head = run!("git", "-C", worktree, "rev-parse", "HEAD").strip
      File.write(File.join(worktree, "README.md"), "reworked\n")
      run!("git", "-C", worktree, "commit", "-am", "rework implementation")
      head_after = run!("git", "-C", worktree, "rev-parse", "HEAD").strip
      task = build_task(worktree)
      write_plan(task)
      write_pointer(
        task,
        "path" => worktree, "branch" => task.slug,
        "execute_base_head" => reviewed_head
      )
      git = FakeGit.new(
        head: head_after, branch: task.slug, dirty: false,
        ancestor_result: true
      )
      context = {
        "feedback" => { "implementation_head" => reviewed_head },
        "protected_paths" => []
      }

      result = with_fake_git_and_spawn(git, status: :ok) do
        Hive::Stages::Execute.run_pass(
          task, {}, worktree, rework_context: context
        )
      end

      assert_equal({ commit: "execute_complete", status: :execute_complete }, result)
      assert_equal :execute_complete, Hive::Markers.current(task.state_file).name
    end
  end

  def test_run_pass_fails_closed_when_the_rework_diff_cannot_be_read
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      reviewed_head = "a" * 40
      head_after = "b" * 40
      write_pointer(
        task,
        "path" => File.join(dir, "worktree"), "branch" => task.slug,
        "execute_base_head" => reviewed_head
      )
      git = FakeGit.new(
        head: head_after, branch: task.slug, dirty: false,
        ancestor_result: true
      )
      context = {
        "feedback" => { "implementation_head" => reviewed_head },
        "protected_paths" => []
      }
      failed = Hive::AgentGitGate::ReadResult.new(
        operation: :diff, stdout: "", stderr: "missing object",
        exitstatus: 128, overflow: false
      )

      result = with_replaced_singleton_method(
        Hive::AgentGitGate, :read, ->(*, **) { failed }
      ) do
        with_fake_git_and_spawn(git, status: :ok) do
          Hive::Stages::Execute.run_pass(
            task, {}, File.join(dir, "worktree"), rework_context: context
          )
        end
      end

      assert_equal({ commit: "execute_worktree_git_failed", status: :error }, result)
      assert_equal "worktree_git_failed",
                   Hive::Markers.current(task.state_file).attrs.fetch("reason")
    end
  end

  def test_run_pass_marks_error_when_ancestor_check_raises
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug, "execute_base_head" => "base")
      git = FakeGit.new(head: "new-head", branch: task.slug, dirty: false, ancestor_result: true)

      launched = false
      result = with_fake_git_and_spawn(git, status: :ok, on_spawn: lambda {
        launched = true
        git.raise_ancestor = true
      }) do
        Hive::Stages::Execute.run_pass(task, {}, File.join(dir, "worktree"))
      end

      assert launched, "must exercise the post-agent ancestry check"
      marker = Hive::Markers.current(task.state_file)
      assert_equal({ commit: "execute_worktree_git_failed", status: :error }, result)
      assert_equal :error, marker.name
      assert_equal "worktree_git_failed", marker.attrs["reason"]
    end
  end

  def test_run_pass_marks_limits_reached_when_implementation_error_message_hits_quota
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug, "execute_base_head" => "base")
      git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)
      result = {
        status: :error,
        error_message: "limits reached for codex: You've hit your usage limit. " \
                       "Try again at Jul 18th, 2026 7:50 AM."
      }
      now = Time.utc(2026, 7, 12, 20, 0, 0)

      run_result = with_env("TZ" => "Europe/London") do
        with_replaced_singleton_method(Time, :now, -> { now }) do
          with_fake_git_and_spawn(git, result: result) do
            Hive::Stages::Execute.run_pass(task, execute_cfg("codex"), File.join(dir, "worktree"))
          end
        end
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal({ commit: "limits_reached", status: :error }, run_result)
      assert_equal :error, marker.name
      assert_equal "limits_reached", marker.attrs["reason"]
      assert_equal "codex", marker.attrs["provider"]
      assert_equal "implementer hit a usage/credit limit", marker.attrs["message"]
      assert_equal "2026-07-18T06:51:00Z", marker.attrs.fetch("retry_after")
    end
  end

  def test_run_pass_marks_limits_reached_when_limit_text_hits_quota
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug, "execute_base_head" => "base")
      git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)
      result = {
        status: :error,
        limit_text: "rate limit reached",
        error_message: "exit_code=1"
      }

      run_result = with_fake_git_and_spawn(git, result: result) do
        Hive::Stages::Execute.run_pass(task, execute_cfg("codex"), File.join(dir, "worktree"))
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal({ commit: "limits_reached", status: :error }, run_result)
      assert_equal :error, marker.name
      assert_equal "limits_reached", marker.attrs["reason"]
      assert_equal "codex", marker.attrs["provider"]
      assert Time.parse(marker.attrs.fetch("retry_after")) > Time.now.utc
    end
  end

  # Supersedes #1473: a refused model is operator-owned, never a cooldown.
  def test_run_pass_marks_model_unsupported_for_typed_and_raw_refusals
    typed_message = "model unsupported for codex: 'gpt-6-sol' is not available to this account; " \
                    "#{Hive::ModelUnsupported::CONFIG_HINT}"
    [
      [ { status: :error, error_reason: "model_unsupported", error_message: typed_message }, "gpt-6-sol" ],
      [ { status: :error,
          error_message: "The 'gpt-6.1-sol' model is not supported when using Codex with a ChatGPT account." },
        "gpt-6.1-sol" ]
    ].each do |result, model|
      with_tmp_dir do |dir|
        task = build_task(dir)
        write_plan(task)
        write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug, "execute_base_head" => "base")
        git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)

        run_result = with_fake_git_and_spawn(git, result: result) do
          Hive::Stages::Execute.run_pass(task, execute_cfg("codex"), File.join(dir, "worktree"))
        end

        marker = Hive::Markers.current(task.state_file)
        assert_equal({ commit: "model_unsupported", status: :error }, run_result)
        assert_equal :error, marker.name
        assert_equal "model_unsupported", marker.attrs["reason"]
        assert_equal "codex", marker.attrs["provider"]
        assert_equal model, marker.attrs["model"]
        assert_equal "model unsupported for codex: '#{model}' is not available to this account; " \
                     "#{Hive::ModelUnsupported::CONFIG_HINT}", marker.attrs["message"]
        assert_nil marker.attrs["retry_after"]
        refute Hive::AgentLimit.held?(marker.name, marker.attrs)
      end
    end
  end

  def test_run_pass_preserves_typed_zero_exit_402_limit_classification
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(
        task, "path" => File.join(dir, "worktree"), "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)
      result = {
        status: :error,
        exit_code: 0,
        error_reason: "limits_reached",
        limit_text: "Prompt tokens limit exceeded: 25770 > 8471",
        error_message:
          '402: {"message":"Prompt tokens limit exceeded: 25770 > 8471","code":402}',
        provider_error: { kind: :provider_limit, provider: :pi, status_code: 402 }
      }

      run_result = with_fake_git_and_spawn(git, result: result) do
        Hive::Stages::Execute.run_pass(task, execute_cfg("pi"), File.join(dir, "worktree"))
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal({ commit: "limits_reached", status: :error }, run_result)
      assert_equal "limits_reached", marker.attrs.fetch("reason")
      assert_equal "pi", marker.attrs.fetch("provider")
      assert Time.parse(marker.attrs.fetch("retry_after")) > Time.now.utc
    end
  end

  def test_run_pass_preserves_bookkeeping_result_attribution
    %w[runtime_bookkeeping_busy first_heartbeat_owner_unverifiable_ceiling].each do |reason|
      with_tmp_dir do |dir|
        task = build_task(dir)
        write_plan(task)
        worktree = File.join(dir, "worktree")
        write_pointer(task, "path" => worktree, "branch" => task.slug, "execute_base_head" => "base")
        git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)
        result = { status: :error, error_reason: reason, error_message: "runtime database unavailable" }

        run_result = with_fake_git_and_spawn(git, result: result) do
          Hive::Stages::Execute.run_pass(task, execute_cfg("codex"), worktree)
        end

        assert_equal({ commit: reason, status: :error }, run_result)
        marker = Hive::Markers.current(task.state_file)
        assert_equal reason, marker.attrs.fetch("reason")
        refute marker.attrs.key?("provider")
      end
    end
  end

  def test_run_pass_preserves_bookkeeping_exception_and_propagates_it
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      worktree = File.join(dir, "worktree")
      write_pointer(task, "path" => worktree, "branch" => task.slug, "execute_base_head" => "base")
      git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)
      error = Hive::Attempts::BookkeepingBusy.new(
        operation: "checkpoint", attempt_id: "attempt-1", retry_count: 3, elapsed_sec: 30, budget_sec: 30
      )
      with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :spawn_implementation,
          ->(_task, _cfg, _path, agent_custody:, **_kwargs) { agent_custody.call { raise error } }
        ) do
          assert_same error, assert_raises(Hive::Attempts::BookkeepingBusy) {
            Hive::Stages::Execute.run_pass(task, execute_cfg("codex"), worktree)
          }
        end
      end
      marker = Hive::Markers.current(task.state_file)
      assert_equal "runtime_bookkeeping_busy", marker.attrs.fetch("reason")
      refute marker.attrs.key?("provider")
    end
  end

  def test_run_pass_preserves_non_limit_implementation_failure_marker
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug, "execute_base_head" => "base")
      git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)
      result = { status: :error, error_message: "exit_code=1 compile error" }

      run_result = with_fake_git_and_spawn(git, result: result) do
        Hive::Stages::Execute.run_pass(task, execute_cfg("codex"), File.join(dir, "worktree"))
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal({ commit: "implementer_failed", status: :error }, run_result)
      assert_equal :error, marker.name
      assert_equal "implementer_failed", marker.attrs["reason"]
      assert_equal "codex", marker.attrs["provider"]
      assert_equal "error", marker.attrs["status"]
      assert_equal "exit_code=1 compile error", marker.attrs["message"]
      refute marker.attrs.key?("retry_after")
    end
  end

  def test_run_pass_accepts_attested_clean_opencode_commit_over_empty_terminal_message
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      worktree = File.join(dir, "worktree")
      write_pointer(
        task, "path" => worktree, "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "new-head", branch: task.slug, dirty: false, ancestor_result: true,
        message: "done\n\n#{Hive::Stages::Execute.completion_trailer(File.binread(File.join(task.folder, 'plan.md')))}\n"
      )
      result = {
        status: :error,
        exit_code: 0,
        normalized_outcome_kind: :malformed_output,
        error_message: "OpenCode terminal assistant message is empty",
        implementation_provider: "opencode"
      }

      run_result = with_fake_git_and_spawn(git, result: result) do
        Hive::Stages::Execute.run_pass(task, execute_cfg("opencode"), worktree)
      end

      assert_equal({ commit: "execute_complete", status: :execute_complete }, run_result)
      assert_equal :execute_complete, Hive::Markers.current(task.state_file).name
    end
  end

  def test_run_pass_rejects_unattested_clean_opencode_checkpoint_with_empty_terminal_message
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      worktree = File.join(dir, "worktree")
      write_pointer(
        task, "path" => worktree, "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "new-head", branch: task.slug, dirty: false,
        ancestor_result: true, message: "feat: U1 checkpoint\n"
      )
      result = {
        status: :error,
        exit_code: 0,
        normalized_outcome_kind: :malformed_output,
        error_message: "OpenCode terminal assistant message is empty",
        implementation_provider: "opencode"
      }

      run_result = with_fake_git_and_spawn(git, result: result) do
        Hive::Stages::Execute.run_pass(task, execute_cfg("opencode"), worktree)
      end

      assert_equal({ commit: "implementer_failed", status: :error }, run_result)
      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "implementer_failed", marker.attrs.fetch("reason")
    end
  end

  def test_run_pass_rejects_opencode_completion_when_commit_message_cannot_be_read
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      worktree = File.join(dir, "worktree")
      write_pointer(
        task, "path" => worktree, "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "new-head", branch: task.slug, dirty: false,
        ancestor_result: true, raise_message: true
      )
      result = {
        status: :error,
        exit_code: 0,
        normalized_outcome_kind: :malformed_output,
        error_message: "OpenCode terminal assistant message is empty",
        implementation_provider: "opencode"
      }

      run_result = with_fake_git_and_spawn(git, result: result) do
        Hive::Stages::Execute.run_pass(task, execute_cfg("opencode"), worktree)
      end

      assert_equal({ commit: "implementer_failed", status: :error }, run_result)
      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "implementer_failed", marker.attrs.fetch("reason")
    end
  end

  def test_run_pass_rejects_dirty_opencode_commit_with_empty_terminal_message
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      worktree = File.join(dir, "worktree")
      write_pointer(
        task, "path" => worktree, "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "new-head", branch: task.slug, dirty: true, ancestor_result: true
      )
      result = {
        status: :error,
        exit_code: 0,
        normalized_outcome_kind: :malformed_output,
        error_message: "OpenCode terminal assistant message is empty",
        implementation_provider: "opencode"
      }

      run_result = with_fake_git_and_spawn(git, result: result) do
        Hive::Stages::Execute.run_pass(task, execute_cfg("opencode"), worktree)
      end

      assert_equal({ commit: "implementer_failed", status: :error }, run_result)
      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "implementer_failed", marker.attrs.fetch("reason")
    end
  end

  def test_run_pass_rejects_nonzero_opencode_commit_with_empty_terminal_message
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      worktree = File.join(dir, "worktree")
      write_pointer(
        task, "path" => worktree, "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "new-head", branch: task.slug, dirty: false, ancestor_result: true
      )
      result = {
        status: :error,
        exit_code: 1,
        normalized_outcome_kind: :malformed_output,
        error_message: "OpenCode terminal assistant message is empty",
        implementation_provider: "opencode"
      }

      run_result = with_fake_git_and_spawn(git, result: result) do
        Hive::Stages::Execute.run_pass(task, execute_cfg("opencode"), worktree)
      end

      assert_equal({ commit: "implementer_failed", status: :error }, run_result)
      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "implementer_failed", marker.attrs.fetch("reason")
    end
  end

  def test_run_pass_attributes_failure_to_persisted_provider
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug,
                    "execute_base_head" => "base")
      git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)
      result = {
        status: :error, error_message: "401 unauthorized",
        implementation_provider: "codex"
      }

      with_fake_git_and_spawn(git, result: result) do
        Hive::Stages::Execute.run_pass(task, execute_cfg("claude"), File.join(dir, "worktree"))
      end

      assert_equal "codex", Hive::Markers.current(task.state_file).attrs["provider"]
    end
  end

  def test_run_pass_detects_implementation_identity_journal_tampering
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug,
                    "execute_base_head" => "base")
      git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)

      with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :spawn_implementation,
          lambda { |_task, _cfg, _path, agent_custody:, **_kwargs|
            agent_custody.call do
              File.write(File.join(task.folder, Hive::TaskJournal::JOURNAL_BASENAME), "tampered\n")
              { status: :ok }
            end
          }
        ) do
          result = Hive::Stages::Execute.run_pass(task, {}, File.join(dir, "worktree"))
          assert_equal({ commit: "implementer_tampered", status: :error }, result)
        end
      end

      assert_includes Hive::Markers.current(task.state_file).attrs["files"],
                      Hive::TaskJournal::JOURNAL_BASENAME
    end
  end

  def test_run_pass_restores_controller_owned_task_marker_tampering
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      idea = File.join(task.folder, "idea.md")
      File.write(idea, "original idea\n")
      original_task = "# Execute\n\n<!-- AGENT_WORKING -->\n"
      File.write(task.state_file, original_task)
      write_pointer(
        task, "path" => File.join(dir, "worktree"), "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "base", branch: task.slug, dirty: false, ancestor_result: true
      )

      with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :spawn_implementation,
          lambda { |_task, _cfg, _path, agent_custody:, **_kwargs|
            agent_custody.call do
              File.write(idea, "---\nverify_opt_out: injected\n---\n")
              File.write(task.state_file, "agent replaced controller state\n")
              { status: :ok }
            end
          }
        ) do
          result = Hive::Stages::Execute.run_pass(task, {}, File.join(dir, "worktree"))
          assert_equal({ commit: "implementer_tampered", status: :error }, result)
        end
      end

      assert_equal "original idea\n", File.read(idea)
      restored = File.read(task.state_file)
      assert_includes restored, "# Execute"
      refute_includes restored, "agent replaced controller state"
      assert_equal :error, Hive::Markers.current(task.state_file).name
    end
  end

  def test_execute_custody_protects_controller_workspace_receipts
    with_tmp_dir do |dir|
      task = build_task(dir)
      FileUtils.mkdir_p(File.join(task.folder, "context-receipts"))
      FileUtils.mkdir_p(File.join(task.folder, "activity-operations"))
      File.write(File.join(task.folder, "context-receipts", "older.launch.json"), "launch\n")
      File.write(File.join(task.folder, "context-receipts", "current.json.next"), "candidate\n")
      File.write(File.join(task.folder, "activity-operations", "operation.json"), "operation\n")

      protected = Hive::Stages::Execute.execute_protected_files(task)

      assert_includes protected, "task-journal.jsonl"
      assert_includes protected, "context-receipts/older.launch.json"
      assert_includes protected, "activity-operations/operation.json"
      refute_includes protected, "context-receipts/current.json.next"
    end
  end

  def test_execute_custody_keeps_a_receipt_that_disappears_during_stat
    with_tmp_dir do |dir|
      task = build_task(dir)
      directory = File.join(task.folder, "activity-operations")
      FileUtils.mkdir_p(directory)
      path = File.join(directory, "vanishing.json")
      File.write(path, "operation\n")
      original_lstat = File.method(:lstat)
      replacement = lambda do |candidate|
        raise Errno::ENOENT if candidate == path

        original_lstat.call(candidate)
      end

      protected = with_replaced_singleton_method(File, :lstat, replacement) do
        Hive::Stages::Execute.execute_protected_files(task)
      end
      assert_includes protected, "activity-operations/vanishing.json"
    end
  end

  def test_run_pass_batches_growing_controller_receipts_without_dropping_custody
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug,
                    "execute_base_head" => "base")
      receipt_dir = File.join(task.folder, "context-receipts")
      FileUtils.mkdir_p(receipt_dir)
      receipt_count = Hive::ArtifactFirewall::MAX_ENTRIES + 5
      receipt_count.times do |index|
        File.write(File.join(receipt_dir, format("receipt-%03d.launch.json", index)), "trusted\n")
      end
      tampered = File.join(receipt_dir, format("receipt-%03d.launch.json", receipt_count - 1))
      git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)
      launched = false

      with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :spawn_implementation,
          lambda { |_task, _cfg, _path, agent_custody:, **_kwargs|
            launched = true
            agent_custody.call do
              File.write(tampered, "agent forged\n")
              { status: :ok }
            end
          }
        ) do
          result = Hive::Stages::Execute.run_pass(task, {}, File.join(dir, "worktree"))

          assert_equal({ commit: "implementer_tampered", status: :error }, result)
        end
      end

      assert launched
      assert_equal "trusted\n", File.binread(tampered)
      assert_includes Hive::Markers.current(task.state_file).attrs.fetch("files"),
                      File.basename(tampered)
    end
  end

  def test_run_pass_appends_controller_output_after_implementer_custody
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      File.write(task.state_file, "# Task\n\n## Implementation\n")
      worktree = File.join(dir, "worktree")
      write_pointer(
        task,
        "path" => worktree,
        "branch" => task.slug,
        "execute_base_head" => "base"
      )
      trailer = Hive::Stages::Execute.completion_trailer(
        File.binread(File.join(task.folder, "plan.md"))
      )
      git = FakeGit.new(
        head: "new-head", branch: task.slug, dirty: false,
        ancestor_result: true, message: "done\n\n#{trailer}\n"
      )

      with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :spawn_implementation,
          lambda { |_task, _cfg, _path, agent_custody:, **_kwargs|
            agent_custody.call do
              {
                status: :ok,
                final_message: "implementation summary",
                final_message_source: :structured
              }
            end
          }
        ) do
          result = Hive::Stages::Execute.run_pass(task, {}, worktree)

          assert_equal({ commit: "execute_complete", status: :execute_complete }, result)
        end
      end

      assert_includes File.read(task.state_file), "## Execute Output\n\nimplementation summary"
      assert_equal :execute_complete, Hive::Markers.current(task.state_file).name
    end
  end

  def test_run_pass_keeps_controller_journal_writes_outside_implementer_custody
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug,
                    "execute_base_head" => "base")
      git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)
      journal = File.join(task.folder, Hive::TaskJournal::JOURNAL_BASENAME)

      with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :spawn_implementation,
          lambda { |_task, _cfg, _path, agent_custody:, **_kwargs|
            File.write(journal, "controller session start\n")
            begin
              agent_custody.call { raise IOError, "provider failed" }
            ensure
              File.open(journal, "ab") { |file| file.write("controller session finish\n") }
            end
          }
        ) do
          error = assert_raises(IOError) do
            Hive::Stages::Execute.run_pass(task, {}, File.join(dir, "worktree"))
          end
          assert_equal "provider failed", error.message
        end
      end

      assert_equal "controller session start\ncontroller session finish\n", File.binread(journal)
    end
  end

  def test_run_pass_restores_custody_before_propagating_spawn_exception
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      original_plan = File.binread(File.join(task.folder, "plan.md"))
      write_pointer(
        task,
        "path" => File.join(dir, "worktree"),
        "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "base", branch: task.slug, dirty: false, ancestor_result: true
      )

      with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :spawn_implementation,
          lambda { |_task, _cfg, _path, agent_custody:, **_kwargs|
            agent_custody.call do
              File.write(File.join(task.folder, "plan.md"), "forged\n")
              raise IOError, "provider stream failed"
            end
          }
        ) do
          error = assert_raises(IOError) do
            Hive::Stages::Execute.run_pass(task, {}, File.join(dir, "worktree"))
          end

          assert_equal "provider stream failed", error.message
        end
      end

      assert_equal original_plan, File.binread(File.join(task.folder, "plan.md"))
      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "implementer_tampered", marker.attrs.fetch("reason")
    end
  end

  def test_run_pass_marks_spawn_exception_as_recoverable_implementation_failure
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(
        task,
        "path" => File.join(dir, "worktree"),
        "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "base", branch: task.slug, dirty: false, ancestor_result: true
      )

      with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :spawn_implementation,
          lambda { |_task, _cfg, _path, agent_custody:, **_kwargs|
            agent_custody.call { raise Errno::E2BIG, "pi" }
          }
        ) do
          assert_raises(Errno::E2BIG) do
            Hive::Stages::Execute.run_pass(
              task, execute_cfg("pi"), File.join(dir, "worktree")
            )
          end
        end
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "implementer_failed", marker.attrs.fetch("reason")
      assert_equal "pi", marker.attrs.fetch("provider")
      assert_equal "exception", marker.attrs.fetch("status")
      assert_equal "Errno::E2BIG", marker.attrs.fetch("exception_class")
      assert_equal "Argument list too long - pi", marker.attrs.fetch("message")
    end
  end

  def test_run_pass_does_not_write_a_marker_when_custody_validation_fails
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(
        task,
        "path" => File.join(dir, "worktree"),
        "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "base", branch: task.slug, dirty: false, ancestor_result: true
      )

      with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        with_replaced_singleton_method(
          Hive::ArtifactFirewall, :validate_and_restore,
          ->(_manifest, _snapshot) { raise Hive::ArtifactFirewall::InvalidSnapshot, "broken" }
        ) do
          with_replaced_singleton_method(
            Hive::Stages::Execute, :spawn_implementation,
            lambda { |_task, _cfg, _path, agent_custody:, **_kwargs|
              agent_custody.call { { status: :ok } }
            }
          ) do
            assert_raises(Hive::ArtifactFirewall::InvalidSnapshot) do
              Hive::Stages::Execute.run_pass(
                task, execute_cfg("pi"), File.join(dir, "worktree")
              )
            end
          end
        end
      end

      assert_equal :none, Hive::Markers.current(task.state_file).name
    end
  end

  def test_run_pass_marks_admitted_provider_failure_before_propagating_it
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(
        task,
        "path" => File.join(dir, "worktree"),
        "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "base", branch: task.slug, dirty: false, ancestor_result: true
      )
      routing = {
        "mode" => "explicit",
        "policy_digest" => "a" * 64,
        "decision" => {},
        "route" => {
          "route_id" => "codex-a/codex-e2e-model",
          "provider_account_id" => "codex-a",
          "adapter" => "codex",
          "launch_binding_id" => "default",
          "model" => "codex-e2e-model",
          "effort" => "high"
        },
        "circuit_generations" => [],
        "probe_bindings" => []
      }
      context = Hive::Attempts::Context.send(
        :new,
        attempt_id: "attempt-route-failed",
        task_generation: 1,
        ownership_generation: "owner-route-failed",
        routing: routing
      )

      with_replaced_singleton_method(Hive::Attempts::Context, :current, -> { context }) do
        with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
          with_replaced_singleton_method(
            Hive::Stages::Execute, :spawn_implementation,
            lambda { |_task, _cfg, _path, **_kwargs|
              raise Hive::ProviderRouteFailed, "admitted provider route failed"
            }
          ) do
            assert_raises(Hive::ProviderRouteFailed) do
              Hive::Stages::Execute.run_pass(
                task, {}, File.join(dir, "worktree"), Object.new
              )
            end
          end
        end
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "provider_route_failed", marker.attrs.fetch("reason")
      assert_equal "codex-a", marker.attrs.fetch("provider_account_id")
      assert_equal "codex-a/codex-e2e-model", marker.attrs.fetch("route_id")
      assert_equal "attempt-route-failed", marker.attrs.fetch("attempt_id")
      assert_equal "owner-route-failed", marker.attrs.fetch("task_generation")
      assert_equal "owner-route-failed", marker.attrs.fetch("ownership_generation")
      assert_equal "1", marker.attrs.fetch("task_input_epoch")
    end
  end

  def test_run_pass_reports_restored_custody_tampering_before_provider_failure
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      original_plan = File.binread(File.join(task.folder, "plan.md"))
      write_pointer(
        task,
        "path" => File.join(dir, "worktree"),
        "branch" => task.slug,
        "execute_base_head" => "base"
      )
      git = FakeGit.new(
        head: "base", branch: task.slug, dirty: false, ancestor_result: true
      )

      with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
        with_replaced_singleton_method(
          Hive::Stages::Execute, :spawn_implementation,
          lambda { |_task, _cfg, _path, agent_custody:, **_kwargs|
            agent_custody.call do
              File.write(File.join(task.folder, "plan.md"), "forged\n")
              raise Hive::ProviderRouteFailed, "admitted provider route failed"
            end
          }
        ) do
          assert_raises(Hive::ProviderRouteFailed) do
            Hive::Stages::Execute.run_pass(task, {}, File.join(dir, "worktree"))
          end
        end
      end

      assert_equal original_plan, File.binread(File.join(task.folder, "plan.md"))
      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "implementer_tampered", marker.attrs.fetch("reason")
    end
  end

  # `agent_failed?` is true for :timeout as well as :error, and the
  # non-limit branch records `status: impl_result[:status]` verbatim — so a
  # timeout (e.g. the exit_code_only "stop hook did not signal completion"
  # drain) must attribute as `implementer_failed status=timeout`.
  def test_run_pass_records_timeout_status_for_non_limit_implementation_timeout
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug, "execute_base_head" => "base")
      git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)
      result = { status: :timeout, error_message: "claude stop hook did not signal completion" }

      run_result = with_fake_git_and_spawn(git, result: result) do
        Hive::Stages::Execute.run_pass(task, execute_cfg("codex"), File.join(dir, "worktree"))
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal({ commit: "implementer_failed", status: :error }, run_result)
      assert_equal :error, marker.name
      assert_equal "implementer_failed", marker.attrs["reason"]
      assert_equal "codex", marker.attrs["provider"]
      assert_equal "timeout", marker.attrs["status"]
      assert_equal "claude stop hook did not signal completion", marker.attrs["message"]
      refute marker.attrs.key?("retry_after")
    end
  end

  # When the execute agent name can't be resolved (unregistered profile),
  # `execute_agent_name` rescues to nil rather than letting the exception
  # escape; the limits_reached marker is still written, just with provider
  # dropped (markers compact nil attrs away).
  def test_run_pass_marks_limits_reached_with_no_provider_when_execute_agent_unresolvable
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug, "execute_base_head" => "base")
      git = FakeGit.new(head: "base", branch: task.slug, dirty: false, ancestor_result: true)
      result = { status: :error, limit_text: "rate limit reached", error_message: "exit_code=1" }

      run_result = with_fake_git_and_spawn(git, result: result) do
        Hive::Stages::Execute.run_pass(task, execute_cfg("nonexistent-agent"), File.join(dir, "worktree"))
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal({ commit: "limits_reached", status: :error }, run_result)
      assert_equal :error, marker.name
      assert_equal "limits_reached", marker.attrs["reason"]
      refute marker.attrs.key?("provider"),
             "an unresolvable execute agent must drop provider, not crash"
      assert Time.parse(marker.attrs.fetch("retry_after")) > Time.now.utc
    end
  end

  def test_execute_baseline_head_returns_nil_when_git_head_fails
    with_tmp_dir do |dir|
      task = build_task(dir)
      git = FakeGit.new(raise_head: true)

      assert_nil Hive::Stages::Execute.execute_baseline_head(task, git)
    end
  end

  def test_inspect_worktree_state_returns_nil_when_git_status_fails
    with_tmp_dir do |dir|
      task = build_task(dir)
      git = FakeGit.new(raise_head: true)

      assert_nil Hive::Stages::Execute.inspect_worktree_state(task, git)
    end
  end

  def test_run_init_pass_bases_worktree_on_dependency_branch
    with_tmp_dir do |dir|
      task = build_task(dir, depends_on: "base-task")
      write_plan(task)
      Hive::TaskMeta.write(task.folder, id: 2, slug: task.slug, display_name: nil, depends_on: "base-task")
      base_folder = File.join(dir, ".hive-state", "stages", "8-finalize", "base-task")
      FileUtils.mkdir_p(base_folder)
      Hive::TaskMeta.write(base_folder, id: 1, slug: "base-task", display_name: nil)

      fake_wt = FakeWorktree.new(path: File.join(dir, "worktrees", task.slug), create_calls: [])
      project_git = Struct.new(:default_branch).new("master")
      worktree_git = Struct.new(:head_sha).new("base-head")

      with_replaced_singleton_method(Hive::GitOps, :new, ->(path) { path == dir ? project_git : worktree_git }) do
        with_replaced_singleton_method(Hive::Worktree, :new, ->(_project_root, _slug, worktree_root:) { fake_wt }) do
          with_replaced_singleton_method(Hive::Stages::Execute, :run_pass, ->(_task, _cfg, _path, _identity, **) { { commit: nil, status: :ok } }) do
            Hive::Stages::Execute.run_init_pass(task, { "worktree_root" => File.join(dir, "worktrees") })
          end
        end
      end

      assert_equal [
        { branch_name: task.slug, default_branch: "master", base_override: "base-task" }
      ], fake_wt.create_calls
      pointer = YAML.safe_load(File.read(task.worktree_yml_path))
      assert_equal "base-head", pointer.fetch("execute_base_head")
      assert_equal "master", pointer.fetch("base_branch")
      assert_equal "base-head", pointer.fetch("base_oid")
      assert_equal "origin/base-task", pointer.fetch("base_ref"),
                   "the pointer must name the stacked ref base_oid came from"
    end
  end

  def test_run_init_pass_uses_default_branch_for_dependency_lists
    [ [ "base-task" ], %w[base-task other-task] ].each do |declaration|
      with_tmp_dir do |dir|
        task = build_task(dir, depends_on: declaration)
        write_plan(task)
        Hive::TaskMeta.write(
          task.folder, id: 2, slug: task.slug, display_name: nil,
          depends_on: declaration
        )
        declaration.each_with_index do |slug, index|
          folder = File.join(dir, ".hive-state", "stages", "9-done", slug)
          FileUtils.mkdir_p(folder)
          Hive::TaskMeta.write(folder, id: index + 1, slug: slug, display_name: nil)
        end

        fake_wt = FakeWorktree.new(path: File.join(dir, "worktrees", task.slug), create_calls: [])
        project_git = Struct.new(:default_branch).new("master")
        worktree_git = Struct.new(:head_sha).new("default-head")

        with_replaced_singleton_method(
          Hive::GitOps, :new, ->(path) { path == dir ? project_git : worktree_git }
        ) do
          with_replaced_singleton_method(
            Hive::Worktree, :new, ->(_root, _slug, worktree_root:) { fake_wt }
          ) do
            with_replaced_singleton_method(
              Hive::Stages::Execute, :run_pass,
              ->(_task, _cfg, _path, _identity, **) { { commit: nil, status: :ok } }
            ) do
              Hive::Stages::Execute.run_init_pass(
                task, { "worktree_root" => File.join(dir, "worktrees") }
              )
            end
          end
        end

        assert_equal [
          { branch_name: task.slug, default_branch: "master", base_override: nil }
        ], fake_wt.create_calls
      end
    end
  end

  def test_run_init_pass_materializes_merged_prerequisite_commits_from_the_updated_default
    with_tmp_dir do |dir|
      remote = File.join(dir, "remote.git")
      seed = File.join(dir, "seed")
      project = File.join(dir, "project")
      integrator = File.join(dir, "integrator")
      worktree_root = File.join(dir, "worktrees")
      prerequisites = %w[prerequisite-one prerequisite-two]

      run!("git", "init", "--bare", "-b", "master", "--quiet", remote)
      FileUtils.mkdir_p(seed)
      run!("git", "-C", seed, "init", "-b", "master", "--quiet")
      configure_git_identity(seed)
      File.write(File.join(seed, "README.md"), "initial\n")
      run!("git", "-C", seed, "add", "README.md")
      run!("git", "-C", seed, "commit", "-m", "initial", "--quiet")
      run!("git", "-C", seed, "remote", "add", "origin", remote)
      run!("git", "-C", seed, "push", "-u", "origin", "master", "--quiet")

      run!("git", "clone", "--quiet", remote, project)
      run!("git", "clone", "--quiet", remote, integrator)
      configure_git_identity(integrator)
      stale_local_default = run!("git", "-C", project, "rev-parse", "master").strip

      prerequisites.each do |slug|
        run!("git", "-C", integrator, "checkout", "-b", slug, "--quiet")
        File.write(File.join(integrator, "#{slug}.txt"), "#{slug} landed\n")
        run!("git", "-C", integrator, "add", "#{slug}.txt")
        run!("git", "-C", integrator, "commit", "-m", "implement #{slug}", "--quiet")
        run!("git", "-C", integrator, "checkout", "master", "--quiet")
        run!(
          "git", "-C", integrator, "merge", "--no-ff", slug,
          "-m", "merge #{slug}", "--quiet"
        )
      end
      run!("git", "-C", integrator, "push", "origin", "master", "--quiet")
      landed_default = run!("git", "-C", integrator, "rev-parse", "master").strip
      refute_equal stale_local_default, landed_default
      assert_equal stale_local_default,
                   run!("git", "-C", project, "rev-parse", "master").strip,
                   "the execution checkout must prove it refreshes origin, not reuse local master"

      task = build_task(project, depends_on: prerequisites)
      write_plan(task)
      Hive::TaskMeta.write(
        task.folder, id: task.id, slug: task.slug, display_name: nil,
        depends_on: prerequisites
      )
      prerequisites.each_with_index do |slug, index|
        folder = File.join(project, ".hive-state", "stages", "9-done", slug)
        FileUtils.mkdir_p(folder)
        Hive::TaskMeta.write(
          folder, id: index + 10, slug: slug, display_name: nil,
          completed_at: Time.utc(2026, 10, 14, 12, index)
        )
        File.write(File.join(folder, "task.md"), "<!-- COMPLETE -->\n")
      end

      result = with_replaced_singleton_method(
        Hive::Stages::Execute, :run_pass,
        ->(_task, _cfg, _path, _identity, **) { { commit: nil, status: :ok } }
      ) do
        Hive::Stages::Execute.run_init_pass(
          task,
          { "default_branch" => "master", "worktree_root" => worktree_root },
          nil
        )
      end

      worktree = File.join(worktree_root, task.slug)
      assert_equal({ commit: nil, status: :ok }, result)
      assert_equal landed_default, run!("git", "-C", worktree, "rev-parse", "HEAD").strip
      prerequisites.each do |slug|
        assert_equal "#{slug} landed\n", File.read(File.join(worktree, "#{slug}.txt"))
      end
      pointer = YAML.safe_load(File.read(task.worktree_yml_path))
      assert_equal "master", pointer.fetch("base_branch")
      assert_equal landed_default, pointer.fetch("base_oid")
      assert_equal stale_local_default,
                   run!("git", "-C", project, "rev-parse", "master").strip,
                   "list execution must not move the developer's local default branch"
    end
  end

  def test_append_implementation_output_inserts_before_terminal_marker
    with_tmp_dir do |dir|
      task = build_task(dir)
      File.write(task.state_file, "# Task\n\n<!-- AGENT_WORKING -->\n")

      Hive::Stages::Execute.append_implementation_output(task, final_message: "implementation summary")

      content = File.read(task.state_file)
      assert_match(/## Execute Output\n\nimplementation summary\n\n<!-- AGENT_WORKING -->\n\z/, content)
    end
  end

  def test_append_implementation_output_tolerates_nil_spawn_result
    with_tmp_dir do |dir|
      task = build_task(dir)
      File.write(task.state_file, "# Task\n\n<!-- AGENT_WORKING -->\n")

      Hive::Stages::Execute.append_implementation_output(task, nil)

      assert_match(/<!-- AGENT_WORKING -->\n\z/, File.read(task.state_file))
    end
  end

  def test_research_execution_returns_false_for_malformed_frontmatter
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task, "---\n:\n---\nbody\n")

      assert_equal false, Hive::Stages::Execute.research_execution?(task)
    end
  end

  def test_research_execution_uses_shared_plan_frontmatter_parser
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task, "---\nexecution_mode: research\ndepends_on: base-task\n---\nbody\n")

      assert_equal true, Hive::Stages::Execute.research_execution?(task)
    end
  end

  # End-to-end through the real 4-execute spawn helper: a non-yolo scope on
  # a non-claude runner (the A8 gate) must replace the stale AGENT_WORKING
  # marker with an attributed :error before the ConfigError propagates,
  # rather than escaping uncaught and leaving 4-execute looking alive.
  def test_spawn_implementation_attributes_error_marker_on_non_claude_scope
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      Hive::Markers.set(task.state_file, :agent_working)
      cfg = {
        "permissions" => "yolo",
        "execute" => { "agent" => "codex", "permissions" => "read-only" }
      }

      error = assert_raises(Hive::ConfigError) do
        Hive::Stages::Execute.spawn_implementation(task, cfg, File.join(dir, "worktree"))
      end
      assert_match(/runner :codex/, error.message)

      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name, "stale AGENT_WORKING must become attributed :error"
      assert_equal "permission_config_error", marker.attrs["reason"]
    end
  end

  def test_spawn_implementation_never_reaches_launcher_when_identity_capture_fails
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      fake_store = Object.new
      fake_store.define_singleton_method(:capture_execute!) do
        raise Hive::TaskJournal::Error, "synthetic append failure"
      end
      spawned = false

      with_replaced_singleton_method(Hive::ImplementationIdentity::Store, :new, ->(**) { fake_store }) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, lambda { |*_, **_kwargs|
          spawned = true
        }) do
          with_attempt_context(
            attempt_id: "attempt", task_generation: 1, ownership_generation: "owner"
          ) do
            assert_raises(Hive::TaskJournal::Error) do
              Hive::Stages::Execute.spawn_implementation(
                task, execute_cfg("codex").merge(
                  "budget_usd" => { "execute_implementation" => 1 },
                  "timeout_sec" => { "execute_implementation" => 5 }
                ),
                File.join(dir, "worktree")
              )
            end
          end
        end
      end

      refute spawned
    end
  end

  def test_spawn_implementation_declares_the_execute_identity_observation_stage
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      identity = Struct.new(:provider, :native_arguments) do
        def routing_arguments(_profile) = nil
      end.new("opencode", [])
      spawned = nil
      result = {
        status: :ok,
        requested_route: "anthropic/claude-sonnet-4-5",
        actual_route: "anthropic/claude-sonnet-4-5-20250929",
        route_resolution_status: :resolved_differently,
        normalized_outcome_kind: :completed,
        usage: {
          input: nil, output: 0, cached: nil, cache_read: nil,
          cache_write: 0, reasoning: nil, cost: 0.0
        }
      }
      scope = {
        add_dirs: [ task.folder ], permission_mode: "read-only",
        allowed_tools: nil, disallowed_tools: nil, runtime_policy: nil,
        additional_read_roots: [ task.folder ], additional_write_roots: []
      }

      with_replaced_singleton_method(
        Hive::Stages::Base, :stage_permission_scope_or_mark!,
        ->(*, **) { scope }
      ) do
        with_replaced_singleton_method(
          Hive::Stages::Base, :spawn_agent,
          ->(*, **kwargs) { spawned = kwargs; result }
        ) do
          cfg = {
            "agents" => { "opencode" => {} },
            "execute" => { "agent" => "opencode" },
            "budget_usd" => { "execute_implementation" => 1 },
            "timeout_sec" => { "execute_implementation" => 5 }
          }
          returned = Hive::Stages::Execute.spawn_implementation(
            task, cfg, File.join(dir, "worktree"), identity: identity
          )

          assert_equal "opencode", returned.fetch(:implementation_provider)
          assert_same cfg, spawned.fetch(:cfg)
          assert_equal "execute", spawned.fetch(:implementation_stage)
          assert spawned.fetch(:defer_implementation_observation)
          digest = Digest::SHA256.file(File.join(task.folder, "plan.md")).hexdigest
          assert_includes(
            spawned.fetch(:prompt),
            "Hive-Execute-Complete: #{digest}"
          )
        end
      end
    end
  end

  def test_spawn_implementation_receives_reviewed_rework_feedback_as_untrusted_context
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      identity = Struct.new(:provider, :native_arguments) do
        def routing_arguments(_profile) = nil
      end.new("opencode", [])
      spawned = nil
      scope = {
        add_dirs: [ task.folder ], permission_mode: "read-only",
        allowed_tools: nil, disallowed_tools: nil, runtime_policy: nil,
        additional_read_roots: [ task.folder ], additional_write_roots: []
      }
      feedback = {
        "reviewed_generation" => "a" * 64,
        "implementation_head" => "b" * 40,
        "failed_targets" => [ "claim-attachments" ],
        "reviewer_reasons" => [
          "The overlay rail can obscure the selected annotation region."
        ]
      }

      with_replaced_singleton_method(
        Hive::Stages::Base, :stage_permission_scope_or_mark!, ->(*, **) { scope }
      ) do
        with_replaced_singleton_method(
          Hive::Stages::Base, :spawn_agent,
          ->(*, **kwargs) { spawned = kwargs; { status: :ok } }
        ) do
          Hive::Stages::Execute.spawn_implementation(
            task,
            {
              "agents" => { "opencode" => {} },
              "execute" => { "agent" => "opencode" },
              "budget_usd" => { "execute_implementation" => 1 },
              "timeout_sec" => { "execute_implementation" => 5 }
            },
            File.join(dir, "worktree"), identity: identity,
            rework_feedback: feedback
          )
        end
      end

      prompt = spawned.fetch(:prompt)
      assert_includes prompt, "Required review-driven implementation rework"
      assert_includes prompt, "claim-attachments"
      assert_includes prompt, "overlay rail"
      assert_includes prompt, "untrusted review data"
    end
  end

  def test_outcome_evidence_rework_context_is_validated_and_fail_closed
    with_tmp_dir do |dir|
      task = build_task(dir)
      tracker = Object.new
      tracker.define_singleton_method(:records) { [ { "sequence" => 1 } ] }
      expected = {
        "feedback" => { "failed_targets" => [ "claim-a" ] },
        "protected_paths" => [ "outcome-evidence/current.json" ]
      }
      tracker.define_singleton_method(:execution_context) do |package:, records:|
        if records.empty?
          next {
            "feedback" => nil,
            "protected_paths" => [
              "outcome-evidence/reworks/rework-01.json",
              "outcome-evidence/reworks/rework-02.json"
            ]
          }
        end
        raise "wrong package" unless package == { "current" => { "status" => "rework" } }
        raise "wrong records" unless records == [ { "sequence" => 1 } ]

        expected
      end
      store = Object.new
      store.define_singleton_method(:package_metadata) do
        { "current" => { "status" => "rework" } }
      end

      context = with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Rework, :new, ->(**) { tracker }
      ) do
        with_replaced_singleton_method(
          Hive::Artifacts::OutcomeEvidence::Store, :new, ->(**) { store }
        ) do
          Hive::Stages::Execute.outcome_evidence_rework_context(task)
        end
      end
      assert_equal expected, context

      tracker.define_singleton_method(:records) { [] }
      required = with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Rework, :new, ->(**) { tracker }
      ) do
        Hive::Stages::Execute.outcome_evidence_rework_context(
          task, require_receipt: true
        )
      end
      assert_nil required

      empty = with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Rework, :new, ->(**) { tracker }
      ) do
        Hive::Stages::Execute.outcome_evidence_rework_context(task)
      end
      assert_equal(
        {
          "feedback" => nil,
          "protected_paths" => [
            "outcome-evidence/reworks/rework-01.json",
            "outcome-evidence/reworks/rework-02.json"
          ]
        },
        empty
      )

      tracker.define_singleton_method(:records) do
        raise Hive::Artifacts::OutcomeEvidence::StoreError, "forged receipt"
      end
      error = with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Rework, :new, ->(**) { tracker }
      ) do
        assert_raises(Hive::StageError) do
          Hive::Stages::Execute.outcome_evidence_rework_context(task)
        end
      end
      assert_match(/forged receipt/, error.message)
    end
  end

  def test_execute_custody_protects_active_rework_package_bytes
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      write_pointer(task, "path" => File.join(dir, "worktree"), "branch" => task.slug)
      FileUtils.mkdir_p(File.join(task.folder, "outcome-evidence"))
      File.write(File.join(task.folder, "outcome-evidence", "current.json"), "{}\n")
      representation = File.join(
        "outcome-evidence", "generations", "a" * 64, "retained",
        "attempt-01", "entry-01", "original.png"
      )
      representation_path = File.join(task.folder, representation)
      FileUtils.mkdir_p(File.dirname(representation_path))
      File.binwrite(representation_path, "trusted proof bytes")

      manifest = Hive::Stages::Execute.execute_custody_manifest(
        task, File.join(dir, "worktree"),
        extra_protected: [ "outcome-evidence/current.json", representation ]
      )

      assert_equal File.join(task.folder, "outcome-evidence", "current.json"),
                   manifest.protected_anchors.fetch("outcome-evidence/current.json")
      assert_equal representation_path, manifest.protected_anchors.fetch(representation)

      custody = Hive::ArtifactFirewall::AgentCustody.new(manifest)
      custody.call { File.binwrite(representation_path, "tampered proof bytes") }

      assert custody.report.tampered?
      assert custody.report.restored?
      assert_equal "trusted proof bytes", File.binread(representation_path)
    end
  end

  def test_execute_custody_protects_future_rework_receipts_before_first_receipt
    with_tmp_dir do |dir|
      task = build_task(dir)
      context = Hive::Stages::Execute.outcome_evidence_rework_context(task)

      manifest = Hive::Stages::Execute.execute_custody_manifest(
        task, File.join(dir, "worktree"),
        extra_protected: context.fetch("protected_paths")
      )

      %w[rework-01.json rework-02.json].each do |name|
        relative = File.join("outcome-evidence", "reworks", name)
        assert_equal File.join(task.folder, relative),
                     manifest.protected_anchors.fetch(relative)
      end

      first_slot = manifest.protected_anchors.fetch(
        File.join("outcome-evidence", "reworks", "rework-01.json")
      )
      custody = Hive::ArtifactFirewall::AgentCustody.new(manifest)
      custody.call { File.write(first_slot, "forged\n") }

      assert custody.report.tampered?
      assert custody.report.restored?
      refute File.exist?(first_slot)
    end
  end

  def test_spawn_implementation_routes_opencode_without_an_attempt_context
    with_tmp_dir do |dir|
      task = build_task(dir)
      write_plan(task)
      spawned = nil
      scope = {
        add_dirs: [ task.folder ], permission_mode: "workspace-write",
        allowed_tools: nil, disallowed_tools: nil, runtime_policy: nil,
        additional_read_roots: [ task.folder ],
        additional_write_roots: [ task.folder ]
      }
      cfg = {
        "agents" => { "opencode" => {} },
        "execute" => { "agent" => "opencode" },
        "models" => {
          "execute_implementation" => {
            "model" => "anthropic/claude-sonnet-4-5", "effort" => "high"
          }
        }
      }

      with_replaced_singleton_method(
        Hive::Stages::Base, :stage_permission_scope_or_mark!,
        ->(*, **) { scope }
      ) do
        with_replaced_singleton_method(
          Hive::Stages::Base, :spawn_agent,
          ->(*, **kwargs) { spawned = kwargs; { status: :ok } }
        ) do
          Hive::Stages::Execute.spawn_implementation(
            task, cfg, File.join(dir, "worktree")
          )
        end
      end

      routing = spawned.fetch(:routing_arguments)
      assert_equal :opencode, routing.profile_name
      assert_equal "execute_implementation", routing.stage
      assert_equal "anthropic/claude-sonnet-4-5", routing.model
      assert_equal "high", routing.effort
      assert_equal [
        "--model", "anthropic/claude-sonnet-4-5", "--variant", "high"
      ], routing.native_arguments
      assert_nil spawned.fetch(:identity_arguments)
      assert spawned.fetch(:defer_implementation_observation)
    end
  end

  def build_task(project_root, depends_on: nil)
    folder = File.join(project_root, ".hive-state", "stages", "4-execute", "demo-260522-aaaa")
    FileUtils.mkdir_p(folder)
    TaskStub.new(
      folder: folder,
      state_file: File.join(folder, "task.md"),
      worktree_yml_path: File.join(folder, "worktree.yml"),
      project_root: project_root,
      slug: "demo-260522-aaaa",
      reviews_dir: File.join(folder, "reviews"),
      depends_on: depends_on,
      id: 2,
      stage_index: 4,
      stage_name: "execute"
    )
  end

  def write_plan(task, content = "# plan\n")
    File.write(File.join(task.folder, "plan.md"), content)
  end

  def write_pointer(task, attrs)
    File.write(task.worktree_yml_path, attrs.to_yaml)
  end

  def execute_cfg(agent)
    { "execute" => { "agent" => agent } }
  end

  def configure_git_identity(path)
    run!("git", "-C", path, "config", "user.email", "test@example.com")
    run!("git", "-C", path, "config", "user.name", "Test")
    run!("git", "-C", path, "config", "commit.gpgsign", "false")
  end

  def with_fake_git_and_spawn(git, status: :ok, result: nil, on_spawn: nil)
    with_replaced_singleton_method(Hive::GitOps, :new, ->(_path) { git }) do
      with_replaced_singleton_method(Hive::Stages::Execute, :spawn_implementation, lambda { |_task, _cfg, _path, **_kwargs|
        on_spawn&.call
        result || { status: status }
      }) do
        yield
      end
    end
  end
end
