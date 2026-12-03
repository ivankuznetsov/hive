require "test_helper"
require "hive/task"
require "hive/stages/clean_exit"
require "hive/stages/review"

class HiveStagesReviewPreFixCleanExitTest < Minitest::Test
  include HiveTestHelper

  FakeTask = Struct.new(:folder, :slug, :state_file, keyword_init: true)

  def fake_task
    folder = Dir.mktmpdir("hive-review-task")
    FakeTask.new(
      folder: folder,
      slug: "demo-260530-aaaa",
      state_file: File.join(folder, "task.md")
    )
  end

  def teardown
    FileUtils.rm_rf(@task.folder) if @task
  end

  def test_prepare_worktree_for_fix_returns_clean_when_cleanup_reports_clean
    @task = fake_task
    status_calls = 0

    with_replaced_singleton_method(Hive::Stages::Review, :worktree_status, lambda { |_path|
      status_calls += 1
      :dirty
    }) do
      with_replaced_singleton_method(Hive::Stages::CleanExit, :run!, ->(**_kwargs) { { status: :clean } }) do
        result = Hive::Stages::Review.send(:prepare_worktree_for_fix, @task, {}, "/worktree")

        assert_equal :clean, result
      end
    end

    assert_equal 1, status_calls
  end

  def test_prepare_worktree_for_fix_preserves_cleanup_git_failure
    @task = fake_task

    with_replaced_singleton_method(Hive::Stages::Review, :worktree_status, ->(_path) { :dirty }) do
      with_replaced_singleton_method(Hive::Stages::CleanExit, :run!, lambda { |**_kwargs|
        { status: :git_failed, message: "git status exploded" }
      }) do
        result = Hive::Stages::Review.send(:prepare_worktree_for_fix, @task, {}, "/worktree")

        assert_equal({ status: :git_failed, message: "git status exploded" }, result)
      end
    end
  end

  def test_prepare_worktree_for_fix_surfaces_safety_failure_detail
    @task = fake_task
    cleanup = {
      status: :safety_violation,
      message: "auto-commit safety check failed: wiki/link: staged symlinks are not eligible"
    }

    with_replaced_singleton_method(Hive::Stages::Review, :worktree_status, ->(_path) { :dirty }) do
      with_replaced_singleton_method(Hive::Stages::CleanExit, :run!, ->(**_kwargs) { cleanup }) do
        result = Hive::Stages::Review.send(:prepare_worktree_for_fix, @task, {}, "/worktree")

        assert_equal cleanup, result
        assert_includes result.fetch(:message), "staged symlinks"
      end
    end
  end

  def test_prepare_worktree_for_fix_maps_cleanup_config_error_to_typed_git_failure
    @task = fake_task

    with_replaced_singleton_method(Hive::Stages::Review, :worktree_status, ->(_path) { :dirty }) do
      with_replaced_singleton_method(Hive::Stages::CleanExit, :run!, lambda { |**_kwargs|
        raise Hive::ConfigError, "bad sign_policy"
      }) do
        result = Hive::Stages::Review.send(:prepare_worktree_for_fix, @task, {}, "/worktree")

        assert_equal(
          { status: :git_failed, message: "invalid auto-commit config: bad sign_policy" },
          result
        )
      end
    end
  end

  def test_mark_pre_fix_clean_exit_failure_writes_canonical_lossless_recovery_marker
    @task = fake_task
    paths = [ "test/visual/home,desktop.png" ] +
            24.times.map { |index| "test/visual/task-#{index}.png" }
    cleanup = {
      status: :safety_violation,
      message: "oversized visual baselines",
      paths: paths
    }

    Hive::Stages::Review.send(:mark_pre_fix_clean_exit_failure, @task, cleanup, 2)

    marker = Hive::Markers.current(File.join(@task.folder, "task.md"))
    assert_equal :error, marker.name
    assert_equal "ensure_clean_on_exit_failed", marker.attrs.fetch("reason")
    assert_equal "review_pre_fix", marker.attrs.fetch("origin")
    assert_equal "safety_violation", marker.attrs.fetch("failure_kind")
    assert_equal "fix", marker.attrs.fetch("phase")
    assert_equal "2", marker.attrs.fetch("pass")
    assert_equal paths.sort,
                 JSON.parse(Base64.strict_decode64(marker.attrs.fetch("residue_paths_b64")))
    assert_operator marker.attrs.fetch("residue_paths").length, :<=, 200
    refute_includes marker.attrs.fetch("residue_paths"), "task-9.png"
  end

  def test_large_pre_fix_residue_keeps_marker_readable_and_paths_in_bounded_sidecar
    @task = fake_task
    paths = 12_000.times.map do |index|
      "test/visual/#{format('%05d', index)}-#{'baseline-' * 8}.png"
    end
    cleanup = {
      status: :safety_violation,
      message: "oversized visual baselines",
      paths: paths
    }

    Hive::Stages::Review.send(:mark_pre_fix_clean_exit_failure, @task, cleanup, 3)

    marker = Hive::Markers.current(File.join(@task.folder, "task.md"))
    assert_equal :error, marker.name
    assert_equal Hive::Stages::CleanExit::RESIDUE_PATHS_FILE,
                 marker.attrs.fetch("residue_paths_file")
    assert_equal paths.length.to_s, marker.attrs.fetch("residue_paths_count")
    refute marker.attrs.key?("residue_paths_b64")
    assert_operator marker.raw.bytesize, :<, Hive::Markers::MAX_MARKER_SCAN_BYTES

    stored = JSON.parse(
      File.read(File.join(@task.folder, Hive::Stages::CleanExit::RESIDUE_PATHS_FILE))
    )
    assert_equal paths, stored
  end

  def test_large_baseline_with_a_secret_becomes_recoverable_without_staging_source_residue
    @task = fake_task
    worktree = Dir.mktmpdir("hive-review-worktree")
    run!("git", "-C", worktree, "init", "-b", "main", "--quiet")
    run!("git", "-C", worktree, "config", "user.email", "t@example.com")
    run!("git", "-C", worktree, "config", "user.name", "T")
    run!("git", "-C", worktree, "config", "commit.gpgsign", "false")
    File.write(File.join(worktree, "README.md"), "seed\n")
    run!("git", "-C", worktree, "add", ".")
    run!("git", "-C", worktree, "commit", "-m", "seed", "--quiet")
    FileUtils.mkdir_p(File.join(worktree, "test", "visual"))
    FileUtils.mkdir_p(File.join(worktree, "lib"))
    File.binwrite(
      File.join(worktree, "test", "visual", "task.png"),
      "ordinary content\n" * 300_000 + "ghp_#{"aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hI6"}"
    )
    File.write(File.join(worktree, "lib", "repair.rb"), "meaningful change\n")

    result = Hive::Stages::Review.send(
      :prepare_worktree_for_fix, @task, Hive::Config::DEFAULTS, worktree
    )
    Hive::Stages::Review.send(:mark_pre_fix_clean_exit_failure, @task, result, 1)

    assert_equal :safety_violation, result.fetch(:status)
    assert_equal [ "test/visual/task.png" ], result.fetch(:paths)
    assert_empty `git -C #{worktree} diff --cached --name-only`
    assert_equal [ "lib/repair.rb", "test/visual/task.png" ],
                 `git -C #{worktree} status --porcelain -uall`.lines.map { |line| line[3..].strip }.sort
    marker = Hive::Markers.current(@task.state_file)
    assert_equal :error, marker.name
    assert_equal "ensure_clean_on_exit_failed", marker.attrs.fetch("reason")
    assert_equal "review_pre_fix", marker.attrs.fetch("origin")
    assert_equal "safety_violation", marker.attrs.fetch("failure_kind")
  ensure
    FileUtils.rm_rf(worktree) if worktree
  end

  def test_review_run_stops_before_fix_agent_on_recoverable_pre_fix_residue
    root = Dir.mktmpdir("hive-review-project")
    slug = "review-residue-260824-abcd"
    folder = File.join(root, ".hive-state", "stages", "6-review", slug)
    worktree = File.join(root, "worktree")
    FileUtils.mkdir_p(File.join(folder, "reviews"))
    FileUtils.mkdir_p(worktree)
    run!("git", "-C", worktree, "init", "-b", "main", "--quiet")
    run!("git", "-C", worktree, "config", "user.email", "t@example.com")
    run!("git", "-C", worktree, "config", "user.name", "T")
    run!("git", "-C", worktree, "config", "commit.gpgsign", "false")
    File.write(File.join(worktree, "README.md"), "seed\n")
    run!("git", "-C", worktree, "add", ".")
    run!("git", "-C", worktree, "commit", "-m", "seed", "--quiet")
    FileUtils.mkdir_p(File.join(worktree, "test", "visual"))
    File.binwrite(
      File.join(worktree, "test", "visual", "task.png"),
      "ordinary content\n" * 300_000 + "ghp_#{"aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hI6"}"
    )
    task = Hive::Task.new(folder)
    File.write(task.state_file, "---\nslug: #{slug}\n---\n")
    File.write(task.worktree_yml_path, { "path" => worktree, "branch" => slug }.to_yaml)
    File.write(File.join(folder, "reviews", "stub-reviewer-01.md"), "## High\n- [x] apply a fix\n")
    Hive::Markers.set(task.state_file, :review_waiting, pass: 1, escalations: 1)

    with_replaced_singleton_method(Hive::Stages::Review, :canonical_worktree_root, ->(_task, _cfg) { root }) do
      owned_pointer = ->(_folder, **_kwargs) { { "path" => worktree, "branch" => slug } }
      with_replaced_singleton_method(Hive::Worktree, :read_owned_pointer, owned_pointer) do
        with_replaced_singleton_method(Hive::Stages::Review, :reviewer_compare_ref, ->(_cfg, _ops) { "main" }) do
          result = Hive::Stages::Review.run!(task, { "review" => {} })

          assert_equal :review_error, result.fetch(:status)
          assert_equal "ensure_clean_on_exit_failed_pass_01", result.fetch(:commit)
        end
      end
    end

    marker = Hive::Markers.current(task.state_file)
    assert_equal :error, marker.name
    assert_equal "ensure_clean_on_exit_failed", marker.attrs.fetch("reason")
    assert_equal "review_pre_fix", marker.attrs.fetch("origin")
    assert_equal "safety_violation", marker.attrs.fetch("failure_kind")
  ensure
    FileUtils.rm_rf(root) if root
  end

  def test_emit_pre_fix_clean_exit_event_is_best_effort
    @task = fake_task

    with_replaced_singleton_method(Hive::Events, :emit, ->(**_kwargs) { raise IOError, "blocked" }) do
      result = Hive::Stages::Review.send(
        :emit_pre_fix_clean_exit_event,
        @task,
        { head: "abc123", paths: [ "wiki/page.md" ] }
      )

      assert_nil result
    end
  end

  def test_prepare_worktree_for_fix_preserves_preflight_status_failure_without_calling_clean_exit
    @task = fake_task
    clean_exit_called = false

    with_replaced_singleton_method(Hive::Stages::Review, :worktree_status, ->(_path) { [ :status_failed, "fatal: broken" ] }) do
      with_replaced_singleton_method(Hive::Stages::CleanExit, :run!, ->(**_kw) { clean_exit_called = true; { status: :clean } }) do
        result = Hive::Stages::Review.send(:prepare_worktree_for_fix, @task, {}, "/worktree")

        assert_equal [ :status_failed, "fatal: broken" ], result
      end
    end
    refute clean_exit_called
  end

  def test_prepare_worktree_for_fix_delegates_clean_preflight_to_catch_ignored_submodule_dirt
    @task = fake_task
    with_tmp_dir do |dir|
      worktree, sub_path = init_worktree_with_ignored_submodule(dir)
      File.write(File.join(worktree, sub_path, "nested.txt"), "dirty nested\n")

      # Shared worktree_status retains default Git visibility (sees :clean).
      assert_equal :clean, Hive::Stages::Review.worktree_status(worktree)
      refute Hive::Stages::Review.worktree_dirty?(worktree)

      # prepare_worktree_for_fix delegates to CleanExit anyway and blocks pre-fix.
      result = Hive::Stages::Review.send(
        :prepare_worktree_for_fix, @task, Hive::Config::DEFAULTS, worktree
      )

      assert_kind_of Hash, result
      assert_equal :git_failed, result.fetch(:status)
      assert_equal [ sub_path ], result.fetch(:recovery_paths)
      assert_equal "dirty nested\n", File.read(File.join(worktree, sub_path, "nested.txt"))
    end
  end

  def test_prepare_worktree_for_fix_followup_uses_read_only_strict_status_after_auto_commit
    @task = fake_task
    with_tmp_dir do |dir|
      worktree, sub_path = init_worktree_with_ignored_submodule(dir)
      File.write(File.join(worktree, "preexisting.txt"), "commit me\n")
      # Simulate a post-commit hook dirtying an ignored submodule after the pre-commit snapshot.
      hook = File.join(worktree, ".git", "hooks", "post-commit")
      File.write(hook, "#!/bin/sh\necho hook-dirt > \"#{File.join(worktree, sub_path, 'nested.txt')}\"\n")
      File.chmod(0o755, hook)

      add_calls = 0
      original_capture = Hive::Stages::AutoCommit.method(:capture_git_with_timeout)
      result = with_replaced_singleton_method(
        Hive::Stages::AutoCommit, :capture_git_with_timeout,
        lambda { |argv, **kwargs|
          add_calls += 1 if argv.include?("add")
          original_capture.call(argv, **kwargs)
        }
      ) do
        Hive::Stages::Review.send(
          :prepare_worktree_for_fix, @task, Hive::Config::DEFAULTS, worktree
        )
      end

      assert_equal :dirty, result, "read-only strict follow-up must observe ignored nested dirt left by hook"
      assert_equal 1, add_calls, "follow-up must be read-only and must not rerun auto-staging"
    end
  end

  def test_strict_worktree_status_maps_clean_dirty_and_failure
    with_replaced_singleton_method(Hive::Stages::CleanExit, :porcelain_status, ->(_p) { { status: :ok, entries: [] } }) do
      assert_equal :clean, Hive::Stages::Review.strict_worktree_status("/worktree")
    end
    with_replaced_singleton_method(Hive::Stages::CleanExit, :porcelain_status, ->(_p) { { status: :ok, entries: [ { xy: " M", path: "sub" } ] } }) do
      assert_equal :dirty, Hive::Stages::Review.strict_worktree_status("/worktree")
    end
    with_replaced_singleton_method(Hive::Stages::CleanExit, :porcelain_status, ->(_p) { { status: :git_failed, message: "git boom" } }) do
      assert_equal [ :status_failed, "git boom" ], Hive::Stages::Review.strict_worktree_status("/worktree")
    end
  end

  private

  def init_worktree_with_ignored_submodule(dir, sub_rel: "vendor/sub")
    sub_origin = File.join(dir, "sub-origin")
    worktree = File.join(dir, "worktree")
    FileUtils.mkdir_p([ sub_origin, worktree ])
    run!("git", "-C", sub_origin, "init", "-b", "main", "--quiet")
    run!("git", "-C", sub_origin, "config", "user.email", "t@example.com")
    run!("git", "-C", sub_origin, "config", "user.name", "T")
    run!("git", "-C", sub_origin, "config", "commit.gpgsign", "false")
    File.write(File.join(sub_origin, "nested.txt"), "nested\n")
    run!("git", "-C", sub_origin, "add", ".")
    run!("git", "-C", sub_origin, "commit", "-m", "init sub", "--quiet")

    run!("git", "-C", worktree, "init", "-b", "main", "--quiet")
    run!("git", "-C", worktree, "config", "user.email", "t@example.com")
    run!("git", "-C", worktree, "config", "user.name", "T")
    run!("git", "-C", worktree, "config", "commit.gpgsign", "false")
    File.write(File.join(worktree, "README.md"), "seed\n")
    run!("git", "-C", worktree, "add", ".")
    run!("git", "-C", worktree, "commit", "-m", "seed", "--quiet")
    run!("git", "-C", worktree, "-c", "protocol.file.allow=always", "submodule", "add", "--quiet", sub_origin, sub_rel)
    run!("git", "-C", worktree, "commit", "-m", "add submodule", "--quiet")
    run!("git", "-C", worktree, "config", "-f", ".gitmodules", "submodule.#{sub_rel}.ignore", "all")
    run!("git", "-C", worktree, "add", ".gitmodules")
    run!("git", "-C", worktree, "commit", "-m", "ignore sub", "--quiet")
    [ worktree, sub_rel ]
  end
end
