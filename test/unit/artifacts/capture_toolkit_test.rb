require "open3"
require "test_helper"
require "hive/artifacts/capture_toolkit"
require "hive/agent_support/pi"
require "hive/commands/evidence"

class ArtifactsCaptureToolkitTest < Minitest::Test
  include HiveTestHelper

  FakeBrowser = Data.define(
    :cache_root, :agent_browser_cli, :browser_executable, :agent_browser_version,
    :browsers_path, :skills_path, :cache_key
  )

  def test_document_only_receipt_needs_no_external_capture_tools
    Dir.mktmpdir("hive-capture-toolkit-document") do |root|
      source = File.join(root, "source")
      FileUtils.mkdir_p(source)
      toolkit = Hive::Artifacts::CaptureToolkit.new(
        browser_bundle: -> { flunk "document proof must not bootstrap a browser" },
        tool_resolver: ->(_name) { flunk "document proof must not probe media tools" }
      )

      receipt = toolkit.prepare!(
        kinds: [ "document" ], task_root: root, source_root: source,
        source_sha: "a" * 40, writable_root: File.join(root, "work")
      )

      assert_equal [ "document" ], receipt.fetch("required_kinds")
      assert_nil receipt["web"]
      assert_nil receipt["terminal"]
    end
  end

  def test_pi_receipt_compiles_controller_scoped_producer_tools
    Dir.mktmpdir("hive-capture-toolkit-pi") do |root|
      source = File.join(root, "source")
      writable = File.join(root, "outcome-evidence", "work", "generation", "attempt")
      FileUtils.mkdir_p([ source, writable ])
      policy = Object.new
      policy.define_singleton_method(:cleanup!) { true }
      compiled = nil
      compile = lambda do |**kwargs|
        compiled = kwargs
        policy
      end
      toolkit = Hive::Artifacts::CaptureToolkit.new(hive_executable: "/opt/hive/bin/hive")

      receipt = with_replaced_singleton_method(
        Hive::AgentSupport::Pi::Runtime, :compile_evidence_actor, compile
      ) do
        toolkit.prepare!(
          kinds: %w[document terminal], task_root: root, source_root: source,
          source_sha: "a" * 40, writable_root: writable,
          producer_profile: Hive::AgentProfiles.lookup(:pi)
        )
      end

      assert_same policy, toolkit.producer_runtime_policy
      assert_equal File.realpath(source), compiled.fetch(:task_folder)
      assert_equal File.realpath(root), compiled.fetch(:package_root)
      assert_equal File.realpath(writable), compiled.fetch(:writable_root)
      assert_equal false, compiled.fetch(:browser)
      assert_equal "evidence_write", receipt.dig("producer_interface", "document")
      assert_equal "evidence_terminal", receipt.dig("producer_interface", "terminal")
      refute receipt.dig("producer_interface").key?("browser")
      refute receipt.dig("producer_interface").key?("server")
      toolkit.close
      assert_nil toolkit.producer_runtime_policy
    end
  end

  def test_managed_capture_rejects_an_unsupported_producer
    Dir.mktmpdir("hive-capture-toolkit-unsupported") do |root|
      source = File.join(root, "source")
      writable = File.join(root, "outcome-evidence", "work", "generation", "attempt")
      FileUtils.mkdir_p([ source, writable ])
      profile = Struct.new(:name).new(:unsupported)
      toolkit = Hive::Artifacts::CaptureToolkit.new

      error = assert_raises(Hive::ConfigError) do
        toolkit.prepare!(
          kinds: [ "terminal" ], task_root: root, source_root: source,
          source_sha: "a" * 40, writable_root: writable,
          producer_profile: profile
        )
      end

      assert_includes error.message, "does not support producer :unsupported"
      mailbox = toolkit.launch_environment.fetch("HIVE_EVIDENCE_CAPTURE_MAILBOX")
      refute File.exist?(mailbox)
    end
  end

  def test_project_server_gateway_is_controller_owned_and_attempt_scoped
    toolkit = Hive::Artifacts::CaptureToolkit.new
    proxy = Struct.new(:app_port) do
      def close = true
    end.new(45_678)
    server = Object.new
    starts = []
    closed = []
    server.define_singleton_method(:start!) do |argv|
      starts << argv
      {
        "driver" => "hive-project-server", "status" => "ready",
        "app_port" => 45_678, "app_endpoint" => "http://127.0.0.1:45678"
      }
    end
    server.define_singleton_method(:close) { closed << true }
    factory_args = nil
    factory = lambda do |source_root:, port:, runtime_overlay_root:|
      factory_args = [ source_root, port, runtime_overlay_root ]
      server
    end
    toolkit.instance_variable_set(:@source_root, Dir.pwd)
    toolkit.instance_variable_set(:@capture_proxy, proxy)

    response = with_replaced_singleton_method(
      Hive::Artifacts::ManagedProjectServer, :new, factory
    ) do
      toolkit.send(
        :handle_capture_request,
        "operation" => "server", "argv" => [ "bin/rails", "server" ]
      )
    end

    assert_equal true, response.fetch("ok")
    assert_equal "ready", response.dig("payload", "status")
    assert_equal [ Dir.pwd, 45_678, nil ], factory_args
    assert_equal [ [ "bin/rails", "server" ] ], starts
    toolkit.close
    assert_equal [ true ], closed
  end

  def test_visual_receipt_uses_only_managed_agent_browser_and_media_preflight
    Dir.mktmpdir("hive-capture-toolkit-generic") do |root|
    entry = FakeBrowser.new(
      cache_root: "/managed/capture-cache",
      agent_browser_cli: "/managed/agent-browser",
      browser_executable: "/managed/browsers/chrome",
      agent_browser_version: "0.34.0",
      browsers_path: "/managed/browsers", skills_path: "/managed/skills",
      cache_key: "b" * 64
    )
    bundle = Object.new
    bundle.define_singleton_method(:ensure!) { entry }
    tools = {
      "ffmpeg" => "/usr/bin/ffmpeg", "ffprobe" => "/usr/bin/ffprobe",
      "tesseract" => "/usr/bin/tesseract", "env" => "/usr/bin/env"
    }
    browser_commands = []
    browser_preflight_response = nil
    toolkit = Hive::Artifacts::CaptureToolkit.new(
      browser_bundle: bundle, tool_resolver: ->(name) { tools[name] },
      hive_executable: "/opt/hive/bin/hive",
      runtime_resolver: method(:fake_codex_runtime),
      browser_command_runner: lambda do |environment, argv|
        browser_commands << [ environment, argv ]
        if argv[-2] == "open"
          browser_preflight_response = proxy_request(
            environment.fetch("AGENT_BROWSER_PROXY"), argv.last
          )
        end
      end
    )

    receipt = toolkit.prepare!(
      kinds: %w[screenshot video], task_root: root, source_root: root,
      source_sha: "a" * 40, writable_root: File.join(root, "work")
    )

    assert_equal "agent-browser", receipt.dig("web", "driver")
    assert_equal "cli", receipt.dig("web", "interface")
    assert_equal "ready", receipt.dig("web", "status")
    assert_equal File.join(root, "work"), receipt.dig("web", "output_root")
    command = receipt.dig("web", "argv_prefix")
    assert_equal [ RbConfig.ruby, "/opt/hive/bin/hive", "evidence", "browser" ], command
    socket_root = browser_commands.first.first.fetch("AGENT_BROWSER_SOCKET_DIR")
    assert_operator socket_root.bytesize, :<, 70
    assert File.directory?(socket_root)
    mailbox_root = toolkit.launch_environment.fetch("HIVE_EVIDENCE_CAPTURE_MAILBOX")
    assert File.directory?(mailbox_root)
    assert File.pipe?(File.join(mailbox_root, "requests.fifo"))
    assert_equal [ mailbox_root ], toolkit.producer_add_dirs
    refute_equal socket_root, mailbox_root
    permission_arguments = toolkit.producer_permission_arguments
    assert_includes permission_arguments, 'default_permissions="hive-evidence"'
    assert_includes permission_arguments, "--enable"
    assert_includes permission_arguments, "network_proxy"
    assert permission_arguments.any? { |value| value.include?('network.mode="limited"') }
    assert permission_arguments.any? { |value| value.include?("allow_local_binding=true") }
    assert permission_arguments.any? { |value| value.include?("network.domains={}") }
    refute permission_arguments.any? { |value| value.include?("unix_sockets") }
    filesystem_policy = permission_arguments.find { |value| value.include?("filesystem=") }
    assert_includes filesystem_policy, mailbox_root
    assert_includes filesystem_policy, "/managed/capture-cache"
    assert_includes filesystem_policy, "/managed/codex-runtime"
    assert_includes filesystem_policy, "/opt/hive/bin/hive"
    assert_includes filesystem_policy, "/opt/hive/lib"
    refute_includes filesystem_policy, "/opt/hive/components/agent-cli-runtime/lib"
    assert_includes filesystem_policy, RbConfig.ruby
    assert_includes filesystem_policy, RbConfig::CONFIG.fetch("bindir")
    assert_includes filesystem_policy, RbConfig::CONFIG.fetch("libdir")
    domain = URI.parse(receipt.dig("web", "origin")).host
    browser_environment, browser_argv = browser_commands.first
    assert_includes browser_argv, domain
    assert_equal domain, browser_environment.fetch("AGENT_BROWSER_ALLOWED_DOMAINS")
    assert_match(%r{\Ahttp://127\.0\.0\.1:\d+\z}, browser_environment.fetch("AGENT_BROWSER_PROXY"))
    downloads = browser_environment.fetch("AGENT_BROWSER_DOWNLOAD_PATH")
    assert_match(%r{\A#{Regexp.escape(Dir.tmpdir)}/hive-browser-state-}, downloads)
    refute downloads.start_with?(File.join(root, "work"))
    assert_match(%r{\Ahttp://127\.0\.0\.1:\d+\z}, receipt.dig("web", "app_endpoint"))
    refute_includes JSON.generate(receipt), "playwright"
    refute_includes JSON.generate(receipt), "firefox"
    assert_equal tools.except("env"), receipt.fetch("media")
    assert_equal File.join(root, "work"),
                 toolkit.launch_environment.fetch("HIVE_EVIDENCE_WRITE_ROOT")
    refute toolkit.launch_environment.key?("HOME")
    refute toolkit.launch_environment.key?("AGENT_BROWSER_EXECUTABLE_PATH")
    assert_equal "open", browser_commands.first.last[-2]
    assert_equal receipt.dig("web", "origin"), browser_commands.first.last.last
    assert_includes browser_preflight_response, "200 OK"
    assert browser_preflight_response.end_with?("<!doctype html>")
    app_endpoint = URI(receipt.dig("web", "app_endpoint"))
    released_port = TCPServer.new(app_endpoint.host, app_endpoint.port)
    released_port.close
    toolkit.close
    refute File.exist?(socket_root)
    refute File.exist?(mailbox_root)
    refute File.exist?(File.dirname(downloads))
    assert_empty toolkit.producer_add_dirs
    assert_nil toolkit.producer_permission_arguments
    assert_equal 2, browser_commands.length
    assert_equal "/managed/agent-browser", browser_commands.last.last.first
    assert_equal "close", browser_commands.last.last.last
    end
  end

  def test_visual_preflight_fails_before_the_producer_when_media_tools_are_missing
    entry = FakeBrowser.new(
      cache_root: "/managed/capture-cache",
      agent_browser_cli: "/managed/agent-browser",
      browser_executable: "/managed/chrome",
      agent_browser_version: "0.34.0",
      browsers_path: "/managed/browsers", skills_path: "/managed/skills",
      cache_key: "b" * 64
    )
    bundle = Object.new
    bundle.define_singleton_method(:ensure!) { entry }
    toolkit = Hive::Artifacts::CaptureToolkit.new(
      browser_bundle: bundle,
      runtime_resolver: method(:fake_codex_runtime),
      tool_resolver: ->(name) { name == "ffmpeg" ? "/usr/bin/ffmpeg" : nil }
    )

    error = Dir.mktmpdir("hive-capture-toolkit-missing") do |root|
      source = File.join(root, "source")
      FileUtils.mkdir_p(source)
      assert_raises(Hive::ConfigError) do
        toolkit.prepare!(
          kinds: [ "screenshot" ], task_root: root, source_root: source,
          source_sha: "a" * 40, writable_root: File.join(root, "work")
        )
      end
    end
    assert_match(/ffprobe, tesseract/, error.message)
  end

  def test_project_adapter_starts_and_restarts_before_exposing_its_origin
    Dir.mktmpdir("hive-capture-toolkit-web") do |root|
      source = File.join(root, "source")
      %w[bin web web/bin].each { |path| FileUtils.mkdir_p(File.join(source, path)) }
      %w[bin/hive web/Gemfile web/bin/rails].each do |path|
        File.write(File.join(source, path), "fixture")
      end
      entry = FakeBrowser.new(
        cache_root: "/managed/capture-cache",
        agent_browser_cli: "/managed/agent-browser",
        browser_executable: "/managed/browsers/chrome", agent_browser_version: "0.34.0",
        browsers_path: "/managed/browsers", skills_path: "/managed/skills",
        cache_key: "b" * 64
      )
      bundle = Object.new
      bundle.define_singleton_method(:ensure!) { entry }
      tools = %w[ffmpeg ffprobe tesseract env].to_h { |name| [ name, "/usr/bin/#{name}" ] }
      lifecycle = []
      browser_closes = []
      runner = Object.new
      runner.define_singleton_method(:launch!) { lifecycle << :launch }
      runner.define_singleton_method(:doctor!) { lifecycle << :doctor }
      runner.define_singleton_method(:restart!) { lifecycle << :restart }
      runner.define_singleton_method(:info) { { "surfaces" => %w[cli web] } }
      runner.define_singleton_method(:receipt) { { "env" => { "FIXTURE" => "private-value" } } }
      runner.define_singleton_method(:allocated_port) { 45_679 }
      runner.define_singleton_method(:launch_timeout_sec) { 120 }
      runner.define_singleton_method(:cleanup!) { |proof_snapshots:| lifecycle << proof_snapshots }
      toolkit = Hive::Artifacts::CaptureToolkit.new(
        browser_bundle: bundle, tool_resolver: ->(name) { tools[name] },
        runtime_resolver: method(:fake_codex_runtime),
        browser_command_runner: ->(environment, argv) do
          browser_closes << [ environment, argv ]
        end
      )

      args = {
        kinds: [ "video" ], task_root: root, source_root: source,
        source_sha: "a" * 40, writable_root: File.join(root, "work")
      }
      assert_nil toolkit.prepare!(**args).dig("web", "server")
      toolkit.close
      browser_closes.clear
      receipt = toolkit.prepare!(**args, verify_runner: runner)

      assert_equal "ready", receipt.dig("web", "server", "status")
      assert_equal "http://127.0.0.1:45679", receipt.dig("web", "app_endpoint")
      assert_equal [ "FIXTURE" ], receipt.dig("verify", "env_keys")
      refute_includes receipt.to_json, "private-value"
      assert_equal "165", toolkit.launch_environment.fetch("HIVE_EVIDENCE_RESTART_TIMEOUT_SEC")
      assert toolkit.launch_environment.keys.all? { |key| key.start_with?("HIVE_EVIDENCE_") }
      refute toolkit.send(:handle_capture_request, "operation" => "server", "argv" => %w[bin/app]).fetch("ok")
      assert toolkit.send(:handle_capture_request, "operation" => "restart").fetch("ok")
      assert_equal "cli", receipt.dig("web", "interface")
      assert_equal "browser", receipt.dig("web", "argv_prefix").last
      assert_includes receipt.dig("web", "commands"), "fill-env <selector> <ENV_KEY>"
      browser_environment = browser_closes.first.first
      assert_match(%r{\A#{Regexp.escape(Dir.tmpdir)}/hive-browser-state-}, browser_environment.fetch("HOME"))
      refute browser_environment.fetch("HOME").start_with?(File.join(root, "work"))

      snapshots = { "/retained/proof" => [ 8, "b" * 64 ] }
      toolkit.close(proof_snapshots: snapshots)
      assert_equal [ :launch, :doctor, :restart, snapshots ], lifecycle
      assert_equal 2, browser_closes.length
      assert_equal "open", browser_closes.first.last[-2]
      assert_equal "close", browser_closes.last.last.last
    end
  end

  def test_browser_gateway_uses_live_verify_runner_env_across_restart_and_advertises_fill_env
    Dir.mktmpdir("hive-capture-toolkit-fill-env") do |root|
      entry = FakeBrowser.new(
        cache_root: "/managed/capture-cache",
        agent_browser_cli: "/managed/agent-browser",
        browser_executable: "/managed/browsers/chrome", agent_browser_version: "0.34.0",
        browsers_path: "/managed/browsers", skills_path: "/managed/skills",
        cache_key: "b" * 64
      )
      bundle = Object.new
      bundle.define_singleton_method(:ensure!) { entry }
      tools = %w[ffmpeg ffprobe tesseract env].to_h { |name| [ name, "/usr/bin/#{name}" ] }
      current_env = { "OWNER_PASSWORD" => "-first-secret-pw" }
      runner = Object.new
      runner.define_singleton_method(:launch!) { true }
      runner.define_singleton_method(:doctor!) { true }
      runner.define_singleton_method(:restart!) { current_env = { "OWNER_PASSWORD" => "--second-secret-pw" } }
      runner.define_singleton_method(:info) { { "surfaces" => %w[web] } }
      runner.define_singleton_method(:receipt) { { "env" => current_env } }
      runner.define_singleton_method(:env) { current_env }
      runner.define_singleton_method(:allocated_port) { 45_680 }
      runner.define_singleton_method(:launch_timeout_sec) { 120 }
      runner.define_singleton_method(:cleanup!) { |**| true }
      toolkit = Hive::Artifacts::CaptureToolkit.new(
        browser_bundle: bundle, tool_resolver: ->(name) { tools[name] },
        runtime_resolver: method(:fake_codex_runtime),
        browser_command_runner: ->(*_args) { }
      )

      receipt = toolkit.prepare!(
        kinds: [ "screenshot" ], task_root: root, source_root: root,
        source_sha: "a" * 40, writable_root: File.join(root, "work"),
        verify_runner: runner
      )
      assert_includes receipt.dig("web", "commands"), "fill-env <selector> <ENV_KEY>"
      refute_includes receipt.to_json, "-first-secret-pw"

      dispatched = []
      gateway = toolkit.instance_variable_get(:@browser_gateway)
      gateway.instance_variable_set(:@runner, lambda do |_environment, argv, stdin_data: nil|
        dispatched << { argv: argv, stdin_data: stdin_data }
        [ "✓ Done #{stdin_data}\n", "", 0 ]
      end)

      first = toolkit.send(
        :handle_capture_request,
        "operation" => "browser", "argv" => %w[fill-env @e5 OWNER_PASSWORD]
      )
      assert first.fetch("ok")
      refute_includes first.fetch("stdout"), "-first-secret-pw"

      assert toolkit.send(:handle_capture_request, "operation" => "restart").fetch("ok")

      second = toolkit.send(
        :handle_capture_request,
        "operation" => "browser", "argv" => %w[fill-env @e5 OWNER_PASSWORD]
      )
      assert second.fetch("ok")
      refute_includes second.fetch("stdout"), "--second-secret-pw"
      assert_equal [
        [ [ "fill", "@e5", "-first-secret-pw" ] ],
        [ [ "fill", "@e5", "--second-secret-pw" ] ]
      ], dispatched.map { |call| JSON.parse(call.fetch(:stdin_data)) }

      toolkit.close

      # Without a verify_runner, fill-env fails closed.
      toolkit.prepare!(
        kinds: [ "screenshot" ], task_root: root, source_root: root,
        source_sha: "a" * 40, writable_root: File.join(root, "work")
      )
      unavailable = toolkit.send(
        :handle_capture_request,
        "operation" => "browser", "argv" => %w[fill-env @e5 OWNER_PASSWORD]
      )
      refute unavailable.fetch("ok")
      assert_equal 64, unavailable.fetch("status")
      assert_match(/not available in verification environment/, unavailable.fetch("stderr"))

      prompt_template = File.read(
        File.expand_path("../../../templates/artifacts_producer_prompt.md.erb", __dir__)
      )
      assert_includes prompt_template, "fill-env <selector> <ENV_KEY>"
      assert_includes prompt_template, "env_keys"
    ensure
      toolkit&.close
    end
  end

  def test_browser_bootstrap_failure_cleans_the_short_socket_root
    Dir.mktmpdir("hive-capture-toolkit-bootstrap") do |root|
      entry = FakeBrowser.new(
        cache_root: "/managed/capture-cache",
        agent_browser_cli: "/managed/agent-browser",
        browser_executable: "/managed/chrome", agent_browser_version: "0.34.0",
        browsers_path: "/managed/browsers", skills_path: "/managed/skills",
        cache_key: "b" * 64
      )
      bundle = Object.new
      bundle.define_singleton_method(:ensure!) { entry }
      tools = %w[ffmpeg ffprobe tesseract env].to_h { |name| [ name, "/usr/bin/#{name}" ] }
      socket_root = nil
      runner = lambda do |environment, argv|
        socket_root = environment.fetch("AGENT_BROWSER_SOCKET_DIR")
        raise Hive::ConfigError, "bootstrap failed" unless argv.last == "close"
      end
      toolkit = Hive::Artifacts::CaptureToolkit.new(
        browser_bundle: bundle, tool_resolver: ->(name) { tools[name] },
        runtime_resolver: method(:fake_codex_runtime),
        browser_command_runner: runner
      )

      error = assert_raises(Hive::ConfigError) do
        toolkit.prepare!(
          kinds: [ "screenshot" ], task_root: root, source_root: root,
          source_sha: "a" * 40, writable_root: File.join(root, "work")
        )
      end

      assert_equal "bootstrap failed", error.message
      refute File.exist?(socket_root)
    end
  end

  # Bubblewrap is absent on some supported hosts (CI included), so the receipt
  # plumbing is proven against the injected sandbox seam here and the read-only
  # source boundary -- the guarantee only bubblewrap can enforce -- is proven by
  # the bubblewrap-gated test below.
  def test_terminal_capture_is_controller_executed_and_receipted
    Dir.mktmpdir("hive-capture-toolkit-terminal") do |root|
      source = File.join(root, "source")
      work = File.join(root, "work")
      FileUtils.mkdir_p(source)
      sandbox_arguments = nil
      sandbox_closed = false
      sandbox = Object.new
      sandbox.define_singleton_method(:command_argv) do |_argv|
        [ RbConfig.ruby, "-e", "puts 'captured'" ]
      end
      sandbox.define_singleton_method(:close) { sandbox_closed = true }
      toolkit = Hive::Artifacts::CaptureToolkit.new(
        runtime_resolver: method(:fake_codex_runtime),
        project_sandbox_factory: lambda do |**attributes|
          sandbox_arguments = attributes
          sandbox
        end
      )
      toolkit.prepare!(
        kinds: [ "terminal" ], task_root: root, source_root: source,
        source_sha: "a" * 40, writable_root: work
      )

      out, = capture_io do
        Hive::Commands::Evidence.new(
          "terminal", "proof", json: true,
          command: [ "/bin/sh", "-c", "echo captured" ],
          environment: toolkit.launch_environment
        ).call
      end
      payload = JSON.parse(out)
      assert_equal 0, payload.fetch("exit_status")
      assert_equal source, sandbox_arguments.fetch(:source_root)
      assert sandbox_closed
      candidate = [
        {
          "kind" => "terminal", "representations" => payload.fetch("representations")
        }
      ]
      assert toolkit.verify_captures!(candidate)

      File.open(File.join(root, payload.dig("representations", 1, "path")), "a") do |file|
        file.write("tampered")
      end
      assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        toolkit.verify_captures!(candidate)
      end
    ensure
      toolkit&.close
    end
  end

  def test_terminal_capture_denies_source_mutation_inside_the_sandbox
    skip "bubblewrap is unavailable" unless Hive::InvokedBinary.which("bwrap")

    Dir.mktmpdir("hive-capture-toolkit-terminal-sandbox") do |root|
      source = File.join(root, "source")
      work = File.join(root, "work")
      FileUtils.mkdir_p(source)
      toolkit = Hive::Artifacts::CaptureToolkit.new(
        runtime_resolver: method(:fake_codex_runtime)
      )
      toolkit.prepare!(
        kinds: [ "terminal" ], task_root: root, source_root: source,
        source_sha: "a" * 40, writable_root: work
      )

      out, = capture_io do
        Hive::Commands::Evidence.new(
          "terminal", "proof", json: true,
          command: [
            "/bin/sh", "-c",
            "(echo forbidden > mutation.txt) 2>/dev/null || true; echo captured"
          ],
          environment: toolkit.launch_environment
        ).call
      end
      payload = JSON.parse(out)

      assert_equal 0, payload.fetch("exit_status")
      refute_path_exists File.join(source, "mutation.txt")
      assert toolkit.verify_captures!(
        [ { "kind" => "terminal", "representations" => payload.fetch("representations") } ]
      )
    ensure
      toolkit&.close
    end
  end

  def test_hive_runtime_paths_admits_monorepo_agent_cli_runtime_when_present_and_omits_when_absent
    Dir.mktmpdir("hive-capture-toolkit-runtime-paths") do |root|
      hive_root = File.join(root, "hive-checkout")
      hive_executable = File.join(hive_root, "bin", "hive")
      hive_lib = File.join(hive_root, "lib")
      agent_runtime_lib = File.join(hive_root, "components", "agent-cli-runtime", "lib")
      agent_runtime_entry = File.join(agent_runtime_lib, "agent_cli_runtime.rb")
      FileUtils.mkdir_p([ File.dirname(hive_executable), hive_lib, agent_runtime_lib ])
      File.write(hive_executable, "#!/usr/bin/env ruby\n")
      File.write(agent_runtime_entry, "module AgentCliRuntime; end\n")

      source = File.join(root, "source")
      work = File.join(root, "work")
      FileUtils.mkdir_p(source)

      toolkit = Hive::Artifacts::CaptureToolkit.new(
        hive_executable: hive_executable,
        runtime_resolver: method(:fake_codex_runtime)
      )
      assert_includes toolkit.send(:hive_runtime_paths), agent_runtime_lib

      toolkit.prepare!(
        kinds: [ "terminal" ], task_root: root, source_root: source,
        source_sha: "a" * 40, writable_root: work
      )
      filesystem_policy = toolkit.producer_permission_arguments.find { |value| value.include?("filesystem=") }
      assert_includes filesystem_policy, agent_runtime_lib
      toolkit.close

      # Removing agent_cli_runtime.rb (even while the empty directory remains)
      # mirrors bin/hive's load-path check and omits the directory from mounts.
      File.unlink(agent_runtime_entry)
      refute_includes toolkit.send(:hive_runtime_paths), agent_runtime_lib

      # Removing the components tree entirely (packaged gem layout) also omits cleanly.
      FileUtils.rm_rf(File.join(hive_root, "components"))
      refute_includes toolkit.send(:hive_runtime_paths), agent_runtime_lib

      toolkit.prepare!(
        kinds: [ "terminal" ], task_root: root, source_root: source,
        source_sha: "a" * 40, writable_root: work
      )
      filesystem_policy = toolkit.producer_permission_arguments.find { |value| value.include?("filesystem=") }
      refute_includes filesystem_policy, agent_runtime_lib
    ensure
      toolkit&.close
    end
  end

  def test_sandboxed_hive_evidence_loads_monorepo_agent_cli_runtime_instead_of_stale_gem
    bwrap = Hive::InvokedBinary.which("bwrap")
    skip "bubblewrap namespaces unavailable" unless bwrap && system(
      bwrap, "--unshare-all", "--ro-bind", "/", "/", "--", "/usr/bin/true",
      out: File::NULL, err: File::NULL
    )

    repo_root = File.expand_path("../../..", __dir__)
    hive_executable = File.join(repo_root, "bin", "hive")
    monorepo_runtime_lib = File.join(repo_root, "components", "agent-cli-runtime", "lib")
    skip "monorepo agent-cli-runtime component unavailable" unless
      File.file?(File.join(monorepo_runtime_lib, "agent_cli_runtime.rb"))

    Dir.mktmpdir("hive-capture-toolkit-bwrap-evidence") do |root|
      stale_gem_home = File.join(root, "stale-gems")
      stale_gem_lib = File.join(stale_gem_home, "gems", "agent-cli-runtime-99.0.0", "lib")
      stale_spec_dir = File.join(stale_gem_home, "specifications")
      FileUtils.mkdir_p([ stale_gem_lib, stale_spec_dir ])
      File.write(
        File.join(stale_gem_lib, "agent_cli_runtime.rb"),
        "raise 'stale global agent-cli-runtime gem loaded'\n"
      )
      File.write(
        File.join(stale_spec_dir, "agent-cli-runtime-99.0.0.gemspec"),
        <<~RUBY
          Gem::Specification.new do |s|
            s.name = "agent-cli-runtime"
            s.version = "99.0.0"
            s.summary = "stale fixture"
            s.authors = ["test"]
            s.require_paths = ["lib"]
          end
        RUBY
      )

      mailbox = Hive::Artifacts::CaptureMailbox.new(handler: lambda do |request|
        {
          "ok" => true, "status" => 0,
          "stdout" => "sandbox-browser-ok:#{request.fetch('operation')}\n",
          "stderr" => ""
        }
      end).start!
      toolkit = Hive::Artifacts::CaptureToolkit.new(hive_executable: hive_executable)
      runtime_paths = toolkit.send(:hive_runtime_paths)
      assert_includes runtime_paths, monorepo_runtime_lib

      run_sandboxed = lambda do |mounted_paths|
        ro_mounts = (mounted_paths + [ stale_gem_home ]).uniq.select do |path|
          File.exist?(path) && path != "/usr" && !path.start_with?("/usr/")
        end.sort_by { |path| [ path.count(File::SEPARATOR), path ] }
        parents = Hive::WorkflowPackage::RuntimePolicy.sandbox_parent_dirs(
          ro_mounts + [ mailbox.root ], excluded: %w[/tmp /usr /etc /proc /dev]
        )
        argv = [
          bwrap, "--unshare-all", "--die-with-parent", "--new-session", "--clearenv",
          "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp",
          "--ro-bind", "/usr", "/usr"
        ]
        %w[/bin /sbin /lib /lib64].each do |sys_path|
          if File.symlink?(sys_path)
            argv.concat([ "--symlink", File.readlink(sys_path), sys_path ])
          elsif File.directory?(sys_path)
            argv.concat([ "--ro-bind", sys_path, sys_path ])
          end
        end
        argv.concat([ "--dir", "/etc" ])
        %w[ssl resolv.conf hosts passwd group nsswitch.conf ld.so.cache].each do |relative|
          etc_path = File.join("/etc", relative)
          argv.concat([ "--ro-bind", etc_path, etc_path ]) if File.exist?(etc_path)
        end
        parents.each { |path| argv.concat([ "--dir", path ]) }
        ro_mounts.each { |path| argv.concat([ "--ro-bind", path, path ]) }
        argv.concat([ "--bind", mailbox.root, mailbox.root ])
        argv.concat([
          "--setenv", "HOME", "/nonexistent-sandbox-home",
          "--setenv", "PATH", "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin",
          "--setenv", "GEM_PATH", ([ stale_gem_home ] + Gem.path).uniq.join(File::PATH_SEPARATOR),
          "--setenv", "HIVE_EVIDENCE_CAPTURE_MAILBOX", mailbox.root,
          "--chdir", "/tmp", "--",
          RbConfig.ruby, hive_executable, "evidence", "browser", "snapshot", "-i"
        ])
        Open3.capture3(*argv)
      end

      # Negative control: omitting components/agent-cli-runtime/lib falls back to the stale gem.
      _out, missing_err, missing_status = run_sandboxed.call(runtime_paths - [ monorepo_runtime_lib ])
      refute_predicate missing_status, :success?
      assert_includes missing_err, "stale global agent-cli-runtime gem loaded"

      # With CaptureToolkit#hive_runtime_paths intact, bin/hive loads the monorepo component
      # and completes the mailbox-backed evidence command cleanly.
      stdout, stderr, status = run_sandboxed.call(runtime_paths)
      assert_predicate status, :success?, "expected sandboxed hive evidence to succeed; stderr=#{stderr}"
      assert_equal "sandbox-browser-ok:browser\n", stdout
    ensure
      mailbox&.close
    end
  end

  def test_producer_authored_visual_media_without_a_controller_receipt_is_rejected
    Dir.mktmpdir("hive-capture-toolkit-receipt") do |root|
      source = File.join(root, "source")
      work = File.join(root, "work")
      FileUtils.mkdir_p([ source, work ])
      path = File.join(work, "forged.png")
      File.binwrite(path, "not a controller capture")
      toolkit = Hive::Artifacts::CaptureToolkit.new
      toolkit.prepare!(
        kinds: [ "document" ], task_root: root, source_root: source,
        source_sha: "a" * 40, writable_root: work
      )

      error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        toolkit.verify_captures!([
          {
            "kind" => "screenshot",
            "representations" => [
              { "path" => "work/forged.png", "media_type" => "image/png" }
            ]
          }
        ])
      end
      assert_match(/no matching controller capture receipt/, error.message)

      provider = {
        "kind" => "screenshot", "summary" => "Forged provider media",
        "claims" => [ "claim-a" ],
        "source" => {
          "type" => "project_provider", "name" => "forged-provider",
          "source_sha" => "a" * 40, "manifest_path" => "work/manifest.json"
        },
        "representations" => [
          {
            "role" => "original", "media_type" => "image/png",
            "path" => "work/forged.png", "bytes" => File.size(path),
            "sha256" => Digest::SHA256.file(path).hexdigest
          },
          {
            "role" => "review", "media_type" => "image/png",
            "path" => "work/other.png", "bytes" => File.size(path),
            "sha256" => Digest::SHA256.file(path).hexdigest
          }
        ]
      }
      assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        toolkit.verify_captures!([ provider ])
      end
    ensure
      toolkit&.close
    end
  end

  def test_capture_proxy_maps_only_the_issued_origin_to_the_issued_app_port
    proxy = Hive::Artifacts::CaptureProxy.new
    app = TCPServer.new("127.0.0.1", proxy.app_port)
    request = Queue.new
    app_thread = Thread.new do
      socket = app.accept
      request << socket.readpartial(4096)
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      socket.close
    end

    response = proxy_request(proxy.proxy_url, "#{proxy.origin}/health")
    assert_includes response, "200 OK"
    assert response.end_with?("ok")
    forwarded = request.pop
    assert_match %r{\AGET /health HTTP/1\.1\r\n}, forwarded
    assert_includes forwarded, "Host: 127.0.0.1:#{proxy.app_port}\r\n"
    assert_includes forwarded, "Connection: close\r\n"
    refute_includes forwarded, "Host: ignored"

    wrong_port = proxy_request(proxy.proxy_url, "#{proxy.origin}:81/private")
    assert_includes wrong_port, "403 Forbidden"
    loopback = proxy_request(proxy.proxy_url, "http://127.0.0.1/private")
    assert_includes loopback, "403 Forbidden"
  ensure
    proxy&.close
    app&.close
    app_thread&.join(1)
  end

  def test_capture_proxy_preserves_a_validated_websocket_upgrade
    proxy = Hive::Artifacts::CaptureProxy.new
    app = TCPServer.new("127.0.0.1", proxy.app_port)
    request = Queue.new
    app_thread = Thread.new do
      socket = app.accept
      request << socket.readpartial(4096)
      socket.write("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
      socket.close
    end

    response = proxy_request(
      proxy.proxy_url, "#{proxy.origin}/cable",
      headers: "Connection: keep-alive, Upgrade\r\nUpgrade: websocket\r\n"
    )
    assert_includes response, "101 Switching Protocols"
    forwarded = request.pop
    assert_includes forwarded, "Connection: keep-alive, Upgrade\r\n"
    assert_includes forwarded, "Upgrade: websocket\r\n"
    refute_includes forwarded, "Connection: close\r\n"
  ensure
    proxy&.close
    app&.close
    app_thread&.join(1)
  end

  def test_capture_proxy_maps_issued_request_origin_metadata_to_the_loopback_app
    proxy = Hive::Artifacts::CaptureProxy.new
    app = TCPServer.new("127.0.0.1", proxy.app_port)
    requests = Queue.new
    app_thread = Thread.new do
      2.times do
        socket = app.accept
        requests << socket.readpartial(4096)
        socket.write("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        socket.close
      end
    end

    proxy_request(
      proxy.proxy_url, "#{proxy.origin}/session",
      method: "POST",
      headers: "Origin: #{proxy.origin}\r\nReferer: #{proxy.origin}/session/new?step=1\r\n" \
               "Connection: close\r\n"
    )
    proxy_request(
      proxy.proxy_url, "#{proxy.origin}/session",
      method: "POST",
      headers: "Origin: https://accounts.example.test\r\n" \
               "Referer: not a uri\r\nConnection: close\r\n"
    )

    forwarded = requests.pop
    assert_includes forwarded, "Origin: http://127.0.0.1:#{proxy.app_port}\r\n"
    assert_includes forwarded,
                    "Referer: http://127.0.0.1:#{proxy.app_port}/session/new?step=1\r\n"
    refute_includes forwarded, "Origin: #{proxy.origin}\r\n"

    foreign = requests.pop
    assert_includes foreign, "Origin: https://accounts.example.test\r\n"
    assert_includes foreign, "Referer: not a uri\r\n"
  ensure
    proxy&.close
    app&.close
    app_thread&.join(1)
  end

  def test_capture_proxy_rewrites_only_the_issued_app_redirect_to_the_browser_origin
    proxy = Hive::Artifacts::CaptureProxy.new
    app = TCPServer.new("127.0.0.1", proxy.app_port)
    app_thread = Thread.new do
      [
        "http://127.0.0.1:#{proxy.app_port}/setup/operator?step=1",
        "https://accounts.example.test/login"
      ].each do |location|
        socket = app.accept
        socket.readpartial(4096)
        socket.write(
          "HTTP/1.1 302 Found\r\nLocation: #{location}\r\n" \
          "Content-Length: 0\r\nConnection: close\r\n\r\n"
        )
        socket.close
      end
    end

    response = proxy_request(proxy.proxy_url, "#{proxy.origin}/")
    foreign = proxy_request(proxy.proxy_url, "#{proxy.origin}/login")

    assert_includes response, "Location: #{proxy.origin}/setup/operator?step=1\r\n"
    refute_includes response, "Location: http://127.0.0.1:#{proxy.app_port}"
    assert_includes foreign, "Location: https://accounts.example.test/login\r\n"
  ensure
    proxy&.close
    app&.close
    app_thread&.join(1)
  end

  private

  def fake_codex_runtime(profile)
    assert_equal :codex, profile.name
    [ "/managed/codex-runtime" ]
  end

  def proxy_request(proxy_url, target, headers: "Connection: close\r\n", method: "GET")
    proxy_uri = URI.parse(proxy_url)
    socket = TCPSocket.new(proxy_uri.host, proxy_uri.port)
    socket.write("#{method} #{target} HTTP/1.1\r\nHost: ignored\r\n#{headers}\r\n")
    socket.read
  ensure
    socket&.close
  end
end
