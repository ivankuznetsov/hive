require "test_helper"
require "json"
require "set"
require "hive/babysitter/project_tick"
require "hive/babysitter/logger"
require "hive/babysitter/dispatcher"

class BabysitterProjectTickTest < Minitest::Test
  include HiveTestHelper

  def project_entry(dir)
    { "name" => "demo", "path" => dir, "hive_state_path" => File.join(dir, ".hive-state") }
  end

  def write_config(dir, babysitter:)
    FileUtils.mkdir_p(File.join(dir, ".hive-state"))
    File.write(File.join(dir, ".hive-state", "config.yml"), { "babysitter" => babysitter }.to_yaml)
  end

  def make_logger(dir)
    Hive::Babysitter::Logger.new(path: File.join(dir, ".hive-state", "babysitter", "log.jsonl"))
  end

  def test_filters_ignored_labels_and_limits_to_oldest_updated_prs
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: {
          "enabled" => true,
          "labels_ignore" => %w[wip do-not-merge draft],
          "max_concurrent_prs" => 2
        }
      )
      prs = [
        { "number" => 1, "labels" => [ { "name" => "wip" } ], "updatedAt" => "2026-05-26T12:00:00Z" },
        { "number" => 2, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" },
        { "number" => 3, "labels" => [], "updatedAt" => "2026-05-26T11:00:00Z" },
        { "number" => 4, "labels" => [], "updatedAt" => "2026-05-26T09:00:00Z" }
      ]
      called = []
      logger = make_logger(dir)

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :observe, lambda { |*|
          [ :eligible, { "statusCheckRollup" => [ { "status" => "QUEUED" } ] } ]
        }) do
          with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |pr, _project, _cfg, **kwargs|
            called << pr["number"]
            kwargs[:detail_sink]&.call(
              "statusCheckRollup" => [ { "status" => "QUEUED" } ]
            )
            :success
          }) do
            summary = Hive::Babysitter::ProjectTick.run(
              project, dry_run: true, logger: logger, inflight: Set.new,
              detailed: true
            )
            assert_equal 2, summary.fetch(:total)
            assert_equal [ [ 3, :capacity_deferred ], [ 4, :success ], [ 2, :success ] ],
                         summary.fetch(:prs).map { |row| [ row[:number], row[:outcome] ] }
            assert_equal %w[checks_pending checks_pending],
                         summary.fetch(:prs).drop(1).map { |row| row[:wait] }
          end
        end
      end

      assert_equal [ 4, 2 ], called
      events = File.readlines(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")).map { |line| JSON.parse(line) }
      assert events.any? { |event| event["action"] == "skipped" && event["outcome"] == "label_ignored" && event["pr"] == 1 }
      assert File.exist?(File.join(project.fetch("hive_state_path"), "babysitter", "status.md"))
    ensure
      logger&.close
    end
  end

  def test_closed_admission_skips_project_work
    with_tmp_dir do |dir|
      project = project_entry(dir)
      listed = false

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, lambda { |*_args, **_kwargs|
        listed = true
        []
      }) do
        summary = Hive::Babysitter::ProjectTick.run(
          project,
          dry_run: false,
          logger: nil,
          inflight: Set.new,
          admission_open: -> { false }
        )
        assert_equal({ total: 0, fixed: 0, untouched: 0, needs_human: 0 }, summary)
      end

      refute listed, "a stopped dispatcher must not load project configuration or query GitHub"
    end
  end

  def test_provider_failure_is_retried_by_the_next_project_tick
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(dir, babysitter: { "enabled" => true })
      logger = make_logger(dir)
      attempts = 0

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, lambda { |_path, **_kwargs|
        attempts += 1
        raise Hive::GhError, "offline" if attempts == 1

        []
      }) do
        first = Hive::Babysitter::ProjectTick.run(
          project, dry_run: true, logger: logger, inflight: Set.new
        )
        second = Hive::Babysitter::ProjectTick.run(
          project, dry_run: true, logger: logger, inflight: Set.new
        )

        assert_equal({ total: 0, fixed: 0, untouched: 0, needs_human: 0 }, first)
        assert_equal first, second
      end

      assert_equal 2, attempts
      assert_equal 600, Hive::Babysitter::Dispatcher::DEFAULT_INTERVAL_SEC
      events = File.readlines(
        File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")
      ).map { |line| JSON.parse(line) }
      assert events.any? { |event| event["outcome"] == "gh-error" }
      assert events.any? { |event| event["outcome"] == "success" }
    ensure
      logger&.close
    end
  end

  def test_raising_admission_predicate_fails_closed
    with_tmp_dir do |dir|
      project = project_entry(dir)
      listed = false

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, lambda { |*_args, **_kwargs|
        listed = true
        []
      }) do
        summary = Hive::Babysitter::ProjectTick.run(
          project,
          dry_run: false,
          logger: nil,
          inflight: Set.new,
          admission_open: -> { raise IOError, "shutdown state unavailable" }
        )
        assert_equal({ total: 0, fixed: 0, untouched: 0, needs_human: 0 }, summary)
      end

      refute listed, "an unavailable shutdown state must not admit project work"
    end
  end

  def test_problematic_merge_states_are_selected_before_older_neutral_prs
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: {
          "enabled" => true,
          "labels_ignore" => [],
          "max_concurrent_prs" => 2
        }
      )
      prs = [
        { "number" => 10, "labels" => [], "mergeStateStatus" => "CLEAN", "updatedAt" => "2026-05-26T09:00:00Z" },
        { "number" => 11, "labels" => [], "mergeStateStatus" => "UNKNOWN", "updatedAt" => "2026-05-26T10:00:00Z" },
        { "number" => 341, "labels" => [], "mergeStateStatus" => "DIRTY", "updatedAt" => "2026-05-27T12:00:00Z" },
        { "number" => 12, "labels" => [], "mergeStateStatus" => "CLEAN", "updatedAt" => "2026-05-26T08:00:00Z" }
      ]
      called = []
      logger = make_logger(dir)

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |pr, _project, _cfg, **_kwargs|
          called << pr["number"]
          :success
        }) do
          summary = Hive::Babysitter::ProjectTick.run(project, dry_run: true, logger: logger, inflight: Set.new)
          assert_equal({ total: 2, fixed: 2, untouched: 0, needs_human: 0 }, summary)
        end
      end

      assert_equal [ 341, 11 ], called
    ensure
      logger&.close
    end
  end

  def test_skips_draft_prs_before_spawning_agent
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: {
          "enabled" => true,
          "labels_ignore" => %w[wip do-not-merge draft],
          "max_concurrent_prs" => 2
        }
      )
      prs = [
        { "number" => 10, "isDraft" => true, "labels" => [], "updatedAt" => "2026-05-26T09:00:00Z" },
        { "number" => 11, "isDraft" => false, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" }
      ]
      called = []
      logger = make_logger(dir)

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |pr, _project, _cfg, **_kwargs|
          called << pr["number"]
          :dry_run
        }) do
          summary = Hive::Babysitter::ProjectTick.run(project, dry_run: true, logger: logger, inflight: Set.new)
          assert_equal({ total: 1, fixed: 0, untouched: 1, needs_human: 0 }, summary)
        end
      end

      assert_equal [ 11 ], called
      events = File.readlines(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")).map { |line| JSON.parse(line) }
      assert events.any? { |event| event["action"] == "skipped" && event["outcome"] == "draft_pr" && event["pr"] == 10 }
    ensure
      logger&.close
    end
  end

  def write_task_pointer(dir, stage_dir, slug, branch)
    task_dir = File.join(dir, ".hive-state", "stages", stage_dir, slug)
    FileUtils.mkdir_p(task_dir)
    File.write(File.join(task_dir, "worktree.yml"),
               { "branch" => branch, "path" => File.join(dir, "wt", slug) }.to_yaml)
    task_dir
  end

  # A PR whose branch an active pipeline task still owns (per hive-state) must
  # be skipped — even though it is non-draft (finalize un-drafted it). This is
  # the babysitter-vs-pipeline rebase race fix: git/hive-state is the source of
  # truth, not the GitHub draft flag.
  def test_skips_prs_owned_by_an_active_pipeline_task
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(dir, babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 5 })
      write_task_pointer(dir, "6-review", "patrol-fix-thing", "hive-patrol/owned-branch")
      # A pre-execute task (no worktree.yml) in an active stage must not crash
      # the scan and contributes no branch.
      FileUtils.mkdir_p(File.join(dir, ".hive-state", "stages", "3-plan", "no-worktree-yet"))
      prs = [
        { "number" => 20, "headRefName" => "hive-patrol/owned-branch", "isDraft" => false, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" },
        { "number" => 21, "headRefName" => "some/other-branch", "isDraft" => false, "labels" => [], "updatedAt" => "2026-05-26T11:00:00Z" }
      ]
      called = []
      logger = make_logger(dir)

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |pr, _project, _cfg, **_kwargs|
          called << pr["number"]
          :success
        }) do
          summary = Hive::Babysitter::ProjectTick.run(project, dry_run: true, logger: logger, inflight: Set.new)
          assert_equal({ total: 1, fixed: 1, untouched: 0, needs_human: 0 }, summary)
        end
      end

      assert_equal [ 21 ], called, "only the PR not owned by an active task may be touched"
      events = File.readlines(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")).map { |line| JSON.parse(line) }
      assert events.any? { |e| e["action"] == "skipped" && e["outcome"] == "pipeline_owned" && e["pr"] == 20 },
             "the pipeline-owned PR must be skipped with outcome pipeline_owned"
    ensure
      logger&.close
    end
  end

  # A task in the terminal done stage no longer owns its branch — its PR is
  # finished with the pipeline, so the babysitter may manage it again.
  def test_done_stage_task_does_not_protect_its_branch
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(dir, babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 5 })
      write_task_pointer(dir, "9-done", "finished-task", "feature/done-branch")
      prs = [
        { "number" => 30, "headRefName" => "feature/done-branch", "isDraft" => false, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" }
      ]
      called = []
      logger = make_logger(dir)

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |pr, _project, _cfg, **_kwargs|
          called << pr["number"]
          :success
        }) do
          Hive::Babysitter::ProjectTick.run(project, dry_run: true, logger: logger, inflight: Set.new)
        end
      end

      assert_equal [ 30 ], called, "a done-stage task must not shield its branch from the babysitter"
    ensure
      logger&.close
    end
  end

  # A finalized task only waits for its PR to merge; its red CI must reach the
  # babysitter. A finalize still in progress keeps its branch protected, and an
  # unreadable finalize marker fails safe to protected.
  def test_completed_finalize_releases_its_branch_but_running_finalize_does_not
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(dir, babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 5 })
      done = write_task_pointer(dir, "8-finalize", "finalized-task", "feature/finalized")
      File.write(File.join(done, "pr.md"), "# PR\n\n<!-- COMPLETE pr_url=https://example.test/pr/40 -->\n")
      running = write_task_pointer(dir, "8-finalize", "finalizing-task", "feature/finalizing")
      File.write(File.join(running, "pr.md"), "# PR\n\n<!-- AGENT_WORKING pid=1 -->\n")
      write_task_pointer(dir, "8-finalize", "no-state-file", "feature/no-state")
      prs = %w[feature/finalized feature/finalizing feature/no-state].each_with_index.map do |branch, index|
        { "number" => 40 + index, "headRefName" => branch, "isDraft" => false, "labels" => [],
          "updatedAt" => "2026-05-26T10:00:00Z" }
      end
      called = []
      logger = make_logger(dir)

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |pr, _project, _cfg, **_kwargs|
          called << pr["number"]
          :success
        }) do
          Hive::Babysitter::ProjectTick.run(project, dry_run: true, logger: logger, inflight: Set.new)
        end
      end

      assert_equal [ 40 ], called, "only the completed finalize hands its PR to the babysitter"
    ensure
      logger&.close
    end
  end

  def test_unreadable_finalize_marker_keeps_the_branch_owned
    with_tmp_dir do |dir|
      folder = write_task_pointer(dir, "8-finalize", "odd-task", "feature/odd")
      File.write(File.join(folder, "pr.md"), "<!-- COMPLETE -->\n")
      with_replaced_singleton_method(Hive::Markers, :current, ->(*) { raise IOError, "unreadable" }) do
        assert_includes Hive::Babysitter::ProjectTick.pipeline_owned_branches(project_entry(dir)), "feature/odd"
      end
    end
  end

  # Persistently red PRs must not win every tick: never-attempted PRs go
  # first, then the least recently attempted, regardless of age or priority.
  def test_selection_round_robins_by_last_attempt
    with_tmp_dir do |dir|
      project = project_entry(dir)
      events = File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")
      FileUtils.mkdir_p(File.dirname(events))
      File.write(events, [
        { "ts" => "2026-05-26T12:00:00Z", "pr" => 1, "action" => "agent-fix", "outcome" => "success" },
        { "ts" => "2026-05-26T09:00:00Z", "pr" => 2, "action" => "rebase", "outcome" => "success" },
        { "ts" => "2026-05-26T13:00:00Z", "pr" => 3, "action" => "skipped", "outcome" => "draft_pr" }
      ].map { |record| JSON.generate(record) }.join("\n") + "\nnot json\n")
      prs = [
        { "number" => 1, "mergeStateStatus" => "BLOCKED", "updatedAt" => "2026-05-01T00:00:00Z" },
        { "number" => 2, "mergeStateStatus" => "BLOCKED", "updatedAt" => "2026-05-02T00:00:00Z" },
        { "number" => 3, "mergeStateStatus" => "BEHIND", "updatedAt" => "2026-05-25T00:00:00Z" }
      ]

      ordered = Hive::Babysitter::ProjectTick.fair_order(prs, project).map { |pr| pr["number"] }

      assert_equal [ 3, 2, 1 ], ordered, "never attempted, then oldest attempt, then most recent"
    end
  end

  def test_already_green_noops_count_as_a_turn
    with_tmp_dir do |dir|
      project = project_entry(dir)
      events = File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")
      FileUtils.mkdir_p(File.dirname(events))
      File.write(events, JSON.generate(
        "ts" => "2026-05-26T12:00:00Z", "pr" => 1, "action" => "noop", "outcome" => "already-green"
      ) + "\n")
      prs = [
        { "number" => 1, "mergeStateStatus" => "CLEAN", "updatedAt" => "2026-05-01T00:00:00Z" },
        { "number" => 2, "mergeStateStatus" => "BLOCKED", "updatedAt" => "2026-05-25T00:00:00Z" }
      ]

      assert_equal [ 2, 1 ], Hive::Babysitter::ProjectTick.fair_order(prs, project).map { |pr| pr["number"] }
    end
  end

  def test_label_remove_counts_as_attempt_and_tick_shares_viewer_cache
    with_tmp_dir do |dir|
      project = project_entry(dir)
      events = File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")
      FileUtils.mkdir_p(File.dirname(events))
      File.write(events, JSON.generate(
        "ts" => "2026-05-26T12:00:00Z", "pr" => 1, "action" => "label-remove", "outcome" => "success"
      ) + "\n")
      prs = [
        { "number" => 1, "labels" => [], "mergeStateStatus" => "CLEAN", "updatedAt" => "2026-05-26T09:00:00Z" },
        { "number" => 2, "labels" => [], "mergeStateStatus" => "CLEAN", "updatedAt" => "2026-05-26T10:00:00Z" }
      ]
      assert_equal [ 2, 1 ], Hive::Babysitter::ProjectTick.fair_order(prs, project).map { |pr| pr["number"] }

      write_config(dir, babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 2 })
      logger = make_logger(dir)
      caches = []
      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |_pr, _proj, _cfg, **kwargs|
          caches << kwargs.fetch(:viewer_cache)
          :already_green
        }) do
          Hive::Babysitter::ProjectTick.run(project, dry_run: false, logger: logger, inflight: Set.new)
        end
      end
      assert_equal 2, caches.size
      assert_same caches[0], caches[1], "selected PRs in one tick must share a viewer_cache"
    ensure
      logger&.close
    end
  end

  def test_missing_or_unreadable_attempt_log_means_no_history
    with_tmp_dir do |dir|
      project = project_entry(dir)
      assert_equal({}, Hive::Babysitter::ProjectTick.last_attempt_times(project))
      events = File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")
      FileUtils.mkdir_p(File.dirname(events))
      File.write(events, "")
      with_replaced_singleton_method(File, :open, ->(*) { raise Errno::EACCES, "denied" }) do
        assert_equal({}, Hive::Babysitter::ProjectTick.last_attempt_times(project))
      end
    end
  end

  # A malformed worktree.yml (non-hash) must not crash the scan; that task
  # simply contributes no owned branch and its PR is processed normally.
  def test_malformed_worktree_pointer_does_not_crash_ownership_scan
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(dir, babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 5 })
      bad = File.join(dir, ".hive-state", "stages", "6-review", "broken-task")
      FileUtils.mkdir_p(bad)
      File.write(File.join(bad, "worktree.yml"), "- not\n- a\n- hash\n")
      prs = [
        { "number" => 40, "headRefName" => "feature/whatever", "isDraft" => false, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" }
      ]
      called = []
      logger = make_logger(dir)

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |pr, _project, _cfg, **_kwargs|
          called << pr["number"]
          :success
        }) do
          Hive::Babysitter::ProjectTick.run(project, dry_run: true, logger: logger, inflight: Set.new)
        end
      end

      assert_equal [ 40 ], called, "a malformed pointer must be skipped gracefully, not crash the tick"
    ensure
      logger&.close
    end
  end

  def test_rebased_and_conflict_outcomes_are_tallied
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(dir, babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 2 })
      logger = make_logger(dir)
      prs = [
        { "number" => 20, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" },
        { "number" => 21, "labels" => [], "updatedAt" => "2026-05-26T11:00:00Z" }
      ]
      outcomes = { 20 => :rebased, 21 => :rebase_conflict }

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, ->(pr, *_args, **_kwargs) { outcomes.fetch(pr["number"]) }) do
          summary = Hive::Babysitter::ProjectTick.run(project, dry_run: false, logger: logger, inflight: Set.new)
          assert_equal({ total: 2, fixed: 1, untouched: 0, needs_human: 1 }, summary)
        end
      end
    ensure
      logger&.close
    end
  end

  def test_model_unsupported_outcome_needs_the_operator
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(dir, babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 2 })
      logger = make_logger(dir)
      prs = [ { "number" => 22, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" } ]

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, ->(*_args, **_kwargs) { :model_unsupported }) do
          summary = Hive::Babysitter::ProjectTick.run(project, dry_run: false, logger: logger, inflight: Set.new)
          assert_equal({ total: 1, fixed: 0, untouched: 0, needs_human: 1 }, summary)
        end
      end
      assert_equal :operator, Hive::Babysitter::ProjectTick.outcome_class(:model_unsupported)
    ensure
      logger&.close
    end
  end

  def test_provider_error_and_limits_reached_outcomes_retry_without_counting_needs_human
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(dir, babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 2 })
      logger = make_logger(dir)
      prs = [
        { "number" => 23, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" },
        { "number" => 24, "labels" => [], "updatedAt" => "2026-05-26T11:00:00Z" }
      ]
      outcomes = { 23 => :provider_error, 24 => :limits_reached }

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, ->(pr, *_args, **_kwargs) { outcomes.fetch(pr["number"]) }) do
          summary = Hive::Babysitter::ProjectTick.run(project, dry_run: false, logger: logger, inflight: Set.new)
          assert_equal({ total: 2, fixed: 0, untouched: 0, needs_human: 0 }, summary)
        end
      end
      assert_equal :retry, Hive::Babysitter::ProjectTick.outcome_class(:provider_error)
      assert_equal :retry, Hive::Babysitter::ProjectTick.outcome_class(:limits_reached)
      assert_raises(ArgumentError) { Hive::Babysitter::ProjectTick.outcome_class(:unknown_outcome) }
    ensure
      logger&.close
    end
  end

  def test_gh_error_emits_event_and_does_not_spawn_agent
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(dir, babysitter: { "enabled" => true })
      logger = make_logger(dir)
      spawned = false

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { raise Hive::GhError, "api down" }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, ->(*_args, **_kwargs) { spawned = true }) do
          summary = Hive::Babysitter::ProjectTick.run(project, dry_run: false, logger: logger, inflight: Set.new)
          assert_equal({ total: 0, fixed: 0, untouched: 0, needs_human: 0 }, summary)
        end
      end

      refute spawned
      event = JSON.parse(File.read(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")))
      assert_equal "list-prs", event.fetch("action")
      assert_equal "gh-error", event.fetch("outcome")
    ensure
      logger&.close
    end
  end

  def test_inflight_prs_are_not_spawned
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(dir, babysitter: { "enabled" => true, "max_concurrent_prs" => 2 })
      logger = make_logger(dir)
      prs = [
        { "number" => 7, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" }
      ]
      called = []
      inflight = Set.new([ [ "demo", 7 ] ])

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |pr, *_args, **_kwargs|
          called << pr["number"]
        }) do
          Hive::Babysitter::ProjectTick.run(project, dry_run: false, logger: logger, inflight: inflight)
        end
      end

      assert_empty called
    ensure
      logger&.close
    end
  end

  def test_shutdown_after_one_pr_suppresses_later_prs_in_the_same_project
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 2 }
      )
      logger = make_logger(dir)
      prs = [
        { "number" => 1, "labels" => [], "updatedAt" => "2026-05-26T09:00:00Z" },
        { "number" => 2, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" }
      ]
      admission_open = true
      called = []
      status_written = false

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |pr, *_args, **_kwargs|
          called << pr["number"]
          admission_open = false
          :success
        }) do
          with_replaced_singleton_method(Hive::Babysitter::StatusWriter, :append, lambda { |**_kwargs|
            status_written = true
          }) do
            summary = Hive::Babysitter::ProjectTick.run(
              project,
              dry_run: false,
              logger: logger,
              inflight: Set.new,
              admission_open: -> { admission_open }
            )
            assert_equal({ total: 1, fixed: 1, untouched: 0, needs_human: 0 }, summary)
          end
        end
      end

      assert_equal [ 1 ], called,
                   "shutdown during one PR must suppress later PRs in the same project"
      refute status_written, "a shutdown-truncated project must not report a complete pass"
    ensure
      logger&.close
    end
  end

  def test_pr_fixer_shutdown_stops_project_without_reporting_a_complete_pass
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 2 }
      )
      logger = make_logger(dir)
      prs = [
        { "number" => 1, "labels" => [], "updatedAt" => "2026-05-26T09:00:00Z" },
        { "number" => 2, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" }
      ]
      called = []
      status_written = false

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |pr, *_args, **_kwargs|
          called << pr["number"]
          :shutdown
        }) do
          with_replaced_singleton_method(Hive::Babysitter::StatusWriter, :append, lambda { |**_kwargs|
            status_written = true
          }) do
            summary = Hive::Babysitter::ProjectTick.run(
              project,
              dry_run: false,
              logger: logger,
              inflight: Set.new
            )
            assert_equal({ total: 0, fixed: 0, untouched: 0, needs_human: 0 }, summary)
          end
        end
      end

      assert_equal [ 1 ], called, "a shutdown outcome must stop the project immediately"
      refute status_written, "a shutdown-truncated project must not report a complete pass"
    ensure
      logger&.close
    end
  end

  def test_shutdown_during_pr_listing_skips_the_task_ownership_scan
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(dir, babysitter: { "enabled" => true })
      logger = make_logger(dir)
      admission_open = true
      ownership_scanned = false

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, lambda { |_path, **_kwargs|
        admission_open = false
        []
      }) do
        with_replaced_singleton_method(Hive::Babysitter::ProjectTick, :pipeline_owned_branches, lambda { |_project|
          ownership_scanned = true
          Set.new
        }) do
          summary = Hive::Babysitter::ProjectTick.run(
            project,
            dry_run: false,
            logger: logger,
            inflight: Set.new,
            admission_open: -> { admission_open }
          )
          assert_equal({ total: 0, fixed: 0, untouched: 0, needs_human: 0 }, summary)
        end
      end

      refute ownership_scanned, "shutdown must stop before the task ownership scan"
    ensure
      logger&.close
    end
  end

  def test_observe_only_uses_live_check_state_without_running_repairs
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 2 }
      )
      logger = make_logger(dir)
      prs = [
        { "number" => 4, "labels" => [], "updatedAt" => "2026-05-26T09:00:00Z" },
        { "number" => 5, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" }
      ]

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_path, **_kwargs) { prs }) do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, lambda { |_path, number, **_kwargs|
          if number == 4
            {
              "mergeable" => "MERGEABLE", "mergeStateStatus" => "CLEAN",
              "statusCheckRollup" => [ { "status" => "QUEUED" } ]
            }
          else
            {
              "mergeable" => "CONFLICTING",
              "statusCheckRollup" => [ { "conclusion" => "FAILURE", "status" => "QUEUED" } ]
            }
          end
        }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |*|
          flunk "observe-only ticks must not run the fixer"
        }) do
          summary = Hive::Babysitter::ProjectTick.run(
            project, dry_run: true, logger: logger, inflight: Set.new,
            observe_only: true, detailed: true
          )

          actual = summary.fetch(:prs).map do |row|
            [ row.fetch(:number), row.fetch(:outcome), row[:wait] ]
          end
          assert_equal [ [ 4, :already_green, "checks_pending" ],
                         [ 5, :eligible, nil ] ], actual
        end
        end
      end
    ensure
      logger&.close
    end
  end

  def test_excess_prs_are_observed_before_capacity_is_reported
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 1 }
      )
      logger = make_logger(dir)
      prs = [
        { "number" => 1, "labels" => [], "updatedAt" => "2026-05-26T09:00:00Z" },
        { "number" => 2, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" }
      ]

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(*) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, ->(*) { :success }) do
          with_replaced_singleton_method(Hive::Babysitter::PrFixer, :observe, lambda { |pr, *|
            [ pr.fetch("number") == 2 ? :already_green : :eligible,
              { "statusCheckRollup" => [ { "status" => "QUEUED" } ] } ]
          }) do
            summary = Hive::Babysitter::ProjectTick.run(
              project, dry_run: false, logger: logger, inflight: Set.new,
              detailed: true
            )

            excess = summary.fetch(:prs).find { |row| row.fetch(:number) == 2 }
            assert_equal :already_green, excess.fetch(:outcome)
            assert_equal "checks_pending", excess.fetch(:wait)
          end
        end
      end
    ensure
      logger&.close
    end
  end

  def test_per_pr_github_failure_marks_detailed_summary_as_an_observation_error
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 1 }
      )
      logger = make_logger(dir)
      prs = [ { "number" => 1, "labels" => [], "updatedAt" => "2026-05-26T09:00:00Z" } ]

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(*) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |*|
          raise Hive::GhError, "status unavailable"
        }) do
          summary = Hive::Babysitter::ProjectTick.run(
            project, dry_run: false, logger: logger, inflight: Set.new,
            detailed: true
          )

          assert_equal "github_observation_failed", summary.dig(:error, :code)
          assert_equal :failure, summary.fetch(:prs).fetch(0).fetch(:outcome)
        end
      end
    ensure
      logger&.close
    end
  end

  def test_observe_only_github_failure_is_an_observation_error
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: { "enabled" => true, "labels_ignore" => [], "max_concurrent_prs" => 1 }
      )
      logger = make_logger(dir)
      prs = [ { "number" => 1, "labels" => [], "updatedAt" => "2026-05-26T09:00:00Z" } ]

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(*) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :observe, lambda { |*|
          raise Hive::GhError, "status unavailable"
        }) do
          summary = Hive::Babysitter::ProjectTick.run(
            project, dry_run: true, observe_only: true,
            logger: logger, inflight: Set.new, detailed: true
          )

          assert_equal "github_observation_failed", summary.dig(:error, :code)
          assert_equal :failure, summary.fetch(:prs).fetch(0).fetch(:outcome)
        end
      end
    ensure
      logger&.close
    end
  end

  def test_observe_only_does_not_emit_events_or_write_status
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: { "enabled" => true, "labels_ignore" => [ "wip" ], "max_concurrent_prs" => 1 }
      )
      prs = [
        { "number" => 1, "labels" => [ { "name" => "wip" } ], "updatedAt" => "2026-05-26T09:00:00Z" },
        { "number" => 2, "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" }
      ]
      logger = Object.new
      logger.define_singleton_method(:event) { |*| raise "observe-only must not log mutable state" }

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(*) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::Events, :emit, lambda { |**|
          raise "observe-only must not append babysitter events"
        }) do
          with_replaced_singleton_method(Hive::Babysitter::StatusWriter, :append, lambda { |**|
            raise "observe-only must not append status"
          }) do
            with_replaced_singleton_method(Hive::Babysitter::PrFixer, :observe, lambda { |*|
              [ :eligible, {} ]
            }) do
              summary = Hive::Babysitter::ProjectTick.run(
                project, dry_run: true, logger: logger, inflight: Set.new,
                observe_only: true, detailed: true
              )
              assert_equal [ 2 ], summary.fetch(:prs).map { |row| row.fetch(:number) }
            end
          end
        end
      end

      refute_path_exists File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")
      refute_path_exists File.join(project.fetch("hive_state_path"), "babysitter", "status.md")
    end
  end

  def test_runs_sweep_pass_when_enabled_reusing_open_prs_and_maps_unsafe_dep_to_needs_human
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: {
          "enabled" => true,
          "max_concurrent_prs" => 2,
          "sweep" => { "enabled" => true, "dry_run" => true }
        }
      )
      prs = [ { "number" => 7, "headRefName" => "dep-bump", "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" } ]
      logger = make_logger(dir)
      sweep_calls = []

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(*_a, **_k) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |_pr, _proj, _cfg, detail_sink: nil, **_k|
          detail_sink&.call({ "mergeable" => "MERGEABLE" })
          :unsafe_dep
        }) do
          with_replaced_singleton_method(Hive::Babysitter::SweepPass, :run, lambda { |_proj, _cfg, **kwargs|
            sweep_calls << kwargs
            { ran: true, dry_run: true, evaluated: 1, interrupted: true, counts: { "UNSAFE_DEP" => 1 }, prs: [] }
          }) do
            summary = Hive::Babysitter::ProjectTick.run(
              project, dry_run: false, logger: logger, inflight: Set.new, detailed: true
            )
            assert_equal 1, summary[:needs_human]
            assert_equal :operator, Hive::Babysitter::ProjectTick.outcome_class(:unsafe_dep)
            assert_equal true, summary[:interrupted]
            assert_equal true, summary.dig(:sweep, :ran)
          end
        end
      end

      assert_equal 1, sweep_calls.size
      assert_equal prs, sweep_calls.first.fetch(:open_prs)
      assert_equal({ 7 => { "mergeable" => "MERGEABLE" } }, sweep_calls.first.fetch(:status_by_pr))
    ensure
      logger&.close
    end
  end

  def test_project_tick_does_not_pass_stale_status_to_sweep_after_rebase_or_fix
    with_tmp_dir do |dir|
      project = project_entry(dir)
      write_config(
        dir,
        babysitter: {
          "enabled" => true,
          "max_concurrent_prs" => 2,
          "sweep" => { "enabled" => true, "dry_run" => true }
        }
      )
      prs = [
        { "number" => 11, "headRefName" => "rebased-pr", "labels" => [], "updatedAt" => "2026-05-26T10:00:00Z" },
        { "number" => 12, "headRefName" => "fixed-pr", "labels" => [], "updatedAt" => "2026-05-26T10:01:00Z" }
      ]
      logger = make_logger(dir)
      sweep_calls = []

      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(*_a, **_k) { prs }) do
        with_replaced_singleton_method(Hive::Babysitter::PrFixer, :run, lambda { |pr, _proj, _cfg, detail_sink: nil, **_k|
          detail_sink&.call({ "headRefOid" => "stale" })
          pr["number"] == 11 ? :rebased : :success
        }) do
          with_replaced_singleton_method(Hive::Babysitter::SweepPass, :run, lambda { |_proj, _cfg, **kwargs|
            sweep_calls << kwargs
            { ran: true, dry_run: true, evaluated: 2, interrupted: false, counts: {}, prs: [] }
          }) do
            Hive::Babysitter::ProjectTick.run(
              project, dry_run: false, logger: logger, inflight: Set.new, detailed: true
            )
          end
        end
      end

      assert_equal 1, sweep_calls.size
      assert_equal({}, sweep_calls.first.fetch(:status_by_pr))
    ensure
      logger&.close
    end
  end
end
