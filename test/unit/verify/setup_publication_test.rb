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

  def test_publication_config_styles_validation_and_recovery_edge_cases
    with_project(commit: true) do
      # Worktree checks: subdirectory repo and shared branch fail closed.
      sub = File.join(@source.root, "sub")
      Dir.mkdir(sub)
      sub_repo = Hive::Verify::SetupRepository.new(sub)
      manifest = Hive::Verify::SetupManifest.new(@source, @state, @adapter)
      assert_match(/separate source and state Git worktrees/, assert_raises(Hive::ConfigError) {
        Hive::Verify::SetupPublication.new(source: sub_repo, state: @state, manifest:, commit: false).observe!
      }.message)

      same_branch_state = @state.dup
      same_branch_state.define_singleton_method(:ref) { @source.ref }
      same_branch_state.instance_variable_set(:@source_ref, @source.ref)
      same_branch_state.define_singleton_method(:ref) { @source_ref }
      assert_match(/cannot share a branch/, assert_raises(Hive::ConfigError) {
        Hive::Verify::SetupPublication.new(source: @source, state: same_branch_state, manifest:, commit: false).observe!
      }.message)

      # Invalid YAML and non-mapping config.yml fail closed.
      put(@state, "config.yml", "[]\n")
      assert_match(/YAML config mapping/, assert_raises(Hive::ConfigError) { publication.observe! }.message)
      put(@state, "config.yml", "[unclosed\n")
      assert_match(/invalid verification setup config/, assert_raises(Hive::ConfigError) { publication.observe! }.message)

      # with_verify handles flow mapping update, block mapping replacement, comment-only config, and invalid YAML.
      pub = publication
      flow = pub.send(:with_verify, image('{"verify": {"mode": "required"}, "other": 1}'), @verify)
      assert_equal @verify, YAML.safe_load(Base64.strict_decode64(flow.fetch("bytes"))).fetch("verify")
      block = pub.send(:with_verify, image("# keep\nverify:\n  mode: required\n  path: old\nother: 1\n"), @verify)
      decoded_block = Base64.strict_decode64(block.fetch("bytes"))
      assert_includes decoded_block, "# keep"
      assert_equal @verify, YAML.safe_load(decoded_block).fetch("verify")
      comment_only = pub.send(:with_verify, image("# just a comment"), @verify)
      assert_equal @verify, YAML.safe_load(Base64.strict_decode64(comment_only.fetch("bytes"))).fetch("verify")
      assert_match(/invalid verification setup config/, assert_raises(Hive::ConfigError) {
        pub.send(:with_verify, image("[bad"), @verify)
      }.message)

      # Untracked config.yml (absent from HEAD and index) stages committed entry.
      @state.git("rm", "-qf", "config.yml")
      @state.git("commit", "-qm", "drop config")
      put(@state, "config.yml", "# fresh untracked\n")
      obs = publication.observe!
      publish(publication, obs)
      assert_equal @verify, YAML.safe_load(@state.git("show", "HEAD:config.yml")).fetch("verify")
    end

    # Unmerged source index, staged path absent from images, unowned image path, and index change after check_images!
    with_project(commit: true) do
      put(@source, ".hive/verify/extra.txt", "a")
      @source.git("add", ".hive/verify/extra.txt")
      obs = publication.observe!
      assert_match(/all staged files/, assert_raises(Hive::ConfigError) { publish(publication, obs) }.message)
      assert_match(/ownership manifest/, assert_raises(Hive::ConfigError) {
        publication.publish!(observation: obs, images: { @adapter => image("x"), ".hive/verify/extra.txt" => image("a"), "outside.txt" => image("b") },
                             new_claims: [], verify: @verify)
      }.message)

      # Index drift after check_images! inside publish! fails closed.
      @source.git("reset", "-q", "--", ".hive/verify/extra.txt")
      File.unlink(@source.path(".hive/verify/extra.txt"))
      pub = publication
      obs2 = pub.observe!
      real_check = pub.method(:check_images!)
      pub.define_singleton_method(:check_images!) do |record, recover:|
        real_check.call(record, recover:)
        unless recover
          File.write(@source.path("drift.txt"), "x")
          @source.git("add", "-N", "drift.txt")
        end
      end
      assert_match(/index changed during publication/, assert_raises(Hive::ConfigError) { publish(pub, obs2) }.message)

      # Unmerged source index fails observation.
      oid = @source.git("rev-parse", "HEAD:README.md").strip
      @source.git("update-index", "--force-remove", "README.md")
      @source.git("update-index", "--index-info", input: "100644 #{oid} 2\tREADME.md\n100644 #{oid} 3\tREADME.md\n")
      assert_match(/unmerged source index/, assert_raises(Hive::ConfigError) { publication.observe! }.message)
    end

    # Journal validation (unsafe mode, corrupt JSON, wrong HEAD/ref, and restoring_flags recovery for intent-to-add).
    with_project(commit: true) do
      journal = File.join(@state.git("rev-parse", "--absolute-git-dir").strip, "hive-verify-publication.json")
      File.write(journal, "{}")
      File.chmod(0o644, journal)
      assert_match(/unsafe verification setup recovery record/, assert_raises(Hive::ConfigError) { publication.observe! }.message)
      File.chmod(0o600, journal)
      File.write(journal, "{corrupt")
      assert_match(/invalid verification setup recovery record/, assert_raises(Hive::ConfigError) { publication.observe! }.message)
      File.unlink(journal)

      # Intent-to-add preimage triggers restoring_flags persistence and recovery acceptance.
      put(@source, @adapter, "", 0o755)
      @source.git("add", "-N", @adapter)
      before_index = @source.index
      pub = publication
      obs = pub.observe!
      original_git = @source.method(:git)
      failed = false
      @source.define_singleton_method(:git) do |*args, **kwargs|
        if !failed && args.first == "update-ref"
          failed = true
          raise Hive::ConfigError, "boom"
        end
        original_git.call(*args, **kwargs)
      end
      assert_raises(Hive::ConfigError) { publish(pub, obs) }
      assert_equal before_index, @source.index

      # Interrupted mid-restoring_flags (entry temporarily absent in index) is accepted by recover!
      pub2 = publication
      obs2 = pub2.observe!
      record = {
        "version" => 1,
        "restoring_flags" => [ @source.root, @adapter ],
        "source" => {
          "root" => @source.root, "ref" => @source.ref, "head" => @source.head, "next_head" => @source.head,
          "paths" => { @adapter => { "work" => @source.image(@adapter), "next_work" => image("proved", 0o755),
                                     "index" => @source.index_image(@adapter), "next_index" => @source.index_entry(image("proved", 0o755)) } },
          "missing_dirs" => []
        },
        "state" => {
          "root" => @state.root, "ref" => @state.ref, "head" => @state.head, "next_head" => @state.head,
          "paths" => {}, "missing_dirs" => []
        }
      }
      @source.git("update-index", "--force-remove", "--", @adapter)
      Hive::AtomicFile.write(journal, JSON.generate(record), mode: 0o600)
      publication.observe!
      assert_equal before_index, @source.index

      # Interrupted mid-restoring_flags for skip-worktree (tag S vs H) is also accepted by check_images!.
      put(@source, @adapter, "skip-me", 0o755)
      @source.git("add", @adapter)
      h_entry = @source.index_image(@adapter)
      s_entry = h_entry.merge("tag" => "S")
      sw_record = record.merge(
        "source" => record["source"].merge(
          "paths" => { @adapter => { "work" => @source.image(@adapter), "next_work" => image("proved", 0o755),
                                     "index" => s_entry, "next_index" => @source.index_entry(image("proved", 0o755)) } }
        )
      )
      Hive::AtomicFile.write(journal, JSON.generate(sw_record), mode: 0o600)
      publication.observe!
      assert_equal "S", @source.index_image(@adapter).fetch("tag")
      @source.git("update-index", "--no-skip-worktree", "--", @adapter)

      # Journal referencing mismatched HEAD fails closed in check_images!.
      record["source"]["head"] = "0" * 40
      record["source"]["next_head"] = "0" * 40
      Hive::AtomicFile.write(journal, JSON.generate(record), mode: 0o600)
      assert_match(/repository or HEAD changed/, assert_raises(Hive::ConfigError) { publication.observe! }.message)
      File.unlink(journal)
    end
  end
end
