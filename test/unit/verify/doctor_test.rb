require "test_helper"
require "hive/verify/doctor"

class VerifyDoctorTest < Minitest::Test
  INFO = { "schema" => "hive-verify-adapter", "schema_version" => 1, "surfaces" => %w[cli web],
           "capabilities" => %w[launch doctor cleanup reset] }.freeze

  def setup
    @root = Dir.mktmpdir
    @dir = File.join(@root, ".hive/verify")
    FileUtils.mkdir_p(File.join(@dir, "features"))
    File.write(File.join(@dir, "SKILL.md"), "Use the CLI to read back the saved answer.")
    File.write(File.join(@dir, "features/README.md"), "Drive the [answer](answer.md) journey.")
    File.write(File.join(@dir, "features/answer.md"), "Answer Q1, then read it back.")
    @adapter = File.join(@dir, "run")
    File.write(@adapter, "#!/bin/sh\nprintf '%s\\n' '#{JSON.generate(INFO)}'\n")
    File.chmod(0o755, @adapter)
    system("git", "-C", @root, "init", "-q", exception: true)
    system("git", "-C", @root, "-c", "user.name=Test", "-c", "user.email=test@example.org",
           "commit", "--allow-empty", "-qm", "baseline", exception: true)
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_valid_uncommitted_adapter_reports_declared_capabilities
    %w[codex pi].each do |agent|
      report = doctor({ "artifacts" => { "evidence" => { "producer" => { "agent" => agent } } } }).call
      assert report.fetch("ok"), report.fetch("checks").inspect
      assert_equal INFO.fetch("surfaces"), report.fetch("surfaces")
      assert_equal INFO.fetch("capabilities"), report.fetch("capabilities")
      assert_equal "hive-verify-doctor", report.fetch("schema")
    end
  end

  def test_mutating_info_and_incapable_producer_are_named_independently
    File.write(File.join(@root, "dirty"), "prior")
    File.write(@adapter, File.read(@adapter).sub("printf", "echo changed > dirty\nprintf"))
    report = doctor({ "artifacts" => { "evidence" => { "producer" => { "agent" => "claude" } } } }).call
    refute report.fetch("ok")
    assert_equal %w[info producer], report.fetch("checks").reject { |row| row.fetch("ok") }.map { |r| r.fetch("name") }
  end

  def test_missing_document_and_unsafe_adapter_are_named
    File.chmod(0o666, @adapter)
    File.unlink(File.join(@dir, "features/README.md"))
    refute doctor.unconfigured?
    report = doctor.call
    assert_equal %w[adapter documents], report.fetch("checks").reject { |row| row.fetch("ok") }.map { |r| r.fetch("name") }
  end

  def test_disabled_skips_adapter_execution_and_missing_is_distinct_from_invalid
    File.unlink(@adapter)
    assert doctor.unconfigured?
    refute doctor.call.fetch("ok")
    assert doctor({ "verify" => { "mode" => "disabled" } }).call.fetch("ok")
    File.symlink("dangling", @adapter)
    refute doctor.unconfigured?
    FileUtils.rm_rf(File.join(@root, ".hive"))
    File.write(File.join(@root, ".hive"), "not a directory")
    refute doctor.unconfigured?
  end

  def test_auto_discovers_standalone_verify_and_fails_closed_when_both_exist
    FileUtils.rm_rf(File.join(@root, ".hive"))
    standalone_dir = File.join(@root, ".verify")
    FileUtils.mkdir_p(File.join(standalone_dir, "features"))
    File.write(File.join(standalone_dir, "SKILL.md"), "Drive the standalone CLI.")
    File.write(File.join(standalone_dir, "features/README.md"), "[Demo](demo.md)")
    File.write(File.join(standalone_dir, "features/demo.md"), "Run the CLI and read back state.")
    standalone_info = { "schema" => "verify-adapter", "schema_version" => 1,
                        "surfaces" => %w[cli], "capabilities" => %w[launch doctor cleanup restart fuzz] }
    standalone_run = File.join(standalone_dir, "run")
    File.write(standalone_run, "#!/bin/sh\nprintf '%s\\n' '#{JSON.generate(standalone_info)}'\n")
    File.chmod(0o755, standalone_run)

    refute doctor.unconfigured?
    report = doctor.call
    assert report.fetch("ok"), report.fetch("checks").inspect
    assert_equal ".verify/run", report.fetch("path")
    assert_equal %w[cli], report.fetch("surfaces")
    assert_equal standalone_info.fetch("capabilities"), report.fetch("capabilities")

    # Adding .hive/verify/run without explicit verify.path fails closed on ambiguity.
    FileUtils.mkdir_p(File.join(@root, ".hive/verify"))
    File.write(File.join(@root, ".hive/verify/run"), "#!/bin/sh\nexit 0\n")
    File.chmod(0o755, File.join(@root, ".hive/verify/run"))
    refute doctor.unconfigured?
    ambiguous = doctor.call
    refute ambiguous.fetch("ok")
    assert_equal ".hive/verify/run, .verify/run", ambiguous.fetch("path")
    adapter_check = ambiguous.fetch("checks").find { |row| row.fetch("name") == "adapter" }
    refute adapter_check.fetch("ok")
    assert_includes adapter_check.fetch("message"), "verify.path"

    # Explicit verify.path disambiguates cleanly.
    disambiguated = doctor({ "verify" => { "path" => ".verify/run" } }).call
    assert disambiguated.fetch("ok"), disambiguated.fetch("checks").inspect
    assert_equal ".verify/run", disambiguated.fetch("path")
  end

  private

  def doctor(config = {})
    Hive::Verify::Doctor.new(source_root: @root, config:)
  end
end
