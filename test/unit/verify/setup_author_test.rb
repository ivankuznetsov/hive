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

  private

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
