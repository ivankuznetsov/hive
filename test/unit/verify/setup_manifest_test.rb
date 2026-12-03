require "test_helper"
require "hive/verify/setup_manifest"

class VerifySetupManifestTest < Minitest::Test
  include HiveTestHelper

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
        state = Hive::Verify::SetupRepository.new(tmp)
        manifest = Hive::Verify::SetupManifest.new(source, state, "run")
        ["run", "SKILL.md", "features/README.md", "features/answer.md"].each do |file|
          bytes = file.end_with?("README.md") ? "[Answer](answer.md)" : "verify answer"
          output.write(file, { "bytes" => Base64.strict_encode64(bytes), "mode" => 0o644 })
        end
        images, claims, journeys = manifest.proposal(output, manifest.baseline)
        assert_equal ["features/answer.md"], journeys
        assert_equal images.keys.sort, claims.sort
        output.write("features/roadmap.md", source.image("features/roadmap.md"))
        assert_raises(Hive::ConfigError) { manifest.proposal(output, manifest.baseline) }
      end
    end
  end
end
