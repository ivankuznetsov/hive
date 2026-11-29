require_relative "../../test_helper"

require "hive/markers"
require "hive/commands/run"
require "hive/stages/auto_commit"
require "hive/stages/base"
require "hive/stages/clean_exit"
require "hive/stages/finalize"
require "hive/stages/review"
require "hive/worktree"

# Targeted coverage for branches the existing unit/integration tests
# don't reach. Each test below exists to keep one specific line in the
# 100%-line-coverage gate enforced by HIVE_COVERAGE_MIN_LINE=100.
# Grouped by source file so a future change touching one file doesn't
# require chasing tests across the suite.
class CleanExitCoverageGapsTest < Minitest::Test
  include HiveTestHelper

  # Stand-in for Hive::Task with the minimal surface enforce_clean_exit!
  # and the log-residue helper need.
  Task = Struct.new(:folder, :state_file, :worktree_yml_path, :log_dir, :slug) do
    def respond_to_missing?(_name, _include_private = false); false; end
  end

  def make_task(dir, slug: "cov-260528-aaaa")
    folder = File.join(dir, "stage", slug)
    FileUtils.mkdir_p(folder)
    state_file = File.join(folder, "task.md")
    File.write(state_file, "<!-- COMPLETE -->\n")
    log_dir = File.join(folder, "logs")
    Task.new(folder, state_file, File.join(folder, "worktree.yml"),
             log_dir, slug)
  end

  # --- base.rb:244 — unexpected CleanExit status falls through to else ---

  def test_enforce_clean_exit_returns_envelope_for_unknown_clean_exit_status
    with_tmp_dir do |dir|
      task = make_task(dir)
      worktree = File.join(dir, "worktree")
      FileUtils.mkdir_p(worktree)
      File.write(task.worktree_yml_path, "path: #{worktree}\n")

      with_replaced_singleton_method(Hive::Stages::CleanExit, :run!, ->(**_kwargs) { { status: :surprise } }) do
        out = Hive::Stages::Base.send(:enforce_clean_exit!, task, {}, "8-finalize")

        assert_equal({ status: :surprise, overwrote_marker: false }, out,
                     "unknown CleanExit status must surface as overwrote_marker:false; line 244")
      end
    end
  end

  # --- base.rb:262-263 — generic StandardError swallowed with warn + nil ---

  def test_enforce_clean_exit_rescues_generic_standard_error
    with_tmp_dir do |dir|
      task = make_task(dir)
      worktree = File.join(dir, "worktree")
      FileUtils.mkdir_p(worktree)
      File.write(task.worktree_yml_path, "path: #{worktree}\n")

      out_capture = nil
      err_capture = nil
      with_replaced_singleton_method(Hive::Stages::CleanExit, :run!, ->(**_kwargs) { raise StandardError, "boom" }) do
        out_capture, err_capture = capture_io do
          assert_nil Hive::Stages::Base.send(:enforce_clean_exit!, task, {}, "8-finalize"),
                     "generic rescue must return nil; line 263"
        end
      end

      _ = out_capture
      assert_match(/ensure_clean_on_exit raised StandardError: boom/, err_capture,
                   "warn message documents the swallow; line 262")
    end
  end

  def test_enforce_clean_exit_surfaces_escaping_config_error
    with_tmp_dir do |dir|
      task = make_task(dir)
      worktree = File.join(dir, "worktree")
      FileUtils.mkdir_p(worktree)
      File.write(task.worktree_yml_path, "path: #{worktree}\n")

      result = nil
      with_replaced_singleton_method(Hive::Stages::CleanExit, :run!, lambda { |**_kwargs|
        raise Hive::ConfigError, "bad sign policy"
      }) do
        _out, err = capture_io do
          result = Hive::Stages::Base.send(:enforce_clean_exit!, task, {}, "8-finalize")
        end

        assert_match(/ensure_clean_on_exit invalid config: bad sign policy/, err)
      end

      assert_equal({ status: :git_failed, overwrote_marker: true }, result)
      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "ensure_clean_on_exit_failed", marker.attrs.fetch("reason")
      assert_equal "git_failed", marker.attrs.fetch("failure_kind")
    end
  end

  # --- base.rb:269 — safe_current_marker rescues StandardError ---

  def test_safe_current_marker_rescues_and_returns_nil
    with_replaced_singleton_method(Hive::Markers, :current, ->(_path) { raise "disk gone" }) do
      task = Task.new("/nonexistent", "/nonexistent/task.md", nil, nil, "x")
      assert_nil Hive::Stages::Base.send(:safe_current_marker, task),
                 "marker read failure must not propagate; line 269"
    end
  end

  # --- base.rb:279 — read_worktree_path rescues pointer-read failure ---

  def test_read_worktree_path_rescues_pointer_read_failure
    with_tmp_dir do |dir|
      task = make_task(dir)
      File.write(task.worktree_yml_path, "path: /tmp/whatever\n")
      with_replaced_singleton_method(Hive::Worktree, :read_pointer, ->(_folder) { raise "yaml corrupt" }) do
        assert_nil Hive::Stages::Base.send(:read_worktree_path, task),
                   "corrupt worktree.yml must not crash; line 279"
      end
    end
  end

  def test_controller_move_rejects_a_foreign_task_in_stage_and_command_boundaries
    workflow = Object.new
    workflow.define_singleton_method(:controller?) { true }
    original = Struct.new(
      :workflow, :workflow_generation, :project_root, :slug, keyword_init: true
    ).new(
      workflow: workflow, workflow_generation: "generation-1",
      project_root: "/project", slug: "repair"
    )
    moved = original.dup
    moved.project_root = "/other-project"

    with_replaced_singleton_method(Hive::Task, :new, ->(*, **) { moved }) do
      assert_raises(Hive::InvalidTaskPath) do
        Hive::Stages::Base.send(
          :task_after_controller_move, original,
          moved_task_folder: "/other-project/task"
        )
      end
      assert_raises(Hive::InvalidTaskPath) do
        Hive::Commands::Run.allocate.send(
          :task_after_patrol_fix_move, original,
          moved_task_folder: "/other-project/task"
        )
      end
    end
  end

  def test_controller_exception_rebinding_failure_keeps_the_original_task
    workflow = Object.new
    workflow.define_singleton_method(:controller?) { true }
    workflow.define_singleton_method(:stage_dirs) { raise Hive::ConfigError, "bad workflow" }
    task = Struct.new(:folder, :workflow, keyword_init: true).new(
      folder: "/missing/task", workflow: workflow
    )

    assert_same task, Hive::Stages::Base.send(:task_after_controller_exception, task)
  end

  def test_lightweight_task_with_a_missing_worktree_pointer_exits
    task = Task.new("/missing", "/missing/task.md", nil, nil, "repair")
    with_replaced_singleton_method(Hive::Worktree, :read_pointer, ->(*) { nil }) do
      _out, err, status = with_captured_exit do
        Hive::Stages::Base.send(:worktree_pointer_or_exit, task)
      end
      assert_equal 1, status
      assert_match(/worktree pointer.*no longer exists/, err)
    end
  end

  # --- clean_exit.rb:58 — staged_auto_commit_paths failure path ---

  def test_clean_exit_run_returns_git_failed_when_staged_paths_fails
    fake_add = { success: true, stdout: "", stderr: "", timed_out: false, message: nil }
    fake_reset = { success: true, message: nil, timed_out: false }
    fake_staged = { success: false, message: "git diff --cached failed: lock" }

    capture = ->(argv, **_kw) { argv.include?("add") ? fake_add : fake_reset }

    with_replaced_singleton_method(Hive::Stages::CleanExit, :porcelain_status,
                                   ->(_path) { { status: :ok, porcelain: "M  wiki/foo.md\0", paths: [ "wiki/foo.md" ], entries: [ { xy: "M ", path: "wiki/foo.md" } ] } }) do
      with_replaced_singleton_method(Hive::Stages::CleanExit, :git_operation_state, ->(_path) { { status: :ok } }) do
        with_replaced_singleton_method(Hive::Stages::AutoCommit, :capture_git_with_timeout, capture) do
          with_replaced_singleton_method(Hive::Stages::AutoCommit, :staged_auto_commit_paths,
                                         ->(_path, **_kw) { fake_staged }) do
            out = run_clean_exit
            assert_equal :git_failed, out[:status], "staged-paths failure → :git_failed; line 58"
            assert_match(/git diff --cached failed/, out[:message])
          end
        end
      end
    end
  end

  def test_clean_exit_persist_residue_paths_returns_false_when_write_fails
    directory = Object.new
    directory.define_singleton_method(:atomic_write) do |*|
      raise IOError, "disk unavailable"
    end

    with_replaced_singleton_method(Hive::Stages::CleanExit, :residue_directory,
                                   ->(_folder) { directory }) do
      refute Hive::Stages::CleanExit.send(:persist_residue_paths, "/task", "[]")
    end
  end

  def test_clean_exit_porcelain_status_rejects_malformed_record
    capture = lambda do |_argv, **_kwargs|
      { success: true, stdout: "M malformed\0" }
    end

    with_replaced_singleton_method(Hive::Stages::AutoCommit, :capture_git_with_timeout, capture) do
      result = Hive::Stages::CleanExit.send(:porcelain_status, "/worktree")

      assert_equal :git_failed, result.fetch(:status)
      assert_match(/malformed porcelain data/, result.fetch(:message))
    end
  end

  def test_clean_exit_git_operation_state_error_and_malformed_paths
    [
      [ { success: false, timed_out: true, message: "git rev-parse --git-path timed out after 300s" }, /timed out/, true ],
      [ { success: false, timed_out: false, message: "git rev-parse --git-path failed: fatal: bad repo" }, /fatal: bad repo/, false ],
      [ { success: true, stdout: ".git/MERGE_HEAD\n" }, /malformed git-path data/, false ],
      [ { success: true, stdout: ".git/MERGE_HEAD\n.git/a\n.git/b\n.git/c\n.git/bad\xFF\n".b }, /non-UTF-8 git-path data/, false ]
    ].each do |fake_res, pattern, expect_timeout|
      with_replaced_singleton_method(Hive::Stages::AutoCommit, :capture_git_with_timeout, ->(_argv, **_kw) { fake_res }) do
        result = Hive::Stages::CleanExit.git_operation_state("/worktree")
        assert_equal :git_failed, result.fetch(:status)
        assert_match(pattern, result.fetch(:message))
        assert_equal(expect_timeout, result[:timed_out] == true)
      end
    end

    good_paths = ".git/MERGE_HEAD\n.git/rebase-merge\n.git/rebase-apply\n.git/CHERRY_PICK_HEAD\n.git/REVERT_HEAD\n"
    with_replaced_singleton_method(Hive::Stages::AutoCommit, :capture_git_with_timeout,
                                   ->(_argv, **_kw) { { success: true, stdout: good_paths } }) do
      with_replaced_singleton_method(File, :lstat, ->(_p) { raise Errno::EACCES, "denied" }) do
        result = Hive::Stages::CleanExit.git_operation_state("/worktree")
        assert_equal :git_failed, result.fetch(:status)
        assert_match(/failed to inspect Git operation state/, result.fetch(:message))
      end
    end
  end

  def test_auto_commit_staged_paths_rejects_malformed_nul_framing_and_invalid_utf8
    [
      [ "lib/foo.rb", :malformed, /malformed NUL-delimited/ ],
      [ "\0", :malformed, /malformed NUL-delimited/ ],
      [ "lib/foo.rb\0\0", :malformed, /malformed NUL-delimited/ ],
      [ "lib/foo.rb\0bad\xFF.rb\0".b, :invalid_encoding, /non-UTF-8/ ]
    ].each do |stdout, flag, pattern|
      with_replaced_singleton_method(Hive::Stages::AutoCommit, :capture_git_with_timeout,
                                     ->(_argv, **_kw) { { success: true, stdout: stdout } }) do
        result = Hive::Stages::AutoCommit.staged_auto_commit_paths("/worktree", strict_submodules: true)
        refute result[:success]
        assert result[flag], "expected #{flag} for #{stdout.inspect}"
        assert_match(pattern, result[:message])
      end
    end
  end

  def test_clean_exit_run_handles_post_staging_unmerged_inconsistent_and_malformed_branches
    fake_add = { success: true, stdout: "", stderr: "", timed_out: false, message: nil }
    fake_reset = { success: true, message: nil, timed_out: false }
    capture = ->(argv, **_kw) { argv.include?("add") ? fake_add : fake_reset }
    initial_ok = {
      status: :ok, porcelain: "M  wiki/foo.md\0", paths: [ "wiki/foo.md" ],
      entries: [ { xy: "M ", path: "wiki/foo.md" } ]
    }

    [
      [ { decision: :unmerged, entries: (1..6).map { |i| { xy: "UU", path: "f#{i}.rb" } } }, /unmerged entries.*and 1 more/ ],
      [ { decision: :inconsistent }, /disagreed/ ],
      [ { decision: :malformed }, /malformed porcelain data/ ]
    ].each do |fake_decision, pattern|
      with_replaced_singleton_method(Hive::Stages::CleanExit, :porcelain_status, ->(_path) { initial_ok }) do
        with_replaced_singleton_method(Hive::Stages::CleanExit, :git_operation_state, ->(_path) { { status: :ok } }) do
          with_replaced_singleton_method(Hive::Stages::AutoCommit, :capture_git_with_timeout, capture) do
            with_replaced_singleton_method(Hive::Stages::AutoCommit, :staged_auto_commit_paths,
                                           ->(_path, **_kw) { { success: true, paths: [ "wiki/foo.md" ] } }) do
              with_replaced_singleton_method(Hive::Stages::CleanExit, :classify_post_staging, ->(_e, _s) { fake_decision }) do
                out = run_clean_exit
                assert_equal :git_failed, out[:status]
                assert_match(pattern, out[:message])
                refute out.key?(:recovery_paths)
              end
            end
          end
        end
      end
    end
  end

  def test_clean_exit_sanitize_diagnostic_text_scrubs_invalid_bytes_and_truncates_multibyte_safely
    raw = "prefix \xFF\xFE ".b + ("é" * 20).b
    sanitized = Hive::Stages::CleanExit.sanitize_diagnostic_text(raw, max_bytes: 15)
    assert sanitized.valid_encoding?
    assert_operator sanitized.bytesize, :<=, 15
    assert_includes sanitized, "?"
  end

  def test_clean_exit_run_returns_git_failed_when_safety_inspection_fails
    fake_add = { success: true, stdout: "", stderr: "", timed_out: false, message: nil }
    fake_reset = { success: true, message: nil, timed_out: false }
    fake_staged = { success: true, paths: [ "wiki/foo.md" ], message: nil }
    fake_safety = { success: false, message: "git cat-file failed: missing object" }
    capture = ->(argv, **_kw) { argv.include?("add") ? fake_add : fake_reset }
    ok_status = { status: :ok, porcelain: "M  wiki/foo.md\0", paths: [ "wiki/foo.md" ], entries: [ { xy: "M ", path: "wiki/foo.md" } ] }

    with_replaced_singleton_method(Hive::Stages::CleanExit, :porcelain_status, ->(_path) { ok_status }) do
      with_replaced_singleton_method(Hive::Stages::CleanExit, :git_operation_state, ->(_path) { { status: :ok } }) do
        with_replaced_singleton_method(Hive::Stages::AutoCommit, :capture_git_with_timeout, capture) do
          with_replaced_singleton_method(Hive::Stages::AutoCommit, :staged_auto_commit_paths,
                                         ->(_path, **_kw) { fake_staged }) do
            with_replaced_singleton_method(Hive::Stages::AutoCommit, :auto_commit_scope_check_enabled?,
                                           ->(_cfg) { false }) do
              with_replaced_singleton_method(Hive::Stages::AutoCommit, :auto_commit_sign_policy_for,
                                             ->(_cfg) { :inherit }) do
                with_replaced_singleton_method(Hive::Stages::AutoCommit, :auto_commit_sign_policy_failure,
                                               ->(_path, _policy) { nil }) do
                  with_replaced_singleton_method(Hive::Stages::AutoCommit, :auto_commit_safety_violations,
                                                 ->(_path, _paths, cfg:) { fake_safety }) do
                    out = run_clean_exit

                    assert_equal :git_failed, out.fetch(:status)
                    assert_match(/git cat-file failed/, out.fetch(:message))
                  end
                end
              end
            end
          end
        end
      end
    end
  end

  # --- clean_exit.rb:76 — auto_commit_git_commit failure path ---

  def test_clean_exit_run_returns_git_failed_when_git_commit_fails
    fake_add = { success: true, stdout: "", stderr: "", timed_out: false, message: nil }
    fake_reset = { success: true, message: nil, timed_out: false }
    fake_staged = { success: true, paths: [ "wiki/foo.md" ], message: nil }
    fake_commit = { success: false, message: "git commit: signature required" }

    capture = ->(argv, **_kw) { argv.include?("add") ? fake_add : fake_reset }
    ok_status = { status: :ok, porcelain: "M  wiki/foo.md\0", paths: [ "wiki/foo.md" ], entries: [ { xy: "M ", path: "wiki/foo.md" } ] }

    with_replaced_singleton_method(Hive::Stages::CleanExit, :porcelain_status, ->(_path) { ok_status }) do
      with_replaced_singleton_method(Hive::Stages::CleanExit, :git_operation_state, ->(_path) { { status: :ok } }) do
        with_replaced_singleton_method(Hive::Stages::AutoCommit, :capture_git_with_timeout, capture) do
          with_replaced_singleton_method(Hive::Stages::AutoCommit, :staged_auto_commit_paths,
                                         ->(_path, **_kw) { fake_staged }) do
            with_replaced_singleton_method(Hive::Stages::AutoCommit, :auto_commit_scope_check_enabled?,
                                           ->(_cfg) { false }) do
              with_replaced_singleton_method(Hive::Stages::AutoCommit, :auto_commit_sign_policy_for,
                                             ->(_cfg) { :inherit }) do
                with_replaced_singleton_method(Hive::Stages::AutoCommit, :auto_commit_sign_policy_failure,
                                               ->(_p, _s) { nil }) do
                  with_replaced_singleton_method(
                    Hive::Stages::AutoCommit, :auto_commit_safety_violations,
                    ->(_path, _paths, cfg:) { { success: true, violations: [] } }
                  ) do
                    with_replaced_singleton_method(Hive::Stages::AutoCommit, :auto_commit_git_commit,
                                                   ->(_p, _s, _m) { fake_commit }) do
                      out = run_clean_exit
                      assert_equal :git_failed, out[:status], "commit failure → :git_failed; line 76"
                      assert_match(/signature required/, out[:message])
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end

  # --- clean_exit.rb:137, 138 — reset failure during failure_with_unstage ---

  def test_failure_with_unstage_concatenates_reset_failure_message
    reset_fail = { success: false, message: "git reset: index.lock present", timed_out: true }

    with_replaced_singleton_method(Hive::Stages::AutoCommit, :capture_git_with_timeout,
                                   ->(_argv, **_kw) { reset_fail }) do
      out = Hive::Stages::CleanExit.send(
        :failure_with_unstage, "/x", :scope_violation,
        message: "scope rejected wiki/foo", paths: [ "wiki/foo" ]
      )

      assert_equal :scope_violation, out[:status]
      assert_match(/scope rejected wiki\/foo; git reset: index.lock present/, out[:message],
                   "concatenated message preserves both failures; line 137")
      assert_equal true, out[:timed_out], "timed_out propagates from reset failure; line 138"
    end
  end

  # --- finalize.rb:224 — log writer rescue when File.write raises ---

  def test_finalize_residue_log_writer_rescues_write_failure
    with_tmp_dir do |dir|
      task = make_task(dir)
      result = { head: "abc123", commit_subject: "chore(8-finalize): commit residual worktree changes",
                 paths: [ "wiki/foo.md" ] }

      with_replaced_singleton_method(File, :write, ->(*_args) { raise Errno::EACCES, "Permission denied" }) do
        _, err = capture_io do
          Hive::Stages::Finalize.send(:log_finalize_residue_committed, task, result)
        end

        assert_match(/finalize-residue log write failed.*Errno::EACCES/, err,
                     "log-write failure must warn but not raise; line 224")
      end
    end
  end

  # --- review.rb shims (1557, 1569, 1573, 1674) ---
  # These are module_function shims that delegate to Hive::Stages::AutoCommit.
  # Coverage lands on the line that performs the delegation when called.

  def test_review_shims_delegate_to_auto_commit
    cfg = { "review" => { "fix" => { "auto_commit" => { "scope_check" => { "allowed_paths" => [ "wiki/**" ] } } } } }

    # 1557 — auto_commit_scope_config
    scope_cfg = Hive::Stages::Review.send(:auto_commit_scope_config, cfg)
    refute_nil scope_cfg, "shim must delegate and return the AutoCommit-resolved scope config"

    # 1569 — normalize_staged_path
    assert_equal "wiki/foo.md",
                 Hive::Stages::Review.send(:normalize_staged_path, "wiki/foo.md"),
                 "shim must delegate to AutoCommit.normalize_staged_path"

    # 1573 — staged_path_matches_glob?
    assert Hive::Stages::Review.send(:staged_path_matches_glob?, "wiki/**", "wiki/notes.md"),
           "shim must delegate to AutoCommit.staged_path_matches_glob?"

    # 1674 — auto_commit_signing_error?
    refute Hive::Stages::Review.send(:auto_commit_signing_error?, "unrelated"),
           "shim must delegate to AutoCommit.auto_commit_signing_error?"
    assert Hive::Stages::Review.send(:auto_commit_signing_error?,
                                     "gpg: signing failed: No secret key"),
           "delegation must surface AutoCommit's truthy verdict for signing-error messages"
  end

  private

  def run_clean_exit
    Hive::Stages::CleanExit.run!(
      worktree_path: "/x",
      stage: "8-finalize",
      task: Task.new("/x", "/x/task.md", "/x/wt.yml", "/x/logs", "cov-260528-aaaa"),
      cfg: {},
      reason: :stage_exit
    )
  end
end
