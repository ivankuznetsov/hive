require "test_helper"
require "hive/verify/setup_proof"

class VerifySetupProofTest < Minitest::Test
  include HiveTestHelper

  def with_proof_fixture
    with_tmp_git_repo do |root|
      with_tmp_dir do |tmp|
        checkout = Hive::Verify::SetupRepository.new(root)
        files = {
          "run" => <<~'SCRIPT',
            #!/usr/bin/env ruby
            require "json"
            manifest = JSON.parse(File.binread(ENV.fetch("HIVE_VERIFY_SELF_PROOF_MANIFEST")))
            sha = manifest.fetch("source_sha")
            base = { schema_version: 1 }
            dir = ARGV[ARGV.index("--data-dir") + 1] if ARGV.include?("--data-dir")
            case ARGV.first
            when "info"
              puts JSON.generate(base.merge(schema: "hive-verify-adapter", surfaces: ["cli"], capabilities: %w[launch doctor cleanup]))
            when "launch"
              File.write(File.join(dir, "ready"), sha)
              puts JSON.generate(base.merge(schema: "hive-verify-launch", surfaces: ["cli"], source_sha: sha))
            when "doctor"
              ok = File.exist?(File.join(dir, "ready"))
              puts JSON.generate(base.merge(schema: "hive-verify-adapter-doctor", source_sha: sha, ok: ok))
              exit(ok ? 0 : 1)
            when "cleanup"
              File.open(File.join(File.dirname(ENV.fetch("HIVE_VERIFY_SELF_PROOF_MANIFEST")), "cleanup"), "a") { |f| f.puts dir }
            end
          SCRIPT
          "product" => "#!/bin/sh\necho 'saved answer'\n",
          "SKILL.md" => "Read back an answer with the shipped CLI.",
          "features/README.md" => "[A](a.md) and [B](b.md)",
          "features/a.md" => "Run ./product to retrieve the first saved answer.",
          "features/b.md" => "Run ./product to retrieve the second saved answer."
        }
        files.each do |path, contents|
          checkout.write(path, { "mode" => contents.start_with?("#!") ? 0o755 : 0o644,
                                 "bytes" => Base64.strict_encode64(contents) })
        end
        producer = File.join(tmp, "capture-agent")
        File.write(producer, <<~'SCRIPT')
          #!/usr/bin/env ruby
          require "json"
          if ARGV.include?("--version")
            puts "codex-cli 0.170.0"
            exit
          end
          prompt = STDIN.read
          journey = prompt.include?("second saved answer") ? "b" : "a"
          File.open(File.join(__dir__, "driven"), "a") { |f| f.puts journey }
          abort "producer failed" if File.exist?(File.join(__dir__, "fail"))
          unless ARGV.include?("--ignore-user-config") && ARGV.any? { |a| a.include?(ENV.fetch("HIVE_EVIDENCE_SOURCE_ROOT")) }
            abort "missing capture policy for the actual proof checkout"
          end
          mailbox = ENV.fetch("HIVE_EVIDENCE_CAPTURE_MAILBOX")
          name = "reply-1234567890abcdef12345678.fifo"
          reply = File.join(mailbox, name)
          File.mkfifo(reply, 0600)
          request = {operation: "terminal", name: journey, argv: ["./product"], reply: name}
          File.open(File.join(mailbox, "requests.fifo"), "w") { |f| f.puts JSON.generate(request) }
          result = JSON.parse(File.read(reply))
          abort result["error"] unless result["ok"]
          payload = result.fetch("payload")
          abort "product command failed" unless payload.fetch("exit_status").zero?
          representations = payload.fetch("representations").map { |row| row.slice("path", "media_type", "role") }
          entry = {kind: "terminal", claims: ["journey"], representations: representations, summary: "Read the saved answer."}
          puts JSON.generate(type: "item.completed", item: {type: "agent_message", text: JSON.generate(evidence: [entry])})
        SCRIPT
        File.chmod(0o755, producer)
        journeys = %w[features/a.md features/b.md]
        descriptor = { "source_sha" => checkout.head, "verify_path" => "run", "files" => files.except("product").transform_values do |data|
          { "mode" => data.start_with?("#!") ? 0o755 : 0o644, "sha256" => Digest::SHA256.hexdigest(data) }
        end, "journeys" => journeys, "new_journeys" => journeys }
        manifest_path = File.join(tmp, "manifest.json")
        File.write(manifest_path, JSON.generate(descriptor))
        config = { "agents" => { "codex" => { "bin" => producer } }, "timeout_sec" => { "artifacts" => 20 } }
        yield({ checkout:, config:, descriptor:, manifest_path: }, tmp)
      end
    end
  end

  def test_real_controller_captures_every_new_journey_and_cleans_each_session
    skip "Linux subreaper and bubblewrap required" unless live_capture_available?
    with_proof_fixture do |options, tmp|
      assert Hive::Verify::SetupProof.call(**options)
      assert_equal %w[a b], File.readlines(File.join(tmp, "driven"), chomp: true)
      runtime_dirs = File.readlines(File.join(tmp, "cleanup"), chomp: true)
      assert_equal 2, runtime_dirs.uniq.size
      runtime_dirs.each { |dir| refute_path_exists dir }
    end
  end

  def test_producer_failure_still_cleans_and_retires_the_runtime
    skip "Linux subreaper and bubblewrap required" unless live_capture_available?
    with_proof_fixture do |options, tmp|
      File.write(File.join(tmp, "fail"), "")
      error = assert_raises(Hive::ConfigError) { Hive::Verify::SetupProof.call(**options) }
      assert_match(/producer failed/, error.message)
      runtime_dir = File.read(File.join(tmp, "cleanup")).strip
      refute_path_exists runtime_dir
    end
  end

  def test_self_proof_refuses_a_changed_manifest_before_launch
    with_proof_fixture do |options, tmp|
      File.write(options.fetch(:manifest_path), "{}")
      error = assert_raises(Hive::Verify::AdapterDefectError) { Hive::Verify::SetupProof.call(**options) }
      assert_match(/manifest changed/, error.message)
      refute_path_exists File.join(tmp, "driven")
    end
  end

  def test_self_proof_rejects_bad_manifest_paths_unhealthy_doctor_and_invalid_producer_evidence
    with_proof_fixture do |options, tmp|
      # Manifest inside checkout or absent fails closed.
      inside = File.join(options[:checkout].root, "manifest.json")
      File.write(inside, JSON.generate(options[:descriptor]))
      assert_match(/invalid self-proof source or manifest/, assert_raises(Hive::Verify::AdapterDefectError) {
        Hive::Verify::SetupProof.call(**options.merge(manifest_path: inside))
      }.message)
      assert_match(/invalid self-proof manifest/, assert_raises(Hive::Verify::AdapterDefectError) {
        Hive::Verify::SetupProof.call(**options.merge(manifest_path: File.join(tmp, "missing.json")))
      }.message)

      # Failing doctor check raises AdapterDefectError with joined messages.
      File.chmod(0o644, options[:checkout].path("run"))
      options[:descriptor]["files"]["run"]["mode"] = 0o644
      File.write(options[:manifest_path], JSON.generate(options[:descriptor]))
      assert_raises(Hive::Verify::AdapterDefectError) { Hive::Verify::SetupProof.call(**options) }

      # validate_evidence! and produce! reject malformed proof payloads.
      proof = Hive::Verify::SetupProof.new(options[:checkout], options[:config], options[:descriptor], options[:manifest_path])
      proof.instance_variable_set(:@docs, { "SKILL.md" => "skill" })
      assert_match(/expected managed runtime proof/, assert_raises(Hive::Verify::AdapterDefectError) {
        proof.send(:validate_evidence!, [], %w[terminal], "features/a.md")
      }.message)
      assert_match(/unexpected proof kind/, assert_raises(Hive::Verify::AdapterDefectError) {
        proof.send(:validate_evidence!, [ { "kind" => "screenshot", "claims" => [ "journey" ] } ], %w[terminal], "features/a.md")
      }.message)
      assert_match(/inside the capture directory/, assert_raises(Hive::Verify::AdapterDefectError) {
        proof.send(:validate_evidence!, [ { "kind" => "terminal", "claims" => [ "journey" ], "representations" => [ { "path" => "other/a.txt" } ] } ],
                   %w[terminal], "features/a.md")
      }.message)

      profile = Hive::AgentProfiles.lookup("codex", cfg: options[:config])
      toolkit = Struct.new(:producer_runtime_policy, :producer_permission_arguments, :producer_add_dirs, :launch_environment)
                      .new(nil, [], [], {})
      [
        [ "plain non-json text\n", /complete proof descriptor/ ],
        [ JSON.generate(type: "item.completed", item: { type: "agent_message", text: JSON.generate(evidence: [], extra: 1) }) + "\n", /only evidence/ ],
        [ JSON.generate(type: "item.completed", item: { type: "agent_message", text: "{bad" }) + "\n", /invalid JSON proof descriptor/ ]
      ].each do |raw_output, pattern|
        with_replaced_singleton_method(Hive::Verify::SetupAgent, :run, ->(*_, **_) { raw_output }) do
          error = assert_raises(Hive::Verify::AdapterDefectError) do
            proof.send(:produce!, toolkit, profile, {}, tmp, "features/a.md", "doc")
          end
          assert_match(pattern, error.message)
        end
      end

      # An already MCP-isolated producer runtime policy bypasses redundant Hive::Mcp.with_launch.
      isolated_policy = Struct.new(:mcp_isolated, :permission_flags, :command_prefix, :executable, :cli_flags, :agent_add_dirs, :environment)
                              .new(true, [], [], nil, [], [], {})
      isolated_toolkit = Struct.new(:producer_runtime_policy, :producer_permission_arguments, :producer_add_dirs, :launch_environment)
                               .new(isolated_policy, [], [], {})
      seen_mcp = :unset
      valid_out = JSON.generate(type: "item.completed", item: { type: "agent_message", text: JSON.generate(evidence: [ { "kind" => "terminal" } ]) }) + "\n"
      with_replaced_singleton_method(Hive::Verify::SetupAgent, :run, ->(*_, mcp_launch: nil, **_) { seen_mcp = mcp_launch; valid_out }) do
        assert_equal [ { "kind" => "terminal" } ], proof.send(:produce!, isolated_toolkit, profile, {}, tmp, "features/a.md", "doc")
      end
      assert_nil seen_mcp
    end
  end

  def test_portable_self_proof_runs_doctor_negative_probe_and_retains_proof_without_bwrap
    with_proof_fixture do |options, _tmp|
      # Cover both web (screenshot/video) and cli (terminal) surface handling without requiring host bwrap.
      run_script = File.read(options[:checkout].path("run")).gsub('["cli"]', '["cli", "web"]')
      options[:checkout].write("run", { "mode" => 0o755, "bytes" => Base64.strict_encode64(run_script) })
      options[:descriptor]["files"]["run"]["sha256"] = Digest::SHA256.hexdigest(run_script)
      options[:descriptor]["new_journeys"] = []
      File.write(options[:manifest_path], JSON.generate(options[:descriptor]))

      fake_toolkit = Object.new
      closed_snapshots = nil
      fake_toolkit.define_singleton_method(:prepare!) do |writable_root:, **_|
        FileUtils.mkdir_p(writable_root)
        { "terminal" => true }
      end
      fake_toolkit.define_singleton_method(:producer_runtime_policy) { nil }
      fake_toolkit.define_singleton_method(:producer_permission_arguments) { [] }
      fake_toolkit.define_singleton_method(:producer_add_dirs) { [] }
      fake_toolkit.define_singleton_method(:launch_environment) { {} }
      fake_toolkit.define_singleton_method(:drain_mailbox!) { true }
      fake_toolkit.define_singleton_method(:verify_session_health!) { |_evidence| true }
      fake_toolkit.define_singleton_method(:verify_captures!) { |_evidence| true }
      fake_toolkit.define_singleton_method(:close) do |proof_snapshots: {}|
        closed_snapshots = proof_snapshots
        Hive::Verify::Runner.verify_proofs!(proof_snapshots)
      end

      stub_agent = lambda do |_request, cwd:, **_|
        original = File.join(cwd, "proof.cast")
        review = File.join(cwd, "proof.txt")
        File.write(original, "{\"version\":2,\"width\":80,\"height\":24}\n[0.1,\"o\",\"saved answer\\n\"]\n")
        File.write(review, "saved answer\n")
        entry = {
          "kind" => "terminal", "claims" => [ "journey" ], "summary" => "Read saved answer.",
          "representations" => [
            { "role" => "original", "media_type" => "application/x-asciinema+json", "path" => "capture/proof.cast" },
            { "role" => "review", "media_type" => "text/plain", "path" => "capture/proof.txt" }
          ]
        }
        JSON.generate(type: "item.completed", item: { type: "agent_message", text: JSON.generate(evidence: [ entry ]) }) + "\n"
      end

      with_replaced_singleton_method(Hive::Artifacts::CaptureToolkit, :new, ->(*_, **_) { fake_toolkit }) do
        with_replaced_singleton_method(Hive::Verify::SetupAgent, :run, stub_agent) do
          assert Hive::Verify::SetupProof.call(**options)
        end
      end
      assert_equal 2, closed_snapshots.size
    end
  end

  private

  def live_capture_available?
    RUBY_PLATFORM.include?("linux") && system("/usr/bin/bwrap", "--unshare-all", "--ro-bind", "/", "/", "--", "/bin/true",
                                             out: File::NULL, err: File::NULL)
  end
end
