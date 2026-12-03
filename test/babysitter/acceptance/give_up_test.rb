require_relative "support"
require "hive/babysitter/gh_ops"

class BabysitterAcceptanceGiveUpTest < Minitest::Test
  include HiveTestHelper
  include BabysitterAcceptanceSupport

  def test_failed_agent_labels_comments_and_records_give_up
    with_tmp_dir do |dir|
      project = babysitter_project(dir)
      worktree_path = File.join(dir, "worktree")
      FileUtils.mkdir_p(worktree_path)
      pr = babysitter_pr
      labels = []
      comments = []

      with_non_green_babysitter_context(project, worktree_path, pr) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_args, **_kwargs) { { status: :error, final_message: "still red" } }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, lambda { |_worktree, pr_number, label, **_kwargs|
            labels << [ pr_number, label ]
            Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
          }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |pr_number:, body:, **_kwargs|
              comments << [ pr_number, body ]
              Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :created, comment_id: 1, stdout: "", stderr: "")
            }) do
              outcome = Hive::Babysitter::PrFixer.run(
                pr,
                project,
                babysitter_cfg,
                dry_run: false,
                logger: acceptance_logger,
                inflight: Set.new
              )
              assert_equal :failure, outcome
            end
          end
        end
      end

      assert_equal [ [ 42, "babysitter/needs-human" ] ], labels
      assert_equal 1, comments.size
      assert Hive::Babysitter::CommentCard.babysitter_card?(comments.first.last)
      assert_includes comments.first.last, "still red"
      assert_equal "NEEDS_POLISH", Hive::Babysitter::CommentCard.parse_meta(comments.first.last).fetch("verdict")
      assert babysitter_events(project).any? { |event|
        event["action"] == "give-up" && event["outcome"] == "failure" && event["pr"] == 42
      }
    end
  end

  def test_provider_quota_and_transient_errors_never_comment_or_label_pr
    [
      [ { status: :error, error_message: "exit_code=1", final_message: "429 Too Many Requests: usage cap reached" }, :limits_reached ],
      [ { status: :error, error_reason: "provider_error",
          provider_error: { kind: :provider_error, provider: :claude, status_code: 529, message: "Overloaded" },
          error_message: "API Error: 529 Overloaded" }, :provider_error ]
    ].each do |spawn_result, expected_outcome|
      with_tmp_dir do |dir|
        project = babysitter_project(dir)
        worktree_path = File.join(dir, "worktree")
        FileUtils.mkdir_p(worktree_path)
        pr = babysitter_pr
        gh_calls = []

        with_non_green_babysitter_context(project, worktree_path, pr) do
          with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_args, **_kwargs) { spawn_result }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, ->(*args, **_kwargs) { gh_calls << [ :label, args ] }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**kwargs) { gh_calls << [ :comment, kwargs ] }) do
                outcome = Hive::Babysitter::PrFixer.run(
                  pr,
                  project,
                  babysitter_cfg,
                  dry_run: false,
                  logger: acceptance_logger,
                  inflight: Set.new
                )
                assert_equal expected_outcome, outcome
              end
            end
          end
        end

        assert_empty gh_calls, "provider operational failure #{expected_outcome} must not touch PR labels or comments"
        events = babysitter_events(project)
        assert events.any? { |event| event["action"] == "agent-fix" && event["outcome"] == expected_outcome.to_s && event["pr"] == 42 }
        refute events.any? { |event| %w[give-up pr-comment label-apply].include?(event["action"]) }
      end
    end
  end

  def test_recovered_pr_edits_existing_card_to_ready_and_removes_needs_human_label
    with_tmp_dir do |dir|
      project = babysitter_project(dir)
      head_sha = "e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6"
      pr = babysitter_pr("headRefOid" => head_sha, "labels" => [ { "name" => "babysitter/needs-human" } ])
      green_status = {
        "mergeable" => "MERGEABLE",
        "mergeStateStatus" => "CLEAN",
        "headRefOid" => head_sha,
        "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]
      }
      prior_card = Hive::Babysitter::CommentCard.render_repair_escalation(
        outcome: :failure, result: { final_message: "still red" }, pr: pr, status: green_status
      )
      removed_labels = []
      upserted = []

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { green_status }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) {
          { id: 101, login: "hive-bot", body: prior_card, legacy: false }
        }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :remove_label, lambda { |label:, **_k|
            removed_labels << label
            Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
          }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |body:, existing_comment:, **_k|
              upserted << [ existing_comment.fetch(:id), body ]
              Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :updated, comment_id: 101, stdout: "", stderr: "")
            }) do
              outcome = Hive::Babysitter::PrFixer.run(
                pr, project, babysitter_cfg, dry_run: false, logger: acceptance_logger, inflight: Set.new
              )
              assert_equal :already_green, outcome
            end
          end
        end
      end

      assert_equal [ "babysitter/needs-human" ], removed_labels
      assert_equal 1, upserted.size
      assert_equal 101, upserted.first.first
      assert Hive::Babysitter::CommentCard.resolved_card?(upserted.first.last)
      events = babysitter_events(project)
      assert events.any? { |event| event["action"] == "label-remove" && event["outcome"] == "success" && event["pr"] == 42 }
      assert events.any? { |event| event["action"] == "pr-comment" && event["outcome"] == "success" && event["pr"] == 42 }
    end
  end
end
