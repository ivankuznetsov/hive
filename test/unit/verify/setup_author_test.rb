require "test_helper"
require "hive/verify/setup_author"
require "hive/verify/setup_manifest"

class VerifySetupAuthorTest < Minitest::Test
  include HiveTestHelper

  def with_author
    with_tmp_git_repo do |root|
      with_tmp_dir do |tmp|
        live = Hive::Verify::SetupRepository.new(root)
        state_dir = File.join(root, ".hive-state")
        Dir.mkdir(state_dir)
        state = Hive::Verify::SetupRepository.new(state_dir)
        state.git("init", "-q")
        manifest = Hive::Verify::SetupManifest.new(live, state, ".hive/verify/run")
        checkout = live.independent_checkout(File.join(tmp, "checkout"), live.head)
        Dir.mkdir(File.join(tmp, "out"), 0o700)
        output = Hive::Verify::SetupRepository.new(File.join(tmp, "out"))
        yield live, checkout, output, manifest, tmp
      end
    end
  end

  def test_agent_writes_only_to_the_proposal_and_cannot_read_live_edits
    skip "Linux bubblewrap unavailable" unless sandbox_available?
    with_author do |live, checkout, output, manifest, tmp|
      live.write("private-draft", { "mode" => 0o600, "bytes" => Base64.strict_encode64("unpublished") })
      executable = File.join(tmp, "author-tool")
      File.write(executable, <<~SH)
        #!/bin/sh
        set -eu
        cat >/tmp/instructions
        grep -q 'hive-verify-launch' /tmp/instructions
        test "$(git rev-parse HEAD)" = "#{live.head}"
        test ! -e "#{live.root}"
        test ! -e "/source/private-draft"
        test ! -e "/source/.hive-state"
        test -z "${GH_TOKEN:-}"
        if touch /source/.git/changed 2>/dev/null; then exit 2; fi
        mkdir -p /output/.hive/verify
        echo authored > /output/.hive/verify/run
        chmod +x /output/.hive/verify/run
      SH
      File.chmod(0o755, executable)
      config = { "agents" => { "codex" => { "bin" => executable } } }
      with_test_env("HIVE_CODEX_BIN" => nil, "CODEX_HOME" => File.join(tmp, "no-credentials")) do
        assert Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config:, agent: "codex")
      end
      assert_equal "authored\n", File.read(output.path(manifest.adapter))
      refute_path_exists checkout.path(manifest.adapter)
    end
  end

  def test_mounting_executable_or_credentials_inside_live_checkout_fails_before_launch
    skip "Linux bubblewrap unavailable" unless File.executable?(Hive::Verify::SetupAuthor::SANDBOX)
    with_author do |live, checkout, output, manifest, tmp|
      tool = File.join(live.root, "tool")
      File.write(tool, "#!/bin/sh\ntouch #{File.join(tmp, 'launched')}\n")
      File.chmod(0o755, tool)
      [ [ tool, tmp ], [ "/usr/bin/true", live.root ] ].each do |bin, auth_dir|
        File.write(File.join(auth_dir, "auth.json"), "{}")
        config = { "agents" => { "codex" => { "bin" => bin } } }
        with_test_env("HIVE_CODEX_BIN" => nil, "CODEX_HOME" => auth_dir) do
          error = assert_raises(Hive::ConfigError) do
            Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config:, agent: "codex")
          end
          assert_match(/overlaps live/, error.message)
        end
      end
      refute_path_exists File.join(tmp, "launched")
    end
  end

  def test_author_confinement_edge_cases_runtime_mounts_and_fallback_hooks
    skip "Linux bubblewrap unavailable" unless sandbox_available?
    with_author do |live, checkout, output, manifest, tmp|
      # Non-linux guard fails closed.
      original_platform = RUBY_PLATFORM
      prev_verbose = $VERBOSE
      begin
        $VERBOSE = nil
        Object.const_set(:RUBY_PLATFORM, "darwin")
        assert_match(/Linux bubblewrap/, assert_raises(Hive::ConfigError) {
          Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: {}, agent: "codex")
        }.message)
      ensure
        Object.const_set(:RUBY_PLATFORM, original_platform)
        $VERBOSE = prev_verbose
      end

      # Overlap with live checkout and overlap between checkout and output fail closed.
      assert_match(/overlap the live checkout/, assert_raises(Hive::ConfigError) {
        Hive::Verify::SetupAuthor.call(checkout: live, output:, manifest:, config: {}, agent: "codex")
      }.message)
      assert_match(/separate output directory/, assert_raises(Hive::ConfigError) {
        Hive::Verify::SetupAuthor.call(checkout:, output: checkout, manifest:, config: {}, agent: "codex")
      }.message)

      # Hardlinked credential file fails unsafe credential check.
      cred_dir = File.join(tmp, "cred")
      Dir.mkdir(cred_dir)
      cred = File.join(cred_dir, "auth.json")
      File.write(cred, "{}")
      File.link(cred, File.join(cred_dir, "hardlink.json"))
      with_test_env("HIVE_CODEX_BIN" => nil, "CODEX_HOME" => cred_dir) do
        assert_match(/unsafe verification author credential/, assert_raises(Hive::ConfigError) {
          Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: { "agents" => { "codex" => { "bin" => "/usr/bin/true" } } }, agent: "codex")
        }.message)
      end

      # Sibling codex-resources mount is added to sandbox prefix.
      pkg = File.join(tmp, "codex-pkg")
      FileUtils.mkdir_p(File.join(pkg, "bin"))
      FileUtils.mkdir_p(File.join(pkg, "codex-resources"))
      tool = File.join(pkg, "bin", "codex")
      File.write(tool, "#!/bin/sh\ntest -d /author-runtime/codex-resources\n")
      File.chmod(0o755, tool)
      with_test_env("HIVE_CODEX_BIN" => nil, "CODEX_HOME" => File.join(tmp, "absent")) do
        assert Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: { "agents" => { "codex" => { "bin" => tool } } }, agent: "codex")
      end

      # Agent without runtime_mounts / isolation_flags (grok) uses fallback empty arrays; unknown support fails closed.
      grok_tool = File.join(tmp, "fake-grok")
      File.write(grok_tool, "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, grok_tool)
      with_test_env("HIVE_GROK_BIN" => nil, "GROK_HOME" => File.join(tmp, "absent-grok")) do
        assert Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: { "agents" => { "grok" => { "bin" => grok_tool } } }, agent: "grok")
      end

      author = Hive::Verify::SetupAuthor.new(checkout, output, {}, "codex", manifest)
      author.instance_variable_set(:@support, nil)
      assert_match(/unknown credential layout/, assert_raises(Hive::ConfigError) { author.send(:install_credential, tmp) }.message)

      # SystemCallError during confinement setup maps to ConfigError.
      with_replaced_singleton_method(Dir, :mktmpdir, ->(*_) { raise Errno::EACCES, "denied" }) do
        assert_match(/confinement unavailable/, assert_raises(Hive::ConfigError) {
          Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: {}, agent: "codex")
        }.message)
      end

      # SetupAgent forwards an explicit Hive::Mcp::Launch through Hive::Mcp.compile and environment_for.
      mcp_tool = File.join(tmp, "mcp-echo")
      File.write(mcp_tool, "#!/bin/sh\nprintf '%s|%s' \"$HIVE_MCP_TEST\" \"$*\"\n")
      File.chmod(0o755, mcp_tool)
      profile = Hive::AgentProfiles.lookup("codex", cfg: { "agents" => { "codex" => { "bin" => mcp_tool } } })
      request = Hive::AgentRuntime::Request.new(profile:, executable: mcp_tool, prompt: "hi")
      mcp_launch = Hive::Mcp.launch(isolation: :isolated, arguments: [ "--mcp-flag" ], environment: { "HIVE_MCP_TEST" => "applied" })
      out = Hive::Verify::SetupAgent.run(request, cwd: tmp, environment: {}, timeout: 10, mcp_launch:)
      assert_includes out, "applied|"
      assert_includes out, "--mcp-flag"
    end
  end

  def test_portable_author_confinement_and_setup_agent_contract_without_live_bwrap
    with_author do |live, checkout, output, manifest, tmp|
      fake_bwrap = File.join(tmp, "fake-bwrap")
      File.write(fake_bwrap, "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, fake_bwrap)

      with_sandbox_binary(fake_bwrap) do
        # Non-linux guard fails closed.
        original_platform = RUBY_PLATFORM
        prev_verbose = $VERBOSE
        begin
          $VERBOSE = nil
          Object.const_set(:RUBY_PLATFORM, "darwin")
          assert_match(/Linux bubblewrap/, assert_raises(Hive::ConfigError) {
            Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: {}, agent: "codex")
          }.message)
        ensure
          Object.const_set(:RUBY_PLATFORM, original_platform)
          $VERBOSE = prev_verbose
        end

        # Live checkout overlap and checkout/output overlap fail closed.
        assert_match(/overlap the live checkout/, assert_raises(Hive::ConfigError) {
          Hive::Verify::SetupAuthor.call(checkout: live, output:, manifest:, config: {}, agent: "codex")
        }.message)
        assert_match(/separate output directory/, assert_raises(Hive::ConfigError) {
          Hive::Verify::SetupAuthor.call(checkout:, output: checkout, manifest:, config: {}, agent: "codex")
        }.message)

        # Executable or credential inside live checkout fails before launch.
        live_tool = File.join(live.root, "tool")
        File.write(live_tool, "#!/bin/sh\nexit 0\n")
        File.chmod(0o755, live_tool)
        [ [ live_tool, tmp ], [ fake_bwrap, live.root ] ].each do |bin, auth_dir|
          File.write(File.join(auth_dir, "auth.json"), "{}")
          with_test_env("HIVE_CODEX_BIN" => nil, "CODEX_HOME" => auth_dir) do
            assert_match(/overlaps live/, assert_raises(Hive::ConfigError) {
              Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: { "agents" => { "codex" => { "bin" => bin } } }, agent: "codex")
            }.message)
          end
        end

        # Hardlinked credential rejected; valid credential copied and codex-resources mount included.
        cred_dir = File.join(tmp, "portable-cred")
        Dir.mkdir(cred_dir)
        cred = File.join(cred_dir, "auth.json")
        File.write(cred, '{"token":"ok"}')
        hardlink = File.join(cred_dir, "hardlink.json")
        File.link(cred, hardlink)
        with_test_env("HIVE_CODEX_BIN" => nil, "CODEX_HOME" => cred_dir) do
          assert_match(/unsafe verification author credential/, assert_raises(Hive::ConfigError) {
            Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: { "agents" => { "codex" => { "bin" => fake_bwrap } } }, agent: "codex")
          }.message)
        end
        File.unlink(hardlink)

        pkg = File.join(tmp, "portable-codex")
        FileUtils.mkdir_p(File.join(pkg, "bin"))
        FileUtils.mkdir_p(File.join(pkg, "codex-resources"))
        codex_bin = File.join(pkg, "bin", "codex")
        File.write(codex_bin, "#!/bin/sh\nexit 0\n")
        File.chmod(0o755, codex_bin)
        seen_requests = []
        stub_run = ->(request, **_) { seen_requests << request; "ok" }
        with_replaced_singleton_method(Hive::Verify::SetupAgent, :run, stub_run) do
          with_test_env("HIVE_CODEX_BIN" => nil, "CODEX_HOME" => cred_dir) do
            assert Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: { "agents" => { "codex" => { "bin" => codex_bin } } }, agent: "codex")
          end
          with_test_env("HIVE_GROK_BIN" => nil, "GROK_HOME" => File.join(tmp, "absent-grok")) do
            assert Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: { "agents" => { "grok" => { "bin" => fake_bwrap } } }, agent: "grok")
          end
          with_test_env("HIVE_OPENCODE_BIN" => nil, "XDG_DATA_HOME" => File.join(tmp, "absent-opencode")) do
            assert Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: { "agents" => { "opencode" => { "bin" => fake_bwrap } } }, agent: "opencode")
          end
        end
        assert_includes seen_requests.first.command_prefix, "/author-runtime/codex-resources"
        assert_includes seen_requests.first.prompt, "hive-verify-launch"

        # Unknown credential layout and SystemCallError confinement errors fail closed.
        author = Hive::Verify::SetupAuthor.new(checkout, output, {}, "codex", manifest)
        author.instance_variable_set(:@support, nil)
        assert_match(/unknown credential layout/, assert_raises(Hive::ConfigError) { author.send(:install_credential, tmp) }.message)
        with_replaced_singleton_method(Dir, :mktmpdir, ->(*_) { raise Errno::EACCES, "denied" }) do
          assert_match(/confinement unavailable/, assert_raises(Hive::ConfigError) {
            Hive::Verify::SetupAuthor.call(checkout:, output:, manifest:, config: {}, agent: "codex")
          }.message)
        end
      end

      # SetupAgent.run exercises direct spawn, MCP launch forwarding, non-zero exit, and stdout truncation without bwrap.
      tool = File.join(tmp, "portable-agent")
      File.write(tool, "#!/bin/sh\nprintf '%s|%s' \"$HIVE_MCP_TEST\" \"$*\"\n")
      File.chmod(0o755, tool)
      profile = Hive::AgentProfiles.lookup("codex", cfg: { "agents" => { "codex" => { "bin" => tool } } })
      request = Hive::AgentRuntime::Request.new(profile:, executable: tool, prompt: "hi")
      mcp_launch = Hive::Mcp.launch(isolation: :isolated, arguments: [ "--mcp-flag" ], environment: { "HIVE_MCP_TEST" => "applied" })
      out = Hive::Verify::SetupAgent.run(request, cwd: tmp, environment: {}, timeout: 10, mcp_launch:)
      assert_includes out, "applied|"
      assert_includes out, "--mcp-flag"
      assert_kind_of String, Hive::Verify::SetupAgent.run(request, cwd: tmp, environment: {}, timeout: 10)

      fail_tool = File.join(tmp, "portable-fail")
      File.write(fail_tool, "#!/bin/sh\necho boom >&2\nexit 1\n")
      File.chmod(0o755, fail_tool)
      fail_req = Hive::AgentRuntime::Request.new(profile:, executable: fail_tool, prompt: "hi")
      assert_match(/boom/, assert_raises(Hive::ConfigError) {
        Hive::Verify::SetupAgent.run(fail_req, cwd: tmp, environment: {}, timeout: 10)
      }.message)

      big_tool = File.join(tmp, "portable-big")
      File.write(big_tool, "#!/usr/bin/env ruby\n$stdout.write('x' * (8 * 1024 * 1024 + 16))\n")
      File.chmod(0o755, big_tool)
      big_req = Hive::AgentRuntime::Request.new(profile:, executable: big_tool, prompt: "hi")
      assert_match(/exceeded its limit/, assert_raises(Hive::ConfigError) {
        Hive::Verify::SetupAgent.run(big_req, cwd: tmp, environment: {}, timeout: 10)
      }.message)
    end
  end

  private

  def with_sandbox_binary(path)
    original = Hive::Verify::SetupAuthor::SANDBOX
    prev_verbose = $VERBOSE
    $VERBOSE = nil
    Hive::Verify::SetupAuthor.const_set(:SANDBOX, path)
    yield
  ensure
    Hive::Verify::SetupAuthor.const_set(:SANDBOX, original)
    $VERBOSE = prev_verbose
  end

  def sandbox_available?
    RUBY_PLATFORM.include?("linux") && File.executable?(Hive::Verify::SetupAuthor::SANDBOX) &&
      system(Hive::Verify::SetupAuthor::SANDBOX, "--unshare-all", "--ro-bind", "/", "/", "--", "/bin/true",
             out: File::NULL, err: File::NULL)
  end

  def with_test_env(changes)
    previous = changes.to_h { |key, _| [ key, ENV[key] ] }
    changes.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous.each { |key, value| ENV[key] = value }
  end
end
