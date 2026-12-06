require "test_helper"
require "json"
require "hive/babysitter/sweep_close_guard"

class BabysitterSweepCloseGuardTest < Minitest::Test
  include HiveTestHelper

  NOW = Time.utc(2026, 12, 5, 12, 0, 0)
  HEAD_SHA = ("a" * 40).freeze
  BASE_SHA = ("b" * 40).freeze
  TREE_OID = ("c" * 40).freeze

  def project_entry(dir, include_state_path: true)
    entry = { "name" => "demo", "path" => dir }
    entry["hive_state_path"] = File.join(dir, ".hive-state") if include_state_path
    entry
  end

  def live_auto_close_cfg(auto_close_overrides = {}, sweep_overrides = {}, babysitter_overrides = {})
    sweep = Hive::Config.deep_dup(Hive::Config::DEFAULTS.dig("babysitter", "sweep"))
    sweep["enabled"] = true
    sweep["dry_run"] = false
    sweep["auto_close"] = sweep["auto_close"].merge("enabled" => true).merge(auto_close_overrides)
    sweep = sweep.merge(sweep_overrides)
    {
      "babysitter" => Hive::Config.deep_dup(Hive::Config::DEFAULTS.fetch("babysitter"))
        .merge("enabled" => true, "dry_run" => false, "sweep" => sweep)
        .merge(babysitter_overrides)
    }
  end

  def sample_pr(number = 42, overrides = {})
    {
      "number" => number,
      "title" => "Superseded change",
      "headRefName" => "feat/old",
      "headRefOid" => HEAD_SHA,
      "baseRefName" => "main",
      "url" => "https://github.com/acme/demo/pull/#{number}",
      "isCrossRepository" => false
    }.merge(overrides)
  end

  def sample_proof(overrides = {})
    {
      kind: "git_cherry",
      base_commit: BASE_SHA,
      head_commit: HEAD_SHA,
      matched_commits: 2,
      tree_oid: TREE_OID
    }.merge(overrides)
  end

  def sweep_result(verdict: "SUPERSEDED", proof: sample_proof, head_sha: HEAD_SHA)
    Hive::Babysitter::SweepEvaluator::Result.new(
      verdict: verdict,
      headline: "Already delivered on main",
      detail: "All 2 PR commit patch-ids already on main.",
      next_action: "Close PR.",
      evidence: [ "**Git cherry proof:** matched 2 commits." ],
      deterministic_proof: proof,
      sensitive_paths: [],
      signals: { base_ref: "main", head_sha: head_sha },
      close_eligible_verdict: verdict == "SUPERSEDED" && !proof.nil?
    )
  end

  def live_snapshot(overrides = {})
    {
      number: 42,
      state: "OPEN",
      head_sha: HEAD_SHA,
      head_ref: "feat/old",
      base_ref: "main",
      url: "https://github.com/acme/demo/pull/42",
      labels: [],
      author: "alice",
      author_type: "User",
      is_cross_repository: false,
      created_at: (NOW - 10 * 86_400).iso8601,
      updated_at: (NOW - 5 * 86_400).iso8601,
      viewer_login: "hive-bot",
      existing_status_comment: {
        id: 777,
        login: "hive-bot",
        body: "<!-- hive-babysitter:status v=1 -->\nold card\n<!-- hive-babysitter:meta head=#{HEAD_SHA} verdict=SUPERSEDED mode=sweep content_hash=1234567890ab updated_at=2026-12-04T00:00:00Z -->",
        legacy: false
      },
      human_activities: [ { kind: :pr_created, actor: "alice", at: NOW - 10 * 86_400 } ],
      last_human_activity_at: NOW - 10 * 86_400,
      commits_truncated: false
    }.merge(overrides)
  end

  def read_events(project)
    path = File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")
    return [] unless File.file?(path)

    File.readlines(path).map { |line| JSON.parse(line) }
  end

  def ok_comment(action = :updated)
    Hive::Babysitter::GhOps::CommentResult.new(
      success: true, action: action, comment_id: 777, stdout: "{}", stderr: ""
    )
  end

  def failed_comment(err = "HTTP 500")
    Hive::Babysitter::GhOps::CommentResult.new(
      success: false, action: :failed, comment_id: 777, stdout: "", stderr: err
    )
  end

  def test_gate_1_double_opt_in_blocks_every_missing_flag_without_github_calls
    with_tmp_dir do |dir|
      project = project_entry(dir)
      prior = { "head_sha" => HEAD_SHA, "verdict" => "SUPERSEDED", "proposed_at" => (NOW - 90_000).iso8601 }

      cases = [
        [ "observe_only", live_auto_close_cfg, { observe_only: true }, prior ],
        [ "cli_dry_run", live_auto_close_cfg, { cli_dry_run: true }, prior ],
        [ "babysitter_dry_run", live_auto_close_cfg({}, {}, "dry_run" => true), {}, prior ],
        [ "sweep_disabled", live_auto_close_cfg({}, "enabled" => false), {}, prior ],
        [ "sweep_dry_run", live_auto_close_cfg({}, "dry_run" => true), {}, prior ],
        [ "auto_close_disabled", live_auto_close_cfg("enabled" => false), {}, nil ]
      ]

      cases.each do |expected_reason, config, opts, expected_proposal|
        snapshot_called = false
        close_called = false
        guard = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: config, now: NOW, **opts)
        refute guard.double_opt_in_enabled?, "expected double opt-in false for #{expected_reason}"

        decision = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snapshot_called = true }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :close_pr, ->(**_k) { close_called = true }) do
            guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
          end
        end

        assert_equal :disabled, decision.status
        assert_equal expected_reason, decision.reason
        if expected_proposal.nil?
          assert_nil decision.proposal
        else
          assert_equal expected_proposal, decision.proposal
        end
        refute snapshot_called, "must not query live snapshot when #{expected_reason}"
        refute close_called, "must not close PR when #{expected_reason}"
      end
    end
  end

  def test_gate_2_verdict_allowlist_and_unsafe_dep_never_auto_closed
    with_tmp_dir do |dir|
      project = project_entry(dir, include_state_path: false)
      # Even if an unvalidated in-memory config tries to allow UNSAFE_DEP or READY_TO_MERGE:
      bad_cfg = live_auto_close_cfg("allowed_verdicts" => %w[SUPERSEDED UNSAFE_DEP READY_TO_MERGE])
      guard = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: bad_cfg, now: NOW)
      prior = { "head_sha" => HEAD_SHA, "verdict" => "SUPERSEDED", "proposed_at" => (NOW - 90_000).iso8601 }

      unsafe_dec = guard.evaluate(pr: sample_pr, result: sweep_result(verdict: "UNSAFE_DEP", proof: nil), existing_proposal: prior)
      assert_equal :blocked, unsafe_dec.status
      assert_equal "unsafe_dep_never_closed", unsafe_dec.reason
      assert_nil unsafe_dec.proposal

      ready_dec = guard.evaluate(pr: sample_pr, result: sweep_result(verdict: "READY_TO_MERGE", proof: nil))
      assert_equal :blocked, ready_dec.status
      assert_equal "verdict_not_allowed", ready_dec.reason

      events = read_events(project.merge("hive_state_path" => File.join(dir, ".hive-state")))
      assert_equal 1, events.size
      assert_equal "unsafe_dep_never_closed", events.first["reason"]
    end
  end

  def test_gate_3_deterministic_proof_required_and_live_head_verified
    with_tmp_dir do |dir|
      project = project_entry(dir)
      guard = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: live_auto_close_cfg, now: NOW)

      # Missing proof fails before snapshot
      no_proof = guard.evaluate(pr: sample_pr, result: sweep_result(proof: nil))
      assert_equal :blocked, no_proof.status
      assert_equal "missing_deterministic_proof", no_proof.reason

      # Proof head mismatch against live head fails closed
      snap = live_snapshot
      mismatched_proof = sample_proof(head_commit: "d" * 40)
      mismatch = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result(proof: mismatched_proof))
      end
      assert_equal :blocked, mismatch.status
      assert_equal "proof_head_mismatch", mismatch.reason

      # Hive archive proof that no longer exists in fresh StateCorrelator fails closed
      stale_archive = { kind: "hive_archive", stage: "9-done", slug: "vanished", reason: "already_delivered" }
      invalid_archive = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result(proof: stale_archive))
      end
      assert_equal :blocked, invalid_archive.status
      assert_equal "archive_proof_invalid", invalid_archive.reason
    end
  end

  def test_gate_4_two_phase_proposal_wait_and_gates_8_and_9_live_close
    with_tmp_dir do |dir|
      project = project_entry(dir)
      config = live_auto_close_cfg
      pr = sample_pr
      res = sweep_result
      upserts = []
      close_cmds = []
      snap = live_snapshot
      ok_res = ok_comment(:updated)
      fail_res = failed_comment("502 Bad Gateway")

      # Phase 1: proposal card failure fails closed -> no proposal recorded
      guard_fail_card = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: config, now: NOW)
      card_fail_dec = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**_k) { fail_res }) do
          guard_fail_card.evaluate(pr: pr, result: res, card_renderer: ->(_p) { "proposal card" })
        end
      end
      assert_equal :blocked, card_fail_dec.status
      assert_equal "proposal_card_failed", card_fail_dec.reason
      assert_nil card_fail_dec.proposal

      # Phase 1: clean proposal records 24h wait and publishes card, ZERO close_pr
      guard_p1 = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: config, now: NOW)
      p1 = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**k) { upserts << k; ok_res }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :close_pr, ->(**_k) { raise "must not close during Phase 1" }) do
            guard_p1.evaluate(pr: pr, result: res, card_renderer: ->(prop) { "proposed until #{prop['eligible_at']}" })
          end
        end
      end
      assert p1.proposed?
      assert_equal HEAD_SHA, p1.proposal["head_sha"]
      assert_equal "main", p1.proposal["base_ref"]
      assert_equal "SUPERSEDED", p1.proposal["verdict"]
      assert_equal (NOW + 24 * 3600).iso8601, p1.proposal["eligible_at"]
      assert_equal 1, upserts.size

      # Phase 1.5 (+23h59m): still waiting -> :proposal_pending, ZERO close_pr
      guard_pending = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: config, now: NOW + 24 * 3600 - 60)
      pending = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :close_pr, ->(**_k) { raise "must not close before 24h elapsed" }) do
          guard_pending.evaluate(pr: pr, result: res, existing_proposal: p1.proposal)
        end
      end
      assert_equal :proposal_pending, pending.status
      assert_equal p1.proposal, pending.proposal

      # Phase 2 (+24h00m): close command fails -> :close_failed, card NOT edited to Closed
      guard_close_err = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: config, now: NOW + 24 * 3600)
      fail_close_res = Hive::Gh::PushResult.new(success: false, stdout: "", stderr: "HTTP 403 forbidden")
      close_err = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :close_pr, ->(**_k) { fail_close_res }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**_k) { raise "must not mark closed on failed close" }) do
            guard_close_err.evaluate(pr: pr, result: res, existing_proposal: p1.proposal)
          end
        end
      end
      assert_equal :close_failed, close_err.status
      assert_equal "close_command_failed", close_err.reason

      # Phase 2 (+24h00m): real close succeeds -> Gate 8 NEVER --delete-branch + Gate 9 in-place ⚫ Closed card + sweep-close event
      guard_p2 = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: config, now: NOW + 24 * 3600)
      closed_upserts = []
      capture_stub = lambda do |*cmd, **_k|
        close_cmds << cmd
        [ "Closed PR #42", "", Hive::Gh::CommandStatus.new(exitstatus: 0) ]
      end
      p2 = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        with_replaced_singleton_method(Hive::Gh, :capture3, capture_stub) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**k) { closed_upserts << k; ok_res }) do
            guard_p2.evaluate(pr: pr, result: res, existing_proposal: p1.proposal)
          end
        end
      end

      assert p2.closed?
      assert_nil p2.proposal
      assert_equal [ %w[gh pr close 42] ], close_cmds
      refute close_cmds.flatten.include?("--delete-branch"), "Gate 8: must NEVER pass --delete-branch"
      refute close_cmds.flatten.include?("-d"), "Gate 8: must NEVER pass -d"
      assert_equal 1, closed_upserts.size
      closed_body = closed_upserts.first[:body]
      assert_includes closed_body, "\u26AB Closed (SUPERSEDED)"
      assert_includes closed_body, HEAD_SHA
      assert_includes closed_body, BASE_SHA
      assert_includes closed_body, TREE_OID
      assert_equal 777, closed_upserts.first[:existing_comment][:id]

      events = read_events(project)
      close_ok = events.find { |e| e["action"] == "sweep-close" && e["outcome"] == "success" }
      refute_nil close_ok
      assert_equal "SUPERSEDED", close_ok["verdict"]
      assert_equal false, close_ok["branch_deleted"]
      assert_equal true, close_ok["card_updated"]
    end
  end

  def test_gate_4_restarts_proposal_when_head_verdict_or_timestamp_changes
    with_tmp_dir do |dir|
      project = project_entry(dir)
      guard = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: live_auto_close_cfg, now: NOW)

      mismatched_proposals = [
        [ { "head_sha" => "9" * 40, "base_ref" => "main", "verdict" => "SUPERSEDED", "proposed_at" => (NOW - 90_000).iso8601 }, "proposal_head_changed" ],
        [ { "head_sha" => HEAD_SHA, "base_ref" => "release-v2", "verdict" => "SUPERSEDED", "proposed_at" => (NOW - 90_000).iso8601 }, "proposal_base_changed" ],
        [ { "head_sha" => HEAD_SHA, "base_ref" => "main", "verdict" => "STALE_WAIT", "proposed_at" => (NOW - 90_000).iso8601 }, "proposal_verdict_changed" ],
        [ { "head_sha" => HEAD_SHA, "base_ref" => "main", "verdict" => "SUPERSEDED", "proposed_at" => (NOW + 3600).iso8601 }, "proposal_invalid" ],
        [ { "head_sha" => HEAD_SHA, "base_ref" => "main", "verdict" => "SUPERSEDED", "proposed_at" => "not-a-timestamp" }, "proposal_invalid" ]
      ]

      snap = live_snapshot
      mismatched_proposals.each do |bad_proposal, expected_reason|
        dec = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :close_pr, ->(**_k) { raise "must restart 24h wait" }) do
            guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: bad_proposal)
          end
        end
        assert dec.proposed?, "expected fresh proposal for #{expected_reason}"
        assert_equal NOW.iso8601, dec.proposal["proposed_at"]
      end

      reasons = read_events(project).select { |e| e["outcome"] == "close_blocked" }.map { |e| e["reason"] }
      assert_equal %w[proposal_head_changed proposal_base_changed proposal_verdict_changed proposal_invalid proposal_invalid], reasons
    end
  end

  def test_gate_5_human_activity_cooldown_and_intervening_activity_cancel_proposal
    with_tmp_dir do |dir|
      project = project_entry(dir)
      prior = { "head_sha" => HEAD_SHA, "base_ref" => "main", "verdict" => "SUPERSEDED", "proposed_at" => (NOW - 25 * 3600).iso8601 }

      # Human activity 10h ago (< 72h cooldown) cancels proposal
      guard = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: live_auto_close_cfg, now: NOW)
      recent_snap = live_snapshot(last_human_activity_at: NOW - 10 * 3600)
      dec_recent = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { recent_snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, dec_recent.status
      assert_equal "human_activity_cooldown", dec_recent.reason
      assert_nil dec_recent.proposal

      # Intervening human activity after proposed_at cancels proposal even with short cooldown
      short_cfg = live_auto_close_cfg("human_cooldown_hours" => 1, "proposal_wait_hours" => 24)
      guard_short = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: short_cfg, now: NOW)
      intervening_snap = live_snapshot(last_human_activity_at: NOW - 5 * 3600)
      dec_intervening = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { intervening_snap }) do
        guard_short.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, dec_intervening.status
      assert_equal "human_activity_since_proposal", dec_intervening.reason
      assert_nil dec_intervening.proposal

      # Truncated commits fail closed
      trunc_snap = live_snapshot(commits_truncated: true, last_human_activity_at: nil)
      dec_trunc = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { trunc_snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, dec_trunc.status
      assert_equal "commits_truncated", dec_trunc.reason
      assert_nil dec_trunc.proposal
    end
  end

  def test_gate_6_live_label_and_author_exemptions_cancel_proposal
    with_tmp_dir do |dir|
      project = project_entry(dir)
      config = live_auto_close_cfg("never_close_authors" => [ "CoreMaintainer" ])
      guard = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: config, now: NOW)
      prior = { "head_sha" => HEAD_SHA, "verdict" => "SUPERSEDED", "proposed_at" => (NOW - 30 * 3600).iso8601 }

      %w[keep-open KEEP-OPEN babysitter/keep-open wip do-not-merge].each do |label|
        snap_label = live_snapshot(labels: [ label ])
        dec = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap_label }) do
          guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
        end
        assert_equal :blocked, dec.status, "expected label #{label.inspect} to block close"
        assert_equal "label_exempt", dec.reason
        assert_nil dec.proposal
      end

      snap_author = live_snapshot(author: "coremaintainer")
      author_dec = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap_author }) do
        guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, author_dec.status
      assert_equal "author_exempt", author_dec.reason
      assert_nil author_dec.proposal
    end
  end

  def test_gate_7_hive_state_active_borrowed_and_unreadable_metadata_abort_close
    with_tmp_dir do |dir|
      project = project_entry(dir)
      guard = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: live_auto_close_cfg, now: NOW)
      prior = { "head_sha" => HEAD_SHA, "verdict" => "SUPERSEDED", "proposed_at" => (NOW - 30 * 3600).iso8601 }

      snap = live_snapshot
      # 1. Active pipeline task in 6-review blocks close
      active_folder = File.join(dir, ".hive-state", "stages", "6-review", "my-task")
      FileUtils.mkdir_p(active_folder)
      File.write(File.join(active_folder, "pr.md"), "---\npr_number: 42\n---\n")
      dec_active = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, dec_active.status
      assert_equal "active_pipeline_task", dec_active.reason
      assert_nil dec_active.proposal

      # 2. Borrowed PR (`source: ad-hoc`) blocks close even in 9-done
      FileUtils.rm_rf(active_folder)
      borrowed_folder = File.join(dir, ".hive-state", "stages", "9-done", "borrowed-task")
      FileUtils.mkdir_p(borrowed_folder)
      File.write(File.join(borrowed_folder, "pr.md"), "---\npr_number: 42\nsource: ad-hoc\n---\n")
      File.write(File.join(borrowed_folder, "closure.json"), JSON.generate("reason" => "already_delivered"))
      dec_borrowed = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, dec_borrowed.status
      assert_equal "borrowed_pr", dec_borrowed.reason

      # 3. Unreadable ownership metadata in non-terminal task blocks close even when PR doesn't match
      FileUtils.rm_rf(borrowed_folder)
      corrupt_folder = File.join(dir, ".hive-state", "stages", "4-execute", "corrupt-other")
      FileUtils.mkdir_p(corrupt_folder)
      File.write(File.join(corrupt_folder, "pr.md"), "---\n: [broken\n---\n")
      dec_corrupt = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, dec_corrupt.status
      assert_equal "ownership_unreadable", dec_corrupt.reason

      # 4. Clean archived 9-done task passes Gate 7 and validates hive_archive proof!
      FileUtils.rm_rf(corrupt_folder)
      done_folder = File.join(dir, ".hive-state", "stages", "9-done", "delivered-task")
      FileUtils.mkdir_p(done_folder)
      File.write(File.join(done_folder, "pr.md"), "---\npr_number: 42\n---\n")
      File.write(File.join(done_folder, "closure.json"), JSON.generate("reason" => "already_delivered"))
      archive_proof = { kind: "hive_archive", stage: "9-done", slug: "delivered-task", reason: "already_delivered" }
      dec_done = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result(proof: archive_proof))
      end
      assert dec_done.proposed?
    end
  end

  def test_live_snapshot_errors_closed_state_and_mid_tick_head_change_fail_closed
    with_tmp_dir do |dir|
      project = project_entry(dir)
      logger_events = []
      fake_logger = Struct.new(:events) do
        def event(*args, **kwargs)
          events << [ args, kwargs ]
        end
      end.new(logger_events)
      guard = Hive::Babysitter::SweepCloseGuard.new(
        project_entry: project, cfg: live_auto_close_cfg, now: NOW, logger: fake_logger
      )
      prior = { "head_sha" => HEAD_SHA, "verdict" => "SUPERSEDED", "proposed_at" => (NOW - 30 * 3600).iso8601 }

      # GhError fails closed and preserves proposal without closing
      gh_err_dec = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { raise Hive::GhError, "rate limit" }) do
        guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, gh_err_dec.status
      assert_equal "gh_error", gh_err_dec.reason
      assert_equal prior, gh_err_dec.proposal
      assert_equal 1, logger_events.size

      # Live PR already merged/closed aborts
      merged_snap = live_snapshot(state: "MERGED")
      merged_dec = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { merged_snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, merged_dec.status
      assert_equal "pr_not_open", merged_dec.reason
      assert_nil merged_dec.proposal

      # Live head moved mid-tick aborts
      moved_snap = live_snapshot(head_sha: "e" * 40)
      moved_dec = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { moved_snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, moved_dec.status
      assert_equal "head_sha_changed", moved_dec.reason
      assert_nil moved_dec.proposal

      # Live base_ref retargeted or blank aborts fail-closed
      retargeted_snap = live_snapshot(base_ref: "release-v2")
      retargeted_dec = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { retargeted_snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, retargeted_dec.status
      assert_equal "base_ref_changed", retargeted_dec.reason
      assert_nil retargeted_dec.proposal

      blank_base_snap = live_snapshot(base_ref: "")
      blank_base_dec = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { blank_base_snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result, existing_proposal: prior)
      end
      assert_equal :blocked, blank_base_dec.status
      assert_equal "base_ref_changed", blank_base_dec.reason
      assert_nil blank_base_dec.proposal
    end
  end

  def test_require_deterministic_proof_false_permits_policy_allowed_verdict_without_proof
    with_tmp_dir do |dir|
      project = project_entry(dir)
      cfg_no_proof = live_auto_close_cfg(
        "allowed_verdicts" => %w[SUPERSEDED STALE_WAIT],
        "require_deterministic_proof" => false
      )
      guard = Hive::Babysitter::SweepCloseGuard.new(project_entry: project, cfg: cfg_no_proof, now: NOW)
      snap = live_snapshot
      dec = with_replaced_singleton_method(Hive::Babysitter::GhOps, :pr_live_close_snapshot, ->(**_k) { snap }) do
        guard.evaluate(pr: sample_pr, result: sweep_result(verdict: "STALE_WAIT", proof: nil))
      end
      assert dec.proposed?
      assert_equal "STALE_WAIT", dec.proposal["verdict"]
    end
  end
end
