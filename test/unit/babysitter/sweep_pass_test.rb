require "test_helper"
require "json"
require "hive/babysitter/sweep_pass"

class BabysitterSweepPassTest < Minitest::Test
  include HiveTestHelper

  NOW = Time.utc(2026, 12, 3, 12, 0, 0)

  def project_entry(dir, include_state_path: true)
    entry = { "name" => "demo", "path" => dir }
    entry["hive_state_path"] = File.join(dir, ".hive-state") if include_state_path
    entry
  end

  def cfg(sweep_overrides = {})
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
        .merge("enabled" => true, "sweep" => sweep)
    }
  end

  def sample_pr(number, overrides = {})
    {
      "number" => number,
      "title" => "PR ##{number}",
      "headRefName" => "feat/pr-#{number}",
      "headRefOid" => format("%040x", number),
      "baseRefName" => "main",
      "isDraft" => false,
      "isCrossRepository" => false,
      "author" => { "login" => "alice" },
      "labels" => [],
      "url" => "https://github.com/acme/demo/pull/#{number}",
      "createdAt" => (NOW - 3 * 86_400).iso8601,
      "updatedAt" => (NOW - 2 * 86_400).iso8601,
      "mergeable" => "MERGEABLE",
      "mergeStateStatus" => "CLEAN",
      "reviewDecision" => "APPROVED",
      "additions" => 5,
      "deletions" => 2,
      "changedFiles" => 1
    }.merge(overrides)
  end

  def green_status(number, overrides = {})
    {
      "mergeable" => "MERGEABLE",
      "mergeStateStatus" => "CLEAN",
      "baseRefName" => "main",
      "headRefOid" => format("%040x", number),
      "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]
    }.merge(overrides)
  end

  def read_events(project)
    path = File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")
    return [] unless File.file?(path)

    File.readlines(path).map { |line| JSON.parse(line) }
  end

  def test_dry_run_default_writes_local_reports_and_state_with_zero_github_mutations
    with_tmp_dir do |dir|
      project = project_entry(dir)
      pr = sample_pr(10, "author" => { "login" => "dependabot[bot]" })
      upserts = []
      make_status = method(:green_status)

      repo_id = { "host" => "github.com", "repository" => "acme/demo" }
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, n, **_k) { make_status.call(n) }) do
        with_replaced_singleton_method(Hive::Gh, :pr_changed_files, ->(_p, _n, **_k) { [ ".github/workflows/release.yml" ] }) do
          with_replaced_singleton_method(Hive::Gh, :pr_file_content, ->(*_a, **_k) { "on:\n  push:\n    tags: [\"v*\"]\n" }) do
            with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(_p, **_k) { repo_id }) do
              with_replaced_singleton_method(Hive::Gh, :required_status_check_contexts, ->(**_k) { [] }) do
                with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**k) { upserts << k }) do
                  summary = Hive::Babysitter::SweepPass.run(
                    project,
                    cfg("enabled" => true),
                    open_prs: [ pr ],
                    now: NOW
                  )
                  assert summary[:ran]
                  assert summary[:dry_run]
                  assert_equal 1, summary[:evaluated]
                  assert_equal({ "UNSAFE_DEP" => 1 }, summary[:counts])
                  assert_equal :dry_run, summary[:prs].first[:comment_action]
                end
              end
            end
          end
        end
      end

      assert_empty upserts, "dry_run: true default must never upsert GitHub comments"
      report = File.join(project.fetch("hive_state_path"), "babysitter", "sweep-reports", "pr-10.md")
      assert_path_exists report
      body = File.read(report)
      assert_includes body, "UNSAFE_DEP"
      assert_includes body, ".github/workflows/release.yml"
      assert Hive::Babysitter::CommentCard.babysitter_card?(body)

      state = JSON.parse(File.read(File.join(project.fetch("hive_state_path"), "babysitter", "sweep-state.json")))
      assert_equal NOW.iso8601, state.fetch("last_sweep_at")
      assert_equal "UNSAFE_DEP", state.dig("prs", "10", "verdict")

      events = read_events(project)
      assert_equal 1, events.size
      assert_equal "sweep-eval", events.first["action"]
      assert_equal "unsafe_dep", events.first["outcome"]
      assert_equal true, events.first["dry_run"]
    end
  end

  def test_enforces_sweep_interval_and_respects_force_override_and_corrupt_state
    with_tmp_dir do |dir|
      project = project_entry(dir)
      state_file = File.join(project.fetch("hive_state_path"), "babysitter", "sweep-state.json")
      FileUtils.mkdir_p(File.dirname(state_file))
      File.write(state_file, JSON.generate("last_sweep_at" => (NOW - 3600).iso8601, "prs" => {}))

      # Interval 6h not yet elapsed -> skipped cleanly
      skipped = Hive::Babysitter::SweepPass.run(
        project,
        cfg("enabled" => true, "interval" => "6h"),
        open_prs: [ sample_pr(1) ],
        now: NOW
      )
      refute skipped[:ran]
      assert_equal "interval_not_due", skipped[:skipped_reason]

      # Force: true bypasses interval cooldown
      make_status = method(:green_status)
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, n, **_k) { make_status.call(n) }) do
        with_replaced_singleton_method(Hive::Gh, :pr_changed_files, ->(_p, _n, **_k) { [ "lib/a.rb" ] }) do
          with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(_p, **_k) { raise Hive::GhError, "no remote" }) do
            forced = Hive::Babysitter::SweepPass.run(
              project,
              cfg("enabled" => true, "interval" => "6h"),
              open_prs: [ sample_pr(1) ],
              force: true,
              now: NOW
            )
            assert forced[:ran]
            assert_equal 1, forced[:evaluated]
          end
        end
      end

      # Corrupt / non-hash / invalid-timestamp state files recover cleanly
      [ "[1,2]", "not-json", JSON.generate("last_sweep_at" => "garbage", "prs" => "bad") ].each do |raw|
        File.write(state_file, raw)
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, n, **_k) { make_status.call(n) }) do
          with_replaced_singleton_method(Hive::Gh, :pr_changed_files, ->(_p, _n, **_k) { [ "lib/a.rb" ] }) do
            with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(_p, **_k) { raise Hive::GhError, "no remote" }) do
              res = Hive::Babysitter::SweepPass.run(
                project, cfg("enabled" => true), open_prs: [ sample_pr(1) ], now: NOW
              )
              assert res[:ran]
            end
          end
        end
      end
    end
  end

  def test_live_mode_upserts_non_ready_cards_respects_post_ready_cards_and_preserves_repair_cards
    with_tmp_dir do |dir|
      project = project_entry(dir)
      pr_unsafe = sample_pr(20)
      pr_ready_no_card = sample_pr(21)
      pr_ready_with_card = sample_pr(22)
      pr_ready_lookup_err = sample_pr(23)
      pr_repair_preserved = sample_pr(24, "reviewDecision" => "CHANGES_REQUESTED")
      upserts = []
      live_cfg = cfg("enabled" => true, "dry_run" => false, "post_comments" => true, "post_ready_cards" => false)
      make_status = method(:green_status)
      repair_card_body = Hive::Babysitter::CommentCard.render_rebase_conflict(
        pr: pr_repair_preserved,
        status: make_status.call(24),
        now: NOW
      )

      repo_id = { "host" => "github.com", "repository" => "acme/demo" }
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, n, **_k) { make_status.call(n) }) do
        with_replaced_singleton_method(Hive::Gh, :pr_changed_files, lambda { |_p, n, **_k|
          n == 20 ? [ "packaging/arch/PKGBUILD" ] : [ "lib/ok.rb" ]
        }) do
          with_replaced_singleton_method(Hive::Gh, :pr_file_content, ->(*_a, **_k) { "on:\n  push:\n    tags: [\"v*\"]\n" }) do
            with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(_p, **_k) { repo_id }) do
              with_replaced_singleton_method(Hive::Gh, :required_status_check_contexts, ->(**_k) { [] }) do
                with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, lambda { |pr_number:, **_k|
                  case pr_number
                  when 20, 21 then nil
                  when 22 then { id: 88, login: "hive-bot", body: "<!-- hive-babysitter:status v=1 -->", legacy: false }
                  when 23 then raise Hive::GhError, "lookup failed"
                  when 24 then { id: 90, login: "hive-bot", body: repair_card_body, legacy: false }
                  end
                }) do
                  with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |**kwargs|
                    upserts << kwargs
                    if kwargs[:pr_number] == 22
                      Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :unchanged, comment_id: 88, stdout: "", stderr: "")
                    else
                      Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :created, comment_id: 99, stdout: "", stderr: "")
                    end
                  }) do
                    summary = Hive::Babysitter::SweepPass.run(
                      project,
                      live_cfg,
                      open_prs: [ pr_unsafe, pr_ready_no_card, pr_ready_with_card, pr_ready_lookup_err, pr_repair_preserved ],
                      now: NOW
                    )
                    by_num = summary[:prs].to_h { |row| [ row[:number], row ] }
                    assert_equal :created, by_num.fetch(20)[:comment_action]
                    assert_equal :skipped_ready, by_num.fetch(21)[:comment_action]
                    assert_equal :unchanged, by_num.fetch(22)[:comment_action]
                    assert_equal :failed, by_num.fetch(23)[:comment_action]
                    assert_equal :preserved_repair, by_num.fetch(24)[:comment_action]
                  end
                end
              end
            end
          end
        end
      end

      assert_equal [ 20, 22 ], upserts.map { |call| call[:pr_number] }.sort
      events = read_events(project)
      assert events.any? { |e| e["pr"] == 20 && e["action"] == "sweep-card" && e["outcome"] == "success" }
      assert events.any? { |e| e["pr"] == 22 && e["action"] == "sweep-card" && e["outcome"] == "unchanged" }
      assert events.any? { |e| e["pr"] == 23 && e["action"] == "sweep-card" && e["outcome"] == "failure" }
    end
  end

  def test_top_level_babysitter_dry_run_overrides_sweep_dry_run_false_and_sanitizes_report
    with_tmp_dir do |dir|
      project = project_entry(dir)
      pr = sample_pr(
        29,
        "url" => "https://ghp_123456789012345678901234567890123456@github.com/acme/demo/pull/29\nInjected",
        "headRefName" => "feat/bad\xFFbranch\nline"
      )
      upserts = []
      top_dry_cfg = cfg("enabled" => true, "dry_run" => false, "post_comments" => true)
      top_dry_cfg["babysitter"]["dry_run"] = true
      make_status = method(:green_status)

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, n, **_k) { make_status.call(n) }) do
        with_replaced_singleton_method(Hive::Gh, :pr_changed_files, ->(_p, _n, **_k) { [ "lib/a.rb" ] }) do
          with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(_p, **_k) { nil }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**k) { upserts << k }) do
              summary = Hive::Babysitter::SweepPass.run(project, top_dry_cfg, open_prs: [ pr ], now: NOW)
              assert summary[:dry_run], "top-level babysitter.dry_run: true must force sweep dry_run"
              assert_equal :dry_run, summary[:prs].first[:comment_action]
            end
          end
        end
      end

      assert_empty upserts
      report = File.read(File.join(project.fetch("hive_state_path"), "babysitter", "sweep-reports", "pr-29.md"))
      refute_includes report, "ghp_123456789012345678901234567890123456"
      refute_includes report, "\nInjected"
    end
  end

  def test_live_mode_comment_failure_and_post_comments_disabled_and_observe_only
    with_tmp_dir do |dir|
      project = project_entry(dir, include_state_path: false)
      pr = sample_pr(30, "baseRefName" => "")

      # Observe-only writes zero local files and zero events
      make_status = method(:green_status)
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, n, **_k) { make_status.call(n, "baseRefName" => "") }) do
        with_replaced_singleton_method(Hive::Gh, :pr_changed_files, ->(_p, _n, **_k) { [ "lib/ok.rb" ] }) do
          summary = Hive::Babysitter::SweepPass.run(
            project,
            cfg("enabled" => true, "dry_run" => false, "post_comments" => false),
            open_prs: [ pr ],
            observe_only: true,
            now: NOW
          )
          assert summary[:ran]
          assert_equal :skipped_comments_disabled, summary[:prs].first[:comment_action]
        end
      end
      refute_path_exists File.join(dir, ".hive-state", "babysitter", "sweep-state.json")
      refute_path_exists File.join(dir, ".hive-state", "babysitter", "events.jsonl")

      # Live comment failure records failure event
      repo_id = { "host" => "github.com", "repository" => "acme/demo" }
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, n, **_k) { make_status.call(n) }) do
        with_replaced_singleton_method(Hive::Gh, :pr_changed_files, ->(_p, _n, **_k) { [ ".github/workflows/release.yml" ] }) do
          with_replaced_singleton_method(Hive::Gh, :pr_file_content, ->(*_a, **_k) { "on:\n  push:\n    tags: [\"v*\"]\n" }) do
            with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(_p, **_k) { repo_id }) do
              with_replaced_singleton_method(Hive::Gh, :required_status_check_contexts, ->(**_k) { raise Hive::GhError, "403" }) do
                with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) { nil }) do
                  with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |**_k|
                    Hive::Babysitter::GhOps::CommentResult.new(success: false, action: :failed, comment_id: nil, stdout: "", stderr: "HTTP 500")
                  }) do
                    summary = Hive::Babysitter::SweepPass.run(
                      project,
                      cfg("enabled" => true, "dry_run" => false, "post_comments" => true),
                      open_prs: [ sample_pr(31) ],
                      now: NOW
                    )
                    assert_equal :failed, summary[:prs].first[:comment_action]
                  end
                end
              end
            end
          end
        end
      end
      events = read_events(project_entry(dir))
      assert events.any? { |e| e["pr"] == 31 && e["action"] == "sweep-card" && e["outcome"] == "failure" && e["message"] == "HTTP 500" }
    end
  end

  def test_respects_max_prs_per_sweep_admission_open_and_gh_error_isolation
    with_tmp_dir do |dir|
      project = project_entry(dir)
      # Closed admission before start -> skipped immediately
      closed = Hive::Babysitter::SweepPass.run(
        project, cfg("enabled" => true), open_prs: [ sample_pr(1) ],
        admission_open: -> { raise IOError, "closed" }, now: NOW
      )
      refute closed[:ran]
      assert closed[:interrupted]
      assert_equal "shutdown", closed[:skipped_reason]

      # list_open_prs failure returns error summary cleanly
      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_p, **_k) { raise Hive::GhError, "list boom" }) do
        err_res = Hive::Babysitter::SweepPass.run(project, cfg("enabled" => true), now: NOW)
        refute err_res[:ran]
        assert_equal "list boom", err_res.dig(:error, :message)
      end

      # max_prs_per_sweep + per-PR GhError isolation + mid-loop admission close
      open_now = true
      prs = [ sample_pr(1, "updatedAt" => "bad-time"), sample_pr(2), sample_pr(3) ]
      seen = []
      make_status = method(:green_status)
      with_replaced_singleton_method(Hive::Gh, :list_open_prs, ->(_p, **_k) { prs }) do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, lambda { |_p, n, **_k|
          seen << n
          raise Hive::GhError, "rate limit on #{n}" if n == 1

          open_now = false if n == 2
          make_status.call(n)
        }) do
          with_replaced_singleton_method(Hive::Gh, :pr_changed_files, ->(_p, _n, **_k) { [ "lib/a.rb" ] }) do
            with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(_p, **_k) { nil }) do
              res = Hive::Babysitter::SweepPass.run(
                project,
                cfg("enabled" => true, "max_prs_per_sweep" => 3),
                admission_open: -> { open_now },
                now: NOW
              )
              assert res[:ran]
              assert res[:interrupted]
              assert_equal [ 1, 2 ], seen
              assert_equal 1, res[:evaluated]
              assert_match(/rate limit/, res[:prs].first[:error])
            end
          end
        end
      end

      # Interrupted run preserves nil last_sweep_at so next tick finishes
      state = JSON.parse(File.read(File.join(project.fetch("hive_state_path"), "babysitter", "sweep-state.json")))
      assert_nil state["last_sweep_at"]

      # All-error run (selected.any? && evaluated == 0) also preserves last_sweep_at for immediate retry
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { raise Hive::GhError, "boom" }) do
        with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(_p, **_k) { nil }) do
          err_only = Hive::Babysitter::SweepPass.run(project, cfg("enabled" => true), open_prs: [ sample_pr(99) ], now: NOW)
          assert_equal 0, err_only[:evaluated]
          refute err_only[:interrupted]
        end
      end
      state_after_err = JSON.parse(File.read(File.join(project.fetch("hive_state_path"), "babysitter", "sweep-state.json")))
      assert_nil state_after_err["last_sweep_at"]
    end
  end

  def test_renders_rich_card_variants_for_pipeline_tasks_tag_only_and_missing_checks
    with_tmp_git_repo do |dir|
      run!("git", "-C", dir, "branch", "-M", "main")
      run!("git", "-C", dir, "update-ref", "refs/remotes/origin/main", "HEAD")
      FileUtils.mkdir_p(File.join(dir, ".github", "workflows"))
      File.write(File.join(dir, ".github", "workflows", "tag.yml"), "name: Tag\non:\n  push:\n    tags: ['v*']\n")
      run!("git", "-C", dir, "checkout", "-b", "feat/tag-branch", "--quiet")
      run!("git", "-C", dir, "add", ".")
      run!("git", "-C", dir, "commit", "-m", "tag wf", "--quiet")
      head_oid = run!("git", "-C", dir, "rev-parse", "HEAD").strip

      # Create stalled 6-review task, borrowed task, and normal tracked task in .hive-state
      [
        [ "6-review", "stalled-slug", "feat/stalled", "<!-- REVIEW_STALE -->\n", nil ],
        [ "6-review", "borrowed-slug", "feat/borrowed", "---\nsource: ad-hoc\n---\n<!-- REVIEW_WORKING -->\n", nil ],
        [ "8-finalize", "final-slug", "feat/final", "<!-- COMPLETE -->\n", true ]
      ].each do |stage, slug, branch, body, use_pr_md|
        folder = File.join(dir, ".hive-state", "stages", stage, slug)
        FileUtils.mkdir_p(folder)
        File.write(File.join(folder, "worktree.yml"), { "branch" => branch }.to_yaml)
        File.write(File.join(folder, use_pr_md ? "pr.md" : "task.md"), body)
      end

      done_folder = File.join(dir, ".hive-state", "stages", "9-done", "done-slug")
      FileUtils.mkdir_p(done_folder)
      File.write(File.join(done_folder, "worktree.yml"), { "branch" => "feat/done" }.to_yaml)
      File.write(File.join(done_folder, "closure.json"), JSON.generate("reason" => "already_delivered"))

      project = project_entry(dir)
      prs = [
        sample_pr(40, "headRefName" => "feat/tag-branch", "headRefOid" => head_oid, "author" => { "login" => "" }),
        sample_pr(41, "headRefName" => "feat/stalled"),
        sample_pr(42, "headRefName" => "feat/borrowed"),
        sample_pr(43, "headRefName" => "feat/final"),
        sample_pr(44, "headRefName" => "feat/done"),
        sample_pr(45, "headRefName" => "feat/truncated", "changedFiles" => 200)
      ]

      make_status = method(:green_status)
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, lambda { |_p, n, **_k|
        if n == 40
          make_status.call(n, "headRefOid" => head_oid)
        else
          rollup = n == 42 ? [ { "name" => "lint", "conclusion" => "SUCCESS" } ] : [ { "name" => "ci", "conclusion" => "SUCCESS" } ]
          make_status.call(n, "statusCheckRollup" => rollup)
        end
      }) do
        with_replaced_singleton_method(Hive::Gh, :pr_changed_files, lambda { |_p, n, **_k|
          n == 40 ? [ ".github/workflows/tag.yml" ] : [ "lib/app.rb" ]
        }) do
          with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(_p, **_k) { { "host" => "github.com", "repository" => "acme/demo" } }) do
            with_replaced_singleton_method(Hive::Gh, :required_status_check_contexts, lambda { |**_k|
              [ "ci" ]
            }) do
              summary = Hive::Babysitter::SweepPass.run(project, cfg("enabled" => true), open_prs: prs, now: NOW)
              assert_equal 6, summary[:evaluated]
            end
          end
        end
      end

      report_40 = File.read(File.join(project.fetch("hive_state_path"), "babysitter", "sweep-reports", "pr-40.md"))
      report_41 = File.read(File.join(project.fetch("hive_state_path"), "babysitter", "sweep-reports", "pr-41.md"))
      report_42 = File.read(File.join(project.fetch("hive_state_path"), "babysitter", "sweep-reports", "pr-42.md"))
      report_43 = File.read(File.join(project.fetch("hive_state_path"), "babysitter", "sweep-reports", "pr-43.md"))
      report_44 = File.read(File.join(project.fetch("hive_state_path"), "babysitter", "sweep-reports", "pr-44.md"))
      report_45 = File.read(File.join(project.fetch("hive_state_path"), "babysitter", "sweep-reports", "pr-45.md"))

      assert_includes report_40, "Blind spot:"
      assert_includes report_40, "ahead of `main`"
      assert_includes report_41, "hive task stalled-slug"
      assert_includes report_42, "Borrowed (`borrowed-slug`)"
      assert_includes report_42, "Missing required check(s)"
      assert_includes report_43, "Task `final-slug`"
      assert_includes report_44, "Eligible verdict (auto-close disabled in deterministic sweep)."
      assert_includes report_45, "Truncated file list (1/200 inspected)"
    end
  end
end
