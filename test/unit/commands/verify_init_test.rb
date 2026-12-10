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

  def test_setup_validates_state_worktree_copies_existing_before_and_snapshots_symlinks_and_deletions
    with_tmp_git_repo do |uninitialized|
      assert_match(/hive init/, assert_raises(Hive::ConfigError) { command(uninitialized).call }.message)
    end

    with_project do |root, state|
      # Wrong branch in .hive-state fails closed.
      state.git("checkout", "-qb", "not-hive-state")
      assert_match(/hive\/state/, assert_raises(Hive::ConfigError) { command(root).call }.message)
      state.git("checkout", "-q", "hive/state")

      # Pre-existing .hive/verify files are seeded into checkout & output; snapshot handles symlinks and deleted tracked files.
      live = Hive::Verify::SetupRepository.new(root)
      FileUtils.mkdir_p(File.join(root, ".hive/verify/features"))
      File.write(File.join(root, ".hive/verify/run"), "#!/bin/sh\n")
      File.chmod(0o755, File.join(root, ".hive/verify/run"))
      File.write(File.join(root, "deletable.txt"), "bye")
      File.symlink("deletable.txt", File.join(root, "sym.txt"))
      live.git("add", ".hive/verify/run", "deletable.txt", "sym.txt")
      live.git("commit", "-qm", "seed verify and symlink")
      File.unlink(File.join(root, "deletable.txt"))

      setup = command(root, force: true)
      assert_equal 4, setup.send(:snapshot, live).length
      setup.call
      assert File.executable?(live.path(".hive/verify/run"))

      # Author checkout containing tracked .hive-state fails closed.
      setup = command(root, force: true)
      source = setup.instance_variable_get(:@source)
      real_checkout = source.method(:independent_checkout)
      source.define_singleton_method(:independent_checkout) do |dest, sha|
        copy = real_checkout.call(dest, sha)
        File.write(File.join(copy.root, ".hive-state"), "tracked")
        copy
      end
      assert_match(/tracked \.hive-state/, assert_raises(Hive::ConfigError) { setup.call }.message)
    end
  end

  def test_detects_existing_standalone_verify_without_duplicating_and_supports_explicit_verify_path
    with_project do |root, state|
      live = Hive::Verify::SetupRepository.new(root)
      FileUtils.mkdir_p(File.join(root, ".verify/features"))
      File.write(File.join(root, ".verify/run"), "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, File.join(root, ".verify/run"))
      File.write(File.join(root, ".verify/SKILL.md"), "Standalone guide.")
      File.write(File.join(root, ".verify/features/README.md"), "[Demo](demo.md)")
      File.write(File.join(root, ".verify/features/demo.md"), "Run demo.")
      live.git("add", ".verify")
      live.git("commit", "-qm", "add standalone verify")

      error = assert_raises(Hive::ConfigError) { command(root).call }
      assert_includes error.message, ".verify/run"
      assert_includes error.message, "hive verify doctor"
      assert_includes error.message, "verify.path"
      refute_path_exists File.join(root, ".hive/verify/run")

      # Explicit verify.path: .verify/run allows hive verify init to manage .verify/ as dedicated.
      File.write(File.join(state.root, "config.yml"), YAML.dump("verify" => { "path" => ".verify/run" }))
      state.git("add", "config.yml")
      state.git("commit", "-qm", "pin standalone verify path")
      standalone_author = lambda do |output:, **|
        {
          ".verify/run" => [ "#!/bin/sh\necho ok\n", 0o755 ],
          ".verify/SKILL.md" => [ "Updated standalone guide.", 0o644 ],
          ".verify/features/README.md" => [ "[Demo](demo.md)", 0o644 ],
          ".verify/features/demo.md" => [ "Updated demo.", 0o644 ],
          ".verify/helper.sh" => [ "echo helper\n", 0o755 ]
        }.each do |path, (text, mode)|
          output.write(path, { "mode" => mode, "bytes" => Base64.strict_encode64(text) })
        end
      end
      result = command(root, author: standalone_author).call
      assert_equal ".verify/run", result.fetch("path")
      assert_includes result.fetch("files"), ".verify/helper.sh"
      refute_path_exists File.join(root, ".hive/verify/run")
      assert_nil state.image("verify-manifest.json")
    end
  end
end
