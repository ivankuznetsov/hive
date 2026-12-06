require "test_helper"
require "json"
require "hive/babysitter/state_correlator"

class BabysitterStateCorrelatorTest < Minitest::Test
  include HiveTestHelper

  def project_entry(dir, include_state_path: true)
    entry = { "name" => "demo", "path" => dir }
    entry["hive_state_path"] = File.join(dir, ".hive-state") if include_state_path
    entry
  end

  def create_task(dir, stage:, slug:, branch: nil, pr_md: nil, task_md: nil, idea_md: nil,
                  meta_yml: nil, closure_json: nil, mtime: nil)
    folder = File.join(dir, ".hive-state", "stages", stage, slug)
    FileUtils.mkdir_p(folder)
    if branch
      File.write(File.join(folder, "worktree.yml"), { "branch" => branch, "path" => "/tmp/wt/#{slug}" }.to_yaml)
    end
    File.write(File.join(folder, "pr.md"), pr_md) if pr_md
    File.write(File.join(folder, "task.md"), task_md) if task_md
    File.write(File.join(folder, "idea.md"), idea_md) if idea_md
    File.write(File.join(folder, "meta.yml"), meta_yml) if meta_yml
    File.write(File.join(folder, "closure.json"), closure_json) if closure_json
    if mtime
      Dir.glob(File.join(folder, "*")).each { |path| File.utime(mtime, mtime, path) }
      File.utime(mtime, mtime, folder)
    end
    folder
  end

  def test_returns_untracked_when_stages_missing_or_no_match
    with_tmp_dir do |dir|
      correlator = Hive::Babysitter::StateCorrelator.new(project_entry(dir, include_state_path: false))
      result = correlator.correlate("number" => 99, "headRefName" => "feat/unknown", "url" => "https://github.com/acme/demo/pull/99")

      refute result.tracked?
      assert_equal :none, result.status
      assert_equal :none, result.marker
      refute result.active_pipeline?
      refute result.stalled_review?
      refute result.archived_superseded?
      refute result.borrowed_pr?
    end
  end

  def test_correlates_active_pipeline_task_by_branch_pr_number_and_url
    with_tmp_dir do |dir|
      create_task(
        dir,
        stage: "4-execute",
        slug: "build-widget",
        branch: "feat/build-widget",
        task_md: "# Task\n<!-- AGENT_WORKING -->\n",
        meta_yml: { "id" => 1, "slug" => "build-widget", "workflow" => "coding" }.to_yaml
      )
      create_task(
        dir,
        stage: "5-open-pr",
        slug: "open-pr-task",
        pr_md: "---\npr_number: 42\ncreated: 2026-12-03\n---\n<!-- COMPLETE -->\n"
      )
      create_task(
        dir,
        stage: "5-open-pr",
        slug: "url-only-task",
        pr_md: "---\npr_url: https://example.test/custom/pull/77\n---\nbody\n"
      )
      # Non-directory entries in stages root and stage folder are ignored safely.
      File.write(File.join(dir, ".hive-state", "stages", "README.md"), "ignore\n")
      File.write(File.join(dir, ".hive-state", "stages", "4-execute", "stray.txt"), "ignore\n")

      correlator = Hive::Babysitter::StateCorrelator.new(project_entry(dir))

      by_branch = correlator.correlate("number" => 10, "headRefName" => "feat/build-widget")
      assert by_branch.tracked?
      assert_equal :active, by_branch.status
      assert by_branch.active_pipeline?
      assert_equal :branch, by_branch.matched_by
      assert_equal "4-execute", by_branch.stage
      assert_equal "build-widget", by_branch.slug
      assert_equal :agent_working, by_branch.marker
      refute by_branch.borrowed_pr?

      # Unquoted YAML date in frontmatter does not fail closed as ownership_unreadable
      by_number = correlator.correlate("number" => 42, "headRefName" => "other")
      assert_equal :active, by_number.status
      assert_equal :pr_number, by_number.matched_by
      assert_equal "open-pr-task", by_number.slug
      refute by_number.borrowed_pr?
      refute by_number.ownership_unreadable

      by_url = correlator.correlate("number" => 0, "headRefName" => "other", "url" => "https://example.test/custom/pull/77")
      assert_equal :active, by_url.status
      assert_equal :pr_url, by_url.matched_by
      assert_equal "url-only-task", by_url.slug
    end
  end

  def test_rejects_cross_repo_fork_and_reused_branch_false_correlations
    with_tmp_dir do |dir|
      # Archived task for OTHER repo #42 must NEVER match THIS repo's #42
      create_task(
        dir,
        stage: "9-done",
        slug: "other-repo-42",
        branch: "feat/shared",
        pr_md: "---\npr_number: 42\npr_url: https://github.com/other/repo/pull/42\n---\n",
        closure_json: JSON.generate("reason" => "superseded")
      )
      # Archived branch-only task must NEVER match a fork PR with the same branch name
      create_task(
        dir,
        stage: "9-done",
        slug: "branch-only-done",
        branch: "feat/fork-name",
        closure_json: JSON.generate("reason" => "already_delivered")
      )
      # Archived task bound to PR #90 must NEVER match a recreated PR #99 sharing its branch
      create_task(
        dir,
        stage: "9-done",
        slug: "bound-pr-90",
        branch: "feat/reused",
        pr_md: "---\npr_number: 90\npr_url: https://github.com/acme/demo/pull/90\n---\n",
        closure_json: JSON.generate("reason" => "already_delivered")
      )
      # Task bound to same repo PR #55 with URL matches when URL is present, and by pr_number when repo matches
      create_task(
        dir,
        stage: "5-open-pr",
        slug: "same-repo-55",
        pr_md: "---\npr_number: 55\npr_url: https://github.com/acme/demo/pull/55\n---\n"
      )

      correlator = Hive::Babysitter::StateCorrelator.new(project_entry(dir))

      cross_repo = correlator.correlate(
        "number" => 42, "headRefName" => "feat/shared", "url" => "https://github.com/acme/demo/pull/42"
      )
      refute cross_repo.tracked?, "must not match a task bound to another repository's PR #42"

      fork_pr = correlator.correlate(
        "number" => 101, "headRefName" => "feat/fork-name", "isCrossRepository" => true,
        "url" => "https://github.com/acme/demo/pull/101"
      )
      refute fork_pr.tracked?, "must not match fork PR by bare branch name"

      reused_branch = correlator.correlate(
        "number" => 99, "headRefName" => "feat/reused", "url" => "https://github.com/acme/demo/pull/99"
      )
      refute reused_branch.tracked?, "must not match recreated PR by branch when task is bound to PR #90"

      # Same repo URL match (highest priority) and same-repo pr_number match when URL differs in case/path
      exact = correlator.correlate(
        "number" => 55, "headRefName" => "other", "url" => "https://github.com/acme/demo/pull/55"
      )
      assert_equal :pr_url, exact.matched_by
      assert_equal "same-repo-55", exact.slug

      same_repo_num = correlator.correlate(
        "number" => 55, "headRefName" => "other", "url" => "https://github.com/ACME/DEMO/pull/56"
      )
      assert_equal :pr_number, same_repo_num.matched_by
      assert_equal "same-repo-55", same_repo_num.slug
    end
  end

  def test_rejects_symlinks_and_handles_scan_system_call_errors
    with_tmp_dir do |dir|
      outside_dir = File.join(dir, "outside")
      FileUtils.mkdir_p(outside_dir)
      File.write(File.join(outside_dir, "secret.md"), "---\nsource: coding\n---\n")

      stages_root = File.join(dir, ".hive-state", "stages")
      FileUtils.mkdir_p(File.join(stages_root, "6-review"))
      # Symlink stage dir and symlink task dir must be skipped
      File.symlink(outside_dir, File.join(stages_root, "symlink-stage"))
      File.symlink(outside_dir, File.join(stages_root, "6-review", "symlink-task"))

      # Symlinked pr.md inside a real task folder fails closed (ownership_unreadable -> borrowed_pr)
      real_task = create_task(dir, stage: "5-open-pr", slug: "symlink-file-task", branch: "feat/sym")
      File.symlink(File.join(outside_dir, "secret.md"), File.join(real_task, "pr.md"))

      correlator = Hive::Babysitter::StateCorrelator.new(project_entry(dir))
      assert_equal [ "symlink-file-task" ], correlator.records.map { |r| r[:slug] }
      corr = correlator.correlate("number" => 200, "headRefName" => "feat/sym")
      assert_equal :borrowed, corr.status
      assert corr.ownership_unreadable

      # Symlink stages root itself is rejected cleanly
      sym_proj = File.join(dir, "sym-proj")
      FileUtils.mkdir_p(File.join(sym_proj, ".hive-state"))
      File.symlink(outside_dir, File.join(sym_proj, ".hive-state", "stages"))
      sym_corr = Hive::Babysitter::StateCorrelator.new(project_entry(sym_proj))
      assert_empty sym_corr.records

      # Dir.children / File.lstat SystemCallError rescued safely
      with_replaced_singleton_method(Dir, :children, ->(_p) { raise Errno::EACCES, "denied" }) do
        assert_empty Hive::Babysitter::StateCorrelator.new(project_entry(dir)).records
      end
      with_replaced_singleton_method(File, :realpath, ->(_p) { raise Errno::ENOENT, "gone" }) do
        assert_empty Hive::Babysitter::StateCorrelator.new(project_entry(dir)).records
        c = Hive::Babysitter::StateCorrelator.new(project_entry(dir))
        refute c.send(:confined_directory?, real_task, dir)
        refute c.send(:confined_regular_file?, File.join(outside_dir, "secret.md"), outside_dir)
      end
    end
  end

  def test_correlates_finalized_8_finalize_complete_vs_in_progress
    with_tmp_dir do |dir|
      create_task(
        dir,
        stage: "8-finalize",
        slug: "ready-task",
        branch: "feat/ready",
        pr_md: "---\npr_number: 50\n---\n<!-- COMPLETE -->\n"
      )
      create_task(
        dir,
        stage: "8-finalize",
        slug: "wip-finalize",
        branch: "feat/wip-finalize",
        pr_md: "---\npr_number: 51\n---\n<!-- AGENT_WORKING -->\n"
      )

      correlator = Hive::Babysitter::StateCorrelator.new(project_entry(dir))
      ready = correlator.correlate("number" => 50, "headRefName" => "feat/ready")
      assert_equal :finalized, ready.status
      refute ready.active_pipeline?
      assert_equal :complete, ready.marker

      wip = correlator.correlate("number" => 51, "headRefName" => "feat/wip-finalize")
      assert_equal :active, wip.status
      assert wip.active_pipeline?
    end
  end

  def test_correlates_stalled_6_review_by_marker_and_by_stale_age
    now = Time.utc(2026, 12, 3, 12, 0, 0)
    with_tmp_dir do |dir|
      %w[REVIEW_STALE REVIEW_ERROR REVIEW_WAITING ERROR].each_with_index do |marker, idx|
        create_task(
          dir,
          stage: "6-review",
          slug: "stalled-#{idx}",
          branch: "feat/stalled-#{idx}",
          task_md: "# Review\n<!-- #{marker} reason=stuck -->\n",
          mtime: now - 3600
        )
      end
      create_task(
        dir,
        stage: "6-review",
        slug: "stale-by-age",
        branch: "feat/stale-by-age",
        task_md: "# Review\n<!-- REVIEW_WORKING -->\n",
        mtime: now - (20 * 86_400)
      )
      create_task(
        dir,
        stage: "6-review",
        slug: "fresh-working",
        branch: "feat/fresh-working",
        task_md: "# Review\n<!-- REVIEW_WORKING -->\n",
        mtime: now - 60
      )

      correlator = Hive::Babysitter::StateCorrelator.new(project_entry(dir), stale_days: 14, now: now)

      4.times do |idx|
        corr = correlator.correlate("number" => 100 + idx, "headRefName" => "feat/stalled-#{idx}")
        assert corr.stalled_review?, "expected stalled-#{idx} to be stalled_review"
        assert corr.active_pipeline?
        assert_equal "hive task stalled-#{idx}", corr.recovery_command
      end

      stale_age = correlator.correlate("number" => 200, "headRefName" => "feat/stale-by-age")
      assert stale_age.stalled_review?
      assert_equal "hive task stale-by-age", stale_age.recovery_command

      fresh = correlator.correlate("number" => 201, "headRefName" => "feat/fresh-working")
      assert_equal :active, fresh.status
      refute fresh.stalled_review?
      assert_nil fresh.recovery_command
    end
  end

  def test_correlates_9_done_archive_with_closure_json_and_prefers_active_stage
    with_tmp_dir do |dir|
      create_task(
        dir,
        stage: "9-done",
        slug: "delivered-task",
        branch: "feat/delivered",
        pr_md: "---\npr_url: https://github.com/acme/demo/pull/60\n---\n",
        closure_json: JSON.generate("reason" => "already_delivered")
      )
      create_task(
        dir,
        stage: "9-done",
        slug: "fm-superseded",
        branch: "feat/fm-superseded",
        pr_md: "---\npr_number: 61\nclosure_reason: superseded\n---\n",
        closure_json: "{not valid json"
      )
      create_task(
        dir,
        stage: "9-done",
        slug: "cancelled-task",
        branch: "feat/cancelled",
        pr_md: "---\npr_number: 62\n---\n",
        closure_json: JSON.generate("reason" => "cancelled")
      )
      # Both 9-done and 6-review match PR #63 -> non-terminal stage wins!
      create_task(
        dir,
        stage: "9-done",
        slug: "reopened-old",
        branch: "feat/reopened",
        pr_md: "---\npr_number: 63\n---\n",
        closure_json: JSON.generate("reason" => "superseded")
      )
      create_task(
        dir,
        stage: "6-review",
        slug: "reopened-active",
        branch: "feat/reopened",
        pr_md: "---\npr_number: 63\n---\n",
        task_md: "<!-- REVIEW_WORKING -->\n"
      )

      correlator = Hive::Babysitter::StateCorrelator.new(project_entry(dir))

      delivered = correlator.correlate(
        "number" => 60, "headRefName" => "feat/delivered", "url" => "https://github.com/acme/demo/pull/60"
      )
      assert_equal :archived_done, delivered.status
      assert delivered.archived_superseded?
      assert_equal "already_delivered", delivered.closure_reason

      fm_sup = correlator.correlate("number" => 61, "headRefName" => "feat/fm-superseded")
      assert_equal :archived_done, fm_sup.status
      refute fm_sup.archived_superseded?, "corrupt closure.json fails closed to nil closure_reason"

      # Valid pr_frontmatter fallback when closure.json is absent:
      create_task(
        dir,
        stage: "9-done",
        slug: "fm-only-superseded",
        branch: "feat/fm-only",
        pr_md: "---\npr_number: 64\nclosure_reason: superseded\n---\n"
      )
      correlator2 = Hive::Babysitter::StateCorrelator.new(project_entry(dir))
      fm_only = correlator2.correlate("number" => 64, "headRefName" => "feat/fm-only")
      assert fm_only.archived_superseded?
      assert_equal "superseded", fm_only.closure_reason

      cancelled = correlator.correlate("number" => 62, "headRefName" => "feat/cancelled")
      assert_equal :archived_done, cancelled.status
      refute cancelled.archived_superseded?

      reopened = correlator.correlate("number" => 63, "headRefName" => "feat/reopened")
      assert_equal :active, reopened.status
      assert_equal "reopened-active", reopened.slug
    end
  end

  def test_borrowed_pr_and_unreadable_ownership_metadata_fail_closed
    with_tmp_dir do |dir|
      # 1. source: ad-hoc in pr.md
      create_task(
        dir,
        stage: "6-review",
        slug: "adhoc-pr",
        branch: "contrib/fix",
        pr_md: "---\npr_number: 70\nsource: ad-hoc\n---\n",
        task_md: "<!-- REVIEW_STALE -->\n"
      )
      # 2. workflow: pr-review in meta.yml (even archived in 9-done -> NEVER archived_superseded!)
      create_task(
        dir,
        stage: "9-done",
        slug: "review-only",
        branch: "contrib/review-only",
        pr_md: "---\npr_number: 71\n---\n",
        meta_yml: { "id" => 71, "slug" => "review-only", "workflow" => "pr-review" }.to_yaml,
        closure_json: JSON.generate("reason" => "already_delivered")
      )
      # 3. source: ad-hoc in task.md
      create_task(
        dir,
        stage: "6-review",
        slug: "adhoc-task-md",
        branch: "contrib/task-md",
        task_md: "---\nsource: ad-hoc\n---\nbody\n"
      )
      # 4. Corrupt YAML frontmatter in pr.md -> fails closed (ownership_unreadable & borrowed_pr)
      create_task(
        dir,
        stage: "5-open-pr",
        slug: "corrupt-pr-md",
        branch: "contrib/corrupt-pr",
        pr_md: "---\n: [broken yaml\n---\n"
      )
      # 5. Non-Hash frontmatter in idea.md -> fails closed
      create_task(
        dir,
        stage: "5-open-pr",
        slug: "non-hash-idea",
        branch: "contrib/non-hash",
        idea_md: "---\n- list\n---\n"
      )
      # 6. Corrupt meta.yml -> fails closed
      create_task(
        dir,
        stage: "5-open-pr",
        slug: "corrupt-meta",
        branch: "contrib/corrupt-meta",
        meta_yml: "not a mapping\n"
      )
      # 7. Custom stage with no state file and malformed worktree.yml rescued gracefully
      custom_folder = create_task(dir, stage: "custom-stage", slug: "empty-custom")
      File.write(File.join(custom_folder, "worktree.yml"), ": [bad")
      File.write(File.join(custom_folder, "pr.md"), "---\n---\n")

      correlator = Hive::Babysitter::StateCorrelator.new(project_entry(dir))

      adhoc = correlator.correlate("number" => 70, "headRefName" => "contrib/fix")
      assert_equal :borrowed, adhoc.status
      assert adhoc.borrowed_pr?
      refute adhoc.ownership_unreadable
      assert_equal "hive task adhoc-pr", adhoc.recovery_command

      review_done = correlator.correlate("number" => 71, "headRefName" => "contrib/review-only")
      assert_equal :borrowed, review_done.status
      assert review_done.borrowed_pr?
      refute review_done.archived_superseded?, "borrowed PR must never qualify as archived_superseded"

      task_md_adhoc = correlator.correlate("number" => 72, "headRefName" => "contrib/task-md")
      assert_equal :borrowed, task_md_adhoc.status
      assert task_md_adhoc.borrowed_pr?

      corrupt_pr = correlator.correlate("number" => 73, "headRefName" => "contrib/corrupt-pr")
      assert_equal :borrowed, corrupt_pr.status
      assert corrupt_pr.borrowed_pr?
      assert corrupt_pr.ownership_unreadable

      non_hash = correlator.correlate("number" => 74, "headRefName" => "contrib/non-hash")
      assert_equal :borrowed, non_hash.status
      assert non_hash.borrowed_pr?
      assert non_hash.ownership_unreadable

      corrupt_meta = correlator.correlate("number" => 75, "headRefName" => "contrib/corrupt-meta")
      assert_equal :borrowed, corrupt_meta.status
      assert corrupt_meta.borrowed_pr?
      assert corrupt_meta.ownership_unreadable
    end
  end

  def test_fallback_state_file_and_unreadable_mtime_and_worktree_error_handled_cleanly
    with_tmp_dir do |dir|
      folder = create_task(
        dir,
        stage: "custom-stage",
        slug: "custom-task",
        branch: "feat/custom",
        pr_md: "---\npr_number: 80\n---\n<!-- COMPLETE -->\n"
      )
      correlator = Hive::Babysitter::StateCorrelator.new(project_entry(dir))
      corr = correlator.correlate("number" => 80, "headRefName" => "feat/custom")
      assert_equal :active, corr.status
      assert_equal :complete, corr.marker

      # Exercise SystemCallError rescue on latest_mtime and Worktree.read_pointer rescue
      with_replaced_singleton_method(Hive::Worktree, :read_pointer, ->(_f) { raise StandardError, "boom" }) do
        c2 = Hive::Babysitter::StateCorrelator.new(project_entry(dir))
        r2 = c2.correlate("number" => 80, "headRefName" => "feat/custom")
        assert_equal :active, r2.status
        assert_equal File.realpath(folder), r2.folder
        assert_nil c2.send(:latest_mtime, File.join(folder, "does-not-exist"), root: File.realpath(folder))
      end
    end
  end

  def test_close_safety_audit_fails_closed_on_symlinks_unreadable_dirs_and_corrupt_worktree
    with_tmp_dir do |dir|
      # 1. Missing stages dir is safe (untracked project)
      audit_missing = Hive::Babysitter::StateCorrelator.new(project_entry(dir)).close_safety_audit("number" => 1)
      assert audit_missing[:safe]

      # 2. Regular non-directory file (.gitkeep) inside stages root is safe
      stages_root = File.join(dir, ".hive-state", "stages")
      FileUtils.mkdir_p(File.join(stages_root, "9-done"))
      File.write(File.join(stages_root, ".gitkeep"), "")
      File.write(File.join(stages_root, "9-done", ".gitkeep"), "")
      audit_gitkeep = Hive::Babysitter::StateCorrelator.new(project_entry(dir)).close_safety_audit("number" => 1)
      assert audit_gitkeep[:safe]

      # 3. Symlinked task directory triggers state_unreadable
      outside = File.join(dir, "outside")
      FileUtils.mkdir_p(outside)
      File.symlink(outside, File.join(stages_root, "9-done", "sym-task"))
      audit_sym_task = Hive::Babysitter::StateCorrelator.new(project_entry(dir)).close_safety_audit("number" => 1)
      refute audit_sym_task[:safe]
      assert_equal "state_unreadable", audit_sym_task[:reason]
      File.unlink(File.join(stages_root, "9-done", "sym-task"))

      # 4. Symlinked stage directory triggers state_unreadable
      File.symlink(outside, File.join(stages_root, "sym-stage"))
      audit_sym_stage = Hive::Babysitter::StateCorrelator.new(project_entry(dir)).close_safety_audit("number" => 1)
      refute audit_sym_stage[:safe]
      assert_equal "state_unreadable", audit_sym_stage[:reason]
      File.unlink(File.join(stages_root, "sym-stage"))

      # 5. Symlinked stages root triggers state_unreadable
      sym_proj = File.join(dir, "sym-proj")
      FileUtils.mkdir_p(File.join(sym_proj, ".hive-state"))
      File.symlink(outside, File.join(sym_proj, ".hive-state", "stages"))
      audit_sym_root = Hive::Babysitter::StateCorrelator.new(project_entry(sym_proj)).close_safety_audit("number" => 1)
      refute audit_sym_root[:safe]
      assert_equal "state_unreadable", audit_sym_root[:reason]

      # 6. Unreadable stages root / stage dir / lstat errors fail closed
      c_unreadable_root = Hive::Babysitter::StateCorrelator.new(project_entry(dir))
      audit_dir_err = with_replaced_singleton_method(Dir, :children, ->(_p) { raise Errno::EACCES, "denied" }) do
        c_unreadable_root.close_safety_audit("number" => 1)
      end
      refute audit_dir_err[:safe]
      assert_equal "state_unreadable", audit_dir_err[:reason]

      # Stage children listing error
      call_count = 0
      real_children = Dir.method(:children)
      c_stage_err = Hive::Babysitter::StateCorrelator.new(project_entry(dir))
      audit_stage_err = with_replaced_singleton_method(Dir, :children, lambda { |path|
        call_count += 1
        call_count == 1 ? real_children.call(path) : raise(Errno::EACCES, "denied")
      }) do
        c_stage_err.close_safety_audit("number" => 1)
      end
      refute audit_stage_err[:safe]
      assert_equal "state_unreadable", audit_stage_err[:reason]

      # lstat SystemCallError on stages_root / symlink_or_dir_entry / task_branch_strict
      c_lstat = Hive::Babysitter::StateCorrelator.new(project_entry(dir))
      audit_lstat = with_replaced_singleton_method(File, :lstat, ->(_p) { raise Errno::EACCES, "denied" }) do
        c_lstat.close_safety_audit("number" => 1)
      end
      refute audit_lstat[:safe]
      assert_equal "state_unreadable", audit_lstat[:reason]
      assert_equal true, c_lstat.send(:symlink_or_dir_entry?, File.join(dir, "missing-path"))

      # 7. Corrupt/symlinked worktree.yml in a non-terminal task triggers ownership_unreadable
      bad_wt_folder = create_task(dir, stage: "4-execute", slug: "bad-wt")
      File.write(File.join(bad_wt_folder, "worktree.yml"), ": [broken\n")
      audit_wt = Hive::Babysitter::StateCorrelator.new(project_entry(dir)).close_safety_audit("number" => 1)
      refute audit_wt[:safe]
      assert_equal "ownership_unreadable", audit_wt[:reason]

      # lstat error on worktree.yml itself fails closed
      c_wt_err = Hive::Babysitter::StateCorrelator.new(project_entry(dir))
      branch, unreadable = with_replaced_singleton_method(File, :lstat, ->(_p) { raise Errno::EACCES, "denied" }) do
        c_wt_err.send(:task_branch_strict, bad_wt_folder)
      end
      assert_nil branch
      assert_equal true, unreadable
      FileUtils.rm_rf(bad_wt_folder)

      # 8. Matched unreadable task returns ownership_unreadable directly
      corrupt_matched = create_task(dir, stage: "9-done", slug: "corrupt-done", pr_md: "---\n: [broken\n---\n", branch: "feat/x")
      audit_matched_corrupt = Hive::Babysitter::StateCorrelator.new(project_entry(dir))
        .close_safety_audit("number" => 99, "headRefName" => "feat/x")
      refute audit_matched_corrupt[:safe]
      assert_equal "ownership_unreadable", audit_matched_corrupt[:reason]
      FileUtils.rm_rf(corrupt_matched)
    end
  end
end
