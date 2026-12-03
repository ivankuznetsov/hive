require "test_helper"
require "json"
require "hive/babysitter/state_correlator"
require "hive/babysitter/sweep_evaluator"

class BabysitterSweepEvaluatorTest < Minitest::Test
  include HiveTestHelper

  NOW = Time.utc(2026, 12, 3, 12, 0, 0)

  def project_entry(dir, include_state_path: true)
    entry = { "name" => "demo", "path" => dir }
    entry["hive_state_path"] = File.join(dir, ".hive-state") if include_state_path
    entry
  end

  def base_cfg(sweep_overrides = {}, babysitter_overrides = {})
    sweep = Hive::Config.deep_dup(Hive::Config::DEFAULTS.dig("babysitter", "sweep"))
    sweep_overrides.each do |key, value|
      if value.is_a?(Hash) && sweep[key].is_a?(Hash)
        sweep[key] = sweep[key].merge(value)
      else
        sweep[key] = value
      end
    end
    {
      "babysitter" => Hive::Config.deep_dup(Hive::Config::DEFAULTS.fetch("babysitter"))
        .merge(babysitter_overrides)
        .merge("sweep" => sweep)
    }
  end

  def base_pr(overrides = {})
    {
      "number" => 42,
      "title" => "Fix widget edge case",
      "headRefName" => "feat/widget",
      "headRefOid" => "a" * 40,
      "baseRefName" => "main",
      "isDraft" => false,
      "isCrossRepository" => false,
      "author" => { "login" => "alice" },
      "labels" => [],
      "url" => "https://github.com/acme/demo/pull/42",
      "createdAt" => (NOW - 3 * 86_400).iso8601,
      "updatedAt" => (NOW - 2 * 86_400).iso8601,
      "mergeable" => "MERGEABLE",
      "mergeStateStatus" => "CLEAN",
      "reviewDecision" => "APPROVED",
      "additions" => 10,
      "deletions" => 5,
      "changedFiles" => 1
    }.merge(overrides)
  end

  def green_status(overrides = {})
    {
      "mergeable" => "MERGEABLE",
      "mergeStateStatus" => "CLEAN",
      "baseRefName" => "main",
      "headRefOid" => "a" * 40,
      "statusCheckRollup" => [
        { "name" => "ci", "conclusion" => "SUCCESS", "status" => "COMPLETED" }
      ]
    }.merge(overrides)
  end

  def evaluator_for(dir, cfg: base_cfg, include_state_path: true)
    Hive::Babysitter::SweepEvaluator.new(
      project_entry: project_entry(dir, include_state_path: include_state_path),
      cfg: cfg,
      now: NOW
    )
  end

  def test_dependabot_tag_only_release_workflow_triggers_unsafe_dep_and_never_auto_closeable
    with_tmp_git_repo do |dir|
      FileUtils.mkdir_p(File.join(dir, ".github", "workflows"))
      File.write(File.join(dir, ".github", "workflows", "release.yml"), <<~YAML)
        name: Release
        on:
          push:
            tags:
              - "v*.*.*"
        jobs:
          release:
            runs-on: ubuntu-latest
            steps: []
      YAML
      run!("git", "-C", dir, "add", ".")
      run!("git", "-C", dir, "commit", "-m", "add release workflow", "--quiet")
      head_oid = run!("git", "-C", dir, "rev-parse", "HEAD").strip

      pr = base_pr("author" => { "login" => "dependabot[bot]" }, "headRefOid" => head_oid)
      result = evaluator_for(dir).evaluate(
        pr: pr,
        status: green_status("headRefOid" => head_oid),
        changed_files: [ ".github/workflows/release.yml" ]
      )

      assert_equal "UNSAFE_DEP", result.verdict
      refute result.close_eligible_verdict
      assert_includes result.sensitive_paths, ".github/workflows/release.yml"
      assert_match(/push\.tags/, result.detail)
      assert result.evidence.any? { |line| line.include?("Sensitive path") }
      assert result.evidence.any? { |line| line.include?("Blind-spot workflow") }
      assert result.evidence.any? { |line| line.include?("Bot supply-chain edit") }
      assert result.evidence.any? { |line| line.include?("never auto-closed") }
    end
  end

  def test_nested_sensitive_paths_and_workflow_trigger_variants
    with_tmp_git_repo do |dir|
      FileUtils.mkdir_p(File.join(dir, ".github", "workflows"))
      File.write(File.join(dir, ".github", "workflows", "dispatch.yml"), "name: Manual\non: workflow_dispatch\n")
      File.write(File.join(dir, ".github", "workflows", "schedule.yml"), "name: Cron\non:\n  - schedule\n")
      File.write(File.join(dir, ".github", "workflows", "pr_target.yml"), "name: PR Target\non:\n  pull_request_target:\n")
      File.write(File.join(dir, ".github", "workflows", "empty_on.yml"), "name: Empty\non: []\n")
      File.write(File.join(dir, ".github", "workflows", "pr_ci.yml"), <<~YAML)
        name: CI
        x-date: 2026-12-03
        x-defaults: &defaults
          runs-on: ubuntu-latest
        on:
          pull_request:
          push:
        jobs:
          test:
            <<: *defaults
      YAML
      File.write(File.join(dir, ".github", "workflows", "broken.yml"), "on: [unterminated\n")
      File.write(File.join(dir, ".github", "workflows", "weird_on.yml"), "name: Odd\non: 123\n")
      File.write(File.join(dir, ".github", "workflows", "push_branch.yml"), "name: Main\non:\n  push:\n    branches: [main]\n")
      run!("git", "-C", dir, "add", ".")
      run!("git", "-C", dir, "commit", "-m", "workflows", "--quiet")
      head_oid = run!("git", "-C", dir, "rev-parse", "HEAD").strip

      ev = evaluator_for(dir)

      # Nested double-star sensitive path (.github/actions/** and packaging/**)
      r_action = ev.evaluate(
        pr: base_pr("headRefOid" => head_oid),
        status: green_status("headRefOid" => head_oid),
        changed_files: [ ".github/actions/install-cosign/action.yml" ]
      )
      assert_equal "UNSAFE_DEP", r_action.verdict
      assert_equal [ ".github/actions/install-cosign/action.yml" ], r_action.sensitive_paths

      r_pkg = ev.evaluate(
        pr: base_pr("headRefOid" => head_oid),
        status: green_status("headRefOid" => head_oid),
        changed_files: [ "packaging/arch/PKGBUILD" ]
      )
      assert_equal "UNSAFE_DEP", r_pkg.verdict

      # Non-PR workflow variants (string, array, pull_request_target, empty on, push branch, numeric on)
      %w[dispatch.yml schedule.yml pr_target.yml empty_on.yml push_branch.yml weird_on.yml].each do |wf|
        res = ev.evaluate(
          pr: base_pr("headRefOid" => head_oid),
          status: green_status("headRefOid" => head_oid),
          changed_files: [ ".github/workflows/#{wf}" ]
        )
        assert_equal "UNSAFE_DEP", res.verdict, "expected #{wf} to be UNSAFE_DEP"
        assert_match(/none/, res.detail) if wf == "empty_on.yml"
      end

      # PR-triggered workflow with YAML anchors & unquoted dates edited by human is safe -> READY_TO_MERGE
      r_pr_ci = ev.evaluate(
        pr: base_pr("headRefOid" => head_oid),
        status: green_status("headRefOid" => head_oid),
        changed_files: [ ".github/workflows/pr_ci.yml" ]
      )
      assert_equal "READY_TO_MERGE", r_pr_ci.verdict

      # PR-triggered workflow edited by bot -> UNSAFE_DEP (bot supply-chain edit)
      r_bot = ev.evaluate(
        pr: base_pr("author" => "app/renovate", "headRefOid" => head_oid),
        status: green_status("headRefOid" => head_oid),
        changed_files: [ ".github/workflows/pr_ci.yml" ]
      )
      assert_equal "UNSAFE_DEP", r_bot.verdict

      # Malformed workflow YAML fails CLOSED (UNSAFE_DEP, triggers: unreadable)
      r_broken = ev.evaluate(
        pr: base_pr("headRefOid" => head_oid),
        status: green_status("headRefOid" => head_oid),
        changed_files: [ ".github/workflows/broken.yml" ]
      )
      assert_equal "UNSAFE_DEP", r_broken.verdict
      assert_match(/unreadable/, r_broken.detail)

      # Unfetched PR head reads exact workflow blob via Hive::Gh.pr_file_content (never local working tree!)
      remote_oid = "f" * 40
      remote_call = nil
      with_replaced_singleton_method(Hive::Gh, :pr_file_content, lambda { |_p, path:, ref:, **_k|
        remote_call = [ path, ref ]
        "name: Changed\non:\n  push:\n    tags: [\"v*\"]\n"
      }) do
        r_remote = ev.evaluate(
          pr: base_pr("headRefOid" => remote_oid),
          status: green_status("headRefOid" => remote_oid),
          changed_files: [ ".github/workflows/pr_ci.yml" ]
        )
        assert_equal "UNSAFE_DEP", r_remote.verdict
        assert_match(/push\.tags/, r_remote.detail)
      end
      assert_equal [ ".github/workflows/pr_ci.yml", remote_oid ], remote_call

      # Unreadable workflow (GhError) AND truncated file list both fail CLOSED in auto_rebase_blocked_paths
      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_a, **_k) { raise Hive::GhError, "git error" }) do
        blocked = Hive::Babysitter::SweepEvaluator.auto_rebase_blocked_paths(
          pr: base_pr("headRefOid" => head_oid, "changedFiles" => 150),
          status: green_status("headRefOid" => head_oid),
          changed_files: [ ".github/workflows/dispatch.yml" ],
          repo_root: dir,
          sweep_cfg: base_cfg.dig("babysitter", "sweep")
        )
        assert_includes blocked, ".github/workflows/dispatch.yml"
        assert blocked.any? { |p| p.include?("truncated file list: 1/150") }
      end

      # Truncated file list triggers UNSAFE_DEP in evaluator
      r_trunc = ev.evaluate(
        pr: base_pr("headRefOid" => head_oid, "changedFiles" => 120),
        status: green_status("headRefOid" => head_oid),
        changed_files: [ "lib/a.rb" ]
      )
      assert_equal "UNSAFE_DEP", r_trunc.verdict
      assert_match(/Changed-file list truncated/, r_trunc.detail)
    end
  end

  def test_zero_check_and_missing_required_checks_gating
    with_tmp_dir do |dir|
      ev = evaluator_for(dir)

      # Non-draft, non-pending PR with some passing checks but missing a required check -> UNSAFE_DEP
      r_req = ev.evaluate(
        pr: base_pr,
        status: green_status("statusCheckRollup" => [ { "name" => "lint", "conclusion" => "SUCCESS" } ]),
        changed_files: [ "lib/app.rb" ],
        required_checks: [ "ci", "rubocop" ]
      )
      assert_equal "UNSAFE_DEP", r_req.verdict
      assert_match(/Missing required status check/, r_req.detail)

      # Zero checks on an otherwise clean PR -> UNSAFE_DEP (never READY_TO_MERGE!)
      r_zero = ev.evaluate(
        pr: base_pr,
        status: green_status("statusCheckRollup" => []),
        changed_files: [ "lib/app.rb" ],
        required_checks: []
      )
      assert_equal "UNSAFE_DEP", r_zero.verdict
      assert_match(/No CI checks reported/, r_zero.detail)

      # Required checks MUST NOT cause UNSAFE_DEP on drafts, pending CI, fork PRs, or SUPERSEDED PRs
      r_draft = ev.evaluate(
        pr: base_pr("isDraft" => true),
        status: green_status("statusCheckRollup" => []),
        changed_files: [ "lib/app.rb" ],
        required_checks: [ "ci" ]
      )
      assert_equal "STALE_WAIT", r_draft.verdict

      r_pending = ev.evaluate(
        pr: base_pr,
        status: green_status("statusCheckRollup" => [ { "name" => "lint", "status" => "IN_PROGRESS" } ]),
        changed_files: [ "lib/app.rb" ],
        required_checks: [ "ci" ]
      )
      assert_equal "STALE_WAIT", r_pending.verdict

      r_fork = ev.evaluate(
        pr: base_pr("isCrossRepository" => true, "mergeStateStatus" => "BLOCKED"),
        status: green_status("mergeStateStatus" => "BLOCKED", "statusCheckRollup" => []),
        changed_files: [ "lib/app.rb" ],
        required_checks: [ "ci" ]
      )
      assert_equal "STALE_WAIT", r_fork.verdict

      corr = Hive::Babysitter::StateCorrelator::Correlation.new(
        status: :archived_done, stage: "9-done", slug: "old", marker: :complete,
        borrowed_pr: false, closure_reason: "superseded"
      )
      r_sup = ev.evaluate(
        pr: base_pr,
        status: green_status("statusCheckRollup" => [ { "name" => "old-ci", "conclusion" => "SUCCESS" } ]),
        changed_files: [ "lib/app.rb" ],
        correlation: corr,
        required_checks: [ "new-required-ci" ]
      )
      assert_equal "SUPERSEDED", r_sup.verdict
    end
  end

  def test_superseded_via_real_git_cherry_merge_tree_ancestor_and_hive_archive
    with_tmp_git_repo do |dir|
      run!("git", "-C", dir, "branch", "-M", "main")
      base_sha = run!("git", "-C", dir, "rev-parse", "HEAD").strip

      # 1. git cherry proof: feature commit cherry-picked onto an advanced main (diverged history, identical patch-id)
      run!("git", "-C", dir, "checkout", "-b", "feat/cherry", "--quiet")
      File.write(File.join(dir, "cherry.txt"), "hello cherry\n")
      run!("git", "-C", dir, "add", "cherry.txt")
      run!("git", "-C", dir, "commit", "-m", "add cherry", "--quiet")
      cherry_head = run!("git", "-C", dir, "rev-parse", "HEAD").strip

      run!("git", "-C", dir, "checkout", "main", "--quiet")
      File.write(File.join(dir, "main_advance.txt"), "main moved\n")
      run!("git", "-C", dir, "add", "main_advance.txt")
      run!("git", "-C", dir, "commit", "-m", "advance main", "--quiet")
      run!("git", "-C", dir, "cherry-pick", cherry_head, "--quiet")
      run!("git", "-C", dir, "update-ref", "refs/remotes/origin/main", "HEAD")

      ev = evaluator_for(dir)
      r_cherry = ev.evaluate(
        pr: base_pr("headRefName" => "feat/cherry", "headRefOid" => cherry_head),
        status: green_status("headRefOid" => cherry_head),
        changed_files: [ "cherry.txt" ]
      )
      assert_equal "SUPERSEDED", r_cherry.verdict
      assert_equal "git_cherry", r_cherry.deterministic_proof.fetch(:kind)
      assert_equal 1, r_cherry.deterministic_proof.fetch(:matched_commits)
      assert r_cherry.close_eligible_verdict

      # 2. git merge-tree proof: two commits on branch squashed into one on main (different patch-ids, identical tree!)
      run!("git", "-C", dir, "checkout", "-b", "feat/squashed", base_sha, "--quiet")
      File.write(File.join(dir, "squashed.txt"), "part 1\n")
      run!("git", "-C", dir, "add", "squashed.txt")
      run!("git", "-C", dir, "commit", "-m", "part 1", "--quiet")
      File.write(File.join(dir, "squashed.txt"), "part 1\npart 2\n")
      run!("git", "-C", dir, "add", "squashed.txt")
      run!("git", "-C", dir, "commit", "-m", "part 2", "--quiet")
      squashed_head = run!("git", "-C", dir, "rev-parse", "HEAD").strip

      run!("git", "-C", dir, "checkout", "main", "--quiet")
      File.write(File.join(dir, "squashed.txt"), "part 1\npart 2\n")
      run!("git", "-C", dir, "add", "squashed.txt")
      run!("git", "-C", dir, "commit", "-m", "squashed delivery", "--quiet")
      run!("git", "-C", dir, "update-ref", "refs/remotes/origin/main", "HEAD")

      r_tree = ev.evaluate(
        pr: base_pr("headRefName" => "feat/squashed", "headRefOid" => squashed_head),
        status: green_status("headRefOid" => squashed_head),
        changed_files: [ "squashed.txt" ]
      )
      assert_equal "SUPERSEDED", r_tree.verdict
      assert_equal "git_merge_tree", r_tree.deterministic_proof.fetch(:kind)
      assert r_tree.close_eligible_verdict

      # 3. git ancestor proof: branch commit is already directly on main (using branch ref lookup without headRefOid)
      r_anc = ev.evaluate(
        pr: base_pr("headRefName" => "main", "headRefOid" => "unknown", "changedFiles" => 0),
        status: green_status("headRefOid" => "unknown"),
        changed_files: []
      )
      assert_equal "SUPERSEDED", r_anc.verdict
      assert_equal "git_ancestor", r_anc.deterministic_proof.fetch(:kind)

      # 3b. Empty-commit WIP PR (0 files, 0 lines) must NOT be misclassified as SUPERSEDED
      run!("git", "-C", dir, "checkout", "-b", "feat/empty-wip", "main", "--quiet")
      run!("git", "-C", dir, "commit", "--allow-empty", "-m", "wip empty", "--quiet")
      empty_head = run!("git", "-C", dir, "rev-parse", "HEAD").strip
      r_empty = ev.evaluate(
        pr: base_pr("headRefName" => "feat/empty-wip", "headRefOid" => empty_head,
                    "additions" => 0, "deletions" => 0, "changedFiles" => 0),
        status: green_status("headRefOid" => empty_head),
        changed_files: []
      )
      assert_equal "READY_TO_MERGE", r_empty.verdict

      # 3c. Cherry-picked commit later REVERTED on diverged main must NOT be SUPERSEDED (merge-tree disagrees)
      run!("git", "-C", dir, "checkout", "main", "--quiet")
      run!("git", "-C", dir, "checkout", "-b", "feat/reverted", "--quiet")
      File.write(File.join(dir, "reverted.txt"), "feature\n")
      run!("git", "-C", dir, "add", "reverted.txt")
      run!("git", "-C", dir, "commit", "-m", "add feature", "--quiet")
      reverted_pr_head = run!("git", "-C", dir, "rev-parse", "HEAD").strip
      run!("git", "-C", dir, "checkout", "main", "--quiet")
      File.write(File.join(dir, "diverge.txt"), "main moved\n")
      run!("git", "-C", dir, "add", "diverge.txt")
      run!("git", "-C", dir, "commit", "-m", "advance main before cherry-pick", "--quiet")
      run!("git", "-C", dir, "cherry-pick", reverted_pr_head, "--quiet")
      run!("git", "-C", dir, "revert", "--no-edit", "HEAD", "--quiet")
      run!("git", "-C", dir, "update-ref", "refs/remotes/origin/main", "HEAD")

      r_reverted = ev.evaluate(
        pr: base_pr("headRefName" => "feat/reverted", "headRefOid" => reverted_pr_head),
        status: green_status("headRefOid" => reverted_pr_head),
        changed_files: [ "reverted.txt" ]
      )
      assert_equal "READY_TO_MERGE", r_reverted.verdict

      # 3d. PR with cherry-picked commit + merge commit introducing extra file must NOT be SUPERSEDED
      run!("git", "-C", dir, "checkout", "-b", "feat/side", "main", "--quiet")
      File.write(File.join(dir, "extra.txt"), "extra change\n")
      run!("git", "-C", dir, "add", "extra.txt")
      run!("git", "-C", dir, "commit", "-m", "side change", "--quiet")
      run!("git", "-C", dir, "checkout", "-b", "feat/with-merge", "main", "--quiet")
      File.write(File.join(dir, "picked.txt"), "picked\n")
      run!("git", "-C", dir, "add", "picked.txt")
      run!("git", "-C", dir, "commit", "-m", "picked commit", "--quiet")
      picked_sha = run!("git", "-C", dir, "rev-parse", "HEAD").strip
      run!("git", "-C", dir, "merge", "--no-ff", "feat/side", "-m", "merge side", "--quiet")
      merge_pr_head = run!("git", "-C", dir, "rev-parse", "HEAD").strip
      run!("git", "-C", dir, "checkout", "main", "--quiet")
      run!("git", "-C", dir, "cherry-pick", picked_sha, "--quiet")
      run!("git", "-C", dir, "update-ref", "refs/remotes/origin/main", "HEAD")

      r_merge_pr = ev.evaluate(
        pr: base_pr("headRefName" => "feat/with-merge", "headRefOid" => merge_pr_head, "changedFiles" => 2),
        status: green_status("headRefOid" => merge_pr_head),
        changed_files: [ "picked.txt", "extra.txt" ]
      )
      assert_equal "READY_TO_MERGE", r_merge_pr.verdict

      # Unresolvable branch ref without headRefOid falls back to nil gracefully
      r_missing_ref = ev.evaluate(
        pr: base_pr("headRefName" => "does-not-exist", "headRefOid" => "unknown"),
        status: green_status("headRefOid" => "unknown"),
        changed_files: [ "lib/a.rb" ]
      )
      assert_equal "READY_TO_MERGE", r_missing_ref.verdict

      # 4. Hive 9-done archive proof (works even without local git refs)
      corr = Hive::Babysitter::StateCorrelator::Correlation.new(
        status: :archived_done,
        stage: "9-done",
        slug: "old-task",
        marker: :complete,
        borrowed_pr: false,
        closure_reason: "already_delivered"
      )
      r_arch = ev.evaluate(
        pr: base_pr("headRefOid" => "b" * 40),
        status: green_status("headRefOid" => "b" * 40),
        changed_files: [ "lib/a.rb" ],
        correlation: corr
      )
      assert_equal "SUPERSEDED", r_arch.verdict
      assert_equal "hive_archive", r_arch.deterministic_proof.fetch(:kind)
      assert_match(/old-task/, r_arch.detail)
      assert r_arch.close_eligible_verdict
    end
  end

  def test_needs_redesign_oversized_size_exempt_give_ups_and_massive_conflicts
    with_tmp_dir do |dir|
      ev = evaluator_for(dir, include_state_path: false)

      # 1. Oversized diff -> NEEDS_REDESIGN
      r_big = ev.evaluate(
        pr: base_pr("additions" => 4000, "deletions" => 1500),
        status: green_status,
        changed_files: [ "lib/big.rb" ]
      )
      assert_equal "NEEDS_REDESIGN", r_big.verdict
      assert_match(/5500 lines/, r_big.detail)

      # 2. Same oversized diff with size/accepted-large -> exempt -> READY_TO_MERGE
      r_exempt = ev.evaluate(
        pr: base_pr("additions" => 4000, "deletions" => 1500, "labels" => [ { "name" => "size/accepted-large" } ]),
        status: green_status,
        changed_files: [ "lib/big.rb" ]
      )
      assert_equal "READY_TO_MERGE", r_exempt.verdict

      # 3. >= 3 repair give-ups in events.jsonl -> NEEDS_REDESIGN (ignoring dry_run & corrupt lines)
      events_path = File.join(dir, ".hive-state", "babysitter", "events.jsonl")
      FileUtils.mkdir_p(File.dirname(events_path))
      File.write(events_path, [
        "corrupt-line",
        JSON.generate("pr" => 42, "action" => "give-up", "outcome" => "dry_run"),
        JSON.generate("pr" => 42, "action" => "give-up", "outcome" => "failure"),
        JSON.generate("pr" => 42, "action" => "give-up", "outcome" => "timeout"),
        JSON.generate("pr" => 42, "action" => "give-up", "outcome" => "failure")
      ].join("\n") + "\n")
      r_giveup = ev.evaluate(pr: base_pr, status: green_status, changed_files: [ "lib/a.rb" ])
      assert_equal "NEEDS_REDESIGN", r_giveup.verdict
      assert_match(/gave up 3 times/, r_giveup.detail)

      # Unreadable events.jsonl fails soft to 0 give-ups
      with_replaced_singleton_method(File, :open, ->(*_a) { raise Errno::EACCES, "denied" }) do
        r_unreadable = ev.evaluate(pr: base_pr, status: green_status, changed_files: [ "lib/a.rb" ])
        assert_equal "READY_TO_MERGE", r_unreadable.verdict
      end
      FileUtils.rm_f(events_path)

      # 4. Conflicting across > 15 files -> NEEDS_REDESIGN
      twenty_files = (1..20).map { |i| "lib/file_#{i}.rb" }
      r_files = ev.evaluate(
        pr: base_pr("mergeable" => "CONFLICTING", "mergeStateStatus" => "DIRTY", "changedFiles" => 20),
        status: green_status("mergeable" => "CONFLICTING", "mergeStateStatus" => "DIRTY"),
        changed_files: twenty_files
      )
      assert_equal "NEEDS_REDESIGN", r_files.verdict
      assert_match(/20 files/, r_files.detail)

      # 5. Conflicting > 200 commits behind base -> NEEDS_REDESIGN
      ev_behind = evaluator_for(dir)
      ev_behind.define_singleton_method(:inspect_git) do |**_k|
        { base_commit: "1" * 40, head_commit: "2" * 40, behind: 250, ahead: 3, superseded_proof: nil }
      end
      r_behind = ev_behind.evaluate(
        pr: base_pr("mergeable" => "CONFLICTING", "mergeStateStatus" => "DIRTY", "changedFiles" => 2),
        status: green_status("mergeable" => "CONFLICTING", "mergeStateStatus" => "DIRTY"),
        changed_files: [ "lib/a.rb", "lib/b.rb" ]
      )
      assert_equal "NEEDS_REDESIGN", r_behind.verdict
      assert_match(/250 commits behind/, r_behind.detail)
    end
  end

  def test_needs_polish_failing_ci_conflicts_behind_auto_rebase_off_and_changes_requested
    with_tmp_dir do |dir|
      ev = evaluator_for(dir)

      # Failing CI (including ACTION_REQUIRED and legacy state ERROR)
      [
        [ { "name" => "ci", "conclusion" => "ACTION_REQUIRED" } ],
        [ { "context" => "legacy-ci", "state" => "ERROR" } ],
        [ { "name" => "build", "status" => "FAILURE" } ]
      ].each do |rollup|
        r = ev.evaluate(
          pr: base_pr,
          status: green_status("statusCheckRollup" => rollup),
          changed_files: [ "lib/a.rb" ]
        )
        assert_equal "NEEDS_POLISH", r.verdict
      end

      # Small conflict -> NEEDS_POLISH
      r_conflict = ev.evaluate(
        pr: base_pr("mergeable" => "CONFLICTING", "mergeStateStatus" => "DIRTY", "changedFiles" => 3),
        status: green_status("mergeable" => "CONFLICTING", "mergeStateStatus" => "DIRTY"),
        changed_files: [ "lib/a.rb", "lib/b.rb", "lib/c.rb" ]
      )
      assert_equal "NEEDS_POLISH", r_conflict.verdict

      # BEHIND with auto_rebase: false -> NEEDS_POLISH
      ev_no_rebase = evaluator_for(dir, cfg: base_cfg({}, { "auto_rebase" => false }))
      r_behind = ev_no_rebase.evaluate(
        pr: base_pr("mergeStateStatus" => "BEHIND"),
        status: green_status("mergeStateStatus" => "BEHIND"),
        changed_files: [ "lib/a.rb" ]
      )
      assert_equal "NEEDS_POLISH", r_behind.verdict
      assert_match(/auto_rebase: false/, r_behind.detail)

      # CHANGES_REQUESTED -> NEEDS_POLISH
      r_changes = ev.evaluate(
        pr: base_pr("reviewDecision" => "CHANGES_REQUESTED"),
        status: green_status,
        changed_files: [ "lib/a.rb" ]
      )
      assert_equal "NEEDS_POLISH", r_changes.verdict
      assert_match(/CHANGES_REQUESTED/, r_changes.detail)
    end
  end

  def test_stale_wait_stalled_6_review_stale_draft_fork_pending_and_behind
    with_tmp_dir do |dir|
      ev = evaluator_for(dir)

      # 1. Stalled 6-review -> STALE_WAIT with exact `hive task <slug>` pointer
      stalled = Hive::Babysitter::StateCorrelator::Correlation.new(
        status: :stalled_review,
        stage: "6-review",
        slug: "fix-auth",
        marker: :review_stale,
        marker_summary: "REVIEW_STALE pass=1",
        borrowed_pr: false,
        recovery_command: "hive task fix-auth"
      )
      r_stalled = ev.evaluate(
        pr: base_pr,
        status: green_status,
        changed_files: [ "lib/auth.rb" ],
        correlation: stalled
      )
      assert_equal "STALE_WAIT", r_stalled.verdict
      assert_includes r_stalled.detail, "hive task fix-auth"
      assert_includes r_stalled.next_action, "hive task fix-auth"

      # 2. Stale non-draft (>= 14d)
      r_stale = ev.evaluate(
        pr: base_pr("updatedAt" => (NOW - 16 * 86_400).iso8601),
        status: green_status,
        changed_files: [ "lib/a.rb" ]
      )
      assert_equal "STALE_WAIT", r_stale.verdict
      assert_match(/16d/, r_stale.detail)

      # 3. Stale draft (>= 21d) and fresh draft (< 21d)
      r_stale_draft = ev.evaluate(
        pr: base_pr("isDraft" => true, "updatedAt" => (NOW - 25 * 86_400).iso8601),
        status: green_status,
        changed_files: [ "lib/a.rb" ]
      )
      assert_equal "STALE_WAIT", r_stale_draft.verdict
      assert_match(/Draft PR has been inactive for 25d/, r_stale_draft.detail)

      r_fresh_draft = ev.evaluate(
        pr: base_pr("isDraft" => true, "updatedAt" => (NOW - 2 * 86_400).iso8601),
        status: green_status,
        changed_files: [ "lib/a.rb" ]
      )
      assert_equal "STALE_WAIT", r_fresh_draft.verdict
      assert_match(/Draft PR is still in progress/, r_fresh_draft.detail)

      # 4. Fork PR waiting on contributor (BEHIND)
      r_fork = ev.evaluate(
        pr: base_pr("isCrossRepository" => true, "mergeStateStatus" => "BEHIND"),
        status: green_status("mergeStateStatus" => "BEHIND"),
        changed_files: [ "lib/a.rb" ]
      )
      assert_equal "STALE_WAIT", r_fork.verdict
      assert_match(/fork contributor/i, r_fork.next_action)

      # 5. Pending checks -> STALE_WAIT
      r_pending = ev.evaluate(
        pr: base_pr,
        status: green_status("statusCheckRollup" => [ { "name" => "ci", "status" => "IN_PROGRESS" } ]),
        changed_files: [ "lib/a.rb" ]
      )
      assert_equal "STALE_WAIT", r_pending.verdict
      assert_match(/pending/, r_pending.detail)

      # 6. BEHIND with auto_rebase: true -> STALE_WAIT (awaiting auto-rebase)
      r_behind_wait = ev.evaluate(
        pr: base_pr("mergeStateStatus" => "BEHIND"),
        status: green_status("mergeStateStatus" => "BEHIND"),
        changed_files: [ "lib/a.rb" ]
      )
      assert_equal "STALE_WAIT", r_behind_wait.verdict
      assert_match(/awaiting auto-rebase/, r_behind_wait.detail)

      # 7. BLOCKED merge state with green checks -> STALE_WAIT
      r_blocked = ev.evaluate(
        pr: base_pr("mergeStateStatus" => "BLOCKED", "updatedAt" => "not-a-timestamp", "changedFiles" => nil),
        status: green_status("mergeStateStatus" => "BLOCKED"),
        changed_files: [ "lib/a.rb" ]
      )
      assert_equal "STALE_WAIT", r_blocked.verdict
      assert_match(/BLOCKED/, r_blocked.detail)
    end
  end

  def test_precedence_order_and_git_error_fallbacks
    with_tmp_dir do |dir|
      ev = evaluator_for(dir)
      archived_corr = Hive::Babysitter::StateCorrelator::Correlation.new(
        status: :archived_done,
        stage: "9-done",
        slug: "done-task",
        marker: :complete,
        borrowed_pr: false,
        closure_reason: "superseded"
      )

      # UNSAFE_DEP > SUPERSEDED > NEEDS_REDESIGN > NEEDS_POLISH > STALE_WAIT > READY_TO_MERGE
      r1 = with_replaced_singleton_method(Hive::Gh, :pr_file_content, ->(*_a, **_k) { "on:\n  push:\n    tags: [\"v*\"]\n" }) do
        ev.evaluate(
          pr: base_pr("additions" => 9000, "reviewDecision" => "CHANGES_REQUESTED", "updatedAt" => (NOW - 30 * 86_400).iso8601),
          status: green_status,
          changed_files: [ ".github/workflows/release.yml" ],
          correlation: archived_corr
        )
      end
      assert_equal "UNSAFE_DEP", r1.verdict

      # Partial auto_close override preserves nested defaults via deep_merge
      partial_ev = Hive::Babysitter::SweepEvaluator.new(
        project_entry: project_entry(dir),
        cfg: { "babysitter" => { "sweep" => { "auto_close" => { "enabled" => false } } } },
        now: NOW
      )
      r2 = partial_ev.evaluate(
        pr: base_pr("additions" => 9000, "reviewDecision" => "CHANGES_REQUESTED", "updatedAt" => (NOW - 30 * 86_400).iso8601),
        status: green_status,
        changed_files: [ "lib/normal.rb" ],
        correlation: archived_corr
      )
      assert_equal "SUPERSEDED", r2.verdict
      assert r2.close_eligible_verdict

      r3 = ev.evaluate(
        pr: base_pr("additions" => 9000, "reviewDecision" => "CHANGES_REQUESTED", "updatedAt" => (NOW - 30 * 86_400).iso8601),
        status: green_status,
        changed_files: [ "lib/normal.rb" ]
      )
      assert_equal "NEEDS_REDESIGN", r3.verdict

      r4 = ev.evaluate(
        pr: base_pr("reviewDecision" => "CHANGES_REQUESTED", "updatedAt" => (NOW - 30 * 86_400).iso8601),
        status: green_status,
        changed_files: [ "lib/normal.rb" ]
      )
      assert_equal "NEEDS_POLISH", r4.verdict

      r5 = ev.evaluate(
        pr: base_pr("updatedAt" => (NOW - 30 * 86_400).iso8601),
        status: green_status,
        changed_files: [ "lib/normal.rb" ]
      )
      assert_equal "STALE_WAIT", r5.verdict

      r6 = ev.evaluate(
        pr: base_pr("updatedAt" => (NOW - 1 * 86_400).iso8601),
        status: green_status,
        changed_files: [ "lib/normal.rb" ]
      )
      assert_equal "READY_TO_MERGE", r6.verdict

      # Missing base_ref / missing git / GhError in git helpers never crashes
      ev_missing_dir = Hive::Babysitter::SweepEvaluator.new(
        project_entry: { "name" => "demo", "path" => File.join(dir, "nonexistent") },
        cfg: base_cfg,
        now: NOW
      )
      assert_equal "READY_TO_MERGE", ev_missing_dir.evaluate(
        pr: base_pr("baseRefName" => ""),
        status: green_status("baseRefName" => ""),
        changed_files: [ "lib/a.rb" ]
      ).verdict

      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_a, **_k) { raise Hive::GhError, "git boom" }) do
        assert_equal "READY_TO_MERGE", ev.evaluate(
          pr: base_pr("baseRefName" => ""),
          status: green_status("baseRefName" => ""),
          changed_files: [ "lib/a.rb" ]
        ).verdict
        assert_equal [ nil, nil ], ev.send(:rev_list_counts, "1" * 40, "2" * 40)
        assert_nil ev.send(:git_superseded_proof, "1" * 40, "2" * 40)
        assert_nil ev.send(:git_rev_parse_commit, "HEAD")
      end

      # Unparseable rev-list output returns [nil, nil]
      ok_status = Hive::Gh::CommandStatus.new(exitstatus: 0)
      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_a, **_k) { [ "weird\n", "", ok_status ] }) do
        assert_equal [ nil, nil ], ev.send(:rev_list_counts, "1" * 40, "2" * 40)
      end

      # Non-git rev-list failure returns [nil, nil]
      fail_status = Hive::Gh::CommandStatus.new(exitstatus: 1)
      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_a, **_k) { [ "", "err", fail_status ] }) do
        assert_equal [ nil, nil ], ev.send(:rev_list_counts, "1" * 40, "2" * 40)
        assert_nil ev.send(:git_superseded_proof, "1" * 40, "2" * 40)
      end
    end
  end
end
