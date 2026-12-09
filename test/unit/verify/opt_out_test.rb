require "test_helper"
require "hive/verify/opt_out"

class VerifyOptOutTest < Minitest::Test
  Reader = Hive::Verify::OptOut

  def test_reads_only_explicit_frontmatter_in_operator_owned_files
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "task.md"), frontmatter("verify_opt_out: bypass"))
      File.write(File.join(dir, "plan.md"), "# Plan\nverify_opt_out: bypass\n")
      assert_nil Reader.read(dir)
      File.write(File.join(dir, "idea.md"), frontmatter('verify_opt_out: "docs-only migration"'))
      assert_equal "docs-only migration", Reader.read(dir)
      File.unlink(File.join(dir, "idea.md"))
      File.write(File.join(dir, "plan.md"), frontmatter("verify_opt_out: |\n  deferred\n  migration"))
      assert_equal "deferred\nmigration\n", Reader.read(dir)
    end
  end

  def test_unauthorized_edits_include_respellings_and_malformed_declarations
    assert_nil Reader.read_content(frontmatter("details: unchanged"))
    a = Reader.read_content(frontmatter('verify_opt_out: "résumé"'))
    assert_equal a, Reader.read_content(frontmatter("details: unrelated\n" + 'verify_opt_out: "résumé"'))
    refute_equal a, Reader.read_content(frontmatter("verify_opt_out: résumé"))
    refute_nil Reader.read_content(frontmatter("verify_opt_out: [unterminated"))
    refute_nil Reader.read_content(frontmatter("verify_opt_out: false"))
    refute_nil Reader.read_content("---\nverify_opt_out: missing-closing-fence\n")
  end

  def test_malformed_or_indirect_waivers_fail_closed_in_both_anchors
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "idea.md"), frontmatter("verify_opt_out: valid"))
      [ "verify_opt_out: true", 'verify_opt_out: "  "', "verify_opt_out: [",
        "verify_opt_out: first\nverify_opt_out: second", "<<: {verify_opt_out: nested}",
        "verify_opt_out: " + ("a" * Hive::PlanFrontmatter::MAX_FRONTMATTER_BYTES)
      ].each do |yaml|
        File.write(File.join(dir, "plan.md"), frontmatter(yaml))
        assert_nil Reader.read(dir)
      end
    end
  end

  def test_symlink_cannot_delegate_waiver_authority
    Dir.mktmpdir do |dir|
      target = File.join(dir, "task.md")
      File.write(target, frontmatter("verify_opt_out: bypass"))
      File.symlink(target, File.join(dir, "plan.md"))
      assert_nil Reader.read(dir)
    end
  end

  def test_policy_changes_bind_enforced_generations
    Dir.mktmpdir do |dir|
      resolve = ->(config) { Hive::Verify::Policy.resolve(config:, task_folder: dir) }
      policy = resolve.call({})
      assert policy.enforced?
      assert_equal "verify-v1:auto:.hive/verify/run", policy.binding
      assert_equal "verify-v1:required:bin/run", resolve.call("verify" => { "mode" => "required", "path" => "bin/run" }).binding
      refute resolve.call("verify" => { "mode" => "disabled" }).enforced?
      File.write(File.join(dir, "plan.md"), frontmatter("verify_opt_out: operator-approved"))
      assert_nil resolve.call({}).binding
    end
  end

  def test_policy_resolves_standalone_and_fails_closed_on_ambiguity
    Dir.mktmpdir do |task_dir|
      Dir.mktmpdir do |repo|
        FileUtils.mkdir_p(File.join(repo, ".verify"))
        File.write(File.join(repo, ".verify/run"), "#!/bin/sh\n")

        standalone = Hive::Verify::Policy.resolve(config: {}, task_folder: task_dir, source_root: repo)
        assert_equal ".verify/run", standalone.path
        assert_equal ".verify", standalone.directory!
        assert_equal "verify-v1:auto:.verify/run", standalone.binding
        refute standalone.ambiguous?

        FileUtils.mkdir_p(File.join(repo, ".hive/verify"))
        File.write(File.join(repo, ".hive/verify/run"), "#!/bin/sh\n")

        ambiguous = Hive::Verify::Policy.resolve(config: {}, task_folder: task_dir, source_root: repo)
        assert ambiguous.ambiguous?
        assert_equal "verify-v1:auto:ambiguous", ambiguous.binding
        assert_raises(Hive::Verify::AmbiguousAdapterError) { ambiguous.directory! }

        disabled = Hive::Verify::Policy.resolve(config: { "verify" => { "mode" => "disabled" } },
                                                task_folder: task_dir, source_root: repo)
        refute disabled.enforced?
        refute disabled.ambiguous?
        assert_equal ".hive/verify", disabled.directory!
      end
    end
  end

  private

  def frontmatter(yaml)
    "---\n#{yaml}\n---\n# Body\n"
  end
end
