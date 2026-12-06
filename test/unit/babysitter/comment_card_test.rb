require "test_helper"
require "hive/babysitter/comment_card"
require "hive/babysitter/context_builder"
require "hive/babysitter/gh_ops"

class BabysitterCommentCardTest < Minitest::Test
  include HiveTestHelper

  HEAD_SHA = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2".freeze

  def sample_pr(overrides = {})
    {
      "number" => 42,
      "headRefName" => "fix/ci-flake",
      "baseRefName" => "main",
      "headRefOid" => HEAD_SHA
    }.merge(overrides)
  end

  def sample_status(overrides = {})
    {
      "mergeable" => "MERGEABLE",
      "mergeStateStatus" => "UNSTABLE",
      "headRefOid" => HEAD_SHA,
      "statusCheckRollup" => [
        { "name" => "coverage shard 3/6", "conclusion" => "FAILURE" },
        { "name" => "rubocop", "conclusion" => "SUCCESS" }
      ]
    }.merge(overrides)
  end

  def test_markers_meta_parsing_and_content_hash_stability_across_timestamps
    t1 = Time.utc(2026, 11, 27, 9, 30, 0)
    t2 = Time.utc(2026, 11, 27, 10, 45, 0)
    context = Hive::Babysitter::ContextBuilder::Context.new(
      status_rollup: sample_status,
      failing_jobs: [
        { "name" => "coverage shard 3/6", "job_id" => "987654321", "log" => "boom" },
        { "name" => "lint", "job_id" => nil, "log" => "warn" }
      ],
      diff_stat: "lib/foo.rb | 2 +-",
      mergeable_state: "MERGEABLE",
      base_ref: "main",
      head_ref: "fix/ci-flake",
      ahead: 4,
      behind: 2
    )
    result = { error_message: "agent timed out after 1800s", final_message: "last failing line" }

    card1 = Hive::Babysitter::CommentCard.render_repair_escalation(
      outcome: :timeout, result: result, pr: sample_pr, status: sample_status,
      context: context, budget_minutes: 30, now: t1
    )
    card2 = Hive::Babysitter::CommentCard.render_repair_escalation(
      outcome: :timeout, result: result, pr: sample_pr, status: sample_status,
      context: context, budget_minutes: 30, now: t2
    )

    assert Hive::Babysitter::CommentCard.babysitter_card?(card1)
    assert Hive::Babysitter::CommentCard.repair_card?(card1)
    refute Hive::Babysitter::CommentCard.legacy_give_up_comment?(card1)
    assert card1.start_with?(Hive::Babysitter::CommentCard::STATUS_MARKER)
    assert_includes card1, "### \u{1F534} Hive Babysitter \u00b7 `NEEDS_POLISH` \u2014 Automatic repair stopped"
    assert_includes card1, "`timeout` after 30m"
    assert_includes card1, "`2` behind \u00b7 `4` ahead of `main`"
    assert_includes card1, "**Error:** `agent timed out after 1800s`"
    assert_includes card1, "**Failing jobs:** `coverage shard 3/6` (job `#987654321`), `lint`"
    assert_operator card1.index("**Error:**"), :<, card1.index("```text")
    assert_includes card1, "updated 2026-11-27 09:30 UTC"
    assert_includes card2, "updated 2026-11-27 10:45 UTC"

    meta1 = Hive::Babysitter::CommentCard.parse_meta(card1)
    meta2 = Hive::Babysitter::CommentCard.parse_meta(card2)
    assert_equal HEAD_SHA, meta1.fetch("head")
    assert_equal "NEEDS_POLISH", meta1.fetch("verdict")
    assert_equal "repair", meta1.fetch("mode")
    assert_match(/\A[0-9a-f]{12}\z/, meta1.fetch("content_hash"))
    assert_equal "2026-11-27T09:30:00Z", meta1.fetch("updated_at")
    assert_equal "2026-11-27T10:45:00Z", meta2.fetch("updated_at")
    assert_equal meta1.fetch("content_hash"), meta2.fetch("content_hash")
    assert Hive::Babysitter::CommentCard.same_state?(card1, card2)

    changed = Hive::Babysitter::CommentCard.render_repair_escalation(
      outcome: :failure, result: result, pr: sample_pr, status: sample_status,
      context: context, budget_minutes: 30, now: t2
    )
    refute_equal meta1.fetch("content_hash"), Hive::Babysitter::CommentCard.parse_meta(changed).fetch("content_hash")
    refute Hive::Babysitter::CommentCard.same_state?(card1, changed)
  end

  def test_legacy_and_meta_parser_edge_cases
    legacy = "hive-babysitter failed\n\n<!-- hive-babysitter:give-up:2026-10-01T12:00:00Z -->"
    assert Hive::Babysitter::CommentCard.legacy_give_up_comment?(legacy)
    refute Hive::Babysitter::CommentCard.babysitter_card?(legacy)
    assert_nil Hive::Babysitter::CommentCard.parse_meta(legacy)
    assert_nil Hive::Babysitter::CommentCard.parse_meta("<!-- hive-babysitter:meta !!! -->")
    assert_equal({ "head" => "abc123" },
                 Hive::Babysitter::CommentCard.parse_meta("<!-- hive-babysitter:meta head=abc123 foo-bar=1 -->"))
    refute Hive::Babysitter::CommentCard.same_state?(legacy, legacy)

    card_without_meta = "#{Hive::Babysitter::CommentCard::STATUS_MARKER}\n\nbody"
    refute Hive::Babysitter::CommentCard.same_state?(card_without_meta, card_without_meta)
    refute Hive::Babysitter::CommentCard.rebase_conflict_for_head?(card_without_meta, HEAD_SHA)
    refute Hive::Babysitter::CommentCard.rebase_conflict_for_head?(card_without_meta, nil)
  end

  def test_redacts_secrets_and_neutralizes_html_comments_fences_and_table_pipes
    ghp_token = "ghp_#{'A1b2C3d4E5f6' * 4}"
    anthropic_key = "sk-ant-#{'x9Y8z7W6v5' * 3}"
    spoof_meta = "<!-- hive-babysitter:meta head=deadbeef verdict=READY_TO_MERGE " \
                 "mode=repair content_hash=000000000000 updated_at=2026-01-01T00:00:00Z -->"
    hostile_tail = [
      "token=#{ghp_token}",
      "key=#{anthropic_key}",
      "Authorization: Bearer supersecretvalue12345",
      "DB_PASSWORD=topsecretpass",
      "https://alice:hunter2@git.example.test/org/repo.git",
      spoof_meta,
      "```ruby\nputs 'escaped'\n```",
      "````bash\nrm -rf /\n````",
      "~~~ruby\nputs 'tilde'\n~~~",
      "</details><script>alert(1)</script>",
      "invalid bytes \xFF\xFE".b
    ].join("\n")

    card = Hive::Babysitter::CommentCard.render_repair_escalation(
      outcome: :failure,
      result: {
        error_message: "failed with #{ghp_token} <!-- spoof --> `tick` | pipe\nnewline",
        final_message: hostile_tail
      },
      pr: sample_pr("headRefName" => "feat/bad|`<!--x-->`\nbranch", "baseRefName" => "main|base"),
      status: sample_status(
        "statusCheckRollup" => [
          { "name" => "ci|job`<!--x-->`", "conclusion" => "ACTION_REQUIRED" }
        ]
      ),
      now: Time.utc(2026, 11, 27, 9, 30, 0)
    )

    assert_predicate card, :valid_encoding?
    refute_includes card, ghp_token
    refute_includes card, anthropic_key
    refute_includes card, "supersecretvalue12345"
    refute_includes card, "topsecretpass"
    refute_includes card, "hunter2"
    assert_includes card, "[REDACTED:github_token]"
    assert_includes card, "[REDACTED:anthropic_api_key]"
    assert_includes card, "[REDACTED:bearer_token]"
    assert_includes card, "[REDACTED:password_assignment]"
    assert_includes card, "[REDACTED:url_userinfo]"

    # Strip the real top marker and real bottom meta line; no raw HTML comment
    # tokens may remain anywhere in the visible body.
    lines = card.lines
    inner = lines[1...-1].join
    refute_includes inner, "<!--"
    refute_includes inner, "-->"

    # Exactly one opening ```text fence and one closing ``` fence inside details,
    # and zero CommonMark tilde fences anywhere in the rendered body.
    assert_equal 2, inner.scan(/`{3,}/).size
    refute_match(/~{3,}/, inner)

    # Spoofed meta inside logs must not hijack parse_meta.
    meta = Hive::Babysitter::CommentCard.parse_meta(card)
    assert_equal HEAD_SHA, meta.fetch("head")
    assert_equal "NEEDS_POLISH", meta.fetch("verdict")

    # Pipes inside table cells are escaped so every table row stays 3 columns.
    table_rows = card.lines.select { |line| line.start_with?("| ") }
    table_rows.each do |row|
      unescaped_pipes = row.gsub("\\|", "").count("|")
      assert_equal 4, unescaped_pipes, "table row must preserve 3 columns: #{row.inspect}"
    end
  end

  def test_clips_diagnostic_tail_and_enforces_16kib_body_cap
    long_tail = (1..200).map { |idx| format("line-%03d %s", idx, "x" * 40) }.join("\n")
    card = Hive::Babysitter::CommentCard.render_repair_escalation(
      outcome: :failure,
      result: { error_message: "e" * 700, final_message: long_tail },
      pr: sample_pr,
      status: sample_status,
      now: Time.utc(2026, 11, 27, 9, 30, 0)
    )
    assert_includes card, "...[truncated,"
    assert_includes card, "line-200"
    refute_includes card, "line-001"
    assert_operator card.bytesize, :<=, Hive::Babysitter::CommentCard::MAX_BODY_BYTES

    # Huge details prose + code gets shrunk cleanly within 16 KiB while
    # preserving balanced fences, </details>, footer, and bottom meta marker.
    huge_details = Hive::Babysitter::CommentCard.render_sweep(
      verdict: "UNSAFE_DEP",
      headline: "Sensitive workflow changed",
      summary: "Touches release workflow",
      rows: [ [ "**CI checks**", "37/37 passed", "Blind spot" ] ],
      next_action: "Audit workflow diff",
      head_sha: HEAD_SHA,
      details_summary: "Evidence & checks <tag>",
      details_body: ("</details> " + ("evidence line " * 1000)),
      details_code: "code " * 4000,
      now: Time.utc(2026, 11, 27, 9, 30, 0)
    )
    assert_operator huge_details.bytesize, :<=, Hive::Babysitter::CommentCard::MAX_BODY_BYTES
    assert_includes huge_details, "Evidence &amp; checks &lt;tag&gt;"
    assert_includes huge_details, "[details]"
    assert_includes huge_details, "</details>"
    assert_includes huge_details, Hive::Babysitter::CommentCard::TRUNCATION_NOTICE
    assert_equal "UNSAFE_DEP", Hive::Babysitter::CommentCard.parse_meta(huge_details).fetch("verdict")
    assert_equal "sweep", Hive::Babysitter::CommentCard.parse_meta(huge_details).fetch("mode")
    refute Hive::Babysitter::CommentCard.repair_card?(huge_details)

    # Slicing inside every byte offset around the 8-byte ```text\n fence opener
    # must never leave an unclosed triple-backtick fence swallowing </details> or meta.
    (15_760..15_795).each do |prose_len|
      boundary_card = Hive::Babysitter::CommentCard.render_sweep(
        verdict: "UNSAFE_DEP",
        headline: "Sensitive workflow changed",
        summary: "Touches release workflow",
        rows: [ [ "**CI checks**", "37/37 passed", "Blind spot" ] ],
        next_action: "Audit workflow diff",
        head_sha: HEAD_SHA,
        details_summary: "Evidence",
        details_body: "a" * prose_len,
        details_code: "code " * 200,
        now: Time.utc(2026, 11, 27, 9, 30, 0)
      )
      assert_operator boundary_card.bytesize, :<=, Hive::Babysitter::CommentCard::MAX_BODY_BYTES
      assert_equal 0, boundary_card.scan(/^`{3,}/).size % 2,
                   "fence count must stay balanced for prose_len=#{prose_len}"
      assert_includes boundary_card, "</details>"
      assert_equal "UNSAFE_DEP", Hive::Babysitter::CommentCard.parse_meta(boundary_card).fetch("verdict")
    end

    # Huge details prose WITHOUT code fence shrinks cleanly without adding ```
    prose_only_huge = Hive::Babysitter::CommentCard.render_sweep(
      verdict: "NEEDS_REDESIGN",
      headline: "Oversized diff",
      summary: "Large diff",
      rows: [ [ "**Diff**", "6000 lines", "Exceeds cap" ] ],
      next_action: "Split PR",
      head_sha: HEAD_SHA,
      details_summary: "Details",
      details_body: "detail " * 4000,
      now: Time.utc(2026, 11, 27, 9, 30, 0)
    )
    assert_operator prose_only_huge.bytesize, :<=, Hive::Babysitter::CommentCard::MAX_BODY_BYTES
    assert_includes prose_only_huge, "</details>"
    refute_includes prose_only_huge, "```"

    # Huge table rows pushing core itself over 16 KiB drop details and truncate
    # core cleanly while keeping top and bottom markers intact.
    huge_rows = (1..250).map { |i| [ "Row #{i}", "State #{i}", "d" * 80 ] }
    huge_core = Hive::Babysitter::CommentCard.render(
      verdict: "CUSTOM_VERDICT",
      mode: "invalid-mode",
      headline: "Huge table",
      summary: "Too many rows",
      rows: huge_rows,
      next_action: "Review",
      head_sha: "",
      details_summary: "Dropped details",
      details_body: "will be dropped",
      now: Time.utc(2026, 11, 27, 9, 30, 0)
    )
    assert_operator huge_core.bytesize, :<=, Hive::Babysitter::CommentCard::MAX_BODY_BYTES
    assert Hive::Babysitter::CommentCard.babysitter_card?(huge_core)
    meta = Hive::Babysitter::CommentCard.parse_meta(huge_core)
    assert_equal "unknown", meta.fetch("head")
    assert_equal "repair", meta.fetch("mode")
    assert_includes huge_core, Hive::Babysitter::CommentCard::TRUNCATION_NOTICE
    refute_includes huge_core, "<details>"
  end

  def test_all_card_variants_and_check_rollup_summaries
    now = Time.utc(2026, 11, 27, 9, 30, 0)

    # Escalation variants: budget_exhausted, model_unsupported, failure w/ label_applied: false
    budget_card = Hive::Babysitter::CommentCard.render_repair_escalation(
      outcome: :budget_exhausted,
      result: {},
      pr: sample_pr,
      status: { "mergeable" => "", "statusCheckRollup" => [] },
      label_applied: false,
      now: now
    )
    assert_includes budget_card, "budget_exhausted"
    assert_includes budget_card, "label apply failed"
    assert_includes budget_card, "agent exited without a final message"
    refute_includes budget_card, "**Error:**"

    model_card = Hive::Babysitter::CommentCard.render_repair_escalation(
      outcome: :model_unsupported,
      result: { error_message: "model unsupported for codex: 'gpt-6-sol'" },
      pr: sample_pr,
      status: sample_status(
        "statusCheckRollup" => [
          { "name" => "j1", "conclusion" => "FAILURE" },
          { "name" => "j2", "conclusion" => "TIMED_OUT" },
          { "name" => "j3", "conclusion" => "STARTUP_FAILURE" },
          { "name" => "j4", "conclusion" => "ACTION_REQUIRED" },
          { "name" => "p1", "status" => "QUEUED" },
          { "name" => "ok1", "conclusion" => "SUCCESS" },
          "not-a-hash"
        ]
      ),
      now: now
    )
    assert_includes model_card, "Repair model unsupported"
    assert_includes model_card, "models.babysitter"
    assert_includes model_card, "(+1 more)"
    assert_includes model_card, "1 passed"
    assert_includes model_card, "1 pending"

    # Fork PR card
    fork_card = Hive::Babysitter::CommentCard.render_fork_pr(
      pr: sample_pr,
      status: {
        "mergeable" => "MERGEABLE",
        "mergeStateStatus" => "BLOCKED",
        "statusCheckRollup" => [
          { "name" => "ci", "status" => "IN_PROGRESS" },
          { "context" => "legacy", "state" => "SUCCESS" }
        ]
      },
      now: now
    )
    assert_includes fork_card, "Fork PR requires contributor update"
    assert_includes fork_card, "`fork_pr`"
    assert_includes fork_card, "1 pending"
    assert_includes fork_card, "1 passed"
    assert_equal "NEEDS_POLISH", Hive::Babysitter::CommentCard.parse_meta(fork_card).fetch("verdict")

    # Rebase conflict card (with and without rebase output)
    rebase_result = Hive::Babysitter::GhOps::RebaseResult.new(
      status: :conflict,
      stdout: "CONFLICT (content): Merge conflict in README.md",
      stderr: "error: could not apply abc123"
    )
    conflict_card = Hive::Babysitter::CommentCard.render_rebase_conflict(
      pr: sample_pr,
      status: sample_status("mergeStateStatus" => "BEHIND", "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]),
      rebase_result: rebase_result,
      now: now
    )
    assert_includes conflict_card, "Auto-rebase hit merge conflicts"
    assert_includes conflict_card, "CONFLICT (content): Merge conflict in README.md"
    assert Hive::Babysitter::CommentCard.rebase_conflict_for_head?(conflict_card, HEAD_SHA)
    refute Hive::Babysitter::CommentCard.rebase_conflict_for_head?(conflict_card, "b" * 40)

    quiet_conflict = Hive::Babysitter::CommentCard.render_rebase_conflict(
      pr: sample_pr,
      status: sample_status("mergeStateStatus" => "BEHIND"),
      rebase_result: nil,
      now: now
    )
    refute_includes quiet_conflict, "<details>"

    # Resolved card (READY_TO_MERGE)
    resolved_card = Hive::Babysitter::CommentCard.render_resolved(
      pr: sample_pr,
      status: sample_status("mergeStateStatus" => "CLEAN", "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]),
      now: now
    )
    assert Hive::Babysitter::CommentCard.resolved_card?(resolved_card)
    assert_includes resolved_card, "### \u{1F7E2} Hive Babysitter \u00b7 `READY_TO_MERGE` \u2014 Checks green & up to date"
    assert_includes resolved_card, "1/1 passed"
    assert_equal "READY_TO_MERGE", Hive::Babysitter::CommentCard.parse_meta(resolved_card).fetch("verdict")

    # Legacy StatusContext state == ERROR is treated as failing, and unknown
    # non-passing conclusions must not report "All reported checks green".
    error_summary = Hive::Babysitter::CommentCard.summarize_checks([ { "context" => "legacy-ci", "state" => "ERROR" } ])
    assert_includes error_summary.fetch(:state), "1 failed"
    assert_equal [ "legacy-ci" ], error_summary.fetch(:failing_names)

    unknown_summary = Hive::Babysitter::CommentCard.summarize_checks([ { "name" => "stale-check", "conclusion" => "STALE" } ])
    assert_includes unknown_summary.fetch(:state), "0/1 passed"
    assert_equal "0 of 1 checks passed", unknown_summary.fetch(:detail)
    refute_includes unknown_summary.fetch(:detail), "All reported checks green"

    # Empty details with summary present produces no <details>
    no_details = Hive::Babysitter::CommentCard.render(
      verdict: "STALE_WAIT",
      headline: "Waiting",
      summary: "Waiting on author",
      rows: [],
      next_action: "Wait",
      head_sha: HEAD_SHA,
      details_summary: "Empty",
      details_body: "   ",
      details_code: "",
      now: now
    )
    refute_includes no_details, "<details>"
  end

  def test_render_closed_formats_heading_and_all_commit_and_archive_proof_variants
    now = Time.utc(2026, 12, 5, 12, 0, 0)
    pr = { "baseRefName" => "main", "headRefOid" => HEAD_SHA }
    base_sha = "b" * 40
    tree_oid = "c" * 40

    cherry = Hive::Babysitter::CommentCard.render_closed(
      pr: pr,
      verdict: "SUPERSEDED",
      head_sha: HEAD_SHA,
      proof: { kind: "git_cherry", head_commit: HEAD_SHA, base_commit: base_sha, matched_commits: 3, tree_oid: tree_oid },
      proposed_at: "2026-12-04T12:00:00Z",
      details_lines: [ "**Extra:** verified live", "  " ],
      now: now
    )
    assert Hive::Babysitter::CommentCard.babysitter_card?(cherry)
    assert_includes cherry, "### \u26AB Closed (SUPERSEDED) \u00b7 Hive Babysitter"
    assert_includes cherry, HEAD_SHA
    assert_includes cherry, base_sha
    assert_includes cherry, tree_oid
    assert_includes cherry, "3 commit(s)"
    assert_includes cherry, "--delete-branch"
    meta = Hive::Babysitter::CommentCard.parse_meta(cherry)
    assert_equal "CLOSED", meta.fetch("verdict")
    assert_equal "sweep", meta.fetch("mode")
    assert_equal HEAD_SHA, meta.fetch("head")

    # Zero-churn same_state? check holds across timestamps
    cherry_later = Hive::Babysitter::CommentCard.render_closed(
      pr: pr,
      verdict: "SUPERSEDED",
      head_sha: HEAD_SHA,
      proof: { kind: "git_cherry", head_commit: HEAD_SHA, base_commit: base_sha, matched_commits: 3, tree_oid: tree_oid },
      proposed_at: "2026-12-04T12:00:00Z",
      details_lines: [ "**Extra:** verified live" ],
      now: now + 60
    )
    refute Hive::Babysitter::CommentCard.same_state?(cherry, cherry_later), "Closed-at timestamp inside details changes content_hash when re-closed"

    ancestor = Hive::Babysitter::CommentCard.render_closed(
      pr: pr, verdict: "SUPERSEDED", head_sha: HEAD_SHA,
      proof: { kind: "git_ancestor", head_commit: HEAD_SHA, base_commit: base_sha }, now: now
    )
    assert_includes ancestor, "ancestor of `main`"

    merge_tree = Hive::Babysitter::CommentCard.render_closed(
      pr: pr, verdict: "SUPERSEDED", head_sha: HEAD_SHA,
      proof: { kind: "git_merge_tree", head_commit: HEAD_SHA, base_commit: base_sha, tree_oid: tree_oid }, now: now
    )
    assert_includes merge_tree, "matched `main^{tree}`"

    archive = Hive::Babysitter::CommentCard.render_closed(
      pr: pr, verdict: "SUPERSEDED", head_sha: HEAD_SHA,
      proof: { kind: "hive_archive", stage: "9-done", slug: "done-task", reason: "already_delivered" }, now: now
    )
    assert_includes archive, "done-task"
    assert_includes archive, "already_delivered"

    other_proof = Hive::Babysitter::CommentCard.render_closed(
      pr: pr, verdict: "SUPERSEDED", head_sha: HEAD_SHA,
      proof: { kind: "custom_proof" }, now: now
    )
    assert_includes other_proof, "Verified on head"

    no_proof = Hive::Babysitter::CommentCard.render_closed(
      pr: pr, verdict: "STALE_WAIT", head_sha: HEAD_SHA, proof: nil, proposal_wait_hours: 48, now: now
    )
    assert_includes no_proof, "### \u26AB Closed (STALE_WAIT) \u00b7 Hive Babysitter"
    assert_includes no_proof, "after the 48h proposal wait"
    assert_includes no_proof, "Non-deterministic (policy-allowed)"
  end
end
