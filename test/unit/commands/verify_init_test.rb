require "test_helper"
require "hive/verify/setup"

class VerifyInitTest < Minitest::Test
  include HiveTestHelper

  def with_project
    with_tmp_git_repo do |root|
      git = Hive::Verify::SetupRepository.new(root)
      File.write(File.join(root, ".gitignore"), "/.hive-state/\n")
      git.git("add", ".gitignore")
      git.git("commit", "-qm", "ignore local hive state")
      state = File.join(root, ".hive-state")
      git.git("worktree", "add", "--quiet", "-b", "hive/state", state)
      state_repo = Hive::Verify::SetupRepository.new(state)
      File.write(File.join(state, "config.yml"), "{}\n")
      state_repo.git("add", "config.yml")
      state_repo.git("commit", "-qm", "configure hive")
      yield(root, state_repo)
    end
  end

  def author(checkout:, output:, **)
    assert_equal "", checkout.git("status", "--porcelain")
    {
      ".hive/verify/run" => [ "#!/bin/sh\n", 0o755 ],
      ".hive/verify/SKILL.md" => [ "Verify saved answers.", 0o644 ],
      ".hive/verify/features/README.md" => [ "[Answer](answer.md)", 0o644 ],
      ".hive/verify/features/answer.md" => [ "Submit and read back one answer.", 0o644 ]
    }.each do |path, (text, mode)|
      output.write(path, { "mode" => mode, "bytes" => Base64.strict_encode64(text) })
    end
  end

  def command(root, **kwargs)
    Hive::Verify::Setup.new(source_root: root, config: Hive::Config.load(root),
      author: method(:author), proof: ->(**) { true }, **kwargs)
  end

  def test_dirty_source_refuses_before_authoring
    with_project do |root, state|
      prior = state.head
      File.write(File.join(root, "work.txt"), "unfinished")
      error = assert_raises(Hive::ConfigError) { command(root).call }
      assert_match(/clean|dirty/i, error.message)
      assert_equal prior, state.head
      refute_path_exists File.join(root, ".hive/verify/run")
    end
  end

  def test_proof_failure_and_author_index_change_cannot_publish
    with_project do |root, state|
      before = state.head
      authoring = lambda do |checkout:, **rest|
        author(checkout:, **rest)
        File.write(checkout.path("new.txt"), "must stay private")
        checkout.git("add", "new.txt")
      end
      assert_match(/author/, assert_raises(Hive::ConfigError) { command(root, author: authoring).call }.message)
      failure = ->(**) { raise Hive::Verify::AdapterDefectError, "empty data accepted" }
      assert_raises(Hive::Verify::AdapterDefectError) { command(root, proof: failure).call }
      refute_path_exists File.join(root, ".hive/verify/run")
      assert_equal before, state.head
    end
  end

  def test_proof_checkout_and_published_source_match_when_force_preserves_unrelated_edits
    with_project do |root, state|
      live = Hive::Verify::SetupRepository.new(root)
      File.write(live.path("draft"), "unrelated work")
      original = live.head
      proof = lambda do |checkout:, descriptor:, manifest_path:, **|
        assert_equal live.head, checkout.head
        assert_equal descriptor, JSON.parse(File.read(manifest_path))
        refute_path_exists checkout.path("draft")
        assert File.executable?(checkout.path(".hive/verify/run"))
        true
      end
      command(root, force: true, proof: proof).call
      assert_equal original, live.head
      assert_equal "unrelated work", File.read(live.path("draft"))
      assert_equal "auto", YAML.safe_load(state.git("show", "HEAD:config.yml")).dig("verify", "mode")
      assert File.executable?(live.path(".hive/verify/run"))
    end
  end
end
