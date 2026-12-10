require "test_helper"
require "hive/verify/path_resolver"

class VerifyPathResolverTest < Minitest::Test
  include HiveTestHelper

  Resolver = Hive::Verify::PathResolver

  def test_auto_discovers_hive_or_standalone_and_defaults_when_absent
    with_tmp_dir do |root|
      absent = Resolver.resolve(source_root: root, config: {})
      assert_equal ".hive/verify/run", absent.path
      assert_equal :default, absent.source
      assert absent.unconfigured?
      refute absent.ambiguous?
      refute absent.standalone?
      assert_equal ".hive/verify", absent.directory

      write_file(File.join(root, ".verify/run"), "#!/bin/sh\n")
      standalone = Resolver.resolve!(source_root: root, config: {})
      assert_equal ".verify/run", standalone.path
      assert_equal :standalone, standalone.source
      assert standalone.standalone?
      refute standalone.unconfigured?
      assert_equal ".verify", standalone.directory

      FileUtils.rm_rf(File.join(root, ".verify"))
      write_file(File.join(root, ".hive/verify/run"), "#!/bin/sh\n")
      hive = Resolver.resolve!(source_root: root, config: {})
      assert_equal ".hive/verify/run", hive.path
      assert_equal :hive, hive.source
      refute hive.standalone?
      refute hive.unconfigured?
      assert_equal ".hive/verify", hive.directory
    end
  end

  def test_fails_closed_when_both_exist_and_honors_explicit_config
    with_tmp_dir do |root|
      write_file(File.join(root, ".hive/verify/run"), "#!/bin/sh\n")
      write_file(File.join(root, ".verify/run"), "#!/bin/sh\n")
      write_file(File.join(root, ".hive-state/config.yml"), "verify:\n  mode: auto\n")

      omitted_cfg = Hive::Config.load(root)
      ambiguous = Resolver.resolve(source_root: root, config: omitted_cfg)
      assert ambiguous.ambiguous?
      assert_nil ambiguous.path
      assert_nil ambiguous.directory
      refute ambiguous.unconfigured?
      assert_includes ambiguous.error, ".hive/verify/run"
      assert_includes ambiguous.error, ".verify/run"
      assert_includes ambiguous.error, ".hive-state/config.yml"
      assert_raises(Hive::Verify::AmbiguousAdapterError) { Resolver.resolve!(source_root: root, config: omitted_cfg) }

      %w[.hive/verify/run .verify/run bin/custom-verify].each do |explicit|
        write_file(File.join(root, ".hive-state/config.yml"), YAML.dump("verify" => { "path" => explicit }))
        cfg = Hive::Config.load(root)
        resolved = Resolver.resolve!(source_root: root, config: cfg)
        assert_equal explicit, resolved.path
        assert_equal :configured, resolved.source
        assert_equal(explicit == "bin/custom-verify", resolved.unconfigured?)
      end

      mutated = omitted_cfg.merge("verify" => omitted_cfg.fetch("verify").merge("path" => "tools/run"))
      assert_equal "tools/run", Resolver.resolve!(source_root: root, config: mutated).path
    end
  end

  def test_handles_symlinks_blocked_ancestors_and_missing_source_root
    assert_equal ".hive/verify/run", Resolver.resolve(source_root: nil, config: nil).path
    assert Resolver.resolve(source_root: nil, config: { "verify" => { "path" => "bin/run" } }).unconfigured?

    with_tmp_dir do |root|
      FileUtils.mkdir_p(File.join(root, ".verify"))
      File.symlink("dangling", File.join(root, ".verify/run"))
      dangling = Resolver.resolve(source_root: root, config: {})
      assert_equal ".verify/run", dangling.path
      refute dangling.unconfigured?

      write_file(File.join(root, ".hive/verify/run"), "#!/bin/sh\n")
      assert Resolver.resolve(source_root: root, config: {}).ambiguous?

      FileUtils.rm_rf(File.join(root, ".verify"))
      File.write(File.join(root, ".verify"), "unrelated file")
      assert_equal ".hive/verify/run", Resolver.resolve!(source_root: root, config: {}).path

      FileUtils.rm_rf(File.join(root, ".hive"))
      blocked_standalone = Resolver.resolve(source_root: root, config: {})
      assert_equal ".verify/run", blocked_standalone.path
      refute blocked_standalone.unconfigured?

      File.unlink(File.join(root, ".verify"))
      File.write(File.join(root, ".hive"), "not a directory")
      blocked_hive = Resolver.resolve(source_root: root, config: {})
      assert_equal ".hive/verify/run", blocked_hive.path
      refute blocked_hive.unconfigured?
    end
  end

  private

  def write_file(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end
end
