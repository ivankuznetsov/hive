require "test_helper"
require "json"
require "open3"
require "set"
require "hive/babysitter/pr_fixer"

class BabysitterPrFixerTest < Minitest::Test
  include HiveTestHelper

  WorktreeResult = Struct.new(:path, :branch, keyword_init: true)

  def project_entry(dir)
    { "name" => "demo", "path" => dir, "hive_state_path" => File.join(dir, ".hive-state") }
  end

  def cfg
    {
      "execute" => { "agent" => "claude" },
      "agents" => {},
      "babysitter" => {
        "budget_minutes" => 30,
        "budget_usd" => 50
      }
    }
  end

  def pr
    {
      "number" => 42,
      "url" => "https://example.com/pr/42",
      "headRefName" => "feature-branch",
      "headRefOid" => "prfallbackoid",
      "baseRefName" => "main"
    }
  end

  def test_already_green_pr_noops_without_agent_spawn
    with_tmp_dir do |dir|
      project = project_entry(dir)
      status = {
        "mergeable" => "MERGEABLE",
        "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]
      }
      spawned = false

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_path, _number, **_kwargs) { status }) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_args, **_kwargs) { spawned = true }) do
          outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
          assert_equal :already_green, outcome
        end
      end

      refute spawned
      event = JSON.parse(File.read(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")))
      assert_equal "noop", event.fetch("action")
      assert_equal "already-green", event.fetch("outcome")
    end
  end

  def test_closed_admission_skips_pr_status_query
    with_tmp_dir do |dir|
      project = project_entry(dir)
      queried = false
      inflight = Set.new

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, lambda { |*_args, **_kwargs|
        queried = true
        {}
      }) do
        outcome = Hive::Babysitter::PrFixer.run(
          pr, project, cfg, dry_run: false, logger: nil, inflight: inflight,
          admission_open: -> { false }
        )
        assert_equal :shutdown, outcome
      end

      refute queried, "a stopped dispatcher must not start a PR status query"
      assert_empty inflight
    end
  end

  def test_raising_admission_predicate_fails_closed
    with_tmp_dir do |dir|
      project = project_entry(dir)
      queried = false

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, lambda { |*_args, **_kwargs|
        queried = true
        {}
      }) do
        outcome = Hive::Babysitter::PrFixer.run(
          pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new,
          admission_open: -> { raise IOError, "shutdown state unavailable" }
        )
        assert_equal :shutdown, outcome
      end

      refute queried, "an unavailable shutdown state must not admit PR work"
    end
  end

  def test_already_green_fork_pr_noops_without_needs_human_label
    with_tmp_dir do |dir|
      project = project_entry(dir)
      status = {
        "mergeable" => "MERGEABLE", "mergeStateStatus" => "CLEAN",
        "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]
      }
      labels = []

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_args, **_kwargs) { status }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, ->(*args, **_kwargs) { labels << args }) do
          outcome = Hive::Babysitter::PrFixer.run(
            pr.merge("isCrossRepository" => true), project, cfg,
            dry_run: false, logger: nil, inflight: Set.new
          )
          assert_equal :already_green, outcome
        end
      end

      assert_empty labels
    end
  end

  def test_agent_success_emits_success_and_clears_inflight
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      inflight = Set.new
      seen_pin = nil

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, lambda { |*_args, **kwargs|
          seen_pin = kwargs.fetch(:pin_git_config)
          { status: :ok }
        }) do
          outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: inflight)
          assert_equal :success, outcome
        end
      end

      assert_empty inflight
      assert_equal true, seen_pin, "a live fixer's own git must run with rerere pinned off"
      events = File.readlines(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")).map { |line| JSON.parse(line) }
      assert events.any? { |event| event["action"] == "agent-fix" && event["outcome"] == "success" }
    end
  end

  def test_billing_blocked_ci_never_launches_an_agent_on_repeated_ticks
    with_tmp_dir do |dir|
      project = project_entry(dir)
      inflight = Set.new
      jobs = [ { "name" => "tests", "log" => "[hive-babysitter: GitHub check annotations]\nThe job was not started because recent account payments have failed or your spending limit needs to be increased." } ]
      stub_non_green_context(project, dir, mergeable: "MERGEABLE", failing_jobs: jobs) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_args, **_kwargs) { raise Minitest::Assertion, "billing cannot be repaired by an agent" }) do
          2.times do
            outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: inflight)
            assert_equal :ci_blocked, outcome
          end
        end
      end
      assert_empty inflight
      events = read_events(project)
      assert_equal 2, events.length
      assert events.all? { |event| event["action"] == "noop" && event["outcome"] == "ci_blocked" && event["reason"] == "github_actions_billing" }
    end
  end

  def test_billing_hold_does_not_hide_a_separate_code_failure_or_merge_conflict
    [
      [ "MERGEABLE", [ { "log" => "The job was not started because recent account payments have failed" }, { "log" => "1 test failure" } ] ],
      [ "CONFLICTING", [ { "log" => "The job was not started because recent account payments have failed" } ] ]
    ].each do |mergeable, jobs|
      with_tmp_dir do |dir|
        project = project_entry(dir)
        spawned = false
        stub_non_green_context(project, dir, mergeable: mergeable, failing_jobs: jobs) do
          with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, lambda { |*_args, **_kwargs|
            spawned = true
            { status: :ok }
          }) do
            assert_equal :success, Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
          end
        end
        assert spawned, "an independently repairable failure must remain eligible"
      end
    end
  end

  def test_shutdown_during_context_build_prevents_agent_spawn
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      admission_open = true
      spawned = false
      inflight = Set.new

      stub_non_green_context(project, worktree_path, before_return: -> { admission_open = false }) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, lambda { |*_args, **_kwargs|
          spawned = true
          { status: :ok }
        }) do
          outcome = Hive::Babysitter::PrFixer.run(
            pr, project, cfg, dry_run: false, logger: nil, inflight: inflight,
            admission_open: -> { admission_open }
          )
          assert_equal :shutdown, outcome
        end
      end

      refute spawned, "shutdown must be rechecked immediately before the agent launch"
      assert_empty inflight
    end
  end

  def test_shutdown_while_preparing_agent_prevents_provider_launch
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      admission_open = true
      spawned = false
      original_lookup = Hive::AgentProfiles.method(:lookup)

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::AgentProfiles, :lookup, lambda { |*args, **kwargs|
          profile = original_lookup.call(*args, **kwargs)
          admission_open = false
          profile
        }) do
          with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, lambda { |*_args, **_kwargs|
            spawned = true
            { status: :ok }
          }) do
            outcome = Hive::Babysitter::PrFixer.run(
              pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new,
              admission_open: -> { admission_open }
            )
            assert_equal :shutdown, outcome
          end
        end
      end

      refute spawned, "shutdown during launch preparation must suppress the provider process"
    end
  end

  def test_agent_spawn_receives_babysitter_route
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      routed_cfg = cfg.merge(
        "execute" => { "agent" => "codex" },
        "models" => {
          "babysitter" => { "model" => "gpt-5.6-sol", "effort" => "xhigh" }
        }
      )
      captured = nil

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(
          Hive::Stages::Base,
          :spawn_agent,
          lambda { |_task, **kwargs| captured = kwargs; { status: :ok } }
        ) do
          outcome = Hive::Babysitter::PrFixer.run(
            pr, project, routed_cfg, dry_run: false, logger: nil, inflight: Set.new
          )
          assert_equal :success, outcome
        end
      end

      assert_equal :codex, captured.fetch(:profile).name
      assert_equal [
        "--model", "gpt-5.6-sol", "-c", "model_reasoning_effort=xhigh"
      ], captured.fetch(:routing_arguments).global_arguments
      assert_equal false, captured.fetch(:terminate_on_parent_signal)
    end
  end

  def test_agent_spawn_honors_babysitter_provider_override
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      routed_cfg = cfg.merge(
        "execute" => { "agent" => "codex" },
        "babysitter" => cfg.fetch("babysitter").merge("agent" => "claude"),
        "models" => {
          "babysitter" => { "model" => "claude-opus-5", "effort" => "max" }
        }
      )
      captured = nil

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(
          Hive::Stages::Base,
          :spawn_agent,
          lambda { |_task, **kwargs| captured = kwargs; { status: :ok } }
        ) do
          outcome = Hive::Babysitter::PrFixer.run(
            pr, project, routed_cfg, dry_run: false, logger: nil, inflight: Set.new
          )
          assert_equal :success, outcome
        end
      end

      assert_equal :claude, captured.fetch(:profile).name
      assert_equal [ "--model", "claude-opus-5", "--effort", "max" ],
                   captured.fetch(:routing_arguments).subcommand_arguments
    end
  end

  def test_agent_failure_comments_and_gives_up_when_label_fails
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      label_calls = []
      comment_calls = []

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_args, **_kwargs) { { status: :error, final_message: "tests failed" } }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, lambda { |*args, **_kwargs|
            label_calls << args
            Hive::Gh::PushResult.new(success: false, stdout: "", stderr: "label unavailable")
          }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |**kwargs|
              comment_calls << kwargs
              Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :created, comment_id: 1, stdout: "", stderr: "")
            }) do
              outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
              assert_equal :failure, outcome
            end
          end
        end
      end

      assert_equal 1, label_calls.size
      assert_equal 1, comment_calls.size
      body = comment_calls.first.fetch(:body)
      assert Hive::Babysitter::CommentCard.babysitter_card?(body)
      assert_includes body, "tests failed"
      refute_includes body, "**Error:**"
      assert_includes body, "label apply failed"
      events = File.readlines(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")).map { |line| JSON.parse(line) }
      assert events.any? do |event|
        event["action"] == "label-apply" && event["outcome"] == "failure" &&
          event["message"] == "label unavailable"
      end
      assert events.any? { |event| event["action"] == "pr-comment" && event["outcome"] == "success" }
      assert events.any? { |event| event["action"] == "give-up" && event["outcome"] == "failure" }
    end
  end

  # A provider usage limit is not a repair failure: no needs-human label or
  # comment, and later ticks skip spawning until the hourly cooldown.
  def test_usage_limit_holds_spawns_without_giving_up
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      spawns = 0
      gh_calls = []
      limited = lambda do |*_args, **_kwargs|
        spawns += 1
        { status: :error, error_reason: "limits_reached", retry_at: "2026-10-18T04:59:00Z",
          error_message: "limits reached for codex: You've hit your usage limit",
          final_message: "rmcp::transport::worker AuthRequired" }
      end

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, limited) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, ->(*args, **_kwargs) { gh_calls << args }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**kwargs) { gh_calls << kwargs }) do
              assert_equal :limits_reached,
                           Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
              assert_equal :limits_reached,
                           Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
            end
          end
        end
      end

      assert_equal 1, spawns, "a held provider must not be spawned again before its cooldown"
      assert_empty gh_calls, "a usage limit must not label the PR needs-human or comment"
      hold = JSON.parse(File.read(File.join(project.fetch("hive_state_path"), "babysitter", "agent-limit-hold.json")))
      assert_equal "2026-10-18T04:59:00Z", hold.dig("claude", "retry_after")
      events = File.readlines(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")).map { |line| JSON.parse(line) }
      assert(events.any? { |event| event["action"] == "agent-fix" && event["outcome"] == "limits_reached" })
      assert(events.any? { |event| event["action"] == "skipped" && event["outcome"] == "limits_reached" && event["provider"] == "claude" })
      refute(events.any? { |event| event["action"] == "give-up" })
    end
  end

  def test_unstructured_quota_and_rate_limit_failures_suppress_comments_and_hold_provider
    scenarios = [
      { status: :error, error_message: "exit_code=1", final_message: "You've hit your limit \u00b7 resets 8pm (Europe/London)" },
      { status: :error, error_message: "exit_code=1", final_message: "You have reached your usage cap" },
      { status: :error, error_message: "exit_code=1", final_message: "429 Too Many Requests" },
      { status: :error, error_message: "exit_code=1", final_message: "Your credit balance is too low to access the Anthropic API" },
      { status: :error, timed_out: true, error_reason: "limits_reached", error_message: "limits reached for claude: quota exhausted" }
    ]

    scenarios.each do |spawn_result|
      with_tmp_dir do |dir|
        project = project_entry(dir)
        worktree_path = File.join(dir, "wt")
        FileUtils.mkdir_p(worktree_path)
        spawns = 0
        gh_calls = []

        stub_non_green_context(project, worktree_path) do
          with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_args, **_kwargs) { spawns += 1; spawn_result }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, ->(*args, **_kwargs) { gh_calls << [ :label, args ] }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**kwargs) { gh_calls << [ :comment, kwargs ] }) do
                assert_equal :limits_reached,
                             Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
                assert_equal :limits_reached,
                             Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
              end
            end
          end
        end

        assert_equal 1, spawns, "quota/rate-limit hold must suppress repeated spawns for #{spawn_result.inspect}"
        assert_empty gh_calls, "quota/rate-limit failure must never post a PR comment or label: #{spawn_result.inspect}"
        hold = JSON.parse(File.read(File.join(project.fetch("hive_state_path"), "babysitter", "agent-limit-hold.json"))).fetch("claude")
        assert_equal "limits_reached", hold.fetch("outcome")
        refute_empty hold.fetch("retry_after").to_s
        refute_equal "exit_code=1", hold.fetch("message")
        events = read_events(project)
        assert(events.any? { |event| event["action"] == "agent-fix" && event["outcome"] == "limits_reached" && event["provider"] == "claude" })
        assert(events.any? { |event| event["action"] == "skipped" && event["outcome"] == "limits_reached" && event["provider"] == "claude" })
        refute(events.any? { |event| %w[give-up pr-comment label-apply].include?(event["action"]) })
      end
    end
  end

  def test_transient_provider_capacity_and_preflight_failures_suppress_comments_and_back_off
    scenarios = [
      [ { status: :error, error_reason: "provider_error",
          provider_error: { kind: :provider_error, provider: :claude, status_code: 529, message: "Overloaded" },
          error_message: "API Error: 529 Overloaded" }, "provider_error" ],
      [ { status: :error, error_message: "exit_code=1",
          final_message: "MODEL_CAPACITY_EXHAUSTED: No capacity available for model gemini-3" }, "transient_provider_error" ],
      [ { status: :error, preflight_failed: true,
          error_message: "preflight failed: codex (ENOENT)" }, "preflight_failed" ],
      [ { status: :error, error_reason: "authentication_failure",
          error_message: "This API key has expired" }, "authentication_failure" ]
    ]

    scenarios.each do |spawn_result, expected_reason|
      with_tmp_dir do |dir|
        project = project_entry(dir)
        worktree_path = File.join(dir, "wt")
        FileUtils.mkdir_p(worktree_path)
        spawns = 0
        gh_calls = []

        stub_non_green_context(project, worktree_path) do
          with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_args, **_kwargs) { spawns += 1; spawn_result }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, ->(*args, **_kwargs) { gh_calls << [ :label, args ] }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**kwargs) { gh_calls << [ :comment, kwargs ] }) do
                assert_equal :provider_error,
                             Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
                assert_equal :provider_error,
                             Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
              end
            end
          end
        end

        assert_equal 1, spawns, "transient provider hold must skip same-window retries for #{expected_reason}"
        assert_empty gh_calls, "operational/provider error must never comment or label the PR (#{expected_reason})"
        hold = JSON.parse(File.read(File.join(project.fetch("hive_state_path"), "babysitter", "agent-limit-hold.json"))).fetch("claude")
        assert_equal "provider_error", hold.fetch("outcome")
        assert_equal expected_reason, hold.fetch("reason")
        assert Time.iso8601(hold.fetch("hold_until")) > Time.now.utc
        events = read_events(project)
        assert(events.any? do |event|
          event["action"] == "agent-fix" && event["outcome"] == "provider_error" &&
            event["provider"] == "claude" && event["reason"] == expected_reason
        end)
        assert(events.any? do |event|
          event["action"] == "skipped" && event["outcome"] == "provider_error" &&
            event["provider"] == "claude" && event["reason"] == expected_reason
        end)
        refute(events.any? { |event| %w[give-up pr-comment label-apply].include?(event["action"]) })
      end
    end
  end

  def test_expired_transient_provider_hold_respawns_and_clears_on_success
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      hold_path = File.join(project.fetch("hive_state_path"), "babysitter", "agent-limit-hold.json")
      FileUtils.mkdir_p(File.dirname(hold_path))
      File.write(hold_path, JSON.generate(
        "claude" => {
          "outcome" => "provider_error",
          "limited_at" => (Time.now.utc - 600).iso8601,
          "hold_until" => (Time.now.utc - 60).iso8601,
          "reason" => "provider_error"
        },
        "codex" => { "limited_at" => Time.now.utc.iso8601 }
      ))
      spawns = 0

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_args, **_kwargs) { spawns += 1; { status: :ok } }) do
          assert_equal :success,
                       Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
        end
      end

      assert_equal 1, spawns
      assert_equal %w[codex], JSON.parse(File.read(hold_path)).keys
    end
  end

  def test_budget_exhausted_failure_origin_still_gives_up
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      comments = []
      exhausted = {
        status: :error,
        failure_origin: "budget_exhausted",
        error_message: "agent exhausted its per-run budget (observed $50.1, configured $50)"
      }

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_args, **_kwargs) { exhausted }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, lambda { |*_args, **_kwargs|
            Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
          }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |body:, **_kwargs|
              comments << body
              Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :created, comment_id: 1, stdout: "", stderr: "")
            }) do
              assert_equal :budget_exhausted,
                           Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
            end
          end
        end
      end

      assert_equal 1, comments.size
      assert Hive::Babysitter::CommentCard.babysitter_card?(comments.first)
      assert_includes comments.first, "`budget_exhausted`"
    end
  end

  # Supersedes #1473: a refused babysitter model is operator-owned config. It
  # must not take a limit hold; the PR gets the give-up label and a comment
  # that names the model and the config fix.
  def test_unsupported_model_gives_up_with_the_config_fix_instead_of_holding
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      labels = []
      comments = []
      message = "model unsupported for codex: 'gpt-6-sol' is not available to this account; " \
                "#{Hive::ModelUnsupported::CONFIG_HINT}"
      refused = lambda do |*_args, **_kwargs|
        { status: :error, error_reason: "model_unsupported", error_message: message,
          final_message: "The 'gpt-6-sol' model is not supported when using Codex with a ChatGPT account." }
      end

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, refused) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, lambda { |*args, **_kwargs|
            labels << args
            Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
          }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |body:, **_kwargs|
              comments << body
              Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :created, comment_id: 1, stdout: "", stderr: "")
            }) do
              assert_equal :model_unsupported,
                           Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
            end
          end
        end
      end

      assert_equal 1, labels.size
      assert_includes comments.fetch(0), "`model_unsupported`"
      assert_includes comments.fetch(0), "**Error:** `#{message}`"
      refute File.exist?(File.join(project.fetch("hive_state_path"), "babysitter", "agent-limit-hold.json")),
             "a refused model must not record a provider limit hold"
      events = File.readlines(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")).map { |line| JSON.parse(line) }
      assert(events.any? { |event| event["action"] == "agent-fix" && event["outcome"] == "model_unsupported" })
      assert(events.any? { |event| event["action"] == "give-up" && event["outcome"] == "model_unsupported" })
      refute(events.any? { |event| event["outcome"] == "limits_reached" })
    end
  end

  def test_due_limit_hold_respawns_and_clears_after_a_non_limit_result
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      hold_path = File.join(project.fetch("hive_state_path"), "babysitter", "agent-limit-hold.json")
      FileUtils.mkdir_p(File.dirname(hold_path))
      File.write(hold_path, JSON.generate(
        "claude" => { "limited_at" => (Time.now.utc - 7200).iso8601 },
        "codex" => { "limited_at" => Time.now.utc.iso8601 }
      ))
      spawns = 0

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_args, **_kwargs) { spawns += 1; { status: :ok } }) do
          assert_equal :success,
                       Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
        end
      end

      assert_equal 1, spawns
      assert_equal %w[codex], JSON.parse(File.read(hold_path)).keys
    end
  end

  def test_unreadable_limit_hold_does_not_block_spawns
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      hold_path = File.join(project.fetch("hive_state_path"), "babysitter", "agent-limit-hold.json")
      FileUtils.mkdir_p(File.dirname(hold_path))
      spawns = 0
      [ "not json", JSON.generate([ 1 ]), JSON.generate("claude" => "x"),
        JSON.generate("claude" => { "limited_at" => "garbage" }),
        JSON.generate("claude" => { "outcome" => "provider_error", "hold_until" => "garbage" }) ].each do |content|
        File.write(hold_path, content)
        stub_non_green_context(project, worktree_path) do
          with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_args, **_kwargs) { spawns += 1; { status: :ok } }) do
            assert_equal :success,
                         Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
          end
        end
      end

      assert_equal 5, spawns
    end
  end

  def test_dry_run_provider_error_suppresses_comments_without_persisting_hold
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      gh_calls = []

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, lambda { |*_args, **_kwargs|
          { status: :error, error_reason: "provider_error", error_message: "529 Overloaded" }
        }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, ->(*args, **_kwargs) { gh_calls << args }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**kwargs) { gh_calls << kwargs }) do
              assert_equal :provider_error,
                           Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: true, logger: nil, inflight: Set.new)
            end
          end
        end
      end

      assert_empty gh_calls
      refute File.exist?(File.join(project.fetch("hive_state_path"), "babysitter", "agent-limit-hold.json"))
    end
  end

  # The classified error leads the give-up comment; the raw agent tail is
  # often provider startup noise that hides why the run ended.
  def test_give_up_comment_leads_with_the_classified_error
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      comments = []
      failed = lambda do |*_args, **_kwargs|
        { status: :error, error_message: "provider exited with status 2",
          final_message: "rmcp::transport::worker quit with fatal: AuthRequired" }
      end

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, failed) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, lambda { |*_args, **_kwargs|
            Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
          }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |body:, **_kwargs|
              comments << body
              Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :unchanged, comment_id: 1, stdout: "", stderr: "")
            }) do
              assert_equal :failure,
                           Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
            end
          end
        end
      end

      body = comments.fetch(0)
      assert_operator body.index("**Error:** `provider exited with status 2`"), :<, body.index("```text")
      assert_includes body, "AuthRequired"
      events = read_events(project)
      assert events.any? { |event| event["action"] == "pr-comment" && event["outcome"] == "unchanged" }
    end
  end

  def test_dry_run_wraps_agent_path_and_reports_dry_run
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      seen_path = nil
      seen_prompt = nil
      seen_pin = nil

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, lambda { |_task, **kwargs|
          seen_path = ENV["PATH"]
          seen_prompt = kwargs.fetch(:prompt)
          seen_pin = kwargs.fetch(:pin_git_config)
          File.write(File.join(worktree_path, ".babysitter-dry-run-plan.md"), "would fix\n")
          { status: :ok }
        }) do
          outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: true, logger: nil, inflight: Set.new)
          assert_equal :dry_run, outcome
        end
      end

      assert_includes seen_path, ".hive-babysitter-dry-run-bin"
      assert_equal false, seen_pin,
                   "dry-run git is the PATH stub, which must not see Hive's GIT_CONFIG_COUNT pins"
      assert_includes seen_prompt, "gh pr checks/diff/list/status/view"
      assert_includes seen_prompt, File.join(worktree_path, ".babysitter-dry-run-skipped.log")
      assert_includes seen_prompt, "[dry-run] ... skipped"
      assert_includes seen_prompt, "[dry-run] failed to write skip log ..."
      assert_includes seen_prompt, "continues without a persistent record"
      assert_includes seen_prompt, "synthetic success (exit status 0)"
      assert File.exist?(File.join(worktree_path, ".babysitter-dry-run-plan.md"))
    end
  end

  # Rendering context for prompt-only assertions; no worktree is needed.
  def rendered_prompt_for_head_ref(head_ref)
    context = Hive::Babysitter::ContextBuilder::Context.new(
      status_rollup: {},
      failing_jobs: [],
      diff_stat: "",
      mergeable_state: "CLEAN",
      base_ref: "main",
      head_ref: head_ref
    )
    prompt = nil
    with_replaced_singleton_method(Hive::Babysitter::ContextBuilder, :build, ->(**_kwargs) { context }) do
      fixer = Hive::Babysitter::PrFixer.new(
        pr.merge("headRefName" => head_ref),
        { "name" => "demo", "path" => "/tmp", "hive_state_path" => "/tmp/.hive-state" },
        cfg,
        dry_run: false,
        logger: nil,
        inflight: Set.new
      )
      prompt = fixer.send(:render_prompt, "/tmp/nonexistent-wt", context)
    end
    prompt
  end

  def test_render_prompt_shell_escapes_head_ref_in_executable_positions
    # This exact ref is accepted by `git check-ref-format refs/heads/<ref>`
    # and, once pasted into a shell, runs command substitution before Git.
    hostile_ref = "review$(printf-owned)"
    prompt = rendered_prompt_for_head_ref(hostile_ref)

    escaped = Shellwords.escape(hostile_ref)
    # Every executable position (fetch, rev-parse, push, prose backticks) must
    # use the shell-escaped, fully qualified form so the ref reaches Git as a
    # literal argument that Git also cannot re-parse.
    assert_includes prompt, "git fetch origin #{Shellwords.escape("refs/heads/#{hostile_ref}:refs/remotes/origin/#{hostile_ref}")}"
    assert_includes prompt, "git rev-parse #{Shellwords.escape("refs/remotes/origin/#{hostile_ref}")}"
    assert_includes prompt, "git push --force-with-lease=#{Shellwords.escape("refs/heads/#{hostile_ref}")}:\"$expected_sha\" origin HEAD:#{Shellwords.escape("refs/heads/#{hostile_ref}")}"
    # The raw ref must never appear in an executable shell position; here the
    # unescaped form would run `$(printf owned)` as command substitution.
    refute_includes prompt, "git fetch origin #{escaped}"
    refute_includes prompt, "git fetch origin #{hostile_ref}"
    refute_includes prompt, "git rev-parse origin/#{escaped}"
    refute_includes prompt, "git rev-parse origin/#{hostile_ref}"
    refute_includes prompt, "HEAD:#{escaped}"
    refute_includes prompt, "HEAD:#{hostile_ref}"
    # Display-only lines keep the human-readable name.
    assert_includes prompt, "Head branch: #{hostile_ref}"
  end

  def test_render_prompt_fully_qualifies_git_parsable_head_refs
    # Both names are legal branches (`git check-ref-format` accepts them) but
    # a bare branch argument is re-parsed by Git itself: a leading dash turns
    # `git fetch` into `git fetch origin --upload-pack=<cmd>` (option + local
    # command execution) and a leading `+` turns the argument into a refspec
    # that fetches a different branch. Only fully qualified refs are immune.
    [ "--upload-pack=false", "+topic" ].each do |hostile_ref|
      prompt = rendered_prompt_for_head_ref(hostile_ref)
      # Shellwords escapes `=` as well, so build the expected strings through
      # the same escaping the renderer uses.
      fq_branch = Shellwords.escape("refs/heads/#{hostile_ref}")
      fq_remote = Shellwords.escape("refs/remotes/origin/#{hostile_ref}")
      assert_includes prompt, "git fetch origin #{Shellwords.escape("refs/heads/#{hostile_ref}:refs/remotes/origin/#{hostile_ref}")}",
        "#{hostile_ref} must be fetched fully qualified"
      assert_includes prompt, "git rev-parse #{fq_remote}"
      assert_includes prompt, "git push --force-with-lease=#{fq_branch}:\"$expected_sha\" origin HEAD:#{fq_branch}"
      # The bare form must not survive in any executable position.
      refute_includes prompt, "git fetch origin #{Shellwords.escape(hostile_ref)}"
      refute_includes prompt, "git rev-parse origin/#{Shellwords.escape(hostile_ref)}"
      refute_includes prompt, "HEAD:#{Shellwords.escape(hostile_ref)}"
    end
  end

  def test_push_recipe_executes_safely_against_hostile_head_refs
    skip "git not available" unless system("git", "--version", out: File::NULL)
    hostile_refs = [ "--upload-pack=false", "+topic", "review$(printf-owned)" ]

    with_tmp_dir do |dir|
      origin = File.join(dir, "origin.git")
      run_git!(dir, "init", "--bare", "-q", origin)
      seed = File.join(dir, "seed")
      run_git!(dir, "init", "-q", seed)
      run_git!(seed, "config", "user.email", "test@example.com")
      run_git!(seed, "config", "user.name", "Test")
      run_git!(seed, "commit", "-q", "--allow-empty", "-m", "seed")
      hostile_refs.each { |ref| run_git!(seed, "update-ref", "refs/heads/#{ref}", "HEAD") }
      run_git!(seed, "push", "-q", origin, "refs/heads/*:refs/heads/*")

      hostile_refs.each do |hostile_ref|
        work = File.join(dir, "work-#{rand(1_000_000)}")
        run_git!(dir, "clone", "-q", origin, work)
        prompt = rendered_prompt_for_head_ref(hostile_ref)

        # Execute the trusted recipe from the rendered prompt, verbatim, in a
        # real clone. A leak of the raw ref name shows up as a failed recipe
        # (option/refspec mis-parse) or as command substitution before Git.
        assert system("sh", "-c", recipe_block(prompt), chdir: work),
          "recipe for #{hostile_ref.inspect} must execute without error"

        # The literal, fully qualified branch must exist on the remote at the
        # pushed HEAD — for `+topic` proving the refspec was not rewritten to
        # `topic`, for `--upload-pack=false` proving Git never parsed an
        # `--upload-pack` option out of the branch name.
        pushed = Dir.chdir(work) { `git rev-parse HEAD` }.strip
        # Resolve the remote branch by argv (no shell): this assertion itself
        # must not fall for the same command-substitution trap.
        remote_sha, = Open3.capture2("git", "--git-dir=#{origin}", "rev-parse", "refs/heads/#{hostile_ref}")
        remote_sha = remote_sha.strip
        refute_empty remote_sha
        assert_equal pushed, remote_sha
      end

      hostile_ref = hostile_refs.first
      initial_sha = Dir.chdir(seed) { `git rev-parse HEAD` }.strip
      work = File.join(dir, "race-work")
      run_git!(dir, "clone", "-q", origin, work)
      recipe = recipe_block(rendered_prompt_for_head_ref(hostile_ref))
      first_fetch, after_work = recipe.split("# … work on the PR …\n", 2)
      assert first_fetch
      assert after_work
      assert system("sh", "-c", first_fetch, chdir: work)
      assert_equal initial_sha,
        Dir.chdir(work) { `git rev-parse refs/remotes/origin/#{hostile_ref}` }.strip,
        "the first fetch must populate the tracking ref used by the SHA guard"

      run_git!(seed, "commit", "-q", "--allow-empty", "-m", "remote advance")
      advanced_sha = Dir.chdir(seed) { `git rev-parse HEAD` }.strip
      run_git!(seed, "push", "-q", origin, "HEAD:refs/heads/advance")
      run_git!(origin, "update-ref", "refs/heads/#{hostile_ref}", advanced_sha)

      refute system("sh", "-c", "expected_sha=#{Shellwords.escape(initial_sha)}\n#{after_work}", chdir: work),
        "the second fetch must refresh the tracking ref and abort on a remote move"

      # The rejected recipe fetched the new remote tip. A bare lease would now
      # permit overwriting it; the captured-SHA lease must still reject that.
      push = recipe.lines.find { |line| line.start_with?("git push ") }
      assert push
      refute system("sh", "-c", "expected_sha=#{Shellwords.escape(initial_sha)}\n#{push}", chdir: work),
        "a background fetch must not weaken the captured-SHA lease"
      remote_sha, = Open3.capture2("git", "--git-dir=#{origin}", "rev-parse", "refs/heads/#{hostile_ref}")
      assert_equal advanced_sha, remote_sha.strip
    end
  end

  def run_git!(chdir, *args)
    out, err, status = Open3.capture3("git", *args, chdir: chdir)
    flunk "git #{args.join(' ')} failed in #{chdir}:\n#{out}#{err}" unless status.success?
  end

  def recipe_block(prompt)
    lines = prompt.lines
    opening = lines.index { |line| line.strip == "```sh" }
    assert opening, "prompt must contain an sh recipe block"
    closing = lines[(opening + 1)..].index { |line| line.strip == "```" }
    assert closing, "sh recipe must be terminated"
    lines[(opening + 1)...(opening + 1 + closing)].join
  end

  def green_behind_status
    {
      "mergeable" => "MERGEABLE",
      "mergeStateStatus" => "BEHIND",
      "headRefOid" => "rollupoid",
      "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]
    }
  end

  def with_safe_changed_files(files = [ "lib/feature.rb" ])
    with_replaced_singleton_method(Hive::Gh, :pr_changed_files, ->(*_a, **_k) { files }) { yield }
  end

  def test_green_but_behind_rebases_force_pushes_to_head_ref_and_reports_rebased
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      pushed = []
      pushed_kwargs = []
      spawned = false

      status = green_behind_status
      wt_res = WorktreeResult.new(path: worktree_path, branch: "hive-babysitter/pr-42")
      rebase_ok = Hive::Babysitter::GhOps::RebaseResult.new(status: :success, stdout: "", stderr: "")
      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, _n, **_k) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(_pr, _proj) { wt_res }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :rebase_onto_base, ->(*_a, **_k) { rebase_ok }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :force_push_with_lease, lambda { |*args, **kwargs|
                pushed << args
                pushed_kwargs << kwargs
                Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
              }) do
                with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_a, **_k) { spawned = true }) do
                  outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
                  assert_equal :rebased, outcome
                end
              end
            end
          end
        end
      end

      refute spawned, "rebase path must not spawn the fix agent"
      assert_equal 1, pushed.size
      assert_equal [ worktree_path, "feature-branch" ], pushed.first,
        "must push to the PR head branch, not the internal hive-babysitter/pr-<n> branch"
      assert_equal "rollupoid", pushed_kwargs.first.fetch(:expected_oid),
        "expected_oid must come from the rollup's headRefOid"
      events = read_events(project)
      assert events.any? { |e| e["action"] == "rebase" && e["outcome"] == "success" }
    end
  end

  def test_observe_keeps_pending_checks_runnable_when_auto_rebase_can_fix_behind_head
    with_tmp_dir do |dir|
      status = green_behind_status.merge(
        "statusCheckRollup" => [ { "name" => "ci", "status" => "IN_PROGRESS" } ]
      )
      outcome = with_replaced_singleton_method(
        Hive::Gh, :pr_status_rollup, ->(*) { status }
      ) do
        Hive::Babysitter::PrFixer.observe(pr, project_entry(dir), cfg).first
      end

      assert_equal :eligible, outcome
    end
  end

  def test_green_but_behind_falls_back_to_pr_head_oid_when_rollup_lacks_it
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      pushed_kwargs = []

      # Rollup omits headRefOid -> expected_oid falls back to @pr["headRefOid"].
      status = { "mergeable" => "MERGEABLE", "mergeStateStatus" => "BEHIND", "statusCheckRollup" => [ { "conclusion" => "SUCCESS" } ] }
      wt_res = WorktreeResult.new(path: worktree_path, branch: "hive-babysitter/pr-42")
      rebase_ok = Hive::Babysitter::GhOps::RebaseResult.new(status: :success, stdout: "", stderr: "")
      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, _n, **_k) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(_pr, _proj) { wt_res }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :rebase_onto_base, ->(*_a, **_k) { rebase_ok }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :force_push_with_lease, lambda { |*_args, **kwargs|
                pushed_kwargs << kwargs
                Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
              }) do
                outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
                assert_equal :rebased, outcome
              end
            end
          end
        end
      end

      assert_equal "prfallbackoid", pushed_kwargs.first.fetch(:expected_oid),
        "expected_oid must fall back to @pr['headRefOid'] when the rollup omits it"
    end
  end

  def test_green_but_behind_passes_nil_expected_oid_when_neither_source_has_it
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      pushed_kwargs = []

      # Neither rollup nor @pr carries headRefOid -> nil (bare-lease fallback).
      status = { "mergeable" => "MERGEABLE", "mergeStateStatus" => "BEHIND", "statusCheckRollup" => [ { "conclusion" => "SUCCESS" } ] }
      pr_without_oid = pr.reject { |k, _| k == "headRefOid" }
      wt_res = WorktreeResult.new(path: worktree_path, branch: "hive-babysitter/pr-42")
      rebase_ok = Hive::Babysitter::GhOps::RebaseResult.new(status: :success, stdout: "", stderr: "")
      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, _n, **_k) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(_pr, _proj) { wt_res }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :rebase_onto_base, ->(*_a, **_k) { rebase_ok }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :force_push_with_lease, lambda { |*_args, **kwargs|
                pushed_kwargs << kwargs
                Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
              }) do
                outcome = Hive::Babysitter::PrFixer.run(pr_without_oid, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
                assert_equal :rebased, outcome
              end
            end
          end
        end
      end

      assert_nil pushed_kwargs.first.fetch(:expected_oid),
        "expected_oid must be nil when no headRefOid is available"
    end
  end

  def test_green_but_behind_rebase_conflict_reports_conflict_without_push
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      pushed = false
      spawned = false

      # Rollup omits mergeStateStatus; behind? falls back to the PR object
      # (the listing carries it). Exercises the @pr fallback branch.
      status = { "mergeable" => "MERGEABLE", "statusCheckRollup" => [ { "conclusion" => "SUCCESS" } ] }
      behind_pr = pr.merge("mergeStateStatus" => "BEHIND")
      wt_res = WorktreeResult.new(path: worktree_path, branch: "feature")
      rebase_conflict = Hive::Babysitter::GhOps::RebaseResult.new(status: :conflict, stdout: "", stderr: "")
      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, _n, **_k) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(_pr, _proj) { wt_res }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :rebase_onto_base, ->(*_a, **_k) { rebase_conflict }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :force_push_with_lease, ->(*_a, **_k) { pushed = true }) do
                with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_a, **_k) { spawned = true }) do
                  outcome = Hive::Babysitter::PrFixer.run(behind_pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
                  assert_equal :rebase_conflict, outcome
                end
              end
            end
          end
        end
      end

      refute pushed, "a conflicting rebase must not force-push"
      refute spawned, "a conflicting rebase must not spawn the fix agent"
      events = read_events(project)
      assert events.any? { |e| e["action"] == "rebase" && e["outcome"] == "conflict" }
    end
  end

  def test_shutdown_during_auto_rebase_materialization_prevents_rebase
    with_tmp_dir do |dir|
      project = project_entry(dir)
      admission_open = true
      rebased = false
      pushed = false
      status = green_behind_status
      rebase = Hive::Babysitter::GhOps::RebaseResult.new(status: :success, stdout: "", stderr: "")
      push = Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")

      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_args, **_kwargs) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, lambda { |*_args|
            admission_open = false
            WorktreeResult.new(path: File.join(dir, "wt"), branch: "feature")
          }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :rebase_onto_base, lambda { |*_args, **_kwargs|
              rebased = true
              rebase
            }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :force_push_with_lease, lambda { |*_args, **_kwargs|
                pushed = true
                push
              }) do
                outcome = Hive::Babysitter::PrFixer.run(
                  pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new,
                  admission_open: -> { admission_open }
                )
                assert_equal :shutdown, outcome
              end
            end
          end
        end
      end

      refute rebased
      refute pushed
    end
  end

  def test_shutdown_during_auto_rebase_prevents_force_push
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree = WorktreeResult.new(path: File.join(dir, "wt"), branch: "feature")
      admission_open = true
      pushed = false
      status = green_behind_status
      rebase = Hive::Babysitter::GhOps::RebaseResult.new(status: :success, stdout: "", stderr: "")
      push = Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")

      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_args, **_kwargs) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(*_args) { worktree }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :rebase_onto_base, lambda { |*_args, **_kwargs|
              admission_open = false
              rebase
            }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :force_push_with_lease, lambda { |*_args, **_kwargs|
                pushed = true
                push
              }) do
                outcome = Hive::Babysitter::PrFixer.run(
                  pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new,
                  admission_open: -> { admission_open }
                )
                assert_equal :shutdown, outcome
              end
            end
          end
        end
      end

      refute pushed
      events = read_events(project)
      assert events.any? { |event| event["action"] == "rebase" && event["outcome"] == "shutdown" }
    end
  end

  def test_green_but_behind_reports_failure_when_force_push_fails
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)

      status = green_behind_status
      wt_res = WorktreeResult.new(path: worktree_path, branch: "feature")
      rebase_ok = Hive::Babysitter::GhOps::RebaseResult.new(status: :success, stdout: "", stderr: "")
      push_fail = Hive::Gh::PushResult.new(success: false, stdout: "", stderr: "rejected")
      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, _n, **_k) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(_pr, _proj) { wt_res }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :rebase_onto_base, ->(*_a, **_k) { rebase_ok }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :force_push_with_lease, ->(*_a, **_k) { push_fail }) do
                outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
                assert_equal :failure, outcome
              end
            end
          end
        end
      end

      events = read_events(project)
      assert events.any? { |e| e["action"] == "rebase" && e["outcome"] == "failure" }
    end
  end

  def test_green_but_behind_reports_failure_when_rebase_errors
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      pushed = false

      status = green_behind_status
      wt_res = WorktreeResult.new(path: worktree_path, branch: "feature")
      rebase_fail = Hive::Babysitter::GhOps::RebaseResult.new(status: :failure, stdout: "", stderr: "fetch boom")
      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, _n, **_k) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(_pr, _proj) { wt_res }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :rebase_onto_base, ->(*_a, **_k) { rebase_fail }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :force_push_with_lease, ->(*_a, **_k) { pushed = true }) do
                outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
                assert_equal :failure, outcome
              end
            end
          end
        end
      end

      refute pushed, "a failed rebase must not force-push"
      events = read_events(project)
      assert events.any? { |e| e["action"] == "rebase" && e["outcome"] == "failure" }
    end
  end

  def test_green_but_behind_with_auto_rebase_disabled_noops
    with_tmp_dir do |dir|
      project = project_entry(dir)
      materialized = false
      disabled_cfg = cfg.merge("babysitter" => cfg.fetch("babysitter").merge("auto_rebase" => false))

      status = green_behind_status
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, _n, **_k) { status }) do
        with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(*_a) { materialized = true }) do
          outcome = Hive::Babysitter::PrFixer.run(pr, project, disabled_cfg, dry_run: false, logger: nil, inflight: Set.new)
          assert_equal :already_green, outcome
        end
      end

      refute materialized, "auto_rebase: false must not materialize a worktree"
      event = JSON.parse(File.read(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")))
      assert_equal "noop", event.fetch("action")
      assert_equal "already-green", event.fetch("outcome")
    end
  end

  def test_green_and_not_behind_noops_without_rebase
    with_tmp_dir do |dir|
      project = project_entry(dir)
      materialized = false
      status = {
        "mergeable" => "MERGEABLE",
        "mergeStateStatus" => "CLEAN",
        "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]
      }

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, _n, **_k) { status }) do
        with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(*_a) { materialized = true }) do
          outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
          assert_equal :already_green, outcome
        end
      end

      refute materialized
    end
  end

  def test_dry_run_green_but_behind_emits_rebase_dry_run_without_git
    with_tmp_dir do |dir|
      project = project_entry(dir)
      materialized = false

      status = green_behind_status
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, _n, **_k) { status }) do
        with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(*_a) { materialized = true }) do
          outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: true, logger: nil, inflight: Set.new)
          assert_equal :dry_run, outcome
        end
      end

      refute materialized, "dry-run must not touch git"
      event = JSON.parse(File.read(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")))
      assert_equal "rebase", event.fetch("action")
      assert_equal "dry_run", event.fetch("outcome")
    end
  end

  def test_already_green_recovers_existing_card_to_ready_and_removes_needs_human_label
    with_tmp_dir do |dir|
      project = project_entry(dir)
      head_sha = "e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6"
      status = {
        "mergeable" => "MERGEABLE",
        "mergeStateStatus" => "CLEAN",
        "headRefOid" => head_sha,
        "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]
      }
      flagged_pr = pr.merge("headRefOid" => head_sha, "labels" => [ { "name" => "babysitter/needs-human" } ])
      prior_card = Hive::Babysitter::CommentCard.render_fork_pr(pr: flagged_pr, status: status)
      removed_labels = []
      upserts = []

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) {
          { id: 77, login: "hive-bot", body: prior_card, legacy: false }
        }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :remove_label, lambda { |**kwargs|
            removed_labels << kwargs.fetch(:label)
            Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
          }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |**kwargs|
              upserts << kwargs
              Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :updated, comment_id: 77, stdout: "", stderr: "")
            }) do
              outcome = Hive::Babysitter::PrFixer.run(flagged_pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
              assert_equal :already_green, outcome
            end
          end
        end
      end

      assert_equal [ "babysitter/needs-human" ], removed_labels
      assert_equal 1, upserts.size
      body = upserts.first.fetch(:body)
      assert Hive::Babysitter::CommentCard.resolved_card?(body)
      assert_equal "READY_TO_MERGE", Hive::Babysitter::CommentCard.parse_meta(body).fetch("verdict")
      assert_equal 77, upserts.first.fetch(:existing_comment).fetch(:id)
      events = read_events(project)
      assert events.any? { |e| e["action"] == "label-remove" && e["outcome"] == "success" }
      assert events.any? { |e| e["action"] == "pr-comment" && e["outcome"] == "success" }
      assert events.any? { |e| e["action"] == "noop" && e["outcome"] == "already-green" }

      # Second green tick with label already removed and card already READY_TO_MERGE:
      # local history sees verdict=READY_TO_MERGE and skips all GitHub comment/label calls!
      removed_labels.clear
      upserts.clear
      clean_pr = pr.merge("headRefOid" => head_sha, "labels" => [])
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) {
          flunk "must not re-fetch comments once resolved card is recorded locally"
        }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :remove_label, ->(**kwargs) { removed_labels << kwargs }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**kwargs) { upserts << kwargs }) do
              assert_equal :already_green,
                           Hive::Babysitter::PrFixer.run(clean_pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
            end
          end
        end
      end
      assert_empty removed_labels
      assert_empty upserts
      assert_equal 1, read_events(project).count { |e| e["action"] == "pr-comment" }
    end
  end

  def test_already_green_never_clobbers_sweep_mode_cards
    with_tmp_dir do |dir|
      project = project_entry(dir)
      head_sha = "e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6"
      status = {
        "mergeable" => "MERGEABLE",
        "mergeStateStatus" => "CLEAN",
        "headRefOid" => head_sha,
        "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]
      }
      sweep_card = Hive::Babysitter::CommentCard.render_sweep(
        verdict: "UNSAFE_DEP",
        headline: "Needs maintainer review",
        summary: "Modifies release workflow",
        rows: [ [ "**CI checks**", "1/1 passed", "Blind spot" ] ],
        next_action: "Audit manually",
        head_sha: head_sha
      )
      flagged_pr = pr.merge("headRefOid" => head_sha, "labels" => [ { "name" => "babysitter/needs-human" } ])
      removed_labels = []
      upserts = []

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) {
          { id: 91, login: "hive-bot", body: sweep_card, legacy: false }
        }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :remove_label, lambda { |**kwargs|
            removed_labels << kwargs.fetch(:label)
            Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
          }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**kwargs) { upserts << kwargs }) do
              assert_equal :already_green,
                           Hive::Babysitter::PrFixer.run(flagged_pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
            end
          end
        end
      end

      assert_equal [ "babysitter/needs-human" ], removed_labels
      assert_empty upserts, "green repair pass must never overwrite a mode=sweep status card"

      # A transient GhError during status-card lookup on a labelled green PR
      # must fail gracefully (still removing the stale label without crashing).
      removed_labels.clear
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) {
          raise Hive::GhError, "transient comment lookup error"
        }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :remove_label, lambda { |**kwargs|
            removed_labels << kwargs.fetch(:label)
            Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
          }) do
            assert_equal :already_green,
                         Hive::Babysitter::PrFixer.run(flagged_pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
          end
        end
      end
      assert_equal [ "babysitter/needs-human" ], removed_labels
    end
  end

  def test_already_green_healthy_pr_in_real_git_repo_makes_zero_comment_or_label_api_calls
    with_tmp_git_repo do |dir|
      run!("git", "-C", dir, "remote", "add", "origin", "https://github.com/acme/demo.git")
      project = project_entry(dir)
      status = {
        "mergeable" => "MERGEABLE", "mergeStateStatus" => "CLEAN",
        "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]
      }
      gh_calls = []

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
        with_replaced_singleton_method(Hive::Gh, :capture3, ->(*cmd, **_k) { gh_calls << cmd; flunk "unexpected gh/git call: #{cmd.inspect}" }) do
          assert_equal :already_green,
                       Hive::Babysitter::PrFixer.run(pr.merge("labels" => []), project, cfg, dry_run: false, logger: nil, inflight: Set.new)
        end
      end
      assert_empty gh_calls

      # Legacy events.jsonl history (pr-comment without verdict) triggers one
      # lookup & in-place upgrade, even when labels=[] and an unreadable/corrupt
      # line precedes it; then the next tick returns to zero API calls.
      events_path = File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")
      File.open(events_path, "a") do |f|
        f.puts "not-json"
        f.puts JSON.generate("pr" => 42, "action" => "pr-comment", "outcome" => "success")
      end
      legacy = "old give up\n\n<!-- hive-babysitter:give-up:2026-10-01T12:00:00Z -->"
      upgraded = []
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) {
          { id: 12, login: "hive-bot", body: legacy, legacy: true }
        }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |**kwargs|
            upgraded << kwargs
            Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :updated, comment_id: 12, stdout: "", stderr: "")
          }) do
            assert_equal :already_green,
                         Hive::Babysitter::PrFixer.run(pr.merge("labels" => []), project, cfg, dry_run: false, logger: nil, inflight: Set.new)
          end
        end
      end
      assert_equal 1, upgraded.size
      assert Hive::Babysitter::CommentCard.resolved_card?(upgraded.first.fetch(:body))

      # Unreadable events.jsonl fails closed to false without raising.
      fixer = Hive::Babysitter::PrFixer.new(pr.merge("labels" => []), project, cfg, dry_run: false, logger: nil, inflight: Set.new)
      with_replaced_singleton_method(File, :open, ->(*) { raise Errno::EACCES, "denied" }) do
        refute fixer.send(:unresolved_local_card_history?)
      end
    end
  end

  def test_give_up_multibyte_utf8_errors_at_500_byte_boundary_emit_valid_json_without_aborting
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      multibyte_err = ("a" * 499) + "\u{1F534} trailing"
      comment_calls = 0

      stub_non_green_context(project, worktree_path) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_a, **_k) { { status: :error, final_message: "red" } }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, ->(*_a, **_k) {
            Hive::Gh::PushResult.new(success: false, stdout: "", stderr: multibyte_err)
          }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |**_k|
              comment_calls += 1
              Hive::Babysitter::GhOps::CommentResult.new(success: false, action: :failed, comment_id: nil, stdout: "", stderr: multibyte_err)
            }) do
              assert_equal :failure, Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
            end
          end
        end
      end

      assert_equal 1, comment_calls, "multibyte UTF-8 label error must not abort give_up before comment upsert"
      events = read_events(project)
      label_ev = events.find { |e| e["action"] == "label-apply" }
      comment_ev = events.find { |e| e["action"] == "pr-comment" }
      assert_equal "a" * 499, label_ev.fetch("message")
      assert_equal "a" * 499, comment_ev.fetch("message")
      assert events.any? { |e| e["action"] == "give-up" && e["outcome"] == "failure" }
    end
  end

  def test_already_green_stays_silent_when_healthy_or_pending_and_clears_orphan_label_without_posting
    with_tmp_dir do |dir|
      project = project_entry(dir)
      green_status = {
        "mergeable" => "MERGEABLE", "mergeStateStatus" => "CLEAN",
        "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "SUCCESS" } ]
      }
      pending_status = {
        "mergeable" => "MERGEABLE", "mergeStateStatus" => "CLEAN",
        "statusCheckRollup" => [ { "name" => "ci", "status" => "IN_PROGRESS" } ]
      }
      removed_labels = []
      upserts = []

      # 1. Clean PR with no card and no label: 100% silent.
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { green_status }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) { nil }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :remove_label, ->(**k) { removed_labels << k }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**k) { upserts << k }) do
              assert_equal :already_green,
                           Hive::Babysitter::PrFixer.run(pr.merge("labels" => []), project, cfg, dry_run: false, logger: nil, inflight: Set.new)
            end
          end
        end
      end
      assert_empty removed_labels
      assert_empty upserts

      # 2. Pending checks: must NOT prematurely resolve card or clear label.
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { pending_status }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) { flunk "must not resolve while pending" }) do
          assert_equal :already_green,
                       Hive::Babysitter::PrFixer.run(
                         pr.merge("labels" => [ "babysitter/needs-human" ]),
                         project, cfg, dry_run: false, logger: nil, inflight: Set.new
                       )
        end
      end

      # 3. Orphan needs-human label without existing card: removes label, never creates a new card.
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { green_status }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) { nil }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :remove_label, lambda { |**k|
            removed_labels << k.fetch(:label)
            Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
          }) do
            with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, ->(**k) { upserts << k }) do
              assert_equal :already_green,
                           Hive::Babysitter::PrFixer.run(
                             pr.merge("labels" => [ "babysitter/needs-human" ]),
                             project, cfg, dry_run: false, logger: nil, inflight: Set.new
                           )
            end
          end
        end
      end
      assert_equal [ "babysitter/needs-human" ], removed_labels
      assert_empty upserts, "must never create a brand-new READY_TO_MERGE card when no prior card existed"
    end
  end

  def test_fork_pr_labels_and_upserts_explanation_card
    with_tmp_dir do |dir|
      project = project_entry(dir)
      status = { "mergeable" => "CONFLICTING", "headRefOid" => "f" * 40, "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "FAILURE" } ] }
      fork_pr = pr.merge("isCrossRepository" => true)
      labels = []
      upserts = []

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
        with_replaced_singleton_method(Hive::Babysitter::GhOps, :add_label, lambda { |*args, **_k|
          labels << args
          Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
        }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |**kwargs|
            upserts << kwargs
            Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :created, comment_id: 5, stdout: "", stderr: "")
          }) do
            assert_equal :fork_pr, Hive::Babysitter::PrFixer.run(fork_pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
          end
        end
      end

      assert_equal 1, labels.size
      assert_equal 1, upserts.size
      body = upserts.first.fetch(:body)
      assert Hive::Babysitter::CommentCard.babysitter_card?(body)
      assert_includes body, "Fork PR requires contributor update"
      assert_includes body, "`fork_pr`"
      events = read_events(project)
      assert events.any? { |e| e["action"] == "label-apply" && e["outcome"] == "success" }
      assert events.any? { |e| e["action"] == "pr-comment" && e["outcome"] == "success" }
      assert events.any? { |e| e["action"] == "skipped" && e["outcome"] == "fork_pr" }
    end
  end

  def test_rebase_conflict_upserts_explanation_card_and_avoids_repeat_churn_for_same_head
    with_tmp_dir do |dir|
      project = project_entry(dir)
      worktree_path = File.join(dir, "wt")
      FileUtils.mkdir_p(worktree_path)
      head_sha = "c" * 40
      status = green_behind_status.merge("headRefOid" => head_sha)
      upserts = []
      materializations = 0

      # Tick 1: hits rebase conflict -> upserts explanation card.
      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) { nil }) do
            with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, lambda { |_proj, _pr|
              materializations += 1
              WorktreeResult.new(path: worktree_path, branch: "feature")
            }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :rebase_onto_base, lambda { |*_a, **_k|
                Hive::Babysitter::GhOps::RebaseResult.new(status: :conflict, stdout: "CONFLICT in a.rb", stderr: "")
              }) do
                with_replaced_singleton_method(Hive::Babysitter::GhOps, :upsert_pr_comment, lambda { |**kwargs|
                  upserts << kwargs
                  Hive::Babysitter::GhOps::CommentResult.new(success: true, action: :created, comment_id: 9, stdout: "", stderr: "")
                }) do
                  assert_equal :rebase_conflict,
                               Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
                end
              end
            end
          end
        end
      end

      assert_equal 1, materializations
      assert_equal 1, upserts.size
      conflict_card = upserts.first.fetch(:body)
      assert Hive::Babysitter::CommentCard.rebase_conflict_for_head?(conflict_card, head_sha)
      assert_includes conflict_card, "CONFLICT in a.rb"

      # Tick 2: same head_sha already has rebase_conflict card -> skips materialize & rebase!
      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) {
            { id: 9, login: "hive-bot", body: conflict_card, legacy: false }
          }) do
            with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(*_a) {
              flunk "must not re-materialize same conflicting head"
            }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :rebase_onto_base, ->(*_a, **_k) {
                flunk "must not re-rebase same conflicting head"
              }) do
                assert_equal :rebase_conflict,
                             Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
              end
            end
          end
        end
      end
      events = read_events(project)
      assert events.any? { |e| e["action"] == "rebase" && e["outcome"] == "conflict" && e["reason"] == "rebase_conflict_already_reported" }

      # Tick 3: new commit (different head_sha) re-triggers auto-rebase normally.
      new_status = green_behind_status.merge("headRefOid" => "d" * 40)
      rebased = false
      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { new_status }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, ->(**_k) {
            { id: 9, login: "hive-bot", body: conflict_card, legacy: false }
          }) do
            with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(*_a) {
              WorktreeResult.new(path: worktree_path, branch: "feature")
            }) do
              with_replaced_singleton_method(Hive::Babysitter::GhOps, :rebase_onto_base, lambda { |*_a, **_k|
                rebased = true
                Hive::Babysitter::GhOps::RebaseResult.new(status: :success, stdout: "", stderr: "")
              }) do
                with_replaced_singleton_method(Hive::Babysitter::GhOps, :force_push_with_lease, ->(*_a, **_k) {
                  Hive::Gh::PushResult.new(success: true, stdout: "", stderr: "")
                }) do
                  assert_equal :rebased,
                               Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
                end
              end
            end
          end
        end
      end
      assert rebased, "a new PR head SHA must re-trigger auto-rebase"
    end
  end

  def test_shutdown_after_rebase_card_lookup_prevents_materialization
    with_tmp_dir do |dir|
      project = project_entry(dir)
      Hive::Babysitter::Events.emit(
        project: project, pr: 42, action: "pr-comment", outcome: "success", verdict: "NEEDS_POLISH"
      )
      status = green_behind_status
      admission_open = true
      materialized = false
      with_safe_changed_files do
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::GhOps, :find_status_comment, lambda { |**_k|
            admission_open = false
            nil
          }) do
            with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(*_a) { materialized = true }) do
              outcome = Hive::Babysitter::PrFixer.run(
                pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new,
                admission_open: -> { admission_open }
              )
              assert_equal :shutdown, outcome
            end
          end
        end
      end
      refute materialized
    end
  end

  def test_auto_rebase_suppressed_for_unsafe_dep_sensitive_and_tag_only_workflows
    with_tmp_dir do |dir|
      project = project_entry(dir)
      FileUtils.mkdir_p(File.join(dir, ".github", "workflows"))
      File.write(File.join(dir, ".github", "workflows", "tag-only.yml"), "name: Tag\non:\n  push:\n    tags: ['v*']\n")
      status = green_behind_status

      [
        [ pr.merge("author" => { "login" => "dependabot[bot]" }), [ ".github/workflows/release.yml" ] ],
        [ pr, [ ".github/workflows/tag-only.yml" ] ],
        [ pr, [ ".github/actions/install-cosign/action.yml" ] ]
      ].each do |candidate_pr, files|
        materialized = false
        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
          with_replaced_singleton_method(Hive::Gh, :pr_changed_files, ->(*_a, **_k) { files }) do
            with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(*_a) { materialized = true }) do
              outcome = Hive::Babysitter::PrFixer.run(candidate_pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
              assert_equal :unsafe_dep, outcome
            end
          end
        end
        refute materialized, "UNSAFE_DEP PR touching #{files.inspect} must never materialize or auto-rebase"
      end

      events = read_events(project)
      assert_equal 3, events.count { |e| e["action"] == "skipped" && e["outcome"] == "unsafe_dep" && e["reason"] == "auto_rebase_suppressed" }

      # Shutdown right after changed-files lookup prevents worktree materialization
      admission_open = true
      materialized = false
      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
        with_replaced_singleton_method(Hive::Gh, :pr_changed_files, lambda { |*_a, **_k|
          admission_open = false
          [ "lib/safe.rb" ]
        }) do
          with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(*_a) { materialized = true }) do
            outcome = Hive::Babysitter::PrFixer.run(
              pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new,
              admission_open: -> { admission_open }
            )
            assert_equal :shutdown, outcome
          end
        end
      end
      refute materialized
    end
  end

  def test_action_required_and_startup_failure_trigger_repair
    %w[ACTION_REQUIRED STARTUP_FAILURE].each do |conclusion|
      with_tmp_dir do |dir|
        project = project_entry(dir)
        worktree_path = File.join(dir, "wt")
        FileUtils.mkdir_p(worktree_path)
        status = { "mergeable" => "MERGEABLE", "statusCheckRollup" => [ { "name" => "ci", "conclusion" => conclusion } ] }
        context = Hive::Babysitter::ContextBuilder::Context.new(
          status_rollup: status, failing_jobs: [ { "name" => "ci", "log" => "blocked" } ],
          diff_stat: "", mergeable_state: "MERGEABLE", base_ref: "main", head_ref: "feature"
        )
        spawned = false

        with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(*_a, **_k) { status }) do
          with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(*_a) {
            WorktreeResult.new(path: worktree_path, branch: "feature")
          }) do
            with_replaced_singleton_method(Hive::Babysitter::ContextBuilder, :build, ->(**_k) { context }) do
              with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, ->(*_a, **_k) {
                spawned = true
                { status: :ok }
              }) do
                assert_equal :success, Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
              end
            end
          end
        end
        assert spawned, "#{conclusion} must not be treated as green"
      end
    end
  end

  def test_green_but_behind_auto_rebase_handles_changed_files_gh_error_cleanly
    with_tmp_dir do |dir|
      project = project_entry(dir)
      materialized = false
      status = green_behind_status

      with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_p, _n, **_k) { status }) do
        with_replaced_singleton_method(Hive::Gh, :pr_changed_files, ->(*_a, **_k) { raise Hive::GhError, "api 502" }) do
          with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(*_a) { materialized = true }) do
            outcome = Hive::Babysitter::PrFixer.run(pr, project, cfg, dry_run: false, logger: nil, inflight: Set.new)
            assert_equal :failure, outcome
          end
        end
      end

      refute materialized, "GhError during changed-files check must fail closed without materializing worktree"
      events = read_events(project)
      assert events.any? { |e| e["action"] == "rebase" && e["outcome"] == "gh-error" && e["message"] == "api 502" }
    end
  end

  def read_events(project)
    File.readlines(File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")).map { |line| JSON.parse(line) }
  end

  def stub_non_green_context(project, worktree_path, before_return: nil, mergeable: "CONFLICTING", failing_jobs: [])
    status = { "mergeable" => mergeable, "statusCheckRollup" => [ { "conclusion" => "FAILURE" } ] }
    context = Hive::Babysitter::ContextBuilder::Context.new(
      status_rollup: status,
      failing_jobs: failing_jobs,
      diff_stat: "README.md | 1 +",
      mergeable_state: mergeable,
      base_ref: "main",
      head_ref: "feature"
    )

    with_replaced_singleton_method(Hive::Gh, :pr_status_rollup, ->(_path, _number, **_kwargs) { status }) do
      with_replaced_singleton_method(Hive::Babysitter::Worktree, :materialize, ->(_project, _pr) { WorktreeResult.new(path: worktree_path, branch: "feature") }) do
        with_replaced_singleton_method(Hive::Babysitter::ContextBuilder, :build, lambda { |**_kwargs|
          before_return&.call
          context
        }) do
          yield
        end
      end
    end
  end
end
