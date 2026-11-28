require "test_helper"
require "hive/commands/init"
require "hive/commands/run"
require "hive/stages/finalize"
require "hive/task"

class RunFinalizeTest < Minitest::Test
  include HiveTestHelper

  def setup
    @prev_path = ENV["PATH"]
    @prev_bin = ENV["HIVE_CLAUDE_BIN"]
    ENV["HIVE_CLAUDE_BIN"] = FAKE_CLAUDE_FIXTURE
    @gh_dir = Dir.mktmpdir("fake-gh-bin")
    File.symlink(FAKE_GH_FIXTURE, File.join(@gh_dir, "gh"))
    ENV["PATH"] = "#{@gh_dir}:#{@prev_path}"
    @gh_log_dir = Dir.mktmpdir("fake-gh-log")
    ENV["HIVE_FAKE_GH_LOG_DIR"] = @gh_log_dir
  end

  def teardown
    ENV["PATH"] = @prev_path
    ENV["HIVE_CLAUDE_BIN"] = @prev_bin
    FileUtils.rm_rf(@gh_dir) if @gh_dir
    FileUtils.rm_rf(@gh_log_dir) if @gh_log_dir
    Array(@worktree_paths).each { |p| FileUtils.rm_rf(p) }
    %w[
      HIVE_FAKE_CLAUDE_WRITE_FILE HIVE_FAKE_CLAUDE_WRITE_CONTENT
      HIVE_FAKE_GH_LOG_DIR HIVE_FAKE_GH_PR_BODY HIVE_FAKE_GH_READY_EXIT
      HIVE_FAKE_GH_READY_STDERR HIVE_FAKE_GH_EDIT_EXIT HIVE_FAKE_GH_EDIT_STDERR
      HIVE_FAKE_GH_VIEW_EXIT HIVE_FAKE_GH_AUTH_EXIT
    ].each { |k| ENV.delete(k) }
  end

  def gh_argv_log
    path = File.join(@gh_log_dir, "fake-gh-argv.log")
    File.exist?(path) ? File.read(path) : ""
  end

  def with_stubbed_singleton_method(object, name, replacement)
    original = object.method(name)
    object.define_singleton_method(name, replacement)
    yield
  ensure
    object.define_singleton_method(name) do |*args, **kwargs, &block|
      original.call(*args, **kwargs, &block)
    end
  end

  def setup_finalize_task(dir)
    capture_io { Hive::Commands::Init.new(dir).call }
    cfg_path = File.join(dir, ".hive-state", "config.yml")
    cfg = YAML.safe_load(File.read(cfg_path))
    worktree_root = Dir.mktmpdir("finalize-wt-root-")
    @worktree_paths ||= []
    @worktree_paths << worktree_root
    cfg["worktree_root"] = worktree_root
    File.write(cfg_path, cfg.to_yaml)
    slug = "fix-bug-260424-aaaa"
    task_dir = File.join(dir, ".hive-state", "stages", "8-finalize", slug)
    FileUtils.mkdir_p(task_dir)
    ensure_test_task_identity(task_dir)
    File.write(File.join(task_dir, "plan.md"), "plan content")
    FileUtils.mkdir_p(File.join(task_dir, "reviews"))
    File.write(File.join(task_dir, "reviews", "codex-01.md"), "- [x] fixed\n")
    worktree_path = File.join(worktree_root, slug)
    run!("git", "-C", dir, "worktree", "add", "--quiet", "-b", slug, worktree_path, "HEAD")
    File.write(File.join(worktree_path, "f"), "x")
    run!("git", "-C", worktree_path, "add", ".")
    run!("git", "-C", worktree_path, "commit", "-m", "wt", "--quiet")
    bare = "#{worktree_path}-remote.git"
    @worktree_paths << bare
    run!("git", "init", "--bare", bare, "--quiet")
    run!("git", "-C", worktree_path, "remote", "add", "origin", bare)
    run!("git", "-C", worktree_path, "push", "-u", "origin", slug, "--quiet")
    File.write(File.join(task_dir, "worktree.yml"),
               { "path" => worktree_path, "branch" => slug }.to_yaml)
    pr_md = File.join(task_dir, "pr.md")
    File.write(pr_md, <<~MD)
      ---
      pr_url: https://github.com/acme/app/pull/9
      pr_number: 9
      ---

      ## Summary
      draft

      <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=true -->
    MD
    [ task_dir, worktree_path, pr_md ]
  end

  # Advance the bare remote's branch through a scratch clone — optionally
  # re-applying `dup_file` as a patch-identical "rebase" commit — then fetch
  # so the worktree's upstream points at the now-diverged remote.
  def advance_upstream!(worktree_path, slug, dup_file: nil)
    bare = "#{worktree_path}-remote.git"
    scratch = Dir.mktmpdir("scratch-#{slug}-")
    @worktree_paths << scratch
    run!("git", "clone", "--quiet", "--branch", slug, bare, scratch)
    run!("git", "-C", scratch, "config", "user.email", "t@t")
    run!("git", "-C", scratch, "config", "user.name", "t")
    run!("git", "-C", scratch, "config", "commit.gpgsign", "false")
    run!("git", "-C", scratch, "commit", "--allow-empty", "-m", "upstream advance", "--quiet")
    if dup_file
      File.write(File.join(scratch, dup_file), "fix\n")
      run!("git", "-C", scratch, "add", ".")
      run!("git", "-C", scratch, "commit", "-m", "fix", "--quiet")
    end
    run!("git", "-C", scratch, "push", "--quiet", "origin", slug)
    run!("git", "-C", worktree_path, "fetch", "--quiet", "origin")
  end

  def test_finalize_writes_summary_after_agent_completion
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = pr_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
          ---
          pr_url: https://github.com/acme/app/pull/9
          pr_number: 9
          ---

          ## Summary
          final

          <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=false -->
        MD

        capture_io { Hive::Commands::Run.new(task_dir).call }

        marker = Hive::Markers.current(pr_md)
        assert_equal :complete, marker.name
        # Tightened (round-1 finding): assert the marker carries
        # `is_draft=false` so a regression accepting the open-pr
        # `is_draft=true` marker as terminal would fail.
        assert_equal "false", marker.attrs["is_draft"],
                     "finalize must require is_draft=false marker, not the open-pr is_draft=true"
        assert File.exist?(File.join(task_dir, "summary.md"))
        assert_includes File.read(File.join(task_dir, "summary.md")), "https://github.com/acme/app/pull/9"

        # AC4: runner OWNS `gh pr ready`. Argv log must show it was
        # invoked with the PR URL. A regression that drops this call
        # would silently leave the PR in draft state after finalize.
        assert_match(/arg=ready\n.*arg=https:\/\/github\.com\/acme\/app\/pull\/9/m, gh_argv_log,
                     "finalize runner must invoke `gh pr ready <pr_url>`")
      end
    end
  end

  # Project clones are allowed to fetch only the default branch. A feature
  # branch can still be configured with origin as its upstream and be fully
  # published, but `branch@{u}` is then undefined because the fetch refspec
  # does not map that branch. Finalize must observe the exact remote ref and
  # complete instead of retrying an already-pushed branch forever.
  def test_finalize_accepts_published_branch_outside_fetch_refspec
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        slug = "fix-bug-260424-aaaa"
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        run!("git", "-C", worktree_path, "config", "--unset-all", "remote.origin.fetch")
        run!("git", "-C", worktree_path, "config", "--add", "remote.origin.fetch",
             "+refs/heads/main:refs/remotes/origin/main")

        _out, _err, upstream_status = Open3.capture3(
          "git", "-C", worktree_path, "rev-parse", "#{slug}@{u}"
        )
        refute upstream_status.success?,
               "fixture must reproduce the narrow-refspec branch@{u} failure"

        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = pr_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
          ---
          pr_url: https://github.com/acme/app/pull/9
          pr_number: 9
          ---

          ## Summary
          final

          <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=false -->
        MD

        capture_io { Hive::Commands::Run.new(task_dir).call }

        marker = Hive::Markers.current(pr_md)
        assert_equal :complete, marker.name,
                     "an exact remote HEAD match must not be reported as unpushed_commits"
      end
    end
  end

  # A remote-side auto-rebase (e.g. base churn while several PRs merge in
  # quick succession) advances the PR branch and rebases the fix onto it,
  # leaving the local finalize worktree on the old base with a commit whose
  # CHANGE is already upstream (patch-identical). Finalize must fast-forward
  # the worktree instead of looping on unpushed_commits.
  def test_finalize_resyncs_stale_rebase_duplicate_instead_of_unpushed_error
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        slug = "fix-bug-260424-aaaa"
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)

        # Local fix commit (patch P) on the old base.
        File.write(File.join(worktree_path, "fixfile"), "fix\n")
        run!("git", "-C", worktree_path, "add", ".")
        run!("git", "-C", worktree_path, "commit", "-m", "fix", "--quiet")

        # Upstream advances and re-applies patch P as a patch-identical rebase.
        advance_upstream!(worktree_path, slug, dup_file: "fixfile")

        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = pr_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
          ---
          pr_url: https://github.com/acme/app/pull/9
          pr_number: 9
          ---

          ## Summary
          final

          <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=false -->
        MD

        capture_io { Hive::Commands::Run.new(task_dir).call }

        marker = Hive::Markers.current(pr_md)
        assert_equal :complete, marker.name,
                     "stale rebase-duplicate must resync and finalize, not error unpushed_commits"
        head = run!("git", "-C", worktree_path, "rev-parse", "HEAD").strip
        upstream = run!("git", "-C", worktree_path, "rev-parse", "#{slug}@{u}").strip
        assert_equal upstream, head, "finalize must fast-forward the stale worktree to its upstream"
      end
    end
  end

  # The guardrail: a local commit whose change is genuinely NOT upstream
  # (diverged, push fails non-fast-forward) must still error — never be
  # silently reset away by the rebase-duplicate fast-forward.
  def test_finalize_errors_on_genuine_unpushed_commit_when_diverged
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        slug = "fix-bug-260424-aaaa"
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)

        File.write(File.join(worktree_path, "uniquefile"), "unique\n")
        run!("git", "-C", worktree_path, "add", ".")
        run!("git", "-C", worktree_path, "commit", "-m", "unique work", "--quiet")
        head_before = run!("git", "-C", worktree_path, "rev-parse", "HEAD").strip

        # Upstream advances WITHOUT that change → diverged, push non-ff.
        advance_upstream!(worktree_path, slug)

        _out, _err, status = with_captured_exit { Hive::Commands::Run.new(task_dir).call }

        assert_equal Hive::ExitCodes::TASK_IN_ERROR, status
        marker = Hive::Markers.current(pr_md)
        assert_equal :error, marker.name
        assert_equal "unpushed_commits", marker.attrs["reason"],
                     "a genuinely unpushed unique commit must still error, never be silently discarded"
        head_after = run!("git", "-C", worktree_path, "rev-parse", "HEAD").strip
        assert_equal head_before, head_after,
                     "finalize must NOT reset a worktree that holds real unpushed work"
      end
    end
  end

  # The auto-rebase-during-review case: HEAD is a strict SUPERSET of its
  # upstream by patch-id (the remote holds an older, patch-identical version
  # of the same work) but carries an extra genuine commit, so
  # resync_stale_rebase! does not apply. Finalize must force-push
  # (--force-with-lease) and complete, NOT strand on unpushed_commits.
  def test_finalize_force_pushes_when_head_supersedes_diverged_upstream
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        slug = "fix-bug-260424-aaaa"
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)

        # Local fix commit (patch P).
        File.write(File.join(worktree_path, "fixfile"), "fix\n")
        run!("git", "-C", worktree_path, "add", ".")
        run!("git", "-C", worktree_path, "commit", "-m", "fix", "--quiet")

        # Upstream re-applies P patch-identically on a DIVERGENT commit. Done
        # inline (not via advance_upstream!) to avoid an empty advance commit:
        # git cherry would mark an empty upstream commit as missing from HEAD
        # and wrongly block the superset check.
        bare = "#{worktree_path}-remote.git"
        scratch = Dir.mktmpdir("scratch-#{slug}-")
        @worktree_paths << scratch
        run!("git", "clone", "--quiet", "--branch", slug, bare, scratch)
        run!("git", "-C", scratch, "config", "user.email", "t@t")
        run!("git", "-C", scratch, "config", "user.name", "t")
        run!("git", "-C", scratch, "config", "commit.gpgsign", "false")
        File.write(File.join(scratch, "fixfile"), "fix\n")
        run!("git", "-C", scratch, "add", ".")
        run!("git", "-C", scratch, "commit", "-m", "fix (rebased)", "--quiet")
        run!("git", "-C", scratch, "push", "--quiet", "origin", slug)
        run!("git", "-C", worktree_path, "fetch", "--quiet", "origin")

        # The worktree ALSO holds an extra genuine commit Q on top, so
        # resync_stale_rebase! bails and HEAD strictly supersedes upstream.
        File.write(File.join(worktree_path, "extrafile"), "extra\n")
        run!("git", "-C", worktree_path, "add", ".")
        run!("git", "-C", worktree_path, "commit", "-m", "extra", "--quiet")
        head_before = run!("git", "-C", worktree_path, "rev-parse", "HEAD").strip

        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = pr_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
          ---
          pr_url: https://github.com/acme/app/pull/9
          pr_number: 9
          ---

          ## Summary
          final

          <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=false -->
        MD

        capture_io { Hive::Commands::Run.new(task_dir).call }

        marker = Hive::Markers.current(pr_md)
        assert_equal :complete, marker.name,
                     "force-with-lease push must let finalize complete when HEAD supersedes upstream"
        head_after = run!("git", "-C", worktree_path, "rev-parse", "HEAD").strip
        assert_equal head_before, head_after, "finalize must not reset a superset worktree"
        remote_head = run!("git", "-C", "#{worktree_path}-remote.git", "rev-parse", slug).strip
        assert_equal head_before, remote_head, "force-push must update the remote to HEAD"
      end
    end
  end

  # After the `stages.ensure_clean_on_exit` plan landed, the legacy
  # `dirty_worktree` marker is replaced by `ensure_clean_on_exit_failed`
  # for the scope-violating residue case. The Telegram bot routes that
  # reason to manual-only so an operator gets the "open it on a laptop"
  # reply instead of a retry loop. `dirty` at the worktree root matches
  # no allowed_paths in the default scope-check config, so CleanExit
  # returns :scope_violation and finalize marks :error.
  def test_finalize_dirty_worktree_out_of_scope_marks_clean_exit_failure
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        File.write(File.join(worktree_path, "dirty"), "x")

        _out, _err, status = with_captured_exit { Hive::Commands::Run.new(task_dir).call }

        assert_equal Hive::ExitCodes::TASK_IN_ERROR, status
        marker = Hive::Markers.current(pr_md)
        assert_equal :error, marker.name
        assert_equal "ensure_clean_on_exit_failed", marker.attrs["reason"],
                     "scope-violating residue must surface via the new ensure_clean_on_exit_failed reason"
        assert_equal "scope_violation", marker.attrs["failure_kind"]
        assert_includes marker.attrs["residue_paths"].to_s, "dirty"
      end
    end
  end

  # AE6 at finalize entry: a dirty tracked submodule hidden from default
  # `git status` by `.gitmodules` ignore=all must still be detected by
  # CleanExit before any commit or push, write the compatible error marker,
  # surface in operator `worktree status`, preserve nested edits, and recover
  # normally once cleaned.
  def test_finalize_blocks_ignore_configured_dirty_submodule_and_recovers_after_cleanup
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        sub_origin = Dir.mktmpdir("finalize-sub-origin-")
        @worktree_paths << sub_origin
        run!("git", "-C", sub_origin, "init", "-b", "main", "--quiet")
        run!("git", "-C", sub_origin, "config", "user.email", "t@example.com")
        run!("git", "-C", sub_origin, "config", "user.name", "T")
        run!("git", "-C", sub_origin, "config", "commit.gpgsign", "false")
        File.write(File.join(sub_origin, "nested.txt"), "nested\n")
        run!("git", "-C", sub_origin, "add", ".")
        run!("git", "-C", sub_origin, "commit", "-m", "init sub", "--quiet")

        run!(
          "git", "-C", worktree_path, "-c", "protocol.file.allow=always",
          "submodule", "add", "--quiet", sub_origin, "vendor/sub"
        )
        run!("git", "-C", worktree_path, "config", "-f", ".gitmodules", "submodule.vendor/sub.ignore", "all")
        run!("git", "-C", worktree_path, "add", ".gitmodules", "vendor/sub")
        run!("git", "-C", worktree_path, "commit", "-m", "add ignored submodule", "--quiet")
        run!("git", "-C", worktree_path, "push", "--quiet", "origin", "HEAD")

        nested_file = File.join(worktree_path, "vendor/sub/nested.txt")
        File.write(nested_file, "dirty nested\n")

        assert_empty run!("git", "-C", worktree_path, "status", "--porcelain"),
                     "precondition: default status must hide ignored submodule dirt"
        assert_equal " M vendor/sub\0", run!(
          "git", "--no-optional-locks", "-C", worktree_path, "status", "--porcelain=v1", "-z",
          "--untracked-files=all", "--no-renames", "--ignore-submodules=none"
        )

        head_before = git_head(worktree_path)
        remote_head_before = run!(
          "git", "-C", "#{worktree_path}-remote.git", "rev-parse", "fix-bug-260424-aaaa"
        ).strip

        _out, _err, status = with_captured_exit { Hive::Commands::Run.new(task_dir).call }

        assert_equal Hive::ExitCodes::TASK_IN_ERROR, status
        marker = Hive::Markers.current(pr_md)
        assert_equal :error, marker.name
        assert_equal "ensure_clean_on_exit_failed", marker.attrs.fetch("reason")
        assert_equal "git_failed", marker.attrs.fetch("failure_kind")
        assert_equal "vendor/sub", marker.attrs.fetch("residue_paths")
        assert_equal "1", marker.attrs.fetch("residue_paths_count")
        assert_equal head_before, git_head(worktree_path), "finalize must not commit on submodule residue"
        assert_equal remote_head_before, run!(
          "git", "-C", "#{worktree_path}-remote.git", "rev-parse", "fix-bug-260424-aaaa"
        ).strip, "finalize must not push when blocked by submodule residue"
        assert_equal "dirty nested\n", File.read(nested_file)

        # Operator worktree status sees the ignored dirty submodule and clean: false.
        require "hive/commands/worktree"
        wt_out, = capture_io do
          Hive::Commands::Worktree.new("status", task_dir, json: true).call
        end
        wt_payload = JSON.parse(wt_out)
        assert_equal false, wt_payload.fetch("clean")
        assert_equal [ "vendor/sub" ], wt_payload.fetch("residue_paths")

        # After cleaning inside the submodule, normal retry completes finalize.
        File.write(nested_file, "nested\n")
        assert Hive::Markers.clear_current(
          pr_md, expected_name: :error,
          match_attrs: { "marker_id" => marker.attrs.fetch("marker_id") }
        )
        write_final_pr_body(pr_md)
        capture_io { Hive::Commands::Run.new(task_dir).call }
        assert_equal :complete, Hive::Markers.current(pr_md).name
      end
    end
  end

  # A runner killed under the retired tmux launch mode could leave its
  # Stop-hook stub in the worktree. Finalize repairs it before the
  # clean-worktree gate instead of failing on (or committing) it.
  def test_finalize_removes_legacy_stop_hook_stub_before_worktree_gate
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        # Start from a project without its own settings, so the stub has
        # no backup and is the only thing to clean up.
        run!("git", "-C", worktree_path, "rm", "--quiet", ".claude/settings.json")
        run!("git", "-C", worktree_path, "commit", "-m", "drop settings", "--quiet")
        run!("git", "-C", worktree_path, "push", "--quiet", "origin", "HEAD")
        settings = File.join(worktree_path, ".claude", "settings.json")
        write_legacy_stop_hook_stub(settings, task_dir)
        write_final_pr_body(pr_md)
        head_before = git_head(worktree_path)

        capture_io { Hive::Commands::Run.new(task_dir).call }

        assert_equal :complete, Hive::Markers.current(pr_md).name
        refute File.exist?(settings)
        assert_equal head_before, git_head(worktree_path), "the stub must not be committed"
      end
    end
  end

  # `hive init` tracks .claude/settings.json, so the tmux installer backed
  # it up before writing the stub. Finalize puts the project file back.
  def test_finalize_restores_tracked_settings_from_legacy_backup_before_worktree_gate
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        settings = File.join(worktree_path, ".claude", "settings.json")
        project_settings = File.read(settings)
        File.rename(settings, "#{settings}.hive-pre-install")
        write_legacy_stop_hook_stub(settings, task_dir)
        write_final_pr_body(pr_md)
        head_before = git_head(worktree_path)

        capture_io { Hive::Commands::Run.new(task_dir).call }

        assert_equal :complete, Hive::Markers.current(pr_md).name
        assert_equal project_settings, File.read(settings)
        refute File.exist?("#{settings}.hive-pre-install")
        assert_equal head_before, git_head(worktree_path)
      end
    end
  end

  def write_legacy_stop_hook_stub(settings, task_dir)
    FileUtils.mkdir_p(File.dirname(settings))
    command = "HIVE_TASK_STAGE_DIR=#{task_dir} /opt/hive/lib/hive/scripts/stop_hook.sh"
    File.write(settings, JSON.generate(
      "hooks" => { "Stop" => [ { "hooks" => [ { "type" => "command", "command" => command } ] } ] }
    ))
    File.chmod(0o444, settings)
  end

  def write_final_pr_body(pr_md)
    ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = pr_md
    ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
      ---
      pr_url: https://github.com/acme/app/pull/9
      pr_number: 9
      ---

      ## Summary
      final

      <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=false -->
    MD
  end

  def git_head(worktree_path)
    out, _err, status = Open3.capture3("git", "-C", worktree_path, "rev-parse", "HEAD")
    assert status.success?
    out.strip
  end

  # Defense-in-depth backstop: in-scope residue at finalize entry must
  # auto-commit as `chore(8-finalize): commit residual worktree changes`
  # (with structured Hive-Auto-Commit trailers) and let finalize push,
  # rather than abort. This is the path that self-heals an in-flight
  # feature whose stage hook didn't yet exist.
  def test_finalize_dirty_worktree_in_scope_auto_commits_and_pushes
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        # `lib/foo.rb` matches the default review.fix.auto_commit
        # scope_check allowlist (`lib/**`).
        FileUtils.mkdir_p(File.join(worktree_path, "lib"))
        File.write(File.join(worktree_path, "lib", "foo.rb"), "module Foo; end\n")
        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = pr_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
          ---
          pr_url: https://github.com/acme/app/pull/9
          pr_number: 9
          ---

          ## Summary
          final

          <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=false -->
        MD

        capture_io { Hive::Commands::Run.new(task_dir).call }

        head_subject, _err, head_status = Open3.capture3(
          "git", "-C", worktree_path, "log", "-1", "--pretty=%s"
        )
        head_body, _err2, body_status = Open3.capture3(
          "git", "-C", worktree_path, "log", "-1", "--pretty=%B"
        )
        assert head_status.success?
        assert body_status.success?
        assert_equal "chore(8-finalize): commit residual worktree changes",
                     head_subject.strip,
                     "finalize backstop must commit residue with the canonical chore() subject"
        assert_match(/Hive-Auto-Commit: residue/, head_body)
        assert_match(/Hive-Auto-Commit-Reason: finalize_entry_backstop/, head_body)
        assert_match(/Hive-Stage: 8-finalize/, head_body)

        # And the marker is NOT in error — finalize proceeded past
        # verify_state! into the agent path.
        marker = Hive::Markers.current(pr_md)
        refute_equal :error, marker.name,
                     "in-scope residue must not produce a finalize error marker"

        # A residue log was dropped under the task log dir.
        task = Hive::Task.new(task_dir)
        residue_logs = Dir[File.join(task.log_dir, "finalize-residue-committed-*.log")]
        refute_empty residue_logs, "finalize backstop must record the residue commit to a log file"
      end
    end
  end

  def test_finalize_requires_pr_md
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, _pr_md = setup_finalize_task(dir)
        FileUtils.rm_f(File.join(task_dir, "pr.md"))
        ENV["HIVE_FAKE_GH_AUTH_EXIT"] = "1"

        _out, err, status = with_captured_exit { Hive::Commands::Run.new(task_dir).call }

        assert_equal Hive::ExitCodes::TASK_IN_ERROR, status
        assert_includes err, "finalize entered without 5-open-pr"
        marker = Hive::Markers.current(File.join(task_dir, "pr.md"))
        assert_equal :error, marker.name
        assert_equal "missing_pr_md", marker.attrs["reason"]
        assert_equal "", gh_argv_log,
                     "missing pr.md must short-circuit before gh auth, push, or agent spawn"
      end
    end
  end

  def test_finalize_requires_pr_url
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        File.write(pr_md, <<~MD)
          ---
          pr_number: 9
          ---

          ## Summary
          draft

          <!-- COMPLETE is_draft=true -->
        MD
        ENV["HIVE_FAKE_GH_AUTH_EXIT"] = "1"

        _out, err, status = with_captured_exit { Hive::Commands::Run.new(task_dir).call }

        assert_equal Hive::ExitCodes::TASK_IN_ERROR, status
        assert_includes err, "finalize entered with pr.md missing pr_url"
        marker = Hive::Markers.current(pr_md)
        assert_equal :error, marker.name
        assert_equal "missing_pr_url", marker.attrs["reason"]
        assert_equal "", gh_argv_log,
                     "missing pr_url must short-circuit before gh auth, push, or agent spawn"
      end
    end
  end

  # R4 (secret-in-pr-body in Finalize): the deleted test in run_pr_test.rb
  # had `test_pr_runner_blocks_when_pr_body_contains_anthropic_key`. This
  # is the equivalent for finalize: when the agent-refreshed body
  # contains a credential pattern, the runner MUST land
  # ERROR reason=secret_in_pr_body BEFORE invoking `gh pr ready`,
  # and MUST redact the PR body. A regression in SecretPatterns.scan
  # or the runner's gate would silently let the secret reach a public
  # ready PR.
  def test_finalize_secret_in_pr_body_blocks_ready
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = pr_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
          ---
          pr_url: https://github.com/acme/app/pull/9
          pr_number: 9
          ---

          ## Summary
          api_key ghp_#{"aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hI6"}

          <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=false -->
        MD

        _out, _err, status = with_captured_exit { Hive::Commands::Run.new(task_dir).call }
        assert_equal Hive::ExitCodes::TASK_IN_ERROR, status
        marker = Hive::Markers.current(pr_md)
        assert_equal :error, marker.name
        assert_equal "secret_in_pr_body", marker.attrs["reason"]
        # gh pr ready must NOT have been invoked; gh pr edit (the
        # redact) must have been invoked.
        log = gh_argv_log
        refute_match(/arg=ready\n/, log, "ready must NOT fire when secret detected")
        assert_match(/arg=edit\n.*arg=https:\/\/github\.com\/acme\/app\/pull\/9/m, log,
                     "finalize must redact the secret-bearing PR body")
        # The argv log carries `arg=<value>` one line per gh argv; the
        # redact payload's `--body` argument is the literal placeholder.
        # Without this assertion, a regression that passed the
        # secret-laden agent body to `gh pr edit --body ...` (instead of
        # the placeholder) would pass: the URL + `arg=edit` pair only
        # proves edit was *called*, not that the body was redacted.
        assert_match(/arg=\[redacted: hive detected a credential pattern\]/, log,
                     "gh pr edit --body must carry the redacted placeholder, not the secret-laden agent body")
        refute_match(/arg=.*ghp_aB3dE6/, log,
                     "the agent-supplied secret must NOT appear in any gh argv")
        refute File.exist?(File.join(task_dir, "summary.md")),
               "summary.md must not be written when secret blocks finalize"
      end
    end
  end

  def test_finalize_blocks_a_preexisting_local_secret_before_agent_or_github_mutation
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        File.write(pr_md, <<~MD)
          ---
          pr_url: https://github.com/acme/app/pull/9
          pr_number: 9
          ---

          ## Summary
          leaked token ghp_#{"aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hI6"}

          <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=true -->
        MD

        _out, _err, status = with_captured_exit do
          Hive::Commands::Run.new(task_dir).call
        end

        assert_equal Hive::ExitCodes::TASK_IN_ERROR, status
        marker = Hive::Markers.current(pr_md)
        assert_equal :error, marker.name
        assert_equal "secret_in_pr_body", marker.attrs.fetch("reason")
        assert_includes marker.attrs.fetch("patterns"), "github-pat"
        assert_match(/arg=edit\n.*arg=https:\/\/github\.com\/acme\/app\/pull\/9/m, gh_argv_log)
        refute_match(/arg=ready\n/, gh_argv_log)
      end
    end
  end

  def test_finalize_records_a_remote_scan_failure_after_agent_completion
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = pr_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
          ---
          pr_url: https://github.com/acme/app/pull/9
          pr_number: 9
          ---

          ## Summary
          refreshed

          <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=false -->
        MD
        scans = [
          Hive::Gh::ScanResult.new(
            hits: [], fetch_failed: false, fetch_error: nil
          ),
          Hive::Gh::ScanResult.new(
            hits: [ { name: "github-pat" } ],
            fetch_failed: true,
            fetch_error: "remote body unavailable"
          )
        ]

        with_stubbed_singleton_method(
          Hive::Gh,
          :scan_pr_for_secrets,
          ->(**_kwargs) { scans.shift || raise("unexpected third scan") }
        ) do
          _out, _err, status = with_captured_exit do
            Hive::Commands::Run.new(task_dir).call
          end

          assert_equal Hive::ExitCodes::TASK_IN_ERROR, status
        end

        assert_empty scans
        marker = Hive::Markers.current(pr_md)
        assert_equal :error, marker.name
        assert_equal "secret_scan_fetch_failed", marker.attrs.fetch("reason")
        assert_equal "remote body unavailable", marker.attrs.fetch("detail")
        assert_includes marker.attrs.fetch("patterns"), "github-pat"
        refute_match(/arg=ready\n/, gh_argv_log)
      end
    end
  end

  def finalize_pr_metadata(head:, state: "OPEN", is_draft: false, number: 9,
                           url: "https://github.com/acme/app/pull/9")
    Hive::Gh::PrMetadata.new(
      number: number, url: url, base_ref_name: "main", head_ref_oid: head,
      is_cross_repository: false, state: state, is_draft: is_draft
    )
  end

  # Mark the task as a genuinely completed finalize: summary.md, a ready
  # COMPLETE marker, and the controller-recorded head_oid.
  def mark_finalize_completed!(task_dir, pr_md, head)
    File.write(File.join(task_dir, "summary.md"), "previously written summary\n")
    File.write(pr_md, <<~MD)
      ---
      pr_url: https://github.com/acme/app/pull/9
      pr_number: 9
      head_oid: #{head}
      ---

      ## Summary
      final

      <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=false -->
    MD
  end

  def finalize_agent_completes!(pr_md)
    ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = pr_md
    ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
      ---
      pr_url: https://github.com/acme/app/pull/9
      pr_number: 9
      ---

      ## Summary
      final

      <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=false -->
    MD
  end

  # plan U6 idempotency: a second `hive run` on a task whose summary.md
  # already exists — and whose PR is still ready at the recorded head —
  # must short-circuit (no agent spawn, no `gh pr ready`).
  def test_finalize_already_complete_short_circuits
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        head = run!("git", "-C", worktree_path, "rev-parse", "HEAD").strip
        mark_finalize_completed!(task_dir, pr_md, head)

        err = nil
        metadata = finalize_pr_metadata(head: head)
        with_stubbed_singleton_method(Hive::Gh, :pr_metadata, ->(*, **) { metadata }) do
          _out, err = capture_io { Hive::Commands::Run.new(task_dir).call }
        end
        assert_match(%r{already complete \(https://github\.com/acme/app/pull/9\)}, err)
        # gh pr ready must NOT fire on the idempotent path — argv log
        # may not exist at all if no gh call was issued.
        refute_match(/arg=ready\n/, gh_argv_log,
                     "idempotent already-complete path must NOT invoke gh pr ready")
        assert_equal :complete, Hive::Markers.current(pr_md).name
      end
    end
  end

  # Observed 2026-11-08: finalize wrote summary.md, the merge then failed,
  # and a re-run printed "already complete ((no url))" leaving marker :none.
  # A summary.md whose PR is a draft again must not be reported complete;
  # finalize re-runs its normal path and re-readies the PR.
  def test_finalize_with_summary_reruns_when_pr_is_draft
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        head = run!("git", "-C", worktree_path, "rev-parse", "HEAD").strip
        mark_finalize_completed!(task_dir, pr_md, head)
        finalize_agent_completes!(pr_md)

        err = nil
        metadata = finalize_pr_metadata(head: head, is_draft: true)
        with_stubbed_singleton_method(Hive::Gh, :pr_metadata, ->(*, **) { metadata }) do
          _out, err = capture_io { Hive::Commands::Run.new(task_dir).call }
        end

        refute_match(/already complete/, err)
        assert_includes err, "summary.md exists but finalize is not complete (pr_not_ready is_draft=true)"
        assert_match(%r{arg=ready\n.*arg=https://github\.com/acme/app/pull/9}m, gh_argv_log,
                     "a draft PR behind an old summary.md must be readied again")
        marker = Hive::Markers.current(pr_md)
        assert_equal :complete, marker.name
        assert_equal "false", marker.attrs["is_draft"]
      end
    end
  end

  def test_finalize_with_summary_reruns_when_pr_head_moved
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        head = run!("git", "-C", worktree_path, "rev-parse", "HEAD").strip
        mark_finalize_completed!(task_dir, pr_md, "c" * 40)
        finalize_agent_completes!(pr_md)

        err = nil
        metadata = finalize_pr_metadata(head: head)
        with_stubbed_singleton_method(Hive::Gh, :pr_metadata, ->(*, **) { metadata }) do
          _out, err = capture_io { Hive::Commands::Run.new(task_dir).call }
        end

        refute_match(/already complete/, err)
        assert_includes err, "pr_head_moved recorded=#{'c' * 40} remote=#{head}"
        assert_equal head, Hive::Gh.pr_frontmatter(pr_md)["head_oid"],
                     "the re-run must re-record the PR's current head"
        assert_equal :complete, Hive::Markers.current(pr_md).name
      end
    end
  end

  # The literal observed shape: summary.md plus a cleared (:none) marker.
  # No "(no url)" and no completion claim.
  def test_finalize_with_summary_and_cleared_marker_does_not_claim_completion
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        File.write(File.join(task_dir, "summary.md"), "previously written summary\n")
        File.write(pr_md, "---\npr_url: https://github.com/acme/app/pull/9\npr_number: 9\n---\n\nbody\n")
        task = Hive::Task.new(task_dir)

        with_stubbed_singleton_method(
          Hive::Stages::Base, :worktree_pointer_or_exit, ->(*) { raise "normal path entered" }
        ) do
          _out, err = capture_io do
            assert_raises(RuntimeError, "normal path entered") { Hive::Stages::Finalize.run!(task, {}) }
          end
          refute_includes err, "(no url)"
          assert_includes err, "finalize is not complete (marker_not_complete marker=none)"
        end
      end
    end
  end

  def test_completed_finalize_state_classifies_hosted_drift
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)
        head = "a" * 40
        state = ->() { Hive::Stages::Finalize.completed_finalize_state(task, {}) }

        File.write(pr_md, "---\npr_url: not-a-pr\n---\n\n<!-- COMPLETE is_draft=false -->\n")
        assert_equal({ complete: false, drift: "pr_url_unresolved" }, state.call)

        mark_finalize_completed!(task_dir, pr_md, head)
        File.write(pr_md, File.read(pr_md).sub(/^head_oid: .*\n/, ""))
        assert_equal({ complete: false, drift: "recorded_head_missing" }, state.call)

        mark_finalize_completed!(task_dir, pr_md, head)
        {
          finalize_pr_metadata(head: head, url: "https://github.com/acme/other/pull/9") =>
            { complete: false, drift: "pr_identity_mismatch" },
          finalize_pr_metadata(head: "b" * 40, state: "MERGED", is_draft: nil) =>
            { complete: true, pr_url: "https://github.com/acme/app/pull/9" },
          finalize_pr_metadata(head: head, state: "CLOSED") =>
            { complete: false, drift: "pr_state=CLOSED" },
          finalize_pr_metadata(head: head, is_draft: nil) =>
            { complete: false, drift: "pr_not_ready is_draft=nil" }
        }.each do |metadata, expected|
          with_stubbed_singleton_method(Hive::Gh, :pr_metadata, ->(*, **) { metadata }) do
            assert_equal expected, state.call
          end
        end

        with_stubbed_singleton_method(
          Hive::Gh, :pr_metadata, ->(*, **) { raise Hive::GhError, "gh offline\nmore" }
        ) do
          assert_equal({ complete: false, drift: "pr_state_unobservable: gh offline" }, state.call)
        end
      end
    end
  end

  # plan U6 unpushed-commits: when push fails persistently in
  # verify_state!, finalize must land ERROR reason=unpushed_commits
  # instead of an uncaught exit. Today push_branch! exits 1 on
  # failure — the new push_branch (non-bang) lets finalize record the
  # marker.
  def test_finalize_unpushed_commits_marker
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        # Add an unpushed commit on top, then break the remote to force
        # push failure. `git remote remove origin` strips the upstream
        # so the helper's push attempt fails.
        File.write(File.join(worktree_path, "extra"), "x")
        run!("git", "-C", worktree_path, "add", ".")
        run!("git", "-C", worktree_path, "commit", "-m", "extra", "--quiet")
        run!("git", "-C", worktree_path, "remote", "remove", "origin")

        _out, _err, status = with_captured_exit { Hive::Commands::Run.new(task_dir).call }
        assert_equal Hive::ExitCodes::TASK_IN_ERROR, status,
                     "persistent push failure must surface as a TASK_IN_ERROR exit (marker, not raw exit 1)"
        marker = Hive::Markers.current(pr_md)
        assert_equal :error, marker.name
        assert_equal "unpushed_commits", marker.attrs["reason"]
      end
    end
  end

  # plan U6 review_summary content: passes count + bias surface in
  # summary.md so the operator sees them without grepping reviews/.
  def test_finalize_summary_includes_passes_and_bias_lines
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        # Setup additional review artifacts: pass 02 file + triage doc.
        File.write(File.join(task_dir, "reviews", "codex-02.md"), "- [x] fix\n")
        File.write(File.join(task_dir, "reviews", "triage-02.md"),
                   "bias: courageous\n\n- [x] applied\n")
        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = pr_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
          ---
          pr_url: https://github.com/acme/app/pull/9
          pr_number: 9
          ---

          ## Summary
          final

          <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=false -->
        MD

        capture_io { Hive::Commands::Run.new(task_dir).call }

        summary = File.read(File.join(task_dir, "summary.md"))
        assert_match(/Review passes: 2\b/, summary,
                     "summary must show max pass derived from filenames")
        assert_match(/Triage bias: courageous\b/, summary,
                     "summary must surface triage bias from triage-NN.md")
      end
    end
  end

  def test_finalize_summary_falls_back_to_configured_triage_bias
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, _pr_md = setup_finalize_task(dir)
        File.write(File.join(task_dir, "reviews", "codex-01.md"), "- [x] fix\n")
        task = Hive::Task.new(task_dir)

        summary = Hive::Stages::Finalize.review_summary(
          task,
          { "review" => { "triage" => { "bias" => "safetyist" } } }
        )

        assert_match(/Review passes: 1\b/, summary)
        assert_match(/Triage bias: safetyist\b/, summary)
        refute_match(/\(unknown\)/, summary)
      end
    end
  end

  def test_finalize_agent_tampering_sets_error_marker
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        original_plan = File.binread(File.join(task_dir, "plan.md"))
        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = File.join(task_dir, "plan.md")
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = "tampered plan\n"

        _out, _err, status = with_captured_exit { Hive::Commands::Run.new(task_dir).call }

        assert_equal Hive::ExitCodes::TASK_IN_ERROR, status
        marker = Hive::Markers.current(pr_md)
        assert_equal :error, marker.name
        assert_equal "finalize_tampered", marker.attrs["reason"]
        assert_equal "plan.md", marker.attrs["files"]
        assert_equal "true", marker.attrs["restored"]
        assert_equal original_plan, File.binread(File.join(task_dir, "plan.md"))
        refute File.exist?(File.join(task_dir, "summary.md"))
      end
    end
  end

  def test_finalize_secret_scan_fetch_failure_sets_error_before_ready
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        File.write(pr_md, <<~MD)
          ---
          pr_url: https://github.com/acme/app/pull/9
          pr_number: 9
          ---

          ## Summary
          api_key ghp_#{"aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hI6"}

          <!-- COMPLETE pr_url=https://github.com/acme/app/pull/9 is_draft=true -->
        MD
        ENV["HIVE_FAKE_GH_VIEW_EXIT"] = "1"

        _out = _err = status = nil
        with_stubbed_singleton_method(
          Hive::Stages::Finalize,
          :validate_pr_reference!,
          ->(_task, _worktree, url, _cfg) { [ url, nil ] }
        ) do
          _out, _err, status = with_captured_exit { Hive::Commands::Run.new(task_dir).call }
        end

        assert_equal Hive::ExitCodes::TASK_IN_ERROR, status
        marker = Hive::Markers.current(pr_md)
        assert_equal :error, marker.name
        assert_equal "secret_scan_fetch_failed", marker.attrs["reason"]
        assert_includes marker.attrs["patterns"].to_s, "github-pat",
                        "local hits must remain visible when the remote fetch also fails"
        refute_match(/arg=ready\n/, gh_argv_log)
      end
    end
  end

  def test_finalize_worktree_pointer_exit_paths
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, _pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)
        FileUtils.rm_f(File.join(task_dir, "worktree.yml"))

        _out, err, status = with_captured_exit do
          Hive::Stages::Base.worktree_pointer_or_exit(task)
        end

        assert_equal 1, status
        assert_match(/worktree ownership validation failed: worktree.yml is missing/, err)

        File.write(
          File.join(task_dir, "worktree.yml"),
          { "path" => worktree_path, "branch" => task.slug }.to_yaml
        )
        FileUtils.rm_rf(worktree_path)

        _out, err, status = with_captured_exit do
          Hive::Stages::Base.worktree_pointer_or_exit(task)
        end

        assert_equal 1, status
        assert_match(/worktree ownership validation failed: worktree .* is missing/, err)
      end
    end
  end

  def test_finalize_verify_state_records_git_status_failure
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)
        missing_worktree = File.join(dir, "missing-worktree")

        result = Hive::Stages::Finalize.verify_state!(task, missing_worktree, "missing", {})

        assert_equal({ commit: "finalize_git_status_failed", status: :error }, result)
        marker = Hive::Markers.current(pr_md)
        assert_equal :error, marker.name
        assert_equal "git_status_failed", marker.attrs["reason"]
      end
    end
  end

  def test_finalize_complete_marker_validation_error_paths
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)
        expected_url = "https://github.com/acme/app/pull/9"

        File.write(pr_md, "---\npr_url: https://example.com/pr/wrong\n---\n\nbody\n")
        Hive::Markers.set(pr_md, :complete, pr_url: expected_url, is_draft: "false")
        result = Hive::Stages::Finalize.validate_complete_marker(
          task, Hive::Markers.current(pr_md), expected_url
        )
        assert_equal({ commit: "finalize_pr_url_tampered", status: :error }, result)
        assert_equal "https://example.com/pr/wrong", Hive::Markers.current(pr_md).attrs["actual_pr_url"]

        File.write(pr_md, "---\npr_url: #{expected_url}\n---\n\nbody\n")
        Hive::Markers.set(pr_md, :complete, pr_url: "https://example.com/pr/wrong", is_draft: "false")
        result = Hive::Stages::Finalize.validate_complete_marker(
          task, Hive::Markers.current(pr_md), expected_url
        )
        assert_equal({ commit: "finalize_pr_url_tampered", status: :error }, result)
        assert_equal "https://example.com/pr/wrong", Hive::Markers.current(pr_md).attrs["actual_pr_url"]

        File.write(pr_md, "---\npr_url: #{expected_url}\n---\n\nbody\n")
        Hive::Markers.set(pr_md, :complete, pr_url: expected_url, is_draft: "true")
        result = Hive::Stages::Finalize.validate_complete_marker(
          task, Hive::Markers.current(pr_md), expected_url
        )
        assert_equal({ commit: "finalize_marker_not_ready", status: :error }, result)
        assert_equal "finalize_marker_not_ready", Hive::Markers.current(pr_md).attrs["reason"]
      end
    end
  end

  def test_finalize_refresh_pr_identity_fails_closed_for_url_head_and_transport_errors
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)

        result = Hive::Stages::Finalize.refresh_pr_identity!(
          task, worktree_path, "not-a-pr", {}
        )
        assert_equal(
          { commit: "finalize_pr_url_invalid", status: :error },
          result
        )
        assert_equal "finalize_pr_url_invalid",
                     Hive::Markers.current(pr_md).attrs.fetch("reason")

        status = Hive::Gh::CommandStatus.new(exitstatus: 0)
        metadata = Hive::Gh::PrMetadata.new(
          number: 9,
          url: "https://github.com/acme/app/pull/9",
          base_ref_name: "main",
          head_ref_oid: "b" * 40,
          is_cross_repository: false,
          state: "OPEN", is_draft: nil
        )
        with_stubbed_singleton_method(
          Hive::Stages::Finalize,
          :capture_git,
          ->(*) { [ "a" * 40, status ] }
        ) do
          with_stubbed_singleton_method(
            Hive::Gh, :pr_metadata, ->(*, **) { metadata }
          ) do
            result = Hive::Stages::Finalize.refresh_pr_identity!(
              task,
              worktree_path,
              "https://github.com/acme/app/pull/9",
              {}
            )
            assert_equal(
              { commit: "finalize_pr_head_mismatch", status: :error },
              result
            )
            marker = Hive::Markers.current(pr_md)
            assert_equal "finalize_pr_head_mismatch",
                         marker.attrs.fetch("reason")
            assert_equal "a" * 40, marker.attrs.fetch("local_head")
            assert_equal "b" * 40, marker.attrs.fetch("remote_head")
          end
        end

        with_stubbed_singleton_method(
          Hive::Stages::Finalize,
          :capture_git,
          ->(*) { raise Hive::GhError, "metadata offline" }
        ) do
          result = Hive::Stages::Finalize.refresh_pr_identity!(
            task,
            worktree_path,
            "https://github.com/acme/app/pull/9",
            {}
          )
          assert_equal(
            { commit: "finalize_pr_identity_refresh_failed", status: :error },
            result
          )
          marker = Hive::Markers.current(pr_md)
          assert_equal "finalize_pr_identity_refresh_failed",
                       marker.attrs.fetch("reason")
          assert_equal "metadata offline", marker.attrs.fetch("detail")
        end
      end
    end
  end

  def test_finalize_validates_pr_reference_before_remote_effects
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)

        result = Hive::Stages::Finalize.validate_pr_reference!(
          task, worktree_path, "not-a-pr", {}
        )
        assert_equal({ commit: "finalize_pr_url_invalid", status: :error }, result.last)
        assert_equal "finalize_pr_url_invalid", Hive::Markers.current(pr_md).attrs.fetch("reason")

        metadata = Hive::Gh::PrMetadata.new(
          number: 9,
          url: "https://github.com/acme/other/pull/9",
          base_ref_name: "main",
          head_ref_oid: "a" * 40,
          is_cross_repository: false,
          state: "OPEN", is_draft: nil
        )
        with_stubbed_singleton_method(Hive::Gh, :pr_metadata, ->(*, **) { metadata }) do
          result = Hive::Stages::Finalize.validate_pr_reference!(
            task, worktree_path, "https://github.com/acme/app/pull/9", {}
          )
          assert_equal({ commit: "finalize_pr_identity_mismatch", status: :error }, result.last)
          assert_equal "finalize_pr_identity_mismatch", Hive::Markers.current(pr_md).attrs.fetch("reason")
        end

        with_stubbed_singleton_method(
          Hive::Gh, :pr_metadata, ->(*, **) { raise Hive::GhError, "metadata offline" }
        ) do
          result = Hive::Stages::Finalize.validate_pr_reference!(
            task, worktree_path, "https://github.com/acme/app/pull/9", {}
          )
          assert_equal({ commit: "finalize_pr_identity_refresh_failed", status: :error }, result.last)
          marker = Hive::Markers.current(pr_md)
          assert_equal "finalize_pr_identity_refresh_failed", marker.attrs.fetch("reason")
          assert_equal "metadata offline", marker.attrs.fetch("detail")
        end
      end
    end
  end

  def test_finalize_mark_pr_ready_error_paths
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)
        pr_url = "https://github.com/acme/app/pull/9"
        ENV["HIVE_FAKE_GH_READY_EXIT"] = "1"
        ENV["HIVE_FAKE_GH_READY_STDERR"] = "Pull request is already ready for review"

        assert_nil Hive::Stages::Finalize.mark_pr_ready(task, pr_url, {})

        ENV["HIVE_FAKE_GH_READY_STDERR"] = "permission denied"
        result = Hive::Stages::Finalize.mark_pr_ready(task, pr_url, {})
        assert_equal({ commit: "finalize_pr_ready_failed", status: :error }, result)
        assert_equal "gh_pr_ready_failed", Hive::Markers.current(pr_md).attrs["reason"]
        assert_equal "permission denied", Hive::Markers.current(pr_md).attrs["detail"]

        with_stubbed_singleton_method(Hive::Gh, :capture3, lambda { |*_, **_kwargs|
          raise Hive::GhError, "network down"
        }) do
          result = Hive::Stages::Finalize.mark_pr_ready(task, pr_url, {})
          assert_equal({ commit: "finalize_pr_ready_failed", status: :error }, result)
          assert_equal "network down", Hive::Markers.current(pr_md).attrs["detail"]
        end
      end
    end
  end

  def test_finalize_redact_pr_body_error_paths
    assert_equal :skipped, Hive::Stages::Finalize.redact_pr_body!("", {})

    ENV["HIVE_FAKE_GH_EDIT_EXIT"] = "1"
    ENV["HIVE_FAKE_GH_EDIT_STDERR"] = "edit denied"
    result = nil
    _out, err = capture_io do
      result = Hive::Stages::Finalize.redact_pr_body!("https://github.com/acme/app/pull/9", {})
    end
    assert_equal :failed, result
    assert_match(/failed to redact PR body/, err)
    assert_match(/edit denied/, err)

    with_stubbed_singleton_method(Hive::Gh, :capture3, lambda { |*_, **_kwargs|
      raise RuntimeError, "boom"
    }) do
      result = nil
      _out, err = capture_io do
        result = Hive::Stages::Finalize.redact_pr_body!("https://github.com/acme/app/pull/9", {})
      end
      assert_equal :failed, result
      assert_match(/redact_pr_body raised RuntimeError: boom/, err)
    end
  end

  def test_finalize_summary_helper_fallbacks
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, _pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)

        assert_equal "Final PR description refreshed.",
                     Hive::Stages::Finalize.extract_summary(File.join(task_dir, "missing-pr.md"))

        no_summary = File.join(task_dir, "no-summary.md")
        File.write(no_summary, "## Details\nNo summary section\n")
        assert_equal "Final PR description refreshed.", Hive::Stages::Finalize.extract_summary(no_summary)

        FileUtils.rm_rf(task.reviews_dir)
        assert_equal "(no reviews/ directory found)", Hive::Stages::Finalize.build_reviews_summary(task)
        assert_equal "", Hive::Stages::Finalize.read_optional(task, "missing.md")
      end
    end
  end

  def test_finalize_review_and_escalation_helper_edge_paths
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, _pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)
        File.write(File.join(task.reviews_dir, "notes-extra.md"), "not a numbered review\n")

        assert_match(/Review passes: 1\b/, Hive::Stages::Finalize.review_summary(task))

        missing_escalations = File.join(task.reviews_dir, "escalations-01.md")
        with_stubbed_singleton_method(Dir, :[], lambda { |pattern|
          pattern.include?("escalations-*.md") ? [ missing_escalations ] : []
        }) do
          result = nil
          _out, err = capture_io { result = Hive::Stages::Finalize.open_escalations(task) }
          assert_equal "", result
          assert_match(/disappeared mid-read/, err)
        end
      end
    end
  end

  # A PR merged out-of-band (squash-merged while the task was still
  # mid-pipeline) must finalize-complete via the short-circuit, NOT run the
  # body-refresh agent or trip the unpushed-commits guard — the recurring
  # "merged PR stranded in 8-finalize" failure.
  def test_finalize_short_circuits_when_pr_already_merged
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)

        with_stubbed_singleton_method(Hive::Gh, :pr_state, ->(*_a, **_k) { "MERGED" }) do
          capture_io { Hive::Commands::Run.new(task_dir).call }
        end

        marker = Hive::Markers.current(pr_md)
        assert_equal :complete, marker.name, "a merged PR must finalize-complete via the short-circuit"
        assert_equal "true", marker.attrs["merged"]
        assert_equal "false", marker.attrs["is_draft"]
        refute_match(/arg=ready/, gh_argv_log, "merged short-circuit must not run `gh pr ready`")
        refute File.exist?(File.join(task_dir, "summary.md")),
               "merged short-circuit skips the body-refresh agent, so no summary.md"
      end
    end
  end

  def test_finalize_validates_pr_identity_before_any_url_bound_remote_read
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, worktree_path, _pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)
        calls = []
        invalid = {
          commit: "finalize_pr_identity_refresh_failed",
          status: :error
        }
        clean = Hive::Gh::ScanResult.new(
          hits: [], fetch_failed: false, fetch_error: nil
        )

        with_stubbed_singleton_method(
          Hive::Stages::Finalize,
          :validate_pr_reference!,
          ->(*_args) { calls << :identity; [ nil, invalid ] }
        ) do
          with_stubbed_singleton_method(
            Hive::Gh,
            :scan_pr_for_secrets,
            ->(**_kwargs) { calls << :scan; clean }
          ) do
            with_stubbed_singleton_method(
              Hive::Stages::Finalize,
              :pr_already_merged?,
              ->(*_args) { calls << :merged_state; false }
            ) do
              with_stubbed_singleton_method(
                Hive::Gh, :ensure_authenticated!, ->(*_args) { }
              ) do
                with_stubbed_singleton_method(
                  Hive::Stages::Finalize,
                  :verify_state!,
                  ->(*_args) { nil }
                ) do
                  result = Hive::Stages::Finalize.run!(task, {})

                  assert_equal invalid, result
                  assert_equal(
                    [ :identity ],
                    calls,
                    "unvalidated pr_url must not reach secret scan or lifecycle lookup"
                  )
                end
              end
            end
          end
        end
      end
    end
  end

  def test_finalize_revalidates_pr_identity_after_the_agent_before_readying
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)
        pr_url = "https://github.com/acme/app/pull/9"
        ENV["HIVE_FAKE_CLAUDE_WRITE_FILE"] = pr_md
        ENV["HIVE_FAKE_CLAUDE_WRITE_CONTENT"] = <<~MD
          ---
          pr_url: #{pr_url}
          pr_number: 9
          ---

          ## Summary
          final

          <!-- COMPLETE pr_url=#{pr_url} is_draft=false -->
        MD
        clean = Hive::Gh::ScanResult.new(
          hits: [], fetch_failed: false, fetch_error: nil
        )
        scans = 0
        refreshes = 0
        drift = { commit: "finalize_pr_head_mismatch", status: :error }

        with_stubbed_singleton_method(
          Hive::Stages::Finalize,
          :validate_pr_reference!,
          ->(*_args) { [ pr_url, nil ] }
        ) do
          with_stubbed_singleton_method(
            Hive::Gh,
            :scan_pr_for_secrets,
            lambda { |**_kwargs|
              scans += 1
              clean
            }
          ) do
            with_stubbed_singleton_method(
              Hive::Stages::Finalize,
              :pr_already_merged?,
              ->(*_args) { false }
            ) do
              with_stubbed_singleton_method(
                Hive::Gh, :ensure_authenticated!, ->(*_args) { }
              ) do
                with_stubbed_singleton_method(
                  Hive::Stages::Finalize, :verify_state!, ->(*_args) { nil }
                ) do
                  with_stubbed_singleton_method(
                    Hive::Stages::Finalize,
                    :refresh_pr_identity!,
                    lambda do |*_args|
                      refreshes += 1
                      refreshes == 1 ? nil : drift
                    end
                  ) do
                    with_stubbed_singleton_method(
                      Hive::Stages::Finalize,
                      :spawn_finalize_agent,
                      lambda do |spawned_task, *_args, **kwargs|
                        kwargs.fetch(:agent_custody).call do
                          File.write(
                            spawned_task.state_file,
                            ENV.fetch("HIVE_FAKE_CLAUDE_WRITE_CONTENT")
                          )
                        end
                      end
                    ) do
                      result = Hive::Stages::Finalize.run!(task, {})

                      assert_equal drift, result
                      assert_equal 2, refreshes
                      assert_equal 1, scans,
                                   "post-agent identity drift must stop the second scan"
                      refute_match(/arg=ready/, gh_argv_log)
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

  def test_pr_already_merged_classifies_state_and_falls_through_on_error
    with_stubbed_singleton_method(Hive::Gh, :pr_state, ->(*_a, **_k) { "MERGED" }) do
      assert Hive::Stages::Finalize.pr_already_merged?("https://github.com/acme/app/pull/9", {})
    end
    with_stubbed_singleton_method(Hive::Gh, :pr_state, ->(*_a, **_k) { "OPEN" }) do
      refute Hive::Stages::Finalize.pr_already_merged?("https://github.com/acme/app/pull/9", {})
    end
    with_stubbed_singleton_method(Hive::Gh, :pr_state, ->(*_a, **_k) { raise Hive::GhError, "boom" }) do
      refute Hive::Stages::Finalize.pr_already_merged?("https://github.com/acme/app/pull/9", {}),
             "a GhError on the state lookup must fall through to the normal finalize path"
    end
  end

  def test_successful_finalize_spawn_without_custody_is_rejected
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, _pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)
        pr_url = "https://github.com/acme/app/pull/9"
        clean = Hive::Gh::ScanResult.new(hits: [], fetch_failed: false, fetch_error: nil)

        with_stubbed_singleton_method(
          Hive::Stages::Finalize, :validate_pr_reference!, ->(*) { [ pr_url, nil ] }
        ) do
          with_stubbed_singleton_method(Hive::Gh, :scan_pr_for_secrets, ->(**) { clean }) do
            with_stubbed_singleton_method(Hive::Stages::Finalize, :pr_already_merged?, ->(*) { false }) do
              with_stubbed_singleton_method(Hive::Gh, :ensure_authenticated!, ->(*) { }) do
                with_stubbed_singleton_method(Hive::Stages::Finalize, :verify_state!, ->(*) { nil }) do
                  with_stubbed_singleton_method(
                    Hive::Stages::Finalize, :refresh_pr_identity!, ->(*) { nil }
                  ) do
                    with_stubbed_singleton_method(
                      Hive::Stages::Finalize, :render_prompt, ->(*) { "prompt" }
                    ) do
                      with_stubbed_singleton_method(
                        Hive::Stages::Base, :stage_profile, ->(*) { :profile }
                      ) do
                        with_stubbed_singleton_method(
                          Hive::Stages::Finalize, :spawn_finalize_agent,
                          ->(*, **) { { status: :ok } }
                        ) do
                          result = Hive::Stages::Finalize.run!(task, {})
                          assert_equal({ commit: "finalize_custody_missing", status: :error }, result)
                          assert_equal "finalize_custody_missing",
                                       Hive::Markers.current(task.state_file).attrs.fetch("reason")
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
    end
  end

  def test_successful_finalize_records_attempt_bound_publication_activity
    with_tmp_global_config do
      with_tmp_git_repo do |dir|
        task_dir, _worktree_path, _pr_md = setup_finalize_task(dir)
        task = Hive::Task.new(task_dir)
        pr_url = "https://github.com/acme/app/pull/9"
        clean = Hive::Gh::ScanResult.new(hits: [], fetch_failed: false, fetch_error: nil)
        context = Struct.new(:attempt_id).new("attempt-1")
        records = []
        finalized = <<~MARKDOWN
          ---
          pr_url: #{pr_url}
          pr_number: 9
          ---

          ## Summary
          final

          <!-- COMPLETE pr_url=#{pr_url} is_draft=false -->
        MARKDOWN

        with_stubbed_singleton_method(
          Hive::Stages::Finalize, :validate_pr_reference!, ->(*) { [ pr_url, nil ] }
        ) do
          with_stubbed_singleton_method(Hive::Gh, :scan_pr_for_secrets, ->(**) { clean }) do
            with_stubbed_singleton_method(Hive::Stages::Finalize, :pr_already_merged?, ->(*) { false }) do
              with_stubbed_singleton_method(Hive::Gh, :ensure_authenticated!, ->(*) { }) do
                with_stubbed_singleton_method(Hive::Stages::Finalize, :verify_state!, ->(*) { nil }) do
                  with_stubbed_singleton_method(Hive::Stages::Finalize, :refresh_pr_identity!, ->(*) { nil }) do
                    with_stubbed_singleton_method(Hive::Stages::Finalize, :render_prompt, ->(*) { "prompt" }) do
                      with_stubbed_singleton_method(Hive::Stages::Base, :stage_profile, ->(*) { :profile }) do
                        spawn = lambda do |spawned_task, *_args, agent_custody:, **_kwargs|
                          agent_custody.call do
                            File.write(spawned_task.state_file, finalized)
                            { status: :ok }
                          end
                        end
                        with_stubbed_singleton_method(Hive::Stages::Finalize, :spawn_finalize_agent, spawn) do
                          with_stubbed_singleton_method(Hive::Stages::Finalize, :mark_pr_ready, ->(*) { nil }) do
                            with_stubbed_singleton_method(Hive::Stages::Finalize, :write_summary, ->(*) { true }) do
                              with_stubbed_singleton_method(Hive::Attempts::Context, :current, -> { context }) do
                                recorder = ->(*args, **kwargs) { records << [ args, kwargs ]; true }
                                with_stubbed_singleton_method(
                                  Hive::Stages::Base, :record_task_activity, recorder
                                ) do
                                  result = Hive::Stages::Finalize.run!(task, {})
                                  assert_equal({ commit: "pr_finalized", status: :complete }, result)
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
            end
          end
        end

        assert_equal "publication:attempt-1:ready", records.first.last.fetch(:operation_id)
        assert_equal "ready", records.first.last.dig(:payload, "pr_state")
      end
    end
  end
end
