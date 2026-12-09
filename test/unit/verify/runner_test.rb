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

  def test_launch_cleanup_restart_port_and_snapshot_edge_cases
    skip "Linux subreaper required" unless RUBY_PLATFORM.include?("linux")

    # checkout_snapshot covers symlinks and deleted tracked files.
    File.write(File.join(@root, "tracked.txt"), "v1")
    system("git", "-C", @root, "add", "tracked.txt", exception: true)
    system("git", "-C", @root, "-c", "user.name=fixture", "-c", "user.email=fixture@example.test",
           "commit", "-qm", "add tracked", exception: true)
    File.unlink(File.join(@root, "tracked.txt"))
    File.symlink("missing-target", File.join(@root, "link.txt"))
    assert_equal [ "cli" ], @runner.info!.fetch("surfaces")
    File.unlink(File.join(@root, "link.txt"))
    system("git", "-C", @root, "checkout", "--", "tracked.txt", exception: true)

    # private_directory! rejects group/world-readable directory; port_released! rejects busy port.
    Dir.mktmpdir do |bad|
      File.chmod(0o755, bad)
      assert_match(/unsafe verification custody/, assert_raises(Hive::ConfigError) { Hive::Verify::Runner.private_directory!(bad) }.message)
    end
    TCPServer.open("127.0.0.1", 0) do |server|
      assert_match(/still in use/, assert_raises(Hive::Verify::AdapterDefectError) {
        Hive::Verify::Runner.port_released!(server.local_address.ip_port)
      }.message)
    end

    # launch! cleans up when anchor starts but adapter launch exits non-zero, and discards session when custody.start! fails.
    bad_custody = Object.new
    bad_custody.define_singleton_method(:start!) { |**_| raise Hive::ConfigError, "no anchor" }
    failing_start = Hive::Verify::Runner.new(source_root: @root, config: {}, custody_root: @custody_root, custody: bad_custody)
    failing_start.instance_variable_set(:@info, { "surfaces" => [ "cli" ], "capabilities" => %w[launch doctor cleanup] })
    assert_match(/no anchor/, assert_raises(Hive::ConfigError) { failing_start.launch! }.message)
    assert_empty Dir.children(@custody_root)

    # Web surface exercises verify_listener!, doctor! mismatched port, restart! reused instance_id, and collect_error on cleanup failure.
    web_script = <<~'SCRIPT'
      #!/usr/bin/env ruby
      require "json"
      require "socket"
      dir = ARGV[ARGV.index("--data-dir") + 1] if ARGV.include?("--data-dir")
      port = Integer(ARGV[ARGV.index("--port") + 1]) if ARGV.include?("--port")
      sha = IO.popen(%w[git rev-parse HEAD], &:read).strip
      envelope = { schema_version: 1 }
      case ARGV.first
      when "info"
        puts JSON.generate(envelope.merge(schema: "hive-verify-adapter", surfaces: ["web"], capabilities: %w[launch doctor cleanup]))
      when "launch"
        abort "launch boom" if File.exist?(File.join(File.dirname(dir), "fail-launch"))
        pidfile = File.join(dir, "srv.pid")
        if File.exist?(pidfile)
          old_pid = Integer(File.read(pidfile))
          begin
            Process.kill("KILL", old_pid)
          rescue Errno::ESRCH
          end
          50.times do
            Process.kill(0, old_pid)
            sleep 0.02
          rescue Errno::ESRCH
            break
          end
        end
        pid = Process.spawn(RbConfig.ruby, "-rsocket", "-e", "s = TCPServer.new('127.0.0.1', Integer(ARGV[0])); loop { s.accept.close }", port.to_s,
                            in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true)
        File.write(pidfile, pid.to_s)
        50.times do
          begin
            Socket.tcp("127.0.0.1", port, connect_timeout: 0.2, &:close)
            break
          rescue Errno::ECONNREFUSED
            sleep 0.02
          end
        end
        puts JSON.generate(envelope.merge(schema: "hive-verify-launch", surfaces: ["web"], source_sha: sha,
                                          port: port, base_url: "http://127.0.0.1:#{port}", instance_id: "fixed-id"))
      when "doctor"
        reported_port = File.exist?(File.join(dir, "bad-port")) ? port + 1 : port
        puts JSON.generate(envelope.merge(schema: "hive-verify-adapter-doctor", ok: true, source_sha: sha,
                                          port: reported_port, instance_id: "fixed-id"))
      when "cleanup"
        pidfile = File.join(dir, "srv.pid")
        if File.exist?(pidfile)
          pid = Integer(File.read(pidfile))
          begin
            Process.kill("KILL", pid)
          rescue Errno::ESRCH
          end
          50.times do
            Process.kill(0, pid)
            sleep 0.02
          rescue Errno::ESRCH
            break
          end
        end
        abort "cleanup failed" if File.exist?(File.join(dir, "fail-cleanup"))
      end
    SCRIPT
    File.write(@adapter, web_script)
    File.chmod(0o755, @adapter)
    system("git", "-C", @root, "add", ".hive/verify/run", exception: true)
    system("git", "-C", @root, "-c", "user.name=fixture", "-c", "user.email=fixture@example.test",
           "commit", "-qm", "web adapter", exception: true)

    web_runner = Hive::Verify::Runner.new(source_root: @root, config: {}, custody_root: @custody_root)
    web_runner.launch!
    assert web_runner.doctor!.fetch("ok")
    File.write(File.join(web_runner.data_dir, "bad-port"), "1")
    assert_match(/doctor port differs/, assert_raises(Hive::Verify::AdapterDefectError) { web_runner.doctor! }.message)
    File.unlink(File.join(web_runner.data_dir, "bad-port"))
    assert_match(/reused the previous instance_id/, assert_raises(Hive::Verify::AdapterDefectError) { web_runner.restart! }.message)
    File.write(File.join(web_runner.data_dir, "fail-cleanup"), "1")
    assert_match(/cleanup exited 1/, assert_raises(Hive::Verify::AdapterDefectError) { web_runner.cleanup! }.message)

    # launch! rescues failure after anchor is active and invokes cleanup!
    File.write(@adapter, File.read(@adapter).sub('when "launch"', "when \"launch\"\n  abort 'launch failed'"))
    system("git", "-C", @root, "add", ".hive/verify/run", exception: true)
    system("git", "-C", @root, "-c", "user.name=fixture", "-c", "user.email=fixture@example.test",
           "commit", "-qm", "broken launch", exception: true)
    failing_launch = Hive::Verify::Runner.new(source_root: @root, config: {}, custody_root: @custody_root)
    assert_match(/launch exited 1/, assert_raises(Hive::Verify::AdapterDefectError) { failing_launch.launch! }.message)
  end

  def test_reconcile_interrupted_runtimes_recovers_and_rejects_unsafe_journals
    skip "Linux subreaper required" unless RUBY_PLATFORM.include?("linux")

    # Missing custody_root is a no-op.
    assert_nil Hive::Verify::Runner.reconcile_interrupted_runtimes!(
      custody_root: File.join(@custody_root, "absent"), source_root: @root, config: {}
    )

    # Invalid directory name fails closed.
    Dir.mktmpdir do |dir|
      File.chmod(0o700, dir)
      Dir.mkdir(File.join(dir, "not-a-hex-run-id"), 0o700)
      assert_match(/invalid verification custody entry/, assert_raises(Hive::ConfigError) {
        Hive::Verify::Runner.reconcile_interrupted_runtimes!(custody_root: dir, source_root: @root, config: {})
      }.message)
    end

    # Empty session dir without custody.json is cleaned up safely.
    Dir.mktmpdir do |dir|
      File.chmod(0o700, dir)
      run_id = "a" * 32
      session = File.join(dir, run_id)
      Dir.mkdir(session, 0o700)
      Hive::Verify::Runner.reconcile_interrupted_runtimes!(custody_root: dir, source_root: @root, config: {})
      refute_path_exists session
    end

    # World-readable custody.json, corrupt JSON, contradictory source_root, and mismatched source_sha fail closed.
    Dir.mktmpdir do |dir|
      File.chmod(0o700, dir)
      run_id = "b" * 32
      session = File.join(dir, run_id)
      Dir.mkdir(session, 0o700)
      data_dir = File.join(session, "data")
      Dir.mkdir(data_dir, 0o700)
      journal = File.join(session, "custody.json")
      File.write(journal, "{}")
      File.chmod(0o644, journal)
      assert_match(/unsafe verification custody record/, assert_raises(Hive::ConfigError) {
        Hive::Verify::Runner.reconcile_interrupted_runtimes!(custody_root: dir, source_root: @root, config: {})
      }.message)

      File.chmod(0o600, journal)
      File.write(journal, "{broken")
      assert_match(/reconciliation failed/, assert_raises(Hive::ConfigError) {
        Hive::Verify::Runner.reconcile_interrupted_runtimes!(custody_root: dir, source_root: @root, config: {})
      }.message)

      sha = IO.popen([ "git", "-C", @root, "rev-parse", "HEAD" ], &:read).strip
      receipt_path = File.join(session, "anchor-exit")
      File.write(receipt_path, "nonce123")
      base_record = {
        "run_id" => run_id, "source_root" => File.realpath(@root), "adapter_path" => ".hive/verify/run",
        "source_sha" => sha, "allocated_port" => nil, "data_dir" => data_dir,
        "runtime_endpoint" => {}, "resources" => [],
        "custody_anchor_pid" => 999_999_999, "custody_anchor_start_time" => "1",
        "custody_anchor_nonce" => "nonce123", "custody_anchor_receipt" => receipt_path
      }

      File.write(journal, JSON.generate(base_record.merge("source_root" => "/wrong")))
      assert_match(/contradicts/, assert_raises(Hive::ConfigError) {
        Hive::Verify::Runner.reconcile_interrupted_runtimes!(custody_root: dir, source_root: @root, config: {})
      }.message)

      File.write(journal, JSON.generate(base_record.merge("source_sha" => "0" * 40)))
      assert_match(/recorded source commit/, assert_raises(Hive::ConfigError) {
        Hive::Verify::Runner.reconcile_interrupted_runtimes!(custody_root: dir, source_root: @root, config: {})
      }.message)

      # Matching record recovers cleanly and removes the interrupted session.
      File.write(File.join(data_dir, "seed"), run_id)
      File.write(journal, JSON.generate(base_record))
      Hive::Verify::Runner.reconcile_interrupted_runtimes!(custody_root: dir, source_root: @root, config: {})
      refute_path_exists session
    end
  end

  def test_standalone_verify_auto_discovery_dual_run_id_restart_verb_and_family_consistency
    skip "Linux subreaper required" unless RUBY_PLATFORM.include?("linux")
    Dir.mktmpdir("verify-standalone-source") do |root|
      system("git", "init", "-q", root, exception: true)
      adapter = File.join(root, ".verify/run")
      FileUtils.mkdir_p(File.dirname(adapter))
      File.write(adapter, <<~'SCRIPT')
        #!/usr/bin/env ruby
        require "json"
        dir = ARGV[ARGV.index("--data-dir") + 1] if ARGV.include?("--data-dir")
        sha = IO.popen(%w[git rev-parse HEAD], &:read).strip
        envelope = {schema_version: 1}
        case ARGV.first
        when "info"
          puts JSON.generate(envelope.merge(schema: "verify-adapter", surfaces: ["cli"], capabilities: %w[launch doctor cleanup restart fuzz]))
        when "launch"
          abort "VERIFY_RUN_ID mismatch" unless ENV.fetch("VERIFY_RUN_ID") == ENV.fetch("HIVE_VERIFY_RUN_ID")
          File.write(File.join(dir, "seed"), "v1")
          File.write(File.join(dir, "instance"), "inst-1")
          puts JSON.generate(envelope.merge(schema: "verify-launch", surfaces: ["cli"], source_sha: sha, instance_id: "inst-1"))
        when "restart"
          mode = File.exist?(File.join(dir, "restart-mode")) ? File.read(File.join(dir, "restart-mode")).strip : "receipt"
          if mode == "empty"
            File.write(File.join(dir, "instance"), "inst-3")
          elsif mode == "reuse"
            puts JSON.generate(envelope.merge(schema: "verify-launch", surfaces: ["cli"], source_sha: sha, instance_id: File.read(File.join(dir, "instance")).strip))
          else
            File.write(File.join(dir, "instance"), "inst-2")
            puts JSON.generate(envelope.merge(schema: "verify-launch", surfaces: ["cli"], source_sha: sha, instance_id: "inst-2"))
          end
        when "doctor"
          ok = File.file?(File.join(dir, "seed"))
          inst = File.exist?(File.join(dir, "instance")) ? File.read(File.join(dir, "instance")).strip : nil
          payload = envelope.merge(schema: "verify-adapter-doctor", ok: ok, source_sha: sha)
          payload[:instance_id] = inst if inst
          puts JSON.generate(payload)
          exit(ok ? 0 : 1)
        when "cleanup"
          File.unlink(File.join(dir, "seed")) if File.exist?(File.join(dir, "seed"))
        end
      SCRIPT
      File.chmod(0o755, adapter)
      system("git", "-C", root, "add", ".", exception: true)
      system("git", "-C", root, "-c", "user.name=fixture", "-c", "user.email=fixture@example.test",
             "commit", "-qm", "standalone fixture", exception: true)

      runner = Hive::Verify::Runner.new(source_root: root, config: {}, custody_root: @custody_root)
      assert_equal ".verify/run", runner.path
      assert_equal "verify-adapter", runner.info!.fetch("schema")
      assert runner.negative_doctor_probe!(surfaces: [ "cli" ])
      assert_equal "inst-1", runner.launch!.fetch("instance_id")
      assert runner.doctor!.fetch("ok")

      # restart capability with updated verify-launch receipt
      assert_equal "inst-2", runner.restart!.fetch("instance_id")

      # restart capability preserving instance_id (standalone agent-verify contract)
      File.write(File.join(runner.data_dir, "restart-mode"), "reuse")
      assert_equal "inst-2", runner.restart!.fetch("instance_id")

      # restart capability with empty stdout updates instance_id from doctor
      File.write(File.join(runner.data_dir, "restart-mode"), "empty")
      assert_equal "inst-3", runner.restart!.fetch("instance_id")
      runner.cleanup!

      # Mixed schema family (verify-adapter info + hive-verify-launch) fails closed.
      File.write(adapter, File.read(adapter).sub('schema: "verify-launch"', 'schema: "hive-verify-launch"'))
      mixed = Hive::Verify::Runner.new(source_root: root, config: {}, custody_root: @custody_root)
      assert_raises(Hive::Verify::AdapterDefectError) { mixed.launch! }

      # Ambiguity when both .hive/verify/run and .verify/run exist fails closed.
      FileUtils.mkdir_p(File.join(root, ".hive/verify"))
      File.write(File.join(root, ".hive/verify/run"), "#!/bin/sh\nexit 0\n")
      assert_raises(Hive::Verify::AmbiguousAdapterError) do
        Hive::Verify::Runner.new(source_root: root, config: {}, custody_root: @custody_root)
      end
    ensure
      runner&.cleanup! if runner&.active?
      mixed&.cleanup! if mixed&.active?
    end
  end
end
