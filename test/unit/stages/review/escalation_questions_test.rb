require "test_helper"
require "hive/reviewers"
require "hive/stages/review"

class ReviewEscalationQuestionsTest < Minitest::Test
  include HiveTestHelper

  def make_ctx(worktree, task_folder, pass: 1)
    Hive::Reviewers::Context.new(
      worktree_path: worktree,
      task_folder: task_folder,
      default_branch: "main",
      pass: pass
    )
  end

  def test_unrun_high_requires_a_bound_answer_even_on_a_mixed_pass
    [ :correct, :selected, :rewritten, :dropped ].each do |classification|
      with_tmp_dir do |dir|
        ctx = make_ctx(dir, dir)
        reviews = File.join(dir, "reviews")
        Dir.mkdir(reviews)
        name = "codex-ce-code-review-01.md"
        findings = File.join(reviews, name)
        original = "Lost update [unrun]: two writers may overwrite an answer"
        medium = "Report a missing answer: observed exit 1"
        File.write(findings, "## High\n- [ ] #{original}\n## Medium\n- [ ] #{medium}\n")
        type = Hive::Stages::Review::UnrunHigh
        guard = type.capture(ctx, head: "a" * 40)
        high = case classification
        when :correct then "- [ ] #{original}"
        when :selected then "- [x] AUTO-FIX: #{original}"
        when :rewritten then "- [x] AUTO-FIX: Serialize all writes"
        end
        File.write(findings, "## High\n#{high}\n## Medium\n- [x] AUTO-FIX: #{medium}\n")
        path = Hive::ReviewEscalations.path(dir, 1)
        if classification == :correct
          File.write(path, "### Q1. Can you reproduce this?\nSource: #{name}\nFinding: #{original}\n### A1.\n")
        end
        guard.reconcile!
        questions = Hive::ReviewEscalations.questions(path)
        assert_equal 1, questions.size, classification
        assert_includes questions.first[:body], original
        assert_equal 1, guard.pending_count
        assert_equal [ "AUTO-FIX: #{medium}" ], File.readlines(findings).filter_map { |l| l[/^- \[x\] (.+)/, 1] }
        File.open(path, "a") { |file| file.puts("Preserve the existing locking strategy.") }
        resumed = type.load(ctx)
        resumed.resume!
        assert_equal 0, resumed.pending_count
        File.write(path, File.read(path).sub(original, "An unrelated request"))
        assert_equal 1, resumed.pending_count
      end
    end
  end

  def test_unrun_high_merges_unbound_capture_reconciles_on_resume_and_matches_title_region
    with_tmp_dir do |dir|
      ctx = make_ctx(dir, dir)
      reviews = File.join(dir, "reviews")
      Dir.mkdir(reviews)
      name = "codex-ce-code-review-01.md"
      findings = File.join(reviews, name)
      first = "Lost update: [unrun] two writers may overwrite an answer"
      second = "Missing check: [unrun] verifier skipped edge path"
      File.write(findings, "## High\n- [ ] #{first}\n")
      type = Hive::Stages::Review::UnrunHigh
      type.capture(ctx, head: "a" * 40)

      # Second capture at same head before bindings keeps prior unsettled requirement.
      File.write(findings, "## High\n- [ ] #{second}\n")
      merged = type.capture(ctx, head: "a" * 40)
      assert_equal 2, merged.required.size

      # Escalation referencing only title region matches uniquely; resume! reconciles when bindings absent.
      path = Hive::ReviewEscalations.path(dir, 1)
      File.write(path, "### Q1. How to handle?\nSource: #{name}\nFinding: Lost update\n### A1.\n")
      merged.resume!
      questions = Hive::ReviewEscalations.questions(path)
      assert_equal 2, questions.size
      assert_includes questions.first[:body], first
      assert_equal 2, merged.pending_count

      # Re-capturing at a new head with no unrun High findings clears the stale registry file.
      File.write(findings, "## Medium\n- [ ] Minor formatting note\n")
      assert_nil type.capture(ctx, head: "b" * 40)
      refute_path_exists type.path(ctx)
    end
  end

  def test_count_escalations_counts_unanswered_q_and_a_items
    with_tmp_dir do |dir|
      task_folder = File.join(dir, ".hive-state", "stages", "5-review", "demo")
      reviews_dir = File.join(task_folder, "reviews")
      FileUtils.mkdir_p(reviews_dir)
      File.write(File.join(reviews_dir, "escalations-01.md"), <<~MD)
        # Escalations for pass 01

        ## Round 1

        ### Q1. Which scheduler should be used?
        Source: codex-ce-code-review-01.md
        ### A1.
        Use systemd-user on Linux and launchd on macOS.

        ### Q2. Should the public API be renamed?
        Source: claude-ce-code-review-01.md
        ### A2.
      MD

      ctx = make_ctx(dir, task_folder)
      assert_equal 1, Hive::Stages::Review.count_escalations(ctx)
    end
  end

  def test_collect_accepted_findings_includes_auto_fix_and_answered_escalations_only
    with_tmp_dir do |dir|
      task_folder = File.join(dir, ".hive-state", "stages", "5-review", "demo")
      reviews_dir = File.join(task_folder, "reviews")
      FileUtils.mkdir_p(reviews_dir)
      File.write(File.join(reviews_dir, "codex-ce-code-review-01.md"), <<~MD)
        ## Findings
        - [x] AUTO-FIX: rename the confusing helper <!-- triage: obvious clarity -->
        - [x] RESOLVED/NO-FIX: missing browser test <!-- triage: plan defers browser coverage -->
        - [x] legacy accepted finding without a label
      MD
      File.write(File.join(reviews_dir, "escalations-01.md"), <<~MD)
        # Escalations for pass 01

        ## Round 1

        ### Q1. Which config key should the fix use?
        Source: claude-ce-code-review-01.md
        ### A1.
        Use execute.agent; develop is only the CLI verb.

        ### Q2. Should we add a new abstraction?
        Source: codex-ce-code-review-01.md
        ### A2.
        No, keep the fix local to the current helper.

        ### Q3. Should this remain manual?
        Source: codex-ce-code-review-01.md
        ### A3.
      MD

      ctx = make_ctx(dir, task_folder)
      payload = Hive::Stages::Review.collect_accepted_findings_with_count(ctx)
      accepted = payload.text

      assert_equal 4, payload.count
      assert_equal accepted, Hive::Stages::Review.collect_accepted_findings(ctx)
      assert_includes accepted, "AUTO-FIX: rename the confusing helper"
      assert_includes accepted, "legacy accepted finding without a label"
      assert_includes accepted, "USER-ANSWERED ESCALATION Q1"
      assert_includes accepted, "Use execute.agent"
      assert_includes accepted, "USER-ANSWERED ESCALATION Q2"
      assert_includes accepted, "Should we add a new abstraction?"
      assert_includes accepted, "keep the fix local"
      refute_includes accepted, "RESOLVED/NO-FIX"
      refute_includes accepted, "Should this remain manual?"
    end
  end

  def test_answered_escalation_body_checkboxes_do_not_inflate_finding_count
    with_tmp_dir do |dir|
      task_folder = File.join(dir, ".hive-state", "stages", "5-review", "demo")
      reviews_dir = File.join(task_folder, "reviews")
      FileUtils.mkdir_p(reviews_dir)
      File.write(File.join(reviews_dir, "escalations-01.md"), <<~MD)
        # Escalations for pass 01

        ## Round 1

        ### Q1. Which steps should the user-approved fix follow?
        Source: codex-ce-code-review-01.md
        Body text that includes a checked markdown item:
        - [x] this is context, not a separate accepted finding
        ### A1.
        Apply the user answer, but preserve this checklist as prose:
        - [x] answer body checkbox is context too
      MD

      ctx = make_ctx(dir, task_folder)
      payload = Hive::Stages::Review.collect_accepted_findings_with_count(ctx)
      accepted = payload.text

      assert_equal 1, payload.count
      assert_includes accepted, "USER-ANSWERED ESCALATION Q1"
      assert_includes accepted, "[escalations-01.md] >>> - [x] this is context"
      assert_includes accepted, "[escalations-01.md] >>> - [x] answer body checkbox"
      refute_match(/^\[escalations-01\.md\] - \[x\]/, accepted)
    end
  end

  def test_collect_accepted_findings_preserves_legacy_checked_escalations
    with_tmp_dir do |dir|
      task_folder = File.join(dir, ".hive-state", "stages", "5-review", "demo")
      reviews_dir = File.join(task_folder, "reviews")
      FileUtils.mkdir_p(reviews_dir)
      File.write(File.join(reviews_dir, "codex-ce-code-review-01.md"), <<~MD)
        ## Findings
        - [ ] reviewer finding mirrored into legacy escalations
      MD
      File.write(File.join(reviews_dir, "escalations-01.md"), <<~MD)
        # Escalations for pass 01

        ## codex-ce-code-review-01.md

        - [x] apply the requested legacy escalation fix
        - [ ] still needs a user decision
      MD

      ctx = make_ctx(dir, task_folder)
      payload = Hive::Stages::Review.collect_accepted_findings_with_count(ctx)
      accepted = payload.text

      assert_equal 1, payload.count
      assert_includes accepted, "Accepted legacy escalations from escalations-01.md"
      assert_includes accepted, "apply the requested legacy escalation fix"
      legacy = Hive::Stages::Review.collect_legacy_checked_escalations_with_count(
        Hive::Stages::Review::Triage.escalations_path(ctx)
      )
      assert_equal accepted, legacy.text
      assert_equal 1, Hive::Stages::Review.count_escalations(ctx)
    end
  end

  def with_readlines_failure(target)
    original_readlines = File.method(:readlines)
    File.define_singleton_method(:readlines) do |path, *args, **kwargs, &block|
      if path == target
        raise Errno::EIO, path
      end

      original_readlines.call(path, *args, **kwargs, &block)
    end
    yield
  ensure
    File.define_singleton_method(:readlines, original_readlines) if original_readlines
  end

  def test_collect_legacy_checked_escalations_returns_empty_on_read_failure
    with_tmp_dir do |dir|
      path = File.join(dir, "escalations-01.md")
      File.write(path, "- [x] accepted legacy finding\n")

      with_readlines_failure(path) do
        legacy = Hive::Stages::Review.collect_legacy_checked_escalations_with_count(path)

        assert_equal "", legacy.text
        assert_equal 0, legacy.count
      end
    end
  end

  def test_parse_escalation_questions_returns_empty_on_read_failure
    with_tmp_dir do |dir|
      path = File.join(dir, "escalations-01.md")
      File.write(path, "### Q1. Pick one\n### A1.\n")

      with_readlines_failure(path) do
        assert_equal [], Hive::Stages::Review.parse_escalation_questions(path)
      end
    end
  end
end
