require "test_helper"
require "hive/verify/setup_manifest"

class VerifySetupManifestTest < Minitest::Test
  include HiveTestHelper

  def test_staged_intent_is_distinct_from_a_staged_empty_file_and_can_be_restored
    with_tmp_git_repo do |root|
      repo = Hive::Verify::SetupRepository.new(root)
      File.write(repo.path("draft"), "")
      repo.git("add", "--intent-to-add", "draft")
      before = repo.index
      image = repo.index_image("draft")
      assert image.fetch("intent")
      repo.git("add", "draft")
      refute_equal before, repo.index
      File.unlink(repo.path("draft"))
      repo.set_index("draft", image)
      assert_equal before, repo.index
      refute_path_exists repo.path("draft")
    end
  end

  def test_shared_directory_only_claims_linked_new_contract_documents
    with_tmp_git_repo do |root|
      with_tmp_dir do |tmp|
        source = Hive::Verify::SetupRepository.new(root)
        Dir.mkdir(File.join(root, "features"))
        File.write(File.join(root, "features/roadmap.md"), "Project roadmap")
        source.git("add", "features/roadmap.md")
        source.git("commit", "-qm", "record project roadmap")
        # A new user's staged byte string must never be readable via the
        # isolated author's object database, even by exact blob identity.
        File.write(File.join(root, "features/roadmap.md"), "private draft")
        source.git("add", "features/roadmap.md")
        secret_blob = source.git("rev-parse", ":features/roadmap.md").strip
        author = source.independent_checkout(File.join(tmp, "author"), source.head)
        assert_equal source.head, author.head
        assert_raises(Hive::ConfigError) { author.git("cat-file", "-p", secret_blob) }
        Dir.mkdir(File.join(tmp, "output"))
        output = Hive::Verify::SetupRepository.new(File.join(tmp, "output"))
        state = source.independent_checkout(File.join(tmp, "state"), source.head)
        state.write("verify-manifest.json", { "mode" => 0o644, "bytes" => Base64.strict_encode64(
          JSON.generate("verify_path" => "run", "paths" => [ "features/roadmap.md" ])) })
        manifest = Hive::Verify::SetupManifest.new(source, state, "run")
        [ "run", "SKILL.md", "features/README.md", "features/answer.md" ].each do |file|
          bytes = file.end_with?("README.md") ? "[Answer](answer.md)" : "verify answer"
          output.write(file, { "bytes" => Base64.strict_encode64(bytes), "mode" => 0o644 })
        end
        images, claims, journeys = manifest.proposal(output, manifest.baseline)
        assert_equal [ "features/answer.md" ], journeys
        assert_equal images.keys.sort, claims.sort
        output.write("features/roadmap.md", source.image("features/roadmap.md"))
        assert_raises(Hive::ConfigError) { manifest.proposal(output, manifest.baseline) }

        # Committed verify-manifest.json is read and validated; invalid paths, corrupt JSON, and >32 MiB fail closed.
        state.write("verify-manifest.json", { "mode" => 0o644, "bytes" => Base64.strict_encode64(
          JSON.generate("verify_path" => "run", "paths" => [ "run", "SKILL.md", "features/README.md", "features/answer.md" ])) })
        state.git("add", "verify-manifest.json")
        state.git("-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-qm", "commit ownership")
        committed = Hive::Verify::SetupManifest.new(source, state, "run")
        assert committed.within?("features/answer.md")
        assert_raises(Hive::ConfigError) { committed.bounded!({ "big" => { "bytes" => "x" * (32 * 1024 * 1024 + 1) } }) }

        state.write("verify-manifest.json", { "mode" => 0o644, "bytes" => Base64.strict_encode64(
          JSON.generate("verify_path" => "run", "paths" => [ "outside.txt" ])) })
        state.git("add", "verify-manifest.json")
        state.git("-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-qm", "bad ownership path")
        assert_match(/invalid verification ownership manifest/, assert_raises(Hive::ConfigError) {
          Hive::Verify::SetupManifest.new(source, state, "run")
        }.message)

        state.write("verify-manifest.json", { "mode" => 0o644, "bytes" => Base64.strict_encode64("{bad") })
        state.git("add", "verify-manifest.json")
        state.git("-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-qm", "corrupt ownership")
        assert_match(/invalid verification ownership manifest/, assert_raises(Hive::ConfigError) {
          Hive::Verify::SetupManifest.new(source, state, "run")
        }.message)

        # SetupRepository boundary checks: unsafe paths, non-dir parent, directory image, oversized index blob, and force-remove.
        assert_raises(Hive::ConfigError) { source.path("../escape") }
        File.write(source.path("plain"), "x")
        assert_raises(Hive::ConfigError) { source.path("plain/child") }
        assert_raises(Hive::ConfigError) { source.image("features") }
        source.git("add", "plain")
        real_git = source.method(:git)
        source.define_singleton_method(:git) do |*args, **kwargs|
          args.first(2) == [ "cat-file", "-s" ] ? (9 * 1024 * 1024).to_s : real_git.call(*args, **kwargs)
        end
        assert_match(/oversized staged/, assert_raises(Hive::ConfigError) { source.index_image("plain") }.message)
        source.define_singleton_method(:git) { |*args, **kwargs| real_git.call(*args, **kwargs) }
        source.set_index("plain", nil)
        assert_nil source.index_image("plain")
      end
    end
  end

  def test_treats_standalone_verify_directory_as_dedicated
    with_tmp_git_repo do |root|
      with_tmp_dir do |tmp|
        source = Hive::Verify::SetupRepository.new(root)
        state = source.independent_checkout(File.join(tmp, "state"), source.head)
        manifest = Hive::Verify::SetupManifest.new(source, state, ".verify/run")
        assert manifest.dedicated?
        assert manifest.within?(".verify/run")
        assert manifest.within?(".verify/helper.sh")
        refute manifest.within?("README.md")
      end
    end
  end
end
