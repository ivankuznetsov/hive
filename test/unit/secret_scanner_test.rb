require "test_helper"
require "hive/secret_scanner"
require "hive/gh"

class SecretScannerTest < Minitest::Test
  include HiveTestHelper

  def test_text_scan_detects_a_secret_after_four_megabytes_without_echoing_it
    assert Hive::SecretScanner.match?("ordinary text\n" * 400_000 + token)
    refute Hive::SecretScanner.match?("operator.password = password\n", path: "setup.rb")
    assert Hive::SecretScanner.match?("\0#{token}\0", path: "screenshot.png")
  end

  def test_missing_scanner_is_unavailable_not_clean
    with_replaced_singleton_method(Open3, :capture3, ->(*) { raise Errno::ENOENT }) do
      error = assert_raises(Hive::SecretScanner::Unavailable) { Hive::SecretScanner.match?(token) }
      refute_includes error.message, token
    end
  end

  def test_scanner_errors_and_malformed_reports_fail_closed_without_echoing_output
    secret = token
    [ [ 1, token ], [ 0, "not json" ], [ 0, "{}" ], [ 42, "[]" ], [ 42, "[{}]" ], [ 42, "[null]" ] ].each do |code, output|
      status = Hive::Gh::CommandStatus.new(exitstatus: code)
      with_replaced_singleton_method(Open3, :capture3, ->(*) { [ output, secret, status ] }) do
        error = assert_raises(Hive::SecretScanner::Unavailable) { Hive::SecretScanner.scan("test") }
        refute_includes error.message, token
      end
    end
  end

  def test_git_scan_covers_removed_secrets_and_ignores_repository_suppressions
    with_tmp_dir do |repo|
      run!("git", "init", "-b", "main", "--quiet", repo)
      run!("git", "-C", repo, "config", "user.name", "Test")
      run!("git", "-C", repo, "config", "user.email", "test@example.com")
      File.write(File.join(repo, "base.txt"), "base\n")
      base = commit(repo)
      File.write(File.join(repo, "secret.txt"), "token=#{token} # betterleaks:allow\n")
      File.write(File.join(repo, ".betterleaks.toml"), "prefilter = 'true'\n")
      leaked = commit(repo)
      File.write(File.join(repo, ".betterleaksignore"), "#{leaked}:secret.txt:github-pat:1\n")
      File.write(File.join(repo, "secret.txt"), "removed\n")
      File.binwrite(File.join(repo, "image.png"), "\0#{token}\0")
      head = commit(repo)

      assert Hive::SecretScanner.git_match?(repo, base_oid: base, head_oid: head)
      assert Hive::SecretScanner.git_match?(repo, base_oid: leaked, head_oid: head),
             "binary-only additions must be scanned even when image files are normally skipped"
      refute Hive::SecretScanner.git_match?(repo, base_oid: head, head_oid: head)
      assert_raises(Hive::SecretScanner::Unavailable) do
        Hive::SecretScanner.git_match?(repo, base_oid: "f" * 40, head_oid: head)
      end
      assert_raises(Hive::SecretScanner::Unavailable) do
        Hive::SecretScanner.git_match?(repo, base_oid: "--help", head_oid: head)
      end
    end
  end

  def test_operator_can_allow_one_exact_git_finding_without_disabling_detection
    with_tmp_dir do |repo|
      run!("git", "init", "-b", "main", "--quiet", repo)
      run!("git", "-C", repo, "config", "user.name", "Test")
      run!("git", "-C", repo, "config", "user.email", "test@example.com")
      File.write(File.join(repo, "base.txt"), "base\n")
      base = commit(repo)
      File.write(File.join(repo, "fixture.txt"), "token=#{token}\n")
      first = commit(repo)
      with_tmp_dir do |policy|
        with_replaced_singleton_method(Hive::Paths, :config_home, -> { policy }) do
          hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: first)
          assert_equal 1, hits.length
          File.write(File.join(policy, "betterleaks.ignore"), hits.first.fetch(:fingerprint) + "\n")
          refute Hive::SecretScanner.git_match?(repo, base_oid: base, head_oid: first)
          File.write(File.join(repo, "another.txt"), "token=#{token}\n")
          second = commit(repo)
          assert Hive::SecretScanner.git_match?(repo, base_oid: base, head_oid: second)
        end
      end
    end
  end

  def test_upstream_content_merged_into_the_task_branch_is_not_reattributed_to_the_task
    with_task_repo do |repo, base|
      upstream_fixture(repo)
      run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")
      head = merge_upstream(repo)

      assert Hive::SecretScanner.git_match?(repo, base_oid: base, head_oid: head),
             "the unscoped history scan re-attributes upstream fixtures to the merge commit"
      assert_empty Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: head, upstream_branch: "main")
      assert_empty Hive::SecretScanner.git_findings(repo, base_oid: merge_base(repo, head), head_oid: head,
                                                    upstream_branch: "main")
    end
  end

  def test_task_commit_secret_is_reported_after_merging_upstream
    with_task_repo do |repo, base|
      upstream_fixture(repo)
      File.write(File.join(repo, "task.txt"), "token=#{other_token}\n")
      task_commit = commit(repo)
      head = merge_upstream(repo)

      hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: head, upstream_branch: "main")
      assert_equal 1, hits.length
      assert_equal "task.txt", hits.first.fetch(:path)
      assert hits.first.fetch(:fingerprint).start_with?("#{task_commit}:"),
             "the finding must remain attributed to the introducing task commit, not the merge commit"
      assert hits.none? { |hit| hit.key?(:commit) }
    end
  end

  def test_operator_ignored_task_finding_stays_ignored_across_upstream_merges_and_incremental_scans
    with_task_repo do |repo, base|
      File.write(File.join(repo, "fixture.txt"), "token=#{token}\n")
      ignored_commit = commit(repo)

      with_tmp_dir do |policy|
        with_replaced_singleton_method(Hive::Paths, :config_home, -> { policy }) do
          hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: ignored_commit, upstream_branch: "main")
          assert_equal 1, hits.length
          File.write(File.join(policy, "betterleaks.ignore"), "#{hits.first.fetch(:fingerprint)}\n")

          run!("git", "-C", repo, "checkout", "--quiet", "main")
          File.write(File.join(repo, "upstream1.txt"), "upstream 1\n")
          commit(repo)
          run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")
          run!("git", "-C", repo, "checkout", "--quiet", "task")
          first_merge = merge_upstream(repo)

          run!("git", "-C", repo, "checkout", "--quiet", "main")
          File.write(File.join(repo, "upstream2.txt"), "upstream 2\n")
          commit(repo)
          run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")
          run!("git", "-C", repo, "checkout", "--quiet", "task")
          second_merge = merge_upstream(repo)

          assert_empty Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: second_merge,
                                                        upstream_branch: "main")
          assert_empty Hive::SecretScanner.git_findings(repo, base_oid: merge_base(repo, second_merge),
                                                        head_oid: second_merge, upstream_branch: "main")
          assert_empty Hive::SecretScanner.git_findings(repo, base_oid: ignored_commit, head_oid: first_merge,
                                                        upstream_branch: "main"),
                       "incremental published_head..HEAD scan must honor the ancestor task commit exception"
          assert_empty Hive::SecretScanner.git_findings(repo, base_oid: first_merge, head_oid: second_merge,
                                                        upstream_branch: "main")
          assert_empty Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: second_merge)
        end
      end
    end
  end

  def test_operator_ignored_task_finding_survives_clean_three_way_merge_of_same_file
    with_task_repo do |repo, base|
      File.write(File.join(repo, "shared.txt"), (1..12).map { |n| "line #{n}\n" }.join)
      shared_base = commit(repo)
      run!("git", "-C", repo, "checkout", "--quiet", "main")
      run!("git", "-C", repo, "merge", "--ff-only", "--quiet", "task")
      run!("git", "-C", repo, "checkout", "--quiet", "task")

      lines = File.readlines(File.join(repo, "shared.txt"))
      lines[10] = "token=#{token}\n"
      File.write(File.join(repo, "shared.txt"), lines.join)
      ignored_commit = commit(repo)

      with_tmp_dir do |policy|
        with_replaced_singleton_method(Hive::Paths, :config_home, -> { policy }) do
          hits = Hive::SecretScanner.git_findings(repo, base_oid: shared_base, head_oid: ignored_commit,
                                                  upstream_branch: "main")
          assert_equal 1, hits.length
          File.write(File.join(policy, "betterleaks.ignore"), "#{hits.first.fetch(:fingerprint)}\n")

          run!("git", "-C", repo, "checkout", "--quiet", "main")
          upstream_lines = File.readlines(File.join(repo, "shared.txt"))
          upstream_lines.unshift("inserted upstream header 1\n", "inserted upstream header 2\n")
          File.write(File.join(repo, "shared.txt"), upstream_lines.join)
          commit(repo)
          run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")
          run!("git", "-C", repo, "checkout", "--quiet", "task")
          merged = merge_upstream(repo)

          assert_empty Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: merged,
                                                        upstream_branch: "main")
          assert_empty Hive::SecretScanner.git_findings(repo, base_oid: merge_base(repo, merged), head_oid: merged,
                                                        upstream_branch: "main")
        end
      end
    end
  end

  def test_merge_commit_reports_different_secret_extra_occurrence_moved_path_and_reintroduction
    # 1. Different secret (different sha256 and different rule) at the same path as an operator-ignored finding
    with_task_repo do |repo, base|
      File.write(File.join(repo, "shared.txt"), "token=#{token}\n")
      ignored_commit = commit(repo)
      with_tmp_dir do |policy|
        with_replaced_singleton_method(Hive::Paths, :config_home, -> { policy }) do
          hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: ignored_commit)
          File.write(File.join(policy, "betterleaks.ignore"), "#{hits.first.fetch(:fingerprint)}\n")

          run!("git", "-C", repo, "checkout", "--quiet", "main")
          File.write(File.join(repo, "shared.txt"), "upstream side\n")
          commit(repo)
          run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")
          run!("git", "-C", repo, "checkout", "--quiet", "task")
          _out, _err, status = Open3.capture3("git", "-C", repo, "merge", "--no-edit", "main")
          refute status.success?
          File.write(File.join(repo, "shared.txt"), "token=#{token}\nother=#{other_token}\naws_key=#{generic_key}\n")
          merged = commit(repo)

          merged_hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: merged,
                                                         upstream_branch: "main")
          refute_empty merged_hits
          assert_equal [ Digest::SHA256.hexdigest(other_token), Digest::SHA256.hexdigest(generic_key) ].sort,
                       merged_hits.map { |hit| hit.fetch(:sha256) }.uniq.sort
          assert_equal %w[generic-api-key github-pat],
                       merged_hits.map { |hit| hit.fetch(:name) }.uniq.sort
        end
      end
    end

    # 2. Extra occurrence of the exact same ignored secret added in the same file during merge
    with_task_repo do |repo, base|
      File.write(File.join(repo, "shared.txt"), "token=#{token}\n")
      ignored_commit = commit(repo)
      with_tmp_dir do |policy|
        with_replaced_singleton_method(Hive::Paths, :config_home, -> { policy }) do
          hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: ignored_commit)
          File.write(File.join(policy, "betterleaks.ignore"), "#{hits.first.fetch(:fingerprint)}\n")

          run!("git", "-C", repo, "checkout", "--quiet", "main")
          File.write(File.join(repo, "shared.txt"), "upstream side\n")
          commit(repo)
          run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")
          run!("git", "-C", repo, "checkout", "--quiet", "task")
          _out, _err, status = Open3.capture3("git", "-C", repo, "merge", "--no-edit", "main")
          refute status.success?
          File.write(File.join(repo, "shared.txt"), "token=#{token}\nduplicate=#{token}\n")
          merged = commit(repo)

          merged_hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: merged,
                                                         upstream_branch: "main")
          refute_empty merged_hits
          assert_equal [ "shared.txt" ], merged_hits.map { |hit| hit.fetch(:path) }.uniq
        end
      end
    end

    # 3. Same secret copied/moved to a different path in the merge commit
    with_task_repo do |repo, base|
      File.write(File.join(repo, "fixture.txt"), "token=#{token}\n")
      ignored_commit = commit(repo)
      with_tmp_dir do |policy|
        with_replaced_singleton_method(Hive::Paths, :config_home, -> { policy }) do
          hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: ignored_commit)
          File.write(File.join(policy, "betterleaks.ignore"), "#{hits.first.fetch(:fingerprint)}\n")

          run!("git", "-C", repo, "checkout", "--quiet", "main")
          File.write(File.join(repo, "upstream.txt"), "upstream\n")
          commit(repo)
          run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")
          run!("git", "-C", repo, "checkout", "--quiet", "task")
          run!("git", "-C", repo, "merge", "--no-commit", "--no-ff", "--quiet", "main")
          File.write(File.join(repo, "moved.txt"), "token=#{token}\n")
          merged = commit(repo)

          merged_hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: merged,
                                                         upstream_branch: "main")
          assert_equal [ "moved.txt" ], merged_hits.map { |hit| hit.fetch(:path) }.uniq
        end
      end
    end

    # 4. Deleted operator-ignored secret re-introduced by merge commit
    with_task_repo do |repo, base|
      File.write(File.join(repo, "ephemeral.txt"), "token=#{token}\n")
      ignored_commit = commit(repo)
      File.delete(File.join(repo, "ephemeral.txt"))
      commit(repo)
      with_tmp_dir do |policy|
        with_replaced_singleton_method(Hive::Paths, :config_home, -> { policy }) do
          hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: ignored_commit)
          File.write(File.join(policy, "betterleaks.ignore"), "#{hits.first.fetch(:fingerprint)}\n")

          run!("git", "-C", repo, "checkout", "--quiet", "main")
          File.write(File.join(repo, "upstream.txt"), "upstream\n")
          commit(repo)
          run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")
          run!("git", "-C", repo, "checkout", "--quiet", "task")
          run!("git", "-C", repo, "merge", "--no-commit", "--no-ff", "--quiet", "main")
          File.write(File.join(repo, "ephemeral.txt"), "token=#{token}\n")
          merged = commit(repo)

          merged_hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: merged,
                                                         upstream_branch: "main")
          assert_equal [ "ephemeral.txt" ], merged_hits.map { |hit| hit.fetch(:path) }.uniq
        end
      end
    end
  end

  def test_non_upstream_side_branch_and_orphan_branch_secrets_are_caught_on_incremental_scan
    with_task_repo do |repo, base|
      published_head = run!("git", "-C", repo, "rev-parse", "HEAD").strip
      run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")

      run!("git", "-C", repo, "checkout", "--quiet", "-b", "side", base)
      File.write(File.join(repo, "side.txt"), "token=#{other_token}\n")
      side_commit = commit(repo)

      run!("git", "-C", repo, "checkout", "--quiet", "task")
      run!("git", "-C", repo, "merge", "--no-ff", "--no-edit", "--quiet", "side")
      merged_side = run!("git", "-C", repo, "rev-parse", "HEAD").strip

      side_hits = Hive::SecretScanner.git_findings(repo, base_oid: published_head, head_oid: merged_side,
                                                   upstream_branch: "main")
      assert_equal 1, side_hits.length
      assert_equal "side.txt", side_hits.first.fetch(:path)
      assert side_hits.first.fetch(:fingerprint).start_with?("#{side_commit}:")

      run!("git", "-C", repo, "checkout", "--quiet", "--orphan", "orphan-side")
      run!("git", "-C", repo, "rm", "-rf", "--quiet", ".")
      File.write(File.join(repo, "orphan.txt"), "token=#{token}\n")
      orphan_commit = commit(repo)

      run!("git", "-C", repo, "checkout", "--quiet", "task")
      run!("git", "-C", repo, "reset", "--hard", "--quiet", published_head)
      run!("git", "-C", repo, "merge", "--allow-unrelated-histories", "--no-edit", "--quiet", "orphan-side")
      merged_orphan = run!("git", "-C", repo, "rev-parse", "HEAD").strip

      orphan_hits = Hive::SecretScanner.git_findings(repo, base_oid: published_head, head_oid: merged_orphan,
                                                     upstream_branch: "main")
      assert_equal 1, orphan_hits.length
      assert_equal "orphan.txt", orphan_hits.first.fetch(:path)
      assert orphan_hits.first.fetch(:fingerprint).start_with?("#{orphan_commit}:")
    end
  end

  def test_octopus_merge_handles_ignored_upstream_side_branch_and_new_merge_secrets
    with_task_repo do |repo, base|
      File.write(File.join(repo, "ignored.txt"), "token=#{token}\n")
      ignored_commit = commit(repo)

      with_tmp_dir do |policy|
        with_replaced_singleton_method(Hive::Paths, :config_home, -> { policy }) do
          hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: ignored_commit)
          File.write(File.join(policy, "betterleaks.ignore"), "#{hits.first.fetch(:fingerprint)}\n")

          upstream_fixture(repo)
          run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")

          run!("git", "-C", repo, "checkout", "--quiet", "-b", "clean-side", base)
          File.write(File.join(repo, "clean-side.txt"), "clean\n")
          commit(repo)

          run!("git", "-C", repo, "checkout", "--quiet", "-b", "leaky-side", base)
          File.write(File.join(repo, "leak.txt"), "token=#{other_token}\n")
          leaky_commit = commit(repo)

          run!("git", "-C", repo, "checkout", "--quiet", "task")
          run!("git", "-C", repo, "merge", "--no-edit", "--quiet", "main", "clean-side")
          clean_octopus = run!("git", "-C", repo, "rev-parse", "HEAD").strip
          assert_empty Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: clean_octopus,
                                                        upstream_branch: "main")

          run!("git", "-C", repo, "reset", "--hard", "--quiet", ignored_commit)
          run!("git", "-C", repo, "merge", "--no-edit", "--quiet", "main", "leaky-side")
          leaky_octopus = run!("git", "-C", repo, "rev-parse", "HEAD").strip
          leaky_hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: leaky_octopus,
                                                        upstream_branch: "main")
          assert_equal 1, leaky_hits.length
          assert_equal "leak.txt", leaky_hits.first.fetch(:path)
          assert leaky_hits.first.fetch(:fingerprint).start_with?("#{leaky_commit}:")

          run!("git", "-C", repo, "reset", "--hard", "--quiet", ignored_commit)
          run!("git", "-C", repo, "merge", "--no-commit", "--quiet", "main", "clean-side")
          File.write(File.join(repo, "octopus-new.txt"), "token=#{other_token}\n")
          evil_octopus = commit(repo)
          evil_hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: evil_octopus,
                                                       upstream_branch: "main")
          assert_equal [ "octopus-new.txt" ], evil_hits.map { |hit| hit.fetch(:path) }.uniq
        end
      end
    end
  end

  def test_merge_commit_blocks_tree_and_gitlink_object_impersonation
    # 1. Replacing a parent directory tree whose filename embeds a secret with a file holding that secret
    with_task_repo do |repo, base|
      FileUtils.mkdir_p(File.join(repo, "foo"))
      File.write(File.join(repo, "foo", "token=#{other_token}"), "")
      commit(repo)

      run!("git", "-C", repo, "checkout", "--quiet", "main")
      File.write(File.join(repo, "upstream.txt"), "upstream\n")
      commit(repo)
      run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")
      run!("git", "-C", repo, "checkout", "--quiet", "task")
      run!("git", "-C", repo, "merge", "--no-commit", "--no-ff", "--quiet", "main")
      FileUtils.rm_rf(File.join(repo, "foo"))
      File.write(File.join(repo, "foo"), "token=#{other_token}\n")
      merged = commit(repo)

      [ "main", nil ].each do |branch|
        hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: merged, upstream_branch: branch)
        assert_equal [ "foo" ], hits.map { |hit| hit.fetch(:path) }.uniq,
                     "tree-to-file replacement must stay reported with upstream_branch=#{branch.inspect}"
      end
    end

    # 2. Replacing a parent 160000 gitlink whose commit message embeds a secret with a file holding that secret
    with_task_repo do |repo, base|
      run!("git", "-C", repo, "checkout", "--quiet", "--orphan", "gitlink-target")
      run!("git", "-C", repo, "rm", "-rf", "--quiet", ".")
      File.write(File.join(repo, "readme.txt"), "clean\n")
      run!("git", "-C", repo, "add", ".")
      run!("git", "-C", repo, "commit", "-m", "token=#{other_token}", "--quiet")
      target_oid = run!("git", "-C", repo, "rev-parse", "HEAD").strip

      run!("git", "-C", repo, "checkout", "--quiet", "task")
      run!("git", "-C", repo, "update-index", "--add", "--cacheinfo", "160000,#{target_oid},sub")
      run!("git", "-C", repo, "commit", "-m", "Add gitlink", "--quiet")

      run!("git", "-C", repo, "checkout", "--quiet", "main")
      File.write(File.join(repo, "upstream.txt"), "upstream\n")
      commit(repo)
      run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")
      run!("git", "-C", repo, "checkout", "--quiet", "task")
      run!("git", "-C", repo, "merge", "--no-commit", "--no-ff", "--quiet", "main")
      run!("git", "-C", repo, "rm", "--cached", "--quiet", "sub")
      FileUtils.rm_rf(File.join(repo, "sub"))
      File.write(File.join(repo, "sub"), "token=#{other_token}\n")
      merged = commit(repo)

      [ "main", nil ].each do |branch|
        hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: merged, upstream_branch: branch)
        assert_equal [ "sub" ], hits.map { |hit| hit.fetch(:path) }.uniq,
                     "gitlink-to-file replacement must stay reported with upstream_branch=#{branch.inspect}"
      end
    end
  end

  def test_merge_commit_reports_resurrected_secrets_deleted_before_base_or_upstream
    # 1. Stale side branch forked before remediation merged into remediated main
    with_tmp_dir do |repo|
      run!("git", "init", "-b", "main", "--quiet", repo)
      run!("git", "-C", repo, "config", "user.name", "Test")
      run!("git", "-C", repo, "config", "user.email", "test@example.com")
      File.write(File.join(repo, "secret.txt"), "token=#{token}\n")
      leaked_base = commit(repo)

      run!("git", "-C", repo, "checkout", "--quiet", "-b", "stale-side")
      File.write(File.join(repo, "noop.txt"), "noop\n")
      commit(repo)

      run!("git", "-C", repo, "checkout", "--quiet", "main")
      File.delete(File.join(repo, "secret.txt"))
      remediated = commit(repo)
      run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")

      run!("git", "-C", repo, "checkout", "--quiet", "-b", "task")
      run!("git", "-C", repo, "merge", "--no-commit", "--no-ff", "--quiet", "stale-side")
      File.write(File.join(repo, "secret.txt"), "token=#{token}\n")
      resurrected = commit(repo)

      [ "main", nil ].each do |branch|
        hits = Hive::SecretScanner.git_findings(repo, base_oid: remediated, head_oid: resurrected,
                                                upstream_branch: branch)
        assert_equal [ "secret.txt" ], hits.map { |hit| hit.fetch(:path) }.uniq,
                     "stale side-branch resurrection must be reported with upstream_branch=#{branch.inspect}"
      end
      scoped_from_old_base = Hive::SecretScanner.git_findings(repo, base_oid: leaked_base, head_oid: resurrected,
                                                              upstream_branch: "main")
      assert_equal [ "secret.txt" ], scoped_from_old_base.map { |hit| hit.fetch(:path) }.uniq

      # 2. Direct strict-ancestor merge (commit-tree -p remediated -p leaked_base) keeping secret.txt
      tree_with_secret = run!("git", "-C", repo, "rev-parse", "#{resurrected}^{tree}").strip
      direct_merge = run!("git", "-C", repo, "commit-tree", tree_with_secret,
                          "-p", remediated, "-p", leaked_base, "-m", "Direct ancestor merge").strip
      [ "main", nil ].each do |branch|
        hits = Hive::SecretScanner.git_findings(repo, base_oid: remediated, head_oid: direct_merge,
                                                upstream_branch: branch)
        assert_equal [ "secret.txt" ], hits.map { |hit| hit.fetch(:path) }.uniq,
                     "direct strict-ancestor merge resurrection must be reported with upstream_branch=#{branch.inspect}"
      end
    end

    # 3. Criss-cross merge with two merge bases where only one carried the deleted secret
    with_tmp_dir do |repo|
      run!("git", "init", "-b", "main", "--quiet", repo)
      run!("git", "-C", repo, "config", "user.name", "Test")
      run!("git", "-C", repo, "config", "user.email", "test@example.com")
      File.write(File.join(repo, "root.txt"), "root\n")
      root = commit(repo)

      run!("git", "-C", repo, "checkout", "--quiet", "-b", "branch-a", root)
      File.write(File.join(repo, "a.txt"), "clean\n")
      base_a = commit(repo)

      run!("git", "-C", repo, "checkout", "--quiet", "-b", "branch-b", root)
      File.write(File.join(repo, "secret.txt"), "token=#{token}\n")
      base_b = commit(repo)

      run!("git", "-C", repo, "checkout", "--quiet", "main")
      run!("git", "-C", repo, "reset", "--hard", "--quiet", base_a)
      run!("git", "-C", repo, "merge", "--no-commit", "--no-ff", "--quiet", base_b)
      File.delete(File.join(repo, "secret.txt"))
      remediated = commit(repo)
      run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")

      run!("git", "-C", repo, "checkout", "--quiet", "-b", "criss-side", base_b)
      run!("git", "-C", repo, "merge", "--no-edit", "--quiet", base_a)
      criss_side = run!("git", "-C", repo, "rev-parse", "HEAD").strip
      bases = run!("git", "-C", repo, "merge-base", "--all", criss_side, remediated).lines.map(&:strip)
      assert_equal [ base_a, base_b ].sort, bases.sort

      run!("git", "-C", repo, "checkout", "--quiet", "-b", "task", remediated)
      run!("git", "-C", repo, "merge", "--no-commit", "--no-ff", "--quiet", criss_side)
      File.write(File.join(repo, "secret.txt"), "token=#{token}\n")
      resurrected = commit(repo)

      hits = Hive::SecretScanner.git_findings(repo, base_oid: remediated, head_oid: resurrected,
                                              upstream_branch: "main")
      assert_equal [ "secret.txt" ], hits.map { |hit| hit.fetch(:path) }.uniq
    end
  end

  def test_stale_upstream_ref_keeps_newer_upstream_findings_fail_closed
    with_task_repo do |repo, base|
      run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", base)
      upstream_fixture(repo)
      upstream_commit = run!("git", "-C", repo, "rev-parse", "main").strip
      head = merge_upstream(repo)

      hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: head, upstream_branch: "main")
      assert_equal 1, hits.length
      assert_equal "fixture.txt", hits.first.fetch(:path)
      assert hits.first.fetch(:fingerprint).start_with?("#{upstream_commit}:")
    end
  end

  def test_secret_introduced_only_by_merge_conflict_resolution_is_reported
    with_task_repo do |repo, base|
      File.write(File.join(repo, "shared.txt"), "task side\n")
      run!("git", "-C", repo, "commit", "-am", "Task edit", "--quiet")
      run!("git", "-C", repo, "checkout", "--quiet", "main")
      File.write(File.join(repo, "shared.txt"), "upstream side\n")
      run!("git", "-C", repo, "commit", "-am", "Upstream edit", "--quiet")
      run!("git", "-C", repo, "checkout", "--quiet", "task")
      _out, _err, status = Open3.capture3("git", "-C", repo, "merge", "--no-edit", "main")
      refute status.success?, "the fixture must produce a merge conflict"
      File.write(File.join(repo, "shared.txt"), "token=#{other_token}\n")
      head = commit(repo)

      hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: head, upstream_branch: "main")
      assert_equal [ "shared.txt" ], hits.map { |hit| hit.fetch(:path) }.uniq
    end
  end

  def test_unscopable_upstream_keeps_the_full_history_scan
    with_task_repo do |repo, base|
      upstream_fixture(repo)
      head = merge_upstream(repo)

      [ nil, " ", "missing-branch", "--bad" ].each do |branch|
        assert Hive::SecretScanner.git_match?(repo, base_oid: base, head_oid: head, upstream_branch: branch),
               "upstream #{branch.inspect} must fall back to the full scan"
      end
      run!("git", "-C", repo, "checkout", "--quiet", "--orphan", "unrelated")
      run!("git", "-C", repo, "commit", "--quiet", "--allow-empty", "-m", "Unrelated root")
      assert Hive::SecretScanner.git_match?(repo, base_oid: base, head_oid: head, upstream_branch: "unrelated"),
             "histories without a merge base keep the full scan"
      run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", head)
      assert Hive::SecretScanner.git_match?(repo, base_oid: base, head_oid: head, upstream_branch: "main"),
             "a head already on upstream keeps the full scan"
    end
  end

  def test_git_failures_while_scoping_fail_closed
    with_task_repo do |repo, base|
      upstream_fixture(repo)
      head = merge_upstream(repo)
      original = Hive::AgentGitGate.method(:read)
      broken = lambda do |result_for|
        lambda do |path, operation, **options|
          result_for.call(operation, options) || original.call(path, operation, **options)
        end
      end

      failed = lambda do |operation, _options|
        next unless operation == :ancestor

        Hive::AgentGitGate::ReadResult.new(operation: :ancestor, stdout: "", stderr: "fatal",
                                          exitstatus: 128, overflow: false)
      end
      with_replaced_singleton_method(Hive::AgentGitGate, :read, broken.call(failed)) do
        assert_raises(Hive::SecretScanner::Unavailable) do
          Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: head, upstream_branch: "main")
        end
      end

      invalid = ->(operation, _options) { raise Hive::AgentGitGate::InvalidRequest, "bad" if operation == :ancestor }
      with_replaced_singleton_method(Hive::AgentGitGate, :read, broken.call(invalid)) do
        assert_raises(Hive::SecretScanner::Unavailable) do
          Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: head, upstream_branch: "main")
        end
      end

      unreadable = lambda do |operation, options|
        raise Hive::AgentGitGate::InvalidRequest, "bad" if operation == :blob_content && options[:path]
      end
      with_replaced_singleton_method(Hive::AgentGitGate, :read, broken.call(unreadable)) do
        refute_empty Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: head, upstream_branch: "main"),
                     "an unreadable merge parent blob keeps the finding"
      end

      unreadable_commit = lambda do |operation, options|
        raise Hive::AgentGitGate::InvalidRequest, "bad" if operation == :object_content && options[:path].nil?
      end
      with_replaced_singleton_method(Hive::AgentGitGate, :read, broken.call(unreadable_commit)) do
        assert_raises(Hive::SecretScanner::Unavailable) do
          Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: head, upstream_branch: "main")
        end
      end
    end

    # Boundary merge-base and boundary blob failures must fail closed
    with_task_repo do |repo, base|
      File.write(File.join(repo, "fixture.txt"), "token=#{token}\n")
      ignored_commit = commit(repo)
      with_tmp_dir do |policy|
        with_replaced_singleton_method(Hive::Paths, :config_home, -> { policy }) do
          hits = Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: ignored_commit)
          File.write(File.join(policy, "betterleaks.ignore"), "#{hits.first.fetch(:fingerprint)}\n")

          run!("git", "-C", repo, "checkout", "--quiet", "main")
          File.write(File.join(repo, "upstream.txt"), "upstream\n")
          commit(repo)
          run!("git", "-C", repo, "update-ref", "refs/remotes/origin/main", "main")
          run!("git", "-C", repo, "checkout", "--quiet", "task")
          head = merge_upstream(repo)

          original = Hive::AgentGitGate.method(:read)
          broken = lambda do |result_for|
            lambda do |path, operation, **options|
              result_for.call(operation, options) || original.call(path, operation, **options)
            end
          end

          failed_merge_bases = lambda do |operation, _options|
            next unless operation == :merge_bases

            Hive::AgentGitGate::ReadResult.new(operation: :merge_bases, stdout: "", stderr: "fatal",
                                              exitstatus: 128, overflow: false)
          end
          with_replaced_singleton_method(Hive::AgentGitGate, :read, broken.call(failed_merge_bases)) do
            assert_raises(Hive::SecretScanner::Unavailable) do
              Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: head, upstream_branch: "main")
            end
          end

          invalid_merge_bases = lambda do |operation, _options|
            raise Hive::AgentGitGate::InvalidRequest, "bad" if operation == :merge_bases
          end
          with_replaced_singleton_method(Hive::AgentGitGate, :read, broken.call(invalid_merge_bases)) do
            assert_raises(Hive::SecretScanner::Unavailable) do
              Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: head, upstream_branch: "main")
            end
          end

          unreadable_boundary = lambda do |operation, options|
            if operation == :blob_content && options[:oid] == base
              raise Hive::AgentGitGate::InvalidRequest, "bad"
            end
          end
          with_replaced_singleton_method(Hive::AgentGitGate, :read, broken.call(unreadable_boundary)) do
            refute_empty Hive::SecretScanner.git_findings(repo, base_oid: base, head_oid: head,
                                                          upstream_branch: "main"),
                         "an unreadable boundary blob must fail closed and keep the finding"
          end
        end
      end
    end
  end

  def test_staged_findings_reports_new_secrets_and_skips_unchanged_head_findings
    with_tmp_dir do |repo|
      run!("git", "init", "-b", "main", "--quiet", repo)
      run!("git", "-C", repo, "config", "user.name", "Test")
      run!("git", "-C", repo, "config", "user.email", "test@example.com")
      File.write(File.join(repo, "existing.txt"), "token=#{token}\n")
      commit(repo)
      head_existing_oid = run!("git", "-C", repo, "rev-parse", "HEAD:existing.txt").strip

      File.write(File.join(repo, "existing.txt"), "token=#{token}\nother=#{other_token}\n")
      File.write(File.join(repo, "clean.txt"), "clean\n")
      File.write(File.join(repo, "added.txt"), "aws_key=#{generic_key}\n")
      run!("git", "-C", repo, "add", ".")
      entries = %w[existing.txt clean.txt added.txt].map do |file|
        { path: file, object_id: run!("git", "-C", repo, "rev-parse", ":#{file}").strip }
      end

      hits = Hive::SecretScanner.staged_findings(repo, entries: entries,
                                                       head_objects: { "existing.txt" => head_existing_oid })
      assert_equal [ "added.txt", "existing.txt" ], hits.map { |hit| hit.fetch(:path) }.sort
      assert_equal [ Digest::SHA256.hexdigest(generic_key), Digest::SHA256.hexdigest(other_token) ].sort,
                   hits.map { |hit| hit.fetch(:sha256) }.sort
    end
  end

  private

  def generic_key
    [ "AKIA", "Z9Y8X7W6", "V5U4T3S2" ].join
  end

  def other_token
    "ghp_" + "Zy9Xw8Vu7Ts6Rq5Po4Nm3Lk2Ji1Hg0FeDcBa"
  end

  def with_task_repo
    with_tmp_dir do |repo|
      run!("git", "init", "-b", "main", "--quiet", repo)
      run!("git", "-C", repo, "config", "user.name", "Test")
      run!("git", "-C", repo, "config", "user.email", "test@example.com")
      File.write(File.join(repo, "base.txt"), "base\n")
      File.write(File.join(repo, "shared.txt"), "shared\n")
      base = commit(repo)
      run!("git", "-C", repo, "checkout", "--quiet", "-b", "task")
      File.write(File.join(repo, "feature.txt"), "feature\n")
      commit(repo)
      yield repo, base
    end
  end

  def upstream_fixture(repo)
    run!("git", "-C", repo, "checkout", "--quiet", "main")
    File.write(File.join(repo, "fixture.txt"), "token=#{token}\n")
    commit(repo)
    run!("git", "-C", repo, "checkout", "--quiet", "task")
  end

  def merge_upstream(repo)
    run!("git", "-C", repo, "merge", "--no-ff", "--no-edit", "--quiet", "main")
    run!("git", "-C", repo, "rev-parse", "HEAD").strip
  end

  def merge_base(repo, head)
    run!("git", "-C", repo, "merge-base", "main", head).strip
  end

  def token
    "ghp_" + "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hI6"
  end

  def commit(repo)
    run!("git", "-C", repo, "add", ".")
    run!("git", "-C", repo, "commit", "-m", "Test change", "--quiet")
    run!("git", "-C", repo, "rev-parse", "HEAD").strip
  end
end
