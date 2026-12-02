require "test_helper"
require "hive/verify/runner"

class VerificationRunnerTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir("verify-source")
    @custody_root = Dir.mktmpdir("verify-custody")
    system("git", "init", "-q", @root, exception: true)
    @adapter = File.join(@root, ".hive/verify/run")
    FileUtils.mkdir_p(File.dirname(@adapter))
    File.write(@adapter, <<~'SCRIPT')
      #!/usr/bin/env ruby
      require "json"
      dir = ARGV[ARGV.index("--data-dir") + 1] if ARGV.include?("--data-dir")
      sha = IO.popen(%w[git rev-parse HEAD], &:read).strip
      envelope = {schema_version: 1}
      case ARGV.first
      when "info"
        puts JSON.generate(envelope.merge(schema: "hive-verify-adapter", surfaces: ["cli"], capabilities: %w[launch doctor cleanup]))
      when "launch"
        abort "ambient credentials" if ENV.key?("GH_TOKEN") || ENV.key?("SSH_AUTH_SOCK")
        abort "home permissions" unless (File.stat(ENV.fetch("HOME")).mode & 0777) == 0700
        File.write(File.join(dir, "seed"), ENV.fetch("HIVE_VERIFY_RUN_ID"))
        puts JSON.generate(envelope.merge(schema: "hive-verify-launch", surfaces: ["cli"], source_sha: sha))
      when "doctor"
        ok = File.file?(File.join(dir, "seed"))
        puts JSON.generate(envelope.merge(schema: "hive-verify-adapter-doctor", ok: ok, source_sha: sha))
        exit(ok ? 0 : 1)
      when "cleanup"
        File.unlink(File.join(dir, "seed"))
      end
    SCRIPT
    File.chmod(0755, @adapter)
    system("git", "-C", @root, "add", ".", exception: true)
    system("git", "-C", @root, "-c", "user.name=fixture", "-c", "user.email=fixture@example.test",
           "commit", "-qm", "fixture", exception: true)
    @runner = Hive::Verify::Runner.new(source_root: @root, config: {}, custody_root: @custody_root)
  end

  def teardown
    FileUtils.remove_entry_secure(@root)
    FileUtils.remove_entry_secure(@custody_root)
  end

  def test_lifecycle_and_proof_survival
    skip "Linux subreaper required" unless RUBY_PLATFORM.include?("linux")
    @runner.negative_doctor_probe!(surfaces: [ "cli" ])
    @runner.launch!
    assert @runner.doctor!.fetch("ok")
    data = @runner.data_dir
    assert_match(/\A[\da-f]+\z/, File.read(File.join(data, "seed")))
    @runner.restart!
    proof = File.join(@custody_root, "proof.txt")
    File.write(proof, "saved answer")
    @runner.cleanup!(proof_snapshots: { proof => [ File.size(proof), Digest::SHA256.file(proof).hexdigest ] })
    refute_path_exists data
    assert_equal "saved answer", File.read(proof)
  ensure
    @runner.cleanup! if @runner&.active?
  end

  def test_failed_probe_checks_frozen_identity_with_verb_diagnostic
    seen = []
    File.write(@adapter, "#!/bin/sh\necho failed-check >&2\nexit 2\n")
    runner = Hive::Verify::Runner.new(source_root: @root, config: {}, identity_guard: ->(diagnostic) {
      seen << diagnostic
      raise "frozen identity moved" if diagnostic
    })
    error = assert_raises(RuntimeError) { runner.info! }
    assert_equal "frozen identity moved", error.message
    assert_match(/info.*failed-check/, seen.fetch(0))
  end

  def test_negative_probe_rejects_usage_error
    File.write(@adapter, "#!/bin/sh\nexit 64\n")
    error = assert_raises(Hive::Verify::AdapterDefectError) { @runner.negative_doctor_probe!(surfaces: %w[web]) }
    assert_match(/doctor exited 64/, error.message)
  end

  def test_cleanup_detects_changed_retained_bytes
    proof = File.join(@custody_root, "proof")
    File.write(proof, "one")
    expected = { proof => [ 3, Digest::SHA256.file(proof).hexdigest ] }
    File.write(proof, "two")
    assert_raises(Hive::Verify::AdapterDefectError) { Hive::Verify::Runner.verify_proofs!(expected) }
    File.unlink(proof)
    assert_raises(Hive::Verify::AdapterDefectError) { Hive::Verify::Runner.verify_proofs!(expected) }
  end

  def test_info_accepts_unchanged_dirty_file_but_catches_dirty_content_mutation
    File.write(File.join(@root, "dirty"), "before")
    assert_equal [ "cli" ], @runner.info!.fetch("surfaces")
    original = File.read(@adapter)
    File.write(@adapter, original.sub('when "info"', "when \"info\"\n  File.write('dirty', 'after')"))
    error = assert_raises(Hive::Verify::AdapterDefectError) { @runner.info! }
    assert_match(/checkout changed/, error.message)
  end
end
