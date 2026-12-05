require "test_helper"
require "hive/verify/setup_publication"

class VerifySetupPublicationTest < Minitest::Test
  include HiveTestHelper

  ADAPTER = ".hive/verify/run"

  def with_project(adapter: ADAPTER, commit: false)
    with_tmp_git_repo do |root|
      @source = Hive::Verify::SetupRepository.new(root)
      state_root = File.join(root, ".hive-state")
      @source.git("worktree", "add", "-qb", "hive/state", state_root)
      @state = Hive::Verify::SetupRepository.new(state_root)
      put(@state, "config.yml", "# operator configuration\nsetting: committed\n")
      @state.git("add", "config.yml")
      @state.git("commit", "-qm", "initial state")
      @adapter = adapter
      @commit = commit
      @verify = { "path" => adapter, "mode" => "auto" }
      @images = { adapter => image("proved", 0o755) }
      @claims = []
      yield
    end
  end

  def publication
    manifest = Hive::Verify::SetupManifest.new(@source, @state, @adapter)
    Hive::Verify::SetupPublication.new(source: @source, state: @state, manifest:, commit: @commit)
  end

  def publish(pub, observation)
    pub.publish!(observation:, images: @images, new_claims: @claims, verify: @verify)
  end

  def image(bytes, mode = 0o644)
    { "mode" => mode, "bytes" => Base64.strict_encode64(bytes) }
  end

  def put(repo, path, bytes, mode = 0o644)
    repo.write(path, image(bytes, mode))
  end

  def test_scoped_commits_preserve_unrelated_files_staging_and_config_settings
    with_project(adapter: "bin/run", commit: true) do
      put(@source, "bin/features/roadmap.md", "operator roadmap")
      @source.git("add", "bin/features/roadmap.md")
      @source.git("commit", "-qm", "roadmap")
      put(@state, "README.md", "staged for later")
      @state.git("add", "README.md")
      put(@state, "config.yml", "# operator configuration\nsetting: staged\n")
      @state.git("add", "config.yml")
      put(@state, "config.yml", "# operator configuration\nsetting: local\n")
      put(@source, "README.md", "operator edit")
      @images.merge!("bin/features/README.md" => image("[Demo](demo.md)"), "bin/features/demo.md" => image("demo"))
      @claims = @images.keys

      pub = publication
      publish(pub, pub.observe!)
      assert_equal @images.keys.sort, @source.git("diff-tree", "--no-commit-id", "--name-only", "-r", "HEAD").lines.map(&:strip).sort
      assert_equal "100755", @source.index_image(@adapter).fetch("mode")
      assert_equal "operator edit", File.read(@source.path("README.md"))
      assert_equal [ "README.md", "config.yml" ], @state.staged.sort
      assert_equal "staged for later", @state.git("show", ":README.md")
      assert_equal "test\n", @state.git("show", "HEAD:README.md")
      assert_equal @images.keys.sort, JSON.parse(@state.git("show", "HEAD:verify-manifest.json")).fetch("paths").sort
      assert_equal @verify, YAML.safe_load(@state.git("show", "HEAD:config.yml")).fetch("verify")
      assert_equal "committed", YAML.safe_load(@state.git("show", "HEAD:config.yml")).fetch("setting")
      assert_equal "staged", YAML.safe_load(@state.git("show", ":config.yml")).fetch("setting")
      assert_equal "local", YAML.safe_load_file(@state.path("config.yml")).fetch("setting")
      assert_includes File.read(@state.path("config.yml")), "# operator configuration"
    end
  end

  def test_default_updates_executable_and_deletes_owned_files_without_staging_source
    with_project do
      old = ".hive/verify/features/old.md"
      put(@source, @adapter, "old executable", 0o755)
      put(@source, old, "obsolete")
      @source.git("add", ".hive/verify")
      @source.git("commit", "-qm", "existing verification")
      @images[old] = nil
      head = @source.head
      index = @source.index

      pub = publication
      publish(pub, pub.observe!)
      assert_equal head, @source.head
      assert_equal index, @source.index
      assert_equal @images[@adapter], @source.image(@adapter)
      assert_nil @source.image(old)
      assert_nil @state.image("verify-manifest.json")
      assert_equal @verify, YAML.safe_load(@state.git("show", "HEAD:config.yml")).fetch("verify")
    end
  end

  def test_refuses_unrelated_staging_before_authoring
    with_project(commit: true) do
      put(@source, "README.md", "queued for another change")
      @source.git("add", "README.md")
      assert_raises(Hive::ConfigError) { publication.observe! }
    end
  end

  def test_rejects_unmerged_state_target_before_authoring
    with_project do
      oid = @state.git("rev-parse", "HEAD:config.yml").strip
      @state.git("update-index", "--force-remove", "config.yml")
      @state.git("update-index", "--index-info", input: "100644 #{oid} 2\tconfig.yml\n100644 #{oid} 3\tconfig.yml\n")
      assert_match(/unmerged/, assert_raises(Hive::ConfigError) { publication.observe! }.message)
      assert_nil @source.image(@adapter)
    end
  end

  def test_each_worktrees_branch_and_commit_are_pinned_even_when_trees_are_identical
    with_project do
      [ @source, @state ].each do |repo|
        pub = publication
        obs = pub.observe!
        branch = repo.ref.delete_prefix("refs/heads/")
        repo.git("checkout", "-qb", "#{branch}-other")
        assert_raises(Hive::ConfigError) { publish(pub, obs) }
        repo.git("checkout", "-q", branch)
        repo.git("commit", "--allow-empty", "-qm", "concurrent commit")
        assert_raises(Hive::ConfigError) { publish(pub, obs) }
        assert_nil @source.image(@adapter)
        assert_nil YAML.safe_load_file(@state.path("config.yml"))["verify"]
      end
    end
  end

  def test_custom_new_claim_cannot_replace_untracked_staged_only_or_intent_to_add_file
    with_project(adapter: "run") do
      path = "features/README.md"
      @images[path] = image("proved index")
      @claims = @images.keys
      put(@source, path, "operator notes")
      %i[worktree staged intent].each do |kind|
        case kind
        when :staged
          @source.git("add", path)
          File.unlink(@source.path(path))
        when :intent
          @source.git("reset", "-q", "--", path)
          put(@source, path, "operator intent")
          @source.git("add", "-N", path)
          File.unlink(@source.path(path))
        end
        pub = publication
        observation = pub.observe!
        state_head, state_index = @state.head, @state.index
        source_index, occupant = @source.index, @source.image(path)
        assert_raises(Hive::ConfigError) { publish(pub, observation) }
        assert_nil @source.image(@adapter)
        assert_equal source_index, @source.index
        assert_equal occupant, @source.image(path) if occupant
        assert_equal state_head, @state.head
        assert_equal state_index, @state.index
        assert_nil @state.image("verify-manifest.json")
      end
    end
  end

  def test_refuses_drift_in_either_index_or_ownership_before_source_writes
    with_project(adapter: "run") do
      [ [ @source, "run" ], [ @state, "config.yml" ], [ @state, "verify-manifest.json" ] ].each do |repo, path|
        pub = publication
        obs = pub.observe!
        previous = repo.image(path)
        put(repo, path, path == "verify-manifest.json" ? '{"verify_path":"run","paths":["run"]}' : "drift")
        repo.git("add", path) unless path == "verify-manifest.json"
        repo.write(path, previous) unless path == "verify-manifest.json"
        head = @state.head
        assert_raises(Hive::ConfigError) { publish(pub, obs) }
        assert_equal head, @state.head
        assert_nil @source.image("run")
        repo.git("reset", "-q", "--", path)
        repo.write(path, previous)
      end
    end
  end

  def test_failure_after_source_staging_and_state_commit_restores_exact_preimages
    with_project(commit: true) do
      put(@source, @adapter, "commit A", 0o755)
      @source.git("add", @adapter)
      @source.git("commit", "-qm", "adapter A")
      put(@source, @adapter, "staged B", 0o644)
      @source.git("add", @adapter)
      put(@source, @adapter, "local C", 0o755)
      put(@source, "README.md", "unrelated")
      before = [ @source.head, @source.index_image(@adapter), @source.image(@adapter), @state.head, @state.image("config.yml") ]
      pub = publication
      obs = pub.observe!
      original = @source.method(:git)
      failed = false
      @source.define_singleton_method(:git) do |*args, **kwargs|
        if !failed && args.first == "update-ref"
          failed = true
          raise Hive::ConfigError, "injected source commit failure"
        end
        original.call(*args, **kwargs)
      end
      assert_raises(Hive::ConfigError) { publish(pub, obs) }
      assert failed
      assert_equal before, [ @source.head, @source.index_image(@adapter), @source.image(@adapter), @state.head, @state.image("config.yml") ]
      assert_equal "unrelated", File.read(@source.path("README.md"))
      assert_empty @state.staged
    end
  end

  def test_interrupted_default_state_staging_restores_pruned_blob_and_reloads_ownership
    with_project(adapter: "run") do
      put(@state, "config.yml", "setting: staged-only\n", 0o755)
      @state.git("add", "config.yml")
      put(@state, "config.yml", "setting: working-only\n", 0o644)
      @images["features/README.md"] = image("[Demo](demo.md)")
      @claims = @images.keys
      before = [ @state.head, @state.index_image("config.yml"), @state.image("config.yml"), @source.index ]
      pub = publication
      obs = pub.observe!
      pid = fork do
        original = @state.method(:set_index)
        @state.define_singleton_method(:set_index) do |path, entry, environment: {}|
          original.call(path, entry, environment:)
          Process.exit!(73) if path == "config.yml" && environment.empty?
        end
        publish(pub, obs)
        Process.exit!(1)
      end
      assert_equal 73, Process.wait2(pid).last.exitstatus
      assert_equal @images.fetch("run"), @source.image("run")
      @state.git("prune", "--expire=now")
      assert_raises(Hive::ConfigError) { @state.git("cat-file", "-p", before[1].fetch("oid")) }

      # The state commit has not run yet. A later operator edit must block
      # rollback before it touches either worktree or either index.
      staged = @state.index
      published_config = @state.image("config.yml")
      put(@state, "config.yml", "setting: later operator edit\n")
      assert_raises(Hive::ConfigError) { publication.observe! }
      assert_equal @images.fetch("run"), @source.image("run")
      assert_equal staged, @state.index
      @state.write("config.yml", published_config)

      recovered = publication.observe!
      assert_equal before, [ @state.head, @state.index_image("config.yml"), @state.image("config.yml"), @source.index ]
      assert_nil @source.image("run")
      assert_nil @state.image("verify-manifest.json")
      refute recovered.fetch(:manifest_reader).within?("features/README.md")
      refute File.exist?(@source.path("features"))
    end
  end
end
