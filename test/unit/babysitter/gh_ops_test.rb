require "test_helper"
require "hive/babysitter/gh_ops"

class BabysitterGhOpsTest < Minitest::Test
  include HiveTestHelper

  def test_force_push_uses_bare_force_with_lease_without_expected_oid
    status = Hive::Gh::CommandStatus.new(exitstatus: 0)
    captured = nil
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **kwargs|
      captured = [ cmd, kwargs ]
      [ "ok", "", status ]
    }) do
      result = Hive::Babysitter::GhOps.force_push_with_lease("/tmp/wt", "feature", cfg: {}, dry_run: false)
      assert result.success?
    end

    assert_equal %w[git push --force-with-lease origin HEAD:feature], captured.first
    assert_equal "/tmp/wt", captured.last.fetch(:chdir)
  end

  def test_force_push_uses_explicit_lease_when_expected_oid_present
    status = Hive::Gh::CommandStatus.new(exitstatus: 0)
    captured = nil
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **kwargs|
      captured = [ cmd, kwargs ]
      [ "ok", "", status ]
    }) do
      result = Hive::Babysitter::GhOps.force_push_with_lease("/tmp/wt", "feature", cfg: {}, dry_run: false, expected_oid: "abc123")
      assert result.success?
    end

    assert_equal %w[git push --force-with-lease=feature:abc123 origin HEAD:feature], captured.first
    assert_equal "/tmp/wt", captured.last.fetch(:chdir)
  end

  def test_force_push_treats_empty_expected_oid_as_bare_lease
    status = Hive::Gh::CommandStatus.new(exitstatus: 0)
    captured = nil
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      captured = cmd
      [ "ok", "", status ]
    }) do
      result = Hive::Babysitter::GhOps.force_push_with_lease("/tmp/wt", "feature", cfg: {}, dry_run: false, expected_oid: "")
      assert result.success?
    end

    assert_equal %w[git push --force-with-lease origin HEAD:feature], captured
  end

  def test_force_push_dry_run_skips_git
    called = false
    with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_kwargs) { called = true }) do
      result = Hive::Babysitter::GhOps.force_push_with_lease("/tmp/wt", "feature", cfg: {}, dry_run: true, expected_oid: "abc123")
      assert result.success?
    end
    refute called
  end

  def test_add_label_noops_when_label_already_present
    status = Hive::Gh::CommandStatus.new(exitstatus: 0)
    calls = []
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      calls << cmd
      [ '{"labels":[{"name":"babysitter/needs-human"}]}', "", status ]
    }) do
      result = Hive::Babysitter::GhOps.add_label("/tmp/wt", 42, "babysitter/needs-human", cfg: {}, dry_run: false)
      assert result.success?
      assert_equal "already labelled", result.stdout
    end
    assert_equal 1, calls.size
  end

  def test_add_give_up_label_provisions_repository_label_when_missing
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    missing = Hive::Gh::CommandStatus.new(exitstatus: 1)
    created = false
    commands = []

    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      commands << cmd
      case cmd[0, 3]
      when %w[gh label list]
        [ "", "", ok ]
      when %w[gh label create]
        created = true
        [ "created", "", ok ]
      when %w[gh pr view]
        [ '{"labels":[]}', "", ok ]
      when %w[gh pr edit]
        created ? [ "labelled", "", ok ] : [ "", "label not found", missing ]
      else
        flunk "unexpected command: #{cmd.inspect}"
      end
    }) do
      result = Hive::Babysitter::GhOps.add_label(
        "/tmp/wt",
        42,
        Hive::Babysitter::GhOps::GIVE_UP_LABEL,
        cfg: {},
        dry_run: false
      )
      assert result.success?
    end

    assert_includes commands,
                    [
                      "gh", "label", "list", "--search", "babysitter/needs-human",
                      "--limit", "100", "--json", "name"
                    ]
    assert_includes commands,
                    [
                      "gh", "label", "create", "babysitter/needs-human",
                      "--color", "D73A4A",
                      "--description", "Hive babysitter requires human intervention"
                    ]
  end

  def test_add_give_up_label_preserves_existing_repository_label
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    commands = []
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      commands << cmd
      case cmd[0, 3]
      when %w[gh pr view]
        [ '{"labels":[]}', "", ok ]
      when %w[gh label list]
        [ '[{"name":"Babysitter/Needs-Human"}]', "", ok ]
      when %w[gh pr edit]
        [ "labelled", "", ok ]
      else
        flunk "unexpected command: #{cmd.inspect}"
      end
    }) do
      result = Hive::Babysitter::GhOps.add_label(
        "/tmp/wt", 42, Hive::Babysitter::GhOps::GIVE_UP_LABEL, cfg: {}, dry_run: false
      )
      assert result.success?
    end
    refute commands.any? { |cmd| cmd[0, 3] == %w[gh label create] }
  end

  def test_add_give_up_label_stops_when_provisioning_fails
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    failed = Hive::Gh::CommandStatus.new(exitstatus: 1)
    commands = []
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      commands << cmd
      case cmd[0, 3]
      when %w[gh pr view]
        [ '{"labels":[]}', "", ok ]
      when %w[gh label list]
        [ "[]", "", ok ]
      else
        [ "", "forbidden", failed ]
      end
    }) do
      result = Hive::Babysitter::GhOps.add_label(
        "/tmp/wt", 42, Hive::Babysitter::GhOps::GIVE_UP_LABEL, cfg: {}, dry_run: false
      )
      refute result.success?
      assert_equal "forbidden", result.stderr
    end
    refute commands.any? { |cmd| cmd[0, 3] == %w[gh pr edit] }
  end

  def test_add_give_up_label_preserves_a_concurrently_created_label
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    failed = Hive::Gh::CommandStatus.new(exitstatus: 1)
    list_calls = 0
    commands = []
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      commands << cmd
      case cmd[0, 3]
      when %w[gh pr view]
        [ '{"labels":[]}', "", ok ]
      when %w[gh label list]
        list_calls += 1
        labels = list_calls == 1 ? "[]" : '[{"name":"babysitter/needs-human"}]'
        [ labels, "", ok ]
      when %w[gh label create]
        [ "", "label already exists", failed ]
      when %w[gh pr edit]
        [ "labelled", "", ok ]
      else
        flunk "unexpected command: #{cmd.inspect}"
      end
    }) do
      result = Hive::Babysitter::GhOps.add_label(
        "/tmp/wt", 42, Hive::Babysitter::GhOps::GIVE_UP_LABEL, cfg: {}, dry_run: false
      )
      assert result.success?
    end
    assert_equal 2, list_calls
    refute commands.flatten.include?("--force")
  end

  def test_add_give_up_label_returns_failure_when_provisioning_raises
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      next [ '{"labels":[]}', "", ok ] if cmd[0, 3] == %w[gh pr view]

      raise Hive::GhError, "network operation timed out"
    }) do
      result = Hive::Babysitter::GhOps.add_label(
        "/tmp/wt", 42, Hive::Babysitter::GhOps::GIVE_UP_LABEL, cfg: {}, dry_run: false
      )
      refute result.success?
      assert_equal "network operation timed out", result.stderr
    end
  end

  def test_ensure_give_up_label_rejects_invalid_catalogue_responses
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    failed = Hive::Gh::CommandStatus.new(exitstatus: 1)
    scenarios = [
      [ "", "forbidden", failed, /forbidden/ ],
      [ "{}", "", ok, /unexpected response/ ],
      [ "not json", "", ok, /invalid gh label list response/ ]
    ]

    scenarios.each do |stdout, stderr, status, expected_error|
      with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*_cmd, **_kwargs|
        [ stdout, stderr, status ]
      }) do
        result = Hive::Babysitter::GhOps.ensure_give_up_label("/tmp/wt", cfg: {})
        refute result.success?
        assert_match expected_error, result.stderr
      end
    end
  end

  def test_post_pr_comment_dry_run_skips_gh
    called = false
    with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_kwargs) { called = true }) do
      result = Hive::Babysitter::GhOps.post_pr_comment("/tmp/wt", 42, "body", cfg: {}, dry_run: true)
      assert result.success?
      assert_equal :dry_run, result.action
    end
    refute called
  end

  def test_viewer_login_resolves_caches_and_fails_closed
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    bad = Hive::Gh::CommandStatus.new(exitstatus: 1)
    identity = { "host" => "ghe.example.test", "repository" => "acme/demo" }
    calls = []
    cache = {}

    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **kwargs|
        calls << [ cmd, kwargs ]
        [ "hive-bot\n", "", ok ]
      }) do
        assert_equal "hive-bot", Hive::Babysitter::GhOps.viewer_login(repo_root: "/tmp/wt", cfg: {}, cache: cache)
        assert_equal "hive-bot", Hive::Babysitter::GhOps.viewer_login(repo_root: "/tmp/wt", cfg: {}, cache: cache)
      end
    end

    assert_equal 1, calls.size, "cached viewer_login must not re-query gh api user"
    assert_equal [ "gh", "api", "--hostname", "ghe.example.test", "user", "--jq", ".login // \"\"" ], calls.first.first
    assert_equal Hive::Babysitter::GhOps::VIEWER_LOGIN_MAX_BYTES, calls.first.last.fetch(:max_stdout_bytes)

    with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ "", "auth failed", bad ] }) do
      error = assert_raises(Hive::GhError) do
        Hive::Babysitter::GhOps.viewer_login(repo_root: "/tmp/wt", host: "github.com", cfg: {})
      end
      assert_includes error.message, "auth failed"
    end

    [ "   \n", "null\n", "bad user\n", "\xFF\xFE\n".b ].each do |invalid|
      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ invalid, "", ok ] }) do
        assert_raises(Hive::GhError) do
          Hive::Babysitter::GhOps.viewer_login(repo_root: "/tmp/wt", host: "github.com", cfg: {})
        end
      end
    end
  end

  def test_find_status_comment_paginates_ignores_spoofed_logins_and_prefers_v1_over_legacy
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    identity = { "host" => "github.com", "repository" => "acme/demo" }
    pr = { "number" => 42, "headRefName" => "feat", "baseRefName" => "main", "headRefOid" => "a" * 40 }
    status = { "mergeable" => "MERGEABLE", "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "FAILURE" } ] }
    v1_older = Hive::Babysitter::CommentCard.render_fork_pr(pr: pr, status: status, now: Time.utc(2026, 11, 27, 8, 0, 0))
    v1_newer = Hive::Babysitter::CommentCard.render_fork_pr(pr: pr, status: status, now: Time.utc(2026, 11, 27, 9, 0, 0))
    legacy = "old give up\n\n<!-- hive-babysitter:give-up:2026-10-01T12:00:00Z -->"

    page1 = (1..100).map { |i| { "id" => i, "login" => "other", "body" => "noise #{i}" } }
    page1[10] = { "id" => 11, "login" => "Hive-Bot", "body" => legacy }
    page2 = [
      { "id" => 101, "login" => "hive-bot", "body" => v1_older },
      { "id" => 102, "login" => "hive-bot", "body" => v1_newer },
      { "id" => 103, "login" => "attacker", "body" => v1_newer },
      { "id" => 104, "login" => nil, "body" => v1_newer },
      { "id" => 0, "login" => "hive-bot", "body" => v1_newer }
    ]
    paginated_stdout = "#{JSON.generate(page1)}\n\n#{JSON.generate(page2)}\n"

    captured_cmd = nil
    captured_kwargs = nil
    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **kwargs|
        if cmd.include?("user")
          [ "hive-bot\n", "", ok ]
        else
          captured_cmd = cmd
          captured_kwargs = kwargs
          [ paginated_stdout, "", ok ]
        end
      }) do
        found = Hive::Babysitter::GhOps.find_status_comment(repo_root: "/tmp/wt", pr_number: 42, cfg: {})
        assert_equal 102, found.fetch(:id)
        assert_equal false, found.fetch(:legacy)
        assert_equal v1_newer, found.fetch(:body)
      end
    end

    assert_includes captured_cmd, "--paginate"
    assert_includes captured_cmd, "repos/acme/demo/issues/42/comments?per_page=100"
    assert_equal Hive::Babysitter::GhOps::COMMENTS_MAX_BYTES, captured_kwargs.fetch(:max_stdout_bytes)

    # Falls back to latest viewer-owned legacy comment when no v=1 card exists;
    # ignores spoofed v=1 card from attacker.
    legacy_only = [
      { "id" => 20, "login" => "hive-bot", "body" => legacy },
      { "id" => 21, "login" => "attacker", "body" => v1_newer },
      { "id" => 22, "login" => "attacker", "body" => legacy }
    ]
    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ JSON.generate(legacy_only), "", ok ] }) do
        found = Hive::Babysitter::GhOps.find_status_comment(
          repo_root: "/tmp/wt", pr_number: 42, cfg: {}, viewer_login: "hive-bot"
        )
        assert_equal 20, found.fetch(:id)
        assert_equal true, found.fetch(:legacy)
      end
    end

    # Empty stdout returns nil.
    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ "", "", ok ] }) do
        assert_nil Hive::Babysitter::GhOps.find_status_comment(
          repo_root: "/tmp/wt", pr_number: 42, cfg: {}, viewer_login: "hive-bot"
        )
      end
    end

    # Pretty-printed multi-page JSON (e.g., GH_FORCE_TTY) with nested brackets,
    # escaped quotes/backslashes, and multi-byte UTF-8 parses cleanly.
    pretty_page1 = JSON.pretty_generate([
      { "id" => 1, "login" => "other", "body" => "brackets ] [ \"quoted\" \\\\ \u{1F7E2}" }
    ])
    pretty_page2 = JSON.pretty_generate([
      { "id" => 205, "login" => "hive-bot", "body" => v1_newer }
    ])
    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ "#{pretty_page1}\n#{pretty_page2}\n", "", ok ] }) do
        found = Hive::Babysitter::GhOps.find_status_comment(
          repo_root: "/tmp/wt", pr_number: 42, cfg: {}, viewer_login: "hive-bot".b
        )
        assert_equal 205, found.fetch(:id)
      end
    end
  end

  def test_find_status_comment_fails_closed_on_errors_and_invalid_payloads
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    bad = Hive::Gh::CommandStatus.new(exitstatus: 1)
    identity = { "host" => "github.com", "repository" => "acme/demo" }

    assert_raises(Hive::GhError) do
      Hive::Babysitter::GhOps.find_status_comment(repo_root: "/tmp/wt", pr_number: 0, cfg: {})
    end
    assert_raises(Hive::GhError) do
      Hive::Babysitter::GhOps.find_status_comment(repo_root: "/tmp/wt", pr_number: "42/evil", cfg: {})
    end

    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      [ "  ", "null" ].each do |bad_login|
        assert_raises(Hive::GhError) do
          Hive::Babysitter::GhOps.find_status_comment(repo_root: "/tmp/wt", pr_number: 42, cfg: {}, viewer_login: bad_login)
        end
      end

      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ "", "rate limited", bad ] }) do
        assert_raises(Hive::GhError) do
          Hive::Babysitter::GhOps.find_status_comment(repo_root: "/tmp/wt", pr_number: 42, cfg: {}, viewer_login: "hive-bot")
        end
      end

      [ "not json", "{\"message\":\"Not Found\"}", "[1, 2]", "[{\"id\":1", "[invalid]" ].each do |payload|
        with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ payload, "", ok ] }) do
          assert_raises(Hive::GhError) do
            Hive::Babysitter::GhOps.find_status_comment(repo_root: "/tmp/wt", pr_number: 42, cfg: {}, viewer_login: "hive-bot")
          end
        end
      end
    end
  end

  def test_upsert_pr_comment_posts_new_via_0600_tempfile_and_unlinks
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    identity = { "host" => "github.com", "repository" => "acme/demo" }
    pr = { "number" => 42, "headRefName" => "feat", "baseRefName" => "main", "headRefOid" => "a" * 40 }
    status = { "mergeable" => "MERGEABLE", "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "FAILURE" } ] }
    body = Hive::Babysitter::CommentCard.render_fork_pr(pr: pr, status: status, now: Time.utc(2026, 11, 27, 9, 0, 0))

    post_cmd = nil
    tempfile_path = nil
    tempfile_mode = nil
    tempfile_content = nil

    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_k|
        if cmd.include?("user")
          [ "hive-bot\n", "", ok ]
        elsif cmd.include?("--paginate")
          # Spoofed comment from another login must be ignored; POST new instead of PATCH.
          [ JSON.generate([ { "id" => 99, "login" => "attacker", "body" => body } ]), "", ok ]
        else
          post_cmd = cmd
          field_arg = cmd.last
          tempfile_path = field_arg.delete_prefix("body=@")
          tempfile_mode = File.stat(tempfile_path).mode & 0o777
          tempfile_content = File.read(tempfile_path)
          [ '{"id":555}', "", ok ]
        end
      }) do
        res = Hive::Babysitter::GhOps.upsert_pr_comment(
          repo_root: "/tmp/wt", pr_number: 42, body: body, cfg: {}, dry_run: false
        )
        assert res.success?
        assert_equal :created, res.action
        assert_equal 555, res.comment_id
        refute res.unchanged?
      end
    end

    assert_equal [ "gh", "api", "--hostname", "github.com", "-X", "POST", "repos/acme/demo/issues/42/comments", "-F", "body=@#{tempfile_path}" ],
                 post_cmd
    refute_includes post_cmd, "--body"
    assert_equal 0o600, tempfile_mode
    assert_equal body, tempfile_content
    refute File.exist?(tempfile_path), "comment body tempfile must be unlinked after gh api returns"
  end

  def test_upsert_pr_comment_skips_unchanged_patches_changed_and_upgrades_legacy
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    bad = Hive::Gh::CommandStatus.new(exitstatus: 1)
    identity = { "host" => "github.com", "repository" => "acme/demo" }
    pr = { "number" => 42, "headRefName" => "feat", "baseRefName" => "main", "headRefOid" => "a" * 40 }
    status = { "mergeable" => "MERGEABLE", "statusCheckRollup" => [ { "name" => "ci", "conclusion" => "FAILURE" } ] }
    card_t1 = Hive::Babysitter::CommentCard.render_fork_pr(pr: pr, status: status, now: Time.utc(2026, 11, 27, 9, 0, 0))
    card_t2 = Hive::Babysitter::CommentCard.render_fork_pr(pr: pr, status: status, now: Time.utc(2026, 11, 27, 10, 0, 0))
    resolved = Hive::Babysitter::CommentCard.render_resolved(pr: pr, status: status, now: Time.utc(2026, 11, 27, 11, 0, 0))
    legacy = "old give up\n\n<!-- hive-babysitter:give-up:2026-10-01T12:00:00Z -->"

    # 1. Unchanged head/verdict/content_hash short-circuits with ZERO write calls.
    write_calls = []
    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_k|
        if cmd.include?("--paginate")
          [ JSON.generate([ { "id" => 77, "login" => "hive-bot", "body" => card_t1 } ]), "", ok ]
        else
          write_calls << cmd
          [ "", "", ok ]
        end
      }) do
        res = Hive::Babysitter::GhOps.upsert_pr_comment(
          repo_root: "/tmp/wt", pr_number: 42, body: card_t2, cfg: {}, viewer_login: "hive-bot"
        )
        assert res.success?
        assert res.unchanged?
        assert_equal 77, res.comment_id
      end
    end
    assert_empty write_calls

    # 1b. Pre-fetched unchanged existing_comment short-circuits BEFORE repository_identity!
    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { flunk "must not resolve identity on unchanged card" }) do
      res = Hive::Babysitter::GhOps.upsert_pr_comment(
        repo_root: "/tmp/wt", pr_number: 42, body: card_t2, cfg: {},
        existing_comment: { id: 77, login: "hive-bot", body: card_t1, legacy: false }
      )
      assert res.success?
      assert res.unchanged?
      assert_equal 77, res.comment_id
    end

    # 2. Changed verdict PATCHes existing comment in place (also exercises pre-fetched existing_comment).
    patch_cmds = []
    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_k|
        patch_cmds << cmd
        [ "not-json-ok", "", ok ]
      }) do
        res = Hive::Babysitter::GhOps.upsert_pr_comment(
          repo_root: "/tmp/wt", pr_number: 42, body: resolved, cfg: {},
          existing_comment: { id: 77, login: "hive-bot", body: card_t1, legacy: false }
        )
        assert res.success?
        assert_equal :updated, res.action
        assert_equal 77, res.comment_id
      end
    end
    assert_equal 1, patch_cmds.size
    assert_includes patch_cmds.first, "PATCH"
    assert_includes patch_cmds.first, "repos/acme/demo/issues/comments/77"

    # 3. Legacy give-up comment upgrades in place via PATCH.
    legacy_patch = nil
    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_k|
        if cmd.include?("--paginate")
          [ JSON.generate([ { "id" => 88, "login" => "hive-bot", "body" => legacy } ]), "", ok ]
        else
          legacy_patch = cmd
          [ '{"id":88}', "", ok ]
        end
      }) do
        res = Hive::Babysitter::GhOps.upsert_pr_comment(
          repo_root: "/tmp/wt", pr_number: 42, body: card_t1, cfg: {}, viewer_login: "hive-bot"
        )
        assert res.success?
        assert_equal :updated, res.action
        assert_equal 88, res.comment_id
      end
    end
    assert_includes legacy_patch, "PATCH"
    assert_includes legacy_patch, "repos/acme/demo/issues/comments/88"

    # 4. Non-JSON POST stdout returns nil comment_id cleanly, non-zero exit returns :failed,
    # and GhError fails closed without POSTing.
    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ "plain-ok", "", ok ] }) do
        res = Hive::Babysitter::GhOps.upsert_pr_comment(
          repo_root: "/tmp/wt", pr_number: 42, body: card_t1, cfg: {}, existing_comment: nil
        )
        assert res.success?
        assert_nil res.comment_id
      end

      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ "", "forbidden", bad ] }) do
        res = Hive::Babysitter::GhOps.upsert_pr_comment(
          repo_root: "/tmp/wt", pr_number: 42, body: card_t1, cfg: {}, existing_comment: nil
        )
        refute res.success?
        assert_equal :failed, res.action
        assert_equal "forbidden", res.stderr
      end
    end

    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { raise Hive::GhError, "no origin" }) do
      res = Hive::Babysitter::GhOps.upsert_pr_comment(repo_root: "/tmp/wt", pr_number: 42, body: card_t1, cfg: {})
      refute res.success?
      assert_equal :failed, res.action
      assert_includes res.stderr, "no origin"
    end
  end

  def test_remove_label_handles_dry_run_success_404_and_errors
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    bad = Hive::Gh::CommandStatus.new(exitstatus: 1)
    identity = { "host" => "github.com", "repository" => "acme/demo" }

    called = false
    with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_a, **_k) { called = true }) do
      res = Hive::Babysitter::GhOps.remove_label(
        repo_root: "/tmp/wt", pr_number: 42, label: Hive::Babysitter::GhOps::GIVE_UP_LABEL, cfg: {}, dry_run: true
      )
      assert res.success?
    end
    refute called

    empty_res = Hive::Babysitter::GhOps.remove_label(repo_root: "/tmp/wt", pr_number: 42, label: "  ", cfg: {})
    refute empty_res.success?

    captured_cmd = nil
    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_k|
        captured_cmd = cmd
        [ "[]", "", ok ]
      }) do
        res = Hive::Babysitter::GhOps.remove_label(
          repo_root: "/tmp/wt", pr_number: 42, label: Hive::Babysitter::GhOps::GIVE_UP_LABEL, cfg: {}
        )
        assert res.success?
      end
    end
    assert_equal [
      "gh", "api", "--hostname", "github.com", "-X", "DELETE",
      "repos/acme/demo/issues/42/labels/babysitter%2Fneeds-human"
    ], captured_cmd

    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { identity }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ "", "gh: Label does not exist (HTTP 404)", bad ] }) do
        res = Hive::Babysitter::GhOps.remove_label(
          repo_root: "/tmp/wt", pr_number: 42, label: Hive::Babysitter::GhOps::GIVE_UP_LABEL, cfg: {}
        )
        assert res.success?
        assert_equal "label not present", res.stdout
      end

      [ "HTTP 403 Forbidden", "ssh: host not found", "gh: command not found" ].each do |error_output|
        with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ "", error_output, bad ] }) do
          res = Hive::Babysitter::GhOps.remove_label(
            repo_root: "/tmp/wt", pr_number: 42, label: Hive::Babysitter::GhOps::GIVE_UP_LABEL, cfg: {}
          )
          refute res.success?, "must not swallow non-404 error as label-not-present: #{error_output.inspect}"
          assert_includes res.stderr, error_output
        end
      end
    end

    with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(*_a, **_k) { raise Hive::GhError, "offline" }) do
      res = Hive::Babysitter::GhOps.remove_label(
        repo_root: "/tmp/wt", pr_number: 42, label: Hive::Babysitter::GhOps::GIVE_UP_LABEL, cfg: {}
      )
      refute res.success?
      assert_includes res.stderr, "offline"
    end
  end

  PUSH_URL = "https://github.com/o/r.git".freeze

  def test_rebase_onto_base_fetches_push_url_then_rebases_on_success
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    url = PUSH_URL
    commands = []
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      commands << cmd
      next [ "#{url}\n", "", ok ] if cmd[0, 3] == %w[git remote get-url]

      [ "ok", "", ok ]
    }) do
      result = Hive::Babysitter::GhOps.rebase_onto_base("/tmp/wt", "main", cfg: {}, dry_run: false)
      assert result.success?
      refute result.conflict?
    end

    assert_equal %w[git remote get-url --push origin], commands[0]
    assert_equal [ "git", "fetch", PUSH_URL, "main" ], commands[1], "fetches the resolved push URL, not bare origin"
    assert_equal %w[git rebase FETCH_HEAD], commands[2]
    assert_equal 3, commands.size, "no abort on a clean rebase"
  end

  def test_rebase_onto_base_falls_back_to_origin_when_push_url_unresolved
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    bad = Hive::Gh::CommandStatus.new(exitstatus: 1)
    commands = []
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      commands << cmd
      next [ "", "no such remote", bad ] if cmd[0, 3] == %w[git remote get-url]

      [ "ok", "", ok ]
    }) do
      result = Hive::Babysitter::GhOps.rebase_onto_base("/tmp/wt", "main", cfg: {}, dry_run: false)
      assert result.success?
    end

    assert_equal %w[git fetch origin main], commands[1], "falls back to bare origin"
    assert_equal %w[git rebase FETCH_HEAD], commands[2]
  end

  def test_rebase_onto_base_falls_back_to_origin_when_push_url_empty
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    commands = []
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      commands << cmd
      next [ "  \n", "", ok ] if cmd[0, 3] == %w[git remote get-url]

      [ "ok", "", ok ]
    }) do
      result = Hive::Babysitter::GhOps.rebase_onto_base("/tmp/wt", "main", cfg: {}, dry_run: false)
      assert result.success?
    end

    assert_equal %w[git fetch origin main], commands[1], "empty push URL falls back to bare origin"
  end

  def test_rebase_onto_base_aborts_and_reports_conflict_on_failure
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    bad = Hive::Gh::CommandStatus.new(exitstatus: 1)
    url = PUSH_URL
    commands = []
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      commands << cmd
      next [ "#{url}\n", "", ok ] if cmd[0, 3] == %w[git remote get-url]

      status = cmd[0, 2] == %w[git rebase] && cmd[2] != "--abort" ? bad : ok
      [ "out", "err", status ]
    }) do
      result = Hive::Babysitter::GhOps.rebase_onto_base("/tmp/wt", "main", cfg: {}, dry_run: false)
      assert result.conflict?
      refute result.success?
    end

    assert_equal %w[git rebase --abort], commands.last
  end

  def test_rebase_onto_base_reports_failure_when_fetch_fails
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    bad = Hive::Gh::CommandStatus.new(exitstatus: 1)
    url = PUSH_URL
    commands = []
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_kwargs|
      commands << cmd
      next [ "#{url}\n", "", ok ] if cmd[0, 3] == %w[git remote get-url]

      [ "out", "fetch boom", bad ]
    }) do
      result = Hive::Babysitter::GhOps.rebase_onto_base("/tmp/wt", "main", cfg: {}, dry_run: false)
      refute result.success?
      refute result.conflict?
      assert_equal :failure, result.status
    end

    assert_equal [ "git", "fetch", PUSH_URL, "main" ], commands.last
    assert_equal 2, commands.size, "stops after a failed fetch (push-url resolve + fetch)"
  end

  def test_rebase_onto_base_dry_run_skips_git
    called = false
    with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_kwargs) { called = true }) do
      result = Hive::Babysitter::GhOps.rebase_onto_base("/tmp/wt", "main", cfg: {}, dry_run: true)
      assert result.success?
    end
    refute called
  end

  def test_close_pr_never_passes_delete_branch_and_honors_dry_run_and_errors
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    bad = Hive::Gh::CommandStatus.new(exitstatus: 1)

    called = false
    with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { called = true }) do
      dry = Hive::Babysitter::GhOps.close_pr(repo_root: "/tmp/wt", pr_number: 42, cfg: {}, dry_run: true)
      assert dry.success?
      assert_includes dry.stdout, "dry-run"
    end
    refute called

    captured = nil
    with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **kwargs|
      captured = [ cmd, kwargs ]
      [ "Closed #42", "", ok ]
    }) do
      res = Hive::Babysitter::GhOps.close_pr(repo_root: "/tmp/wt", pr_number: 42, cfg: {}, dry_run: false)
      assert res.success?
    end
    assert_equal %w[gh pr close 42], captured.first
    refute_includes captured.first, "--delete-branch"
    refute_includes captured.first, "-d"
    assert_equal "/tmp/wt", captured.last.fetch(:chdir)

    with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { [ "", "forbidden", bad ] }) do
      failed = Hive::Babysitter::GhOps.close_pr(repo_root: "/tmp/wt", pr_number: 42, cfg: {}, dry_run: false)
      refute failed.success?
      assert_equal "forbidden", failed.stderr
    end

    with_replaced_singleton_method(Hive::Gh, :capture3, ->(*_cmd, **_k) { raise Hive::GhError, "timeout" }) do
      errored = Hive::Babysitter::GhOps.close_pr(repo_root: "/tmp/wt", pr_number: 42, cfg: {}, dry_run: false)
      refute errored.success?
      assert_equal "timeout", errored.stderr
    end

    invalid = Hive::Babysitter::GhOps.close_pr(repo_root: "/tmp/wt", pr_number: 0, cfg: {}, dry_run: false)
    refute invalid.success?
    assert_includes invalid.stderr, "pull request number"
  end

  def test_bot_account_and_pr_live_close_snapshot_classify_human_vs_bot_activity
    assert Hive::Babysitter::GhOps.bot_account?("dependabot[bot]")
    assert Hive::Babysitter::GhOps.bot_account?("app/renovate")
    assert Hive::Babysitter::GhOps.bot_account?("custom-ci", user_type: "Bot")
    refute Hive::Babysitter::GhOps.bot_account?("alice", user_type: "User")
    refute Hive::Babysitter::GhOps.bot_account?("")

    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    now = Time.utc(2026, 12, 5, 12, 0, 0)
    repo_id = { "host" => "github.com", "repository" => "acme/demo" }
    own_card = "<!-- hive-babysitter:status v=1 -->\ncard\n" \
               "<!-- hive-babysitter:meta head=#{'a' * 40} verdict=SUPERSEDED mode=sweep content_hash=1234567890ab updated_at=2026-12-05T11:00:00Z -->"

    pr_doc = {
      "state" => "open",
      "merged" => false,
      "html_url" => "https://github.com/acme/demo/pull/42",
      "created_at" => "2026-11-20T00:00:00Z",
      "updated_at" => "2026-12-05T11:00:00Z",
      "commits" => 2,
      "user" => { "login" => "dependabot[bot]", "type" => "Bot" },
      "head" => { "sha" => "a" * 40, "ref" => "dependabot/foo", "repo" => { "full_name" => "acme/demo" } },
      "base" => { "ref" => "main", "repo" => { "full_name" => "acme/demo" } },
      "labels" => [ { "name" => "dependencies" }, "  " ]
    }
    issue_comments = [
      # Viewer's own babysitter card MUST NOT count as human activity
      {
        "id" => 100, "login" => "operator", "user_type" => "User",
        "body" => own_card, "created_at" => "2026-12-04T00:00:00Z", "updated_at" => "2026-12-05T11:55:00Z"
      },
      # Bot comment excluded
      {
        "id" => 101, "login" => "codecov[bot]", "user_type" => "Bot",
        "body" => "coverage", "created_at" => "2026-12-05T11:00:00Z", "updated_at" => "2026-12-05T11:00:00Z"
      },
      # Viewer's ordinary human comment DOES count!
      {
        "id" => 102, "login" => "operator", "user_type" => "User",
        "body" => "Hold on, let me check this", "created_at" => "2026-12-01T10:00:00Z", "updated_at" => "2026-12-01T12:00:00Z"
      }
    ]
    reviews = [
      { "login" => "bot-reviewer", "user_type" => "Bot", "state" => "COMMENTED", "submitted_at" => "2026-12-05T11:00:00Z" },
      { "login" => "bob", "user_type" => "User", "state" => "COMMENTED", "submitted_at" => "2026-12-02T08:00:00Z" },
      { "login" => "carol", "user_type" => "User", "state" => "PENDING", "submitted_at" => nil }
    ]
    review_comments = [
      { "login" => "dave", "user_type" => "User", "created_at" => "2026-12-01T15:00:00Z", "updated_at" => "2026-12-01T16:00:00Z" }
    ]
    commits = [
      # Bot-authored + web-flow committer -> bot-only commit (excluded!)
      {
        "sha" => "1" * 40,
        "author_login" => "dependabot[bot]", "author_type" => "Bot",
        "committer_login" => "web-flow", "committer_type" => "User",
        "authored_at" => "2026-12-05T10:00:00Z", "committed_at" => "2026-12-05T10:00:00Z"
      },
      # Bot-authored + empty committer -> fail-closed as human activity (e.g. human rebased bot commit with unlinked email)!
      {
        "sha" => "2" * 40,
        "author_login" => "dependabot[bot]", "author_type" => "Bot",
        "committer_login" => nil, "committer_type" => nil,
        "authored_at" => "2026-12-05T09:00:00Z", "committed_at" => "2026-12-05T09:00:00Z"
      },
      # Human-authored commit
      {
        "sha" => "3" * 40,
        "author_login" => "eve", "author_type" => "User",
        "committer_login" => "web-flow", "committer_type" => "User",
        "authored_at" => "2026-11-30T00:00:00Z", "committed_at" => "2026-12-01T00:00:00Z"
      },
      # Unattributed author with human committer -> fail-closed as human activity!
      {
        "sha" => "4" * 40,
        "author_login" => nil, "author_type" => nil,
        "committer_login" => "alice", "committer_type" => "User",
        "authored_at" => "2026-11-30T00:00:00Z", "committed_at" => "2026-12-01T00:00:00Z"
      }
    ]

    capture_stub = lambda do |*cmd, **_k|
      endpoint = cmd.find { |token| token.start_with?("repos/") }
      case endpoint
      when "repos/acme/demo/pulls/42"
        [ JSON.generate(pr_doc), "", ok ]
      when "repos/acme/demo/issues/42/comments?per_page=100"
        [ JSON.generate(issue_comments), "", ok ]
      when "repos/acme/demo/pulls/42/reviews?per_page=100"
        [ JSON.generate(reviews), "", ok ]
      when "repos/acme/demo/pulls/42/comments?per_page=100"
        [ JSON.generate(review_comments), "", ok ]
      when "repos/acme/demo/pulls/42/commits?per_page=100"
        [ JSON.generate(commits), "", ok ]
      else
        [ "operator\n", "", ok ]
      end
    end

    snap = with_replaced_singleton_method(Hive::Gh, :repository_identity, ->(_p, **_k) { repo_id }) do
      with_replaced_singleton_method(Hive::Gh, :capture3, capture_stub) do
        Hive::Babysitter::GhOps.pr_live_close_snapshot(repo_root: "/tmp/wt", pr_number: 42, cfg: {}, now: now)
      end
    end

    assert_equal "OPEN", snap[:state]
    assert_equal "a" * 40, snap[:head_sha]
    assert_equal [ "dependencies" ], snap[:labels]
    assert_equal false, snap[:is_cross_repository]
    assert_equal false, snap[:commits_truncated]
    assert_equal 100, snap[:existing_status_comment][:id]
    assert_equal now, snap[:last_human_activity_at], "PENDING human review must register as active at now"
    kinds = snap[:human_activities].map { |a| [ a[:kind], a[:actor] ] }
    assert_includes kinds, [ :comment, "operator" ]
    assert_includes kinds, [ :review, "bob" ]
    assert_includes kinds, [ :review, "carol" ]
    assert_includes kinds, [ :review_comment, "dave" ]
    assert_includes kinds, [ :commit, "unattributed" ]
    assert_includes kinds, [ :commit, "eve" ]
    assert_includes kinds, [ :commit, "alice" ]
    refute kinds.any? { |_k, actor| actor == "dependabot[bot]" || actor == "codecov[bot]" || actor == "bot-reviewer" }
  end

  def test_pr_live_close_snapshot_handles_merged_fork_and_fails_closed_on_malformed_responses
    ok = Hive::Gh::CommandStatus.new(exitstatus: 0)
    bad = Hive::Gh::CommandStatus.new(exitstatus: 1)
    repo_id = { "host" => "github.com", "repository" => "acme/demo" }

    # Merged PR + cross-repo (deleted fork head.repo nil) + human PR creation
    merged_doc = {
      "state" => "closed",
      "merged" => true,
      "created_at" => "2026-11-25T00:00:00Z",
      "commits" => 5,
      "user" => { "login" => "alice", "type" => "User" },
      "head" => { "sha" => "b" * 40, "ref" => "feat/fork", "repo" => nil },
      "base" => { "ref" => "main", "repo" => { "full_name" => "acme/demo" } },
      "labels" => []
    }
    snap = with_replaced_singleton_method(Hive::Gh, :capture3, lambda { |*cmd, **_k|
      endpoint = cmd.find { |token| token.start_with?("repos/") }
      endpoint == "repos/acme/demo/pulls/7" ? [ JSON.generate(merged_doc), "", ok ] : [ "[]", "", ok ]
    }) do
      Hive::Babysitter::GhOps.pr_live_close_snapshot(
        repo_root: "/tmp/wt", pr_number: 7, cfg: {}, viewer_login: "bot", identity: repo_id
      )
    end
    assert_equal "MERGED", snap[:state]
    assert_equal true, snap[:is_cross_repository]
    assert_equal true, snap[:commits_truncated]
    assert_equal Time.utc(2026, 11, 25, 0, 0, 0), snap[:last_human_activity_at]

    # Fail-closed error cases
    error_cases = [
      [ ->(*_c, **_k) { [ "", "500 err", bad ] }, /gh api repos\/acme\/demo\/pulls\/7.*failed/ ],
      [ ->(*_c, **_k) { [ "{bad-json", "", ok ] }, /invalid GitHub pull request response/ ],
      [ ->(*_c, **_k) { [ "[]", "", ok ] }, /unexpected GitHub pull request response/ ],
      [ ->(*_c, **_k) { [ JSON.generate("head" => { "sha" => "a" * 40 }), "", ok ] }, /missing state/ ],
      [ ->(*_c, **_k) { [ JSON.generate("state" => "open", "head" => {}), "", ok ] }, /missing head sha/ ],
      [ lambda { |*cmd, **_k|
          endpoint = cmd.find { |token| token.start_with?("repos/") }
          if endpoint == "repos/acme/demo/pulls/7"
            doc_no_commits = merged_doc.reject { |k, _| k == "commits" }
            [ JSON.generate(doc_no_commits), "", ok ]
          else
            [ "[]", "", ok ]
          end
        }, /missing commits count/ ],
      [ lambda { |*cmd, **_k|
          endpoint = cmd.find { |token| token.start_with?("repos/") }
          if endpoint == "repos/acme/demo/pulls/7"
            [ JSON.generate(merged_doc.merge("commits" => -1)), "", ok ]
          else
            [ "[]", "", ok ]
          end
        }, /missing commits count/ ],
      [ lambda { |*cmd, **_k|
          endpoint = cmd.find { |token| token.start_with?("repos/") }
          if endpoint == "repos/acme/demo/pulls/7"
            [ JSON.generate(merged_doc.merge("created_at" => "")), "", ok ]
          else
            [ "[]", "", ok ]
          end
        }, /PR created_at timestamp: missing/ ],
      [ lambda { |*cmd, **_k|
          endpoint = cmd.find { |token| token.start_with?("repos/") }
          if endpoint == "repos/acme/demo/pulls/7"
            [ JSON.generate(merged_doc.merge("created_at" => "not-a-date")), "", ok ]
          else
            [ "[]", "", ok ]
          end
        }, /PR created_at timestamp/ ],
      [ lambda { |*cmd, **_k|
          endpoint = cmd.find { |token| token.start_with?("repos/") }
          case endpoint
          when "repos/acme/demo/pulls/7"
            [ JSON.generate(merged_doc), "", ok ]
          when "repos/acme/demo/issues/7/comments?per_page=100"
            [ JSON.generate([ { "id" => 1, "login" => "alice", "user_type" => "User", "body" => "hi", "created_at" => nil, "updated_at" => nil } ]), "", ok ]
          else
            [ "[]", "", ok ]
          end
        }, /issue comment timestamp: missing/ ],
      [ lambda { |*cmd, **_k|
          endpoint = cmd.find { |token| token.start_with?("repos/") }
          case endpoint
          when "repos/acme/demo/pulls/7"
            [ JSON.generate(merged_doc), "", ok ]
          when "repos/acme/demo/issues/7/comments?per_page=100"
            [ JSON.generate([ { "id" => 1, "login" => "alice", "user_type" => "User", "body" => "hi", "created_at" => "bad-ts" } ]), "", ok ]
          else
            [ "[]", "", ok ]
          end
        }, /issue comment timestamp/ ]
    ]

    error_cases.each do |stub, pattern|
      err = assert_raises(Hive::GhError) do
        with_replaced_singleton_method(Hive::Gh, :capture3, stub) do
          Hive::Babysitter::GhOps.pr_live_close_snapshot(
            repo_root: "/tmp/wt", pr_number: 7, cfg: {}, viewer_login: "bot", identity: repo_id
          )
        end
      end
      assert_match pattern, err.message
    end
  end
end
