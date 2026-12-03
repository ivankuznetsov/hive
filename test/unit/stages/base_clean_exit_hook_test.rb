require "test_helper"
require "hive/stages/base"
require "hive/stages/execute"
require "hive/task"
require "hive/markers"
require "hive/worktree"

# `Hive::Stages::Base.with_stage_events` enforces the stage-exit clean-
# worktree invariant on the whitelisted worktree-owning stages.  These
# tests exercise the hook directly with a real worktree + task folder
# and a stub runner that simulates a stage agent leaving residue.
class HiveStagesBaseCleanExitHookTest < Minitest::Test
  include HiveTestHelper

  def setup
    @cfg = deep_dup_default_cfg
  end

  def make_task_and_worktree(stage_dir)
    root = Dir.mktmpdir("hive-task")
    slug = "demo-260528-aaaa"
    task_folder = File.join(root, ".hive-state", "stages", stage_dir, slug)
    FileUtils.mkdir_p(task_folder)
    File.write(File.join(task_folder, "task.md"), "<!-- AGENT_WORKING -->\n")

    worktree = Dir.mktmpdir("hive-wt")
    init_git(worktree)
    File.write(
      File.join(task_folder, "worktree.yml"),
      { "path" => worktree, "branch" => slug }.to_yaml
    )
    [ root, Hive::Task.new(task_folder), worktree ]
  end

  def init_git(worktree_path)
    run!("git", "-C", worktree_path, "init", "-b", "demo", "--quiet")
    run!("git", "-C", worktree_path, "config", "user.email", "t@example.com")
    run!("git", "-C", worktree_path, "config", "user.name", "T")
    run!("git", "-C", worktree_path, "config", "commit.gpgsign", "false")
    File.write(File.join(worktree_path, "seed.txt"), "seed\n")
    run!("git", "-C", worktree_path, "add", ".")
    run!("git", "-C", worktree_path, "commit", "-m", "seed", "--quiet")
  end

  def teardown
    Array(@dirs_to_clean).each { |d| FileUtils.rm_rf(d) }
  end

  def remember(*dirs)
    @dirs_to_clean ||= []
    @dirs_to_clean.concat(dirs)
  end

  def test_with_stage_events_auto_commits_in_scope_residue_on_worktree_owning_stages
    [
      [ "4-execute", :execute_complete ],
      [ "6-review", :review_complete ],
      [ "8-finalize", :complete ]
    ].each do |stage_dir, terminal_marker|
      root, task, worktree = make_task_and_worktree(stage_dir)
      remember(root, worktree)

      Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
        # Stage runner does its work and writes a terminal marker, but
        # leaves a wiki/ edit dirty in the worktree on the way out.  The
        # invariant must clear that residue for every worktree-owning
        # stage without turning the already-terminal marker into an error.
        FileUtils.mkdir_p(File.join(worktree, "wiki"))
        File.write(File.join(worktree, "wiki", "page.md"), "edits\n")
        Hive::Markers.set(task.state_file, terminal_marker, attempts: 1)
      end

      subject = `git -C #{worktree} log -1 --pretty=%s`.strip
      body = `git -C #{worktree} log -1 --pretty=%B`
      assert_equal "chore(#{stage_dir}): commit residual worktree changes", subject
      assert_match(/Hive-Auto-Commit-Reason: stage_exit/, body)
      assert_match(/Hive-Stage: #{Regexp.escape(stage_dir)}/, body)

      porcelain = `git -C #{worktree} status --porcelain`
      assert porcelain.empty?, "stage-exit hook must clear residue for #{stage_dir}"

      # And the runner's own terminal marker survives — auto-committed
      # residue is not an error and must not strand the stage in a stale
      # dirty-worktree state.
      marker = Hive::Markers.current(task.state_file)
      assert_equal terminal_marker, marker.name
    end
  end

  # A tmux-era Stop-hook stub left in the worktree is repaired before the
  # stage body runs, so entry-time dirty-worktree checks never see it.
  # Stages that do not own a worktree leave it alone.
  def test_with_stage_events_repairs_legacy_claude_settings_before_worktree_stages
    { "4-execute" => true, "6-review" => true, "8-finalize" => true, "3-plan" => false }.each do |stage_dir, repaired|
      root, task, worktree = make_task_and_worktree(stage_dir)
      remember(root, worktree)
      settings = File.join(worktree, ".claude", "settings.json")
      FileUtils.mkdir_p(File.dirname(settings))
      command = "HIVE_TASK_STAGE_DIR=#{task.folder} /opt/hive/lib/hive/scripts/stop_hook.sh"
      File.write(settings, JSON.generate(
        "hooks" => { "Stop" => [ { "hooks" => [ { "type" => "command", "command" => command } ] } ] }
      ))

      seen = nil
      Hive::Stages::Base.with_stage_events(task) do
        seen = File.exist?(settings)
        { commit: nil, status: :complete }
      end

      assert_equal !repaired, seen, stage_dir
    end
  end

  def test_with_stage_events_marks_error_on_scope_violation
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)

    Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
      # `unrelated/path.txt` matches no allowed_paths in the default
      # scope-check, so CleanExit returns :scope_violation. The runner
      # itself thinks it succeeded (it wrote :review_complete), but
      # the hook MUST overwrite that with the typed :error.
      FileUtils.mkdir_p(File.join(worktree, "unrelated"))
      File.write(File.join(worktree, "unrelated", "path.txt"), "x\n")
      Hive::Markers.set(task.state_file, :review_complete, attempts: 1)
    end

    marker = Hive::Markers.current(task.state_file)
    assert_equal :error, marker.name
    assert_equal "ensure_clean_on_exit_failed", marker.attrs["reason"]
    assert_equal "scope_violation", marker.attrs["failure_kind"]
    assert_includes marker.attrs["residue_paths"].to_s, "unrelated/path.txt"
  end

  def test_with_stage_events_replaces_success_marker_with_pathless_error_on_invalid_utf8_filename
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)
    bad_path = File.join(worktree.b, "bad-\xFF-name.txt".b)
    begin
      File.binwrite(bad_path, "keep these bytes\n")
    rescue Errno::EINVAL, Errno::EILSEQ => e
      skip "filesystem rejects raw non-UTF-8 filenames: #{e.class}"
    end
    head_before = run!("git", "-C", worktree, "rev-parse", "HEAD").strip

    result = Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
      Hive::Markers.set(task.state_file, :review_complete, attempts: 1)
      { commit: "review_complete", status: :complete }
    end

    marker = Hive::Markers.current(task.state_file)
    assert_equal :error, marker.name,
                 "invalid-UTF-8 path must replace success marker rather than escaping to generic hook rescue"
    assert_equal "ensure_clean_on_exit_failed", marker.attrs.fetch("reason")
    assert_equal "git_failed", marker.attrs.fetch("failure_kind")
    assert_includes marker.attrs.fetch("detail"), "non-UTF-8"
    refute_includes marker.raw.b, "\xFF".b
    %w[residue_paths residue_paths_count residue_paths_sha256 residue_paths_b64 residue_paths_file].each do |key|
      refute marker.attrs.key?(key), "pathless encoding failure must omit #{key}"
    end
    assert_equal "ensure_clean_on_exit_failed", result[:commit]
    assert_equal :error, result[:status]
    assert_equal head_before, run!("git", "-C", worktree, "rev-parse", "HEAD").strip
    assert_equal "keep these bytes\n", File.binread(bad_path)
  end

  def test_with_stage_events_does_not_downgrade_existing_error_marker
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)

    Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
      FileUtils.mkdir_p(File.join(worktree, "unrelated"))
      File.write(File.join(worktree, "unrelated", "path.txt"), "x\n")
      # The runner itself already raised an error of its own — the
      # diagnostic value of that error must NOT be lost just because
      # there's residue too.
      Hive::Markers.set(task.state_file, :error, reason: "agent_crashed",
                        detail: "the agent itself failed first")
    end

    marker = Hive::Markers.current(task.state_file)
    assert_equal :error, marker.name
    assert_equal "agent_crashed", marker.attrs["reason"],
                 "an existing :error marker MUST NOT be overwritten by ensure_clean_on_exit_failed"
  end

  def test_with_stage_events_skips_invariant_on_non_worktree_stage
    root, task, worktree = make_task_and_worktree("3-plan")
    remember(root, worktree)

    Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
      # An out-of-scope residue would have failed loudly under a
      # worktree-owning stage; here it must be ignored.
      FileUtils.mkdir_p(File.join(worktree, "unrelated"))
      File.write(File.join(worktree, "unrelated", "path.txt"), "x\n")
      Hive::Markers.set(task.state_file, :complete)
    end

    marker = Hive::Markers.current(task.state_file)
    assert_equal :complete, marker.name,
                 "non-worktree-owning stages must not be touched by the invariant"
  end

  def test_with_stage_events_disabled_by_config_flag
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)

    cfg = deep_dup_default_cfg
    cfg["stages"] ||= {}
    cfg["stages"]["ensure_clean_on_exit"] = false

    Hive::Stages::Base.with_stage_events(task, cfg: cfg) do
      FileUtils.mkdir_p(File.join(worktree, "unrelated"))
      File.write(File.join(worktree, "unrelated", "path.txt"), "x\n")
      Hive::Markers.set(task.state_file, :review_complete, attempts: 1)
    end

    marker = Hive::Markers.current(task.state_file)
    assert_equal :review_complete, marker.name,
                 "stages.ensure_clean_on_exit=false must opt the entire invariant out"
  end

  def test_with_stage_events_without_cfg_is_a_no_op
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)

    # Callers that haven't been migrated to pass `cfg:` keep their
    # historic behaviour — the hook does nothing.
    Hive::Stages::Base.with_stage_events(task) do
      FileUtils.mkdir_p(File.join(worktree, "unrelated"))
      File.write(File.join(worktree, "unrelated", "path.txt"), "x\n")
      Hive::Markers.set(task.state_file, :review_complete, attempts: 1)
    end

    marker = Hive::Markers.current(task.state_file)
    assert_equal :review_complete, marker.name
  end

  # 4-execute's mid-pass `:execute_waiting reason=dirty_worktree`
  # pause is an intentional "operator decide" semantic — the runner
  # itself wrote that marker after inspecting the worktree. The
  # invariant must not double-process it (plan §"Non-goals" calls
  # this out explicitly).
  def test_with_stage_events_does_not_overwrite_intentional_pause_marker
    root, task, worktree = make_task_and_worktree("4-execute")
    remember(root, worktree)

    Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
      File.write(File.join(worktree, "dirty.txt"), "x\n")
      Hive::Markers.set(task.state_file, :execute_waiting, reason: "dirty_worktree")
    end

    marker = Hive::Markers.current(task.state_file)
    assert_equal :execute_waiting, marker.name,
                 "an intentional pause marker must not be overwritten by the invariant"
    assert_equal "dirty_worktree", marker.attrs["reason"]
  end

  # `:review_waiting` is the 6-review counterpart: when the review
  # orchestrator surfaces escalations awaiting human edit, it writes
  # `<!-- REVIEW_WAITING escalations=N pass=NN -->`. The runner expects
  # the operator to inspect the worktree (and possibly leave residue),
  # so the clean-exit invariant must NOT overwrite it.
  def test_with_stage_events_does_not_overwrite_review_waiting_pause_marker
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)

    Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
      FileUtils.mkdir_p(File.join(worktree, "unrelated"))
      File.write(File.join(worktree, "unrelated", "dirty.txt"), "x\n")
      Hive::Markers.set(task.state_file, :review_waiting, escalations: 2, pass: "01")
    end

    marker = Hive::Markers.current(task.state_file)
    assert_equal :review_waiting, marker.name,
                 ":review_waiting must not be overwritten by the invariant"
    assert_equal "2", marker.attrs["escalations"]
  end

  # When CleanExit overwrites the stage's marker to
  # `:error reason=ensure_clean_on_exit_failed`, the stage's own
  # `result[:commit]` (e.g. "review_complete") is now lying: the
  # hive-state commit `commands/run.rb#commit_after` writes would
  # advertise a success that didn't happen. `with_stage_events` MUST
  # rewrite `result[:commit]` to match the actual outcome.
  def test_with_stage_events_clears_stale_commit_when_marker_overwritten
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)

    result = Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
      FileUtils.mkdir_p(File.join(worktree, "unrelated"))
      File.write(File.join(worktree, "unrelated", "path.txt"), "x\n")
      Hive::Markers.set(task.state_file, :review_complete, attempts: 1)
      { commit: "review_complete", status: :complete }
    end

    assert_equal :error, Hive::Markers.current(task.state_file).name
    assert_equal "ensure_clean_on_exit_failed",
                 Hive::Markers.current(task.state_file).attrs["reason"]
    assert_equal "ensure_clean_on_exit_failed", result[:commit],
                 "result[:commit] must reflect the overwritten outcome so commit_after writes the right hive-state commit"
    assert_equal :error, result[:status]
  end

  # `Hive::ConfigError` (e.g. invalid `sign_policy`) is a programmer/
  # operator misconfiguration, not a transient I/O blip. CleanExit
  # normalizes this supported failure into a typed git_failed envelope
  # with exact known-dirty recovery paths; Base then surfaces it as
  # `:error reason=ensure_clean_on_exit_failed`.
  def test_with_stage_events_surfaces_config_error_as_clean_exit_failure
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)

    # Bad sign_policy fed through cfg; CleanExit calls
    # AutoCommit.auto_commit_sign_policy_for which raises ConfigError.
    cfg = deep_dup_default_cfg
    cfg.dig("review", "fix", "auto_commit")["sign_policy"] = "totally_invalid"

    Hive::Stages::Base.with_stage_events(task, cfg: cfg) do
      # Any dirty worktree triggers CleanExit (so we hit
      # auto_commit_sign_policy_for); the residue itself is irrelevant.
      FileUtils.mkdir_p(File.join(worktree, "wiki"))
      File.write(File.join(worktree, "wiki", "page.md"), "edits\n")
      Hive::Markers.set(task.state_file, :review_complete, attempts: 1)
    end

    marker = Hive::Markers.current(task.state_file)
    assert_equal :error, marker.name
    assert_equal "ensure_clean_on_exit_failed", marker.attrs["reason"]
    assert_match(/invalid auto-commit config/, marker.attrs["detail"].to_s)
  end

  def test_with_stage_events_ignores_clean_exit_event_logging_failure
    root, task, worktree = make_task_and_worktree("4-execute")
    remember(root, worktree)

    calls = []
    original_emit = Hive::Events.method(:emit)
    stub = lambda do |**kwargs|
      calls << kwargs
      raise IOError, "event sink unavailable" if kwargs[:event_type] == :clean_exit_auto_committed

      original_emit.call(**kwargs)
    end

    result = with_replaced_singleton_method(Hive::Events, :emit, stub) do
      Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
        FileUtils.mkdir_p(File.join(worktree, "wiki"))
        File.write(File.join(worktree, "wiki", "page.md"), "edits\n")
        Hive::Markers.set(task.state_file, :execute_complete)
        { commit: "execute_complete", status: :complete }
      end
    end

    assert calls.any? { |kwargs| kwargs[:event_type] == :clean_exit_auto_committed }
    assert_equal "execute_complete", result[:commit]
    assert_equal :execute_complete, Hive::Markers.current(task.state_file).name
    assert_equal "", `git -C #{worktree} status --porcelain`
  end

  # The 2026-11-09 PR #1419 shape: the CI-fix agent hit its provider limit
  # mid-run, review recorded REVIEW_ERROR, and stage-exit CleanExit then
  # committed the agent's leftover edits. That commit is never pushed by
  # this run, so it must be stamped on the failure marker.
  def test_review_failure_marker_records_unpublished_residual_commit
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)

    result = Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
      FileUtils.mkdir_p(File.join(worktree, "test"))
      File.write(File.join(worktree, "test", "coverage_test.rb"), "# new coverage\n")
      Hive::Markers.set(task.state_file, :review_error,
                        phase: "ci", gate: "github", reason: "limits_reached", pass: 1,
                        message: "github CI hit a usage/credit limit",
                        retry_after: "2026-11-11T10:26:00Z")
      { commit: "ci_github_limits_reached", status: :review_error }
    end

    head = `git -C #{worktree} rev-parse HEAD`.strip
    assert_equal "chore(6-review): commit residual worktree changes",
                 `git -C #{worktree} log -1 --pretty=%s`.strip
    marker = Hive::Markers.current(task.state_file)
    assert_equal :review_error, marker.name
    assert_equal "limits_reached", marker.attrs.fetch("reason")
    assert_equal "2026-11-11T10:26:00Z", marker.attrs.fetch("retry_after")
    assert_equal head, marker.attrs.fetch("residual_commit")
    assert_equal "false", marker.attrs.fetch("residual_published")
    assert_match(/residual commit #{head[0, 12]} is local-only/, marker.attrs.fetch("message"))
    assert_equal "ci_github_limits_reached", result[:commit]
  end

  def test_review_success_and_clean_exits_record_no_residual_commit
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)

    Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
      FileUtils.mkdir_p(File.join(worktree, "wiki"))
      File.write(File.join(worktree, "wiki", "page.md"), "edits\n")
      Hive::Markers.set(task.state_file, :review_complete, attempts: 1)
    end
    refute Hive::Markers.current(task.state_file).attrs.key?("residual_commit")

    Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
      Hive::Markers.set(task.state_file, :review_error, phase: "fix", reason: "agent_crashed")
    end
    refute Hive::Markers.current(task.state_file).attrs.key?("residual_commit")
  end

  def test_residual_commit_annotation_failure_warns_and_keeps_the_marker
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)

    _out, err = capture_io do
      with_replaced_singleton_method(
        Hive::ReviewResidualCommit, :annotate!, ->(*, **) { raise IOError, "disk gone" }
      ) do
        Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
          FileUtils.mkdir_p(File.join(worktree, "wiki"))
          File.write(File.join(worktree, "wiki", "page.md"), "edits\n")
          Hive::Markers.set(task.state_file, :review_error, phase: "fix", reason: "agent_crashed")
        end
      end
    end

    assert_match(/could not record residual commit \h+ on the marker: disk gone/, err)
    marker = Hive::Markers.current(task.state_file)
    assert_equal "agent_crashed", marker.attrs.fetch("reason")
    refute marker.attrs.key?("residual_commit")
  end

  # The clean / auto_committed branch must leave the stage's own
  # `result[:commit]` alone — only the overwrite branch mutates.
  def test_with_stage_events_preserves_result_commit_when_auto_committing
    root, task, worktree = make_task_and_worktree("6-review")
    remember(root, worktree)

    result = Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
      FileUtils.mkdir_p(File.join(worktree, "wiki"))
      File.write(File.join(worktree, "wiki", "page.md"), "edits\n")
      Hive::Markers.set(task.state_file, :review_complete, attempts: 1)
      { commit: "review_complete", status: :complete }
    end

    assert_equal "review_complete", result[:commit],
                 "result[:commit] must be preserved when CleanExit auto-commits residue"
    assert_equal :complete, result[:status]
  end

  def test_execute_auto_commit_warns_and_preserves_result_when_promotion_is_rejected
    root, task, worktree = make_task_and_worktree("4-execute")
    remember(root, worktree)
    original_result = { commit: "execute_failed", status: :error }
    rejected = lambda do |*_args|
      raise Hive::WorktreeError, "synthetic recovery rejection"
    end

    result = nil
    _out, err = capture_io do
      with_replaced_singleton_method(
        Hive::Stages::Execute, :recover_committed_residue!, rejected
      ) do
        result = Hive::Stages::Base.with_stage_events(task, cfg: @cfg) do
          FileUtils.mkdir_p(File.join(worktree, "wiki"))
          File.write(File.join(worktree, "wiki", "page.md"), "edits\n")
          Hive::Markers.set(task.state_file, :error, reason: "dirty_worktree")
          original_result
        end
      end
    end

    assert_equal original_result, result
    assert_includes err, "execute residue auto-commit could not complete the stage"
    assert_includes err, "synthetic recovery rejection"
    marker = Hive::Markers.current(task.state_file)
    assert_equal :error, marker.name
    assert_equal "dirty_worktree", marker.attrs.fetch("reason")
  end

  private

  def deep_dup_default_cfg
    require "yaml"
    YAML.unsafe_load(YAML.dump(Hive::Config::DEFAULTS))
  end
end
