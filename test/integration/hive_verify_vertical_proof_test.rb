require "test_helper"
require "digest"
require "net/http"
require "open3"
require "timeout"
require "hive/verify/runner"
require "hive/verify/setup_repository"
require "hive/artifacts/capture_toolkit"
require "hive/invoked_binary"
require "hive/web/github_auth"
require_relative "../support/verify_vertical_custody"
require_relative "../support/verify_vertical_controller"

class HiveVerifyVerticalProofTest < Minitest::Test
  include HiveTestHelper
  include VerifyVerticalController

  ROOT = File.expand_path("../..", __dir__)
  ANSWER = "Keep the operator's verified result after restarting."
  CONFIG = { "verify" => { "mode" => "required", "launch_timeout_sec" => 240 } }.freeze

  def test_portable_product_and_controller_waiting_answer_survives_restart
    with_vertical_source do |source, cache|
      with_tmp_dir do |tmp|
        puts "[portable_product_and_controller] shipped Ruby CLI and Rails/Puma, injected custody"
        custody = VerticalProofCustody.new
        runner = build_runner(source, cache, custody: custody)
        doctor = command_doctor(source)
        assert_equal [ "hive-verify-doctor", true ], doctor.values_at("schema", "ok"), doctor["checks"].inspect
        assert_equal %w[cli web], runner.info!.fetch("surfaces").sort
        assert runner.negative_doctor_probe!(surfaces: runner.info.fetch("surfaces"))

        with_service_sentinels(tmp) do
          receipt = runner.launch!
          assert runner.doctor!.fetch("ok")
          check_receipt(source, runner, receipt)
          cli = runner.env
          slug = cli.fetch("HIVE_VERIFY_TASK_SLUG")
          project = cli.fetch("HIVE_VERIFY_PROJECT")
          fixture = cli.fetch("HIVE_VERIFY_FIXTURE_REPO")
          assert_empty run!("git", "-C", fixture, "remote")
          status = JSON.parse(vertical_cli(source, cli, "status", "--operational", "--project", project, "--json"))
          task = status.fetch("tasks").find { |row| row.dig("identity", "slug") == slug }
          assert task, "waiting fixture task missing from operational status"
          assert_equal [ "2-brainstorm", "waiting" ], task.fetch("position").values_at("stage", "marker")
          path = "/tasks/#{project}/#{slug}"
          assert_includes fetch_page(runner, "/"), "Board"
          assert_includes fetch_page(runner, "/projects"), project
          task_html = fetch_page(runner, path)
          assert_includes task_html, "Which result should survive a restart?"
          assert_includes task_html, 'aria-label="Answer to question 1"'

          inventory = [ "answer", slug, "--project", project, "--json" ]
          before = JSON.parse(vertical_cli(source, cli, *inventory))
          assert_equal 1, before.fetch("unanswered_count")
          binding = before.fetch("slots").first.fetch("binding")
          written = JSON.parse(vertical_cli(source, cli, *inventory, "--binding", binding, input: ANSWER))
          assert written.fetch("ok"), written.inspect
          readback = lambda do
            saved = JSON.parse(vertical_cli(source, runner.env, *inventory))
            assert_equal 0, saved.fetch("unanswered_count")
            assert_equal ANSWER, saved.fetch("slots").fetch(0).fetch("answer")
            html = fetch_page(runner, path)
            assert_includes html, "All questions answered"
            assert_includes CGI.unescapeHTML(html), ANSWER
            html
          end
          proof = File.join(tmp, "readback.html")
          File.write(proof, readback.call)
          digest = Digest::SHA256.file(proof).hexdigest
          previous = lifecycle(runner)
          data_dir = runner.data_dir
          cache_manifests = Dir.glob(File.join(cache, "*", "manifest.json")).to_h { |file| [ file, File.stat(file).ino ] }
          refute_empty cache_manifests
          custody.offline_guard = offline_cache_guard(tmp, source)
          runner.restart!
          assert_equal data_dir, runner.data_dir
          check_replacement(runner, previous)
          assert_equal cache_manifests, cache_manifests.keys.to_h { |file| [ file, File.stat(file).ino ] }
          readback.call
          port = runner.allocated_port
          runner.cleanup!(proof_snapshots: { proof => [ File.size(proof), digest ] })
          refute_path_exists data_dir
          TCPServer.open("127.0.0.1", port, &:close)
          assert_equal digest, Digest::SHA256.file(proof).hexdigest
        ensure
          runner.cleanup! if runner.active?
        end
        assert_empty run!("git", "-C", source, "status", "--porcelain", "--untracked-files=all")
      end
    end
  end

  def test_portable_product_and_controller_unsupported_production_runner_refuses_before_launch
    with_tmp_git_repo do |repo|
      path = File.join(repo, "run")
      File.write(path, "#!/bin/sh\nprintf '%s\\n' \"$1\" >> invoked\n")
      File.chmod(0o755, path)
      script = <<~'RUBY_SCRIPT'
        require "hive/verify/runner"
        Object.send(:remove_const, :RUBY_PLATFORM)
        Object.const_set(:RUBY_PLATFORM, "unsupported-test-host")
        begin
          Hive::Verify::Runner.new(source_root: ARGV.first, config: { "verify" => { "path" => "run" } }).launch!
        rescue Hive::ConfigError => e
          puts e.message
          exit 78
        end
      RUBY_SCRIPT
      out, err, status = Open3.capture3(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e", script, repo)
      assert_equal 78, status.exitstatus, err
      assert_match(/subreaper/, out)
      refute_path_exists File.join(repo, "invoked")
      puts "[portable_product_and_controller] unsupported production runner refused before adapter execution"
    end
  end

  def test_real_linux_custody_owns_puma_restarts_and_rejects_foreign_health
    skip "real_linux_custody requires Linux PR_SET_CHILD_SUBREAPER" unless RUBY_PLATFORM.include?("linux")
    with_vertical_source do |source, cache|
      puts "[real_linux_custody] production runner, listener ownership and restart"
      runner = build_runner(source, cache)
      runner.launch!
      assert runner.doctor!.fetch("ok")
      previous = lifecycle(runner)
      runner.restart!
      current = check_replacement(runner, previous)
      port = runner.allocated_port
      # Replace this fixture's own listener with an unrelated process returning
      # HTTP 200 for the expected build but a different deployment identity.
      Process.kill("TERM", current.fetch("pid"))
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
      server = loop do
        break TCPServer.new("127.0.0.1", port)
      rescue Errno::EADDRINUSE
        raise if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.05
      end
      response = JSON.generate("runtime" => { "build_sha" => runner.receipt.fetch("source_sha"), "deployment_id" => "foreign" })
      worker = Thread.new do
        loop do
          connection = server.accept
          connection.gets
          connection.write("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: #{response.bytesize}\r\n\r\n#{response}")
          connection.close
        end
      rescue IOError, Errno::EBADF, Errno::EPIPE
        nil
      end
      assert_equal "foreign", JSON.parse(fetch_page(runner, "/health")).dig("runtime", "deployment_id")
      raw, err, status = Open3.capture3(File.join(source, ".hive/verify/run"), "doctor", "--data-dir", runner.data_dir,
                                         "--port", port.to_s, "--json", chdir: source)
      assert_equal 1, status.exitstatus, err
      assert_equal false, Hive::Verify::Contract.doctor!(raw, source_sha: runner.receipt.fetch("source_sha")).fetch("ok")
      anchor = Hive::Verify::Custody.start!
      error = assert_raises(Hive::Verify::AdapterDefectError) { anchor.verify_listener!(port) }
      assert_match(/outside the verification process tree/, error.message)
    ensure
      server&.close
      worker&.join
      anchor&.close!
      runner&.cleanup! if runner&.active?
    end
  end

  def test_real_linux_custody_reaps_detached_grandchild
    skip "real_linux_custody requires Linux PR_SET_CHILD_SUBREAPER" unless RUBY_PLATFORM.include?("linux")
    anchor = Hive::Verify::Custody.start!
    with_tmp_dir do |dir|
      script = <<~'PROGRAM'
        pid = fork do
          Process.setsid
          fork do
            File.write(ARGV.fetch(0), Process.pid.to_s)
            sleep
          end
          exit!
        end
        Process.wait(pid)
      PROGRAM
      pidfile = File.join(dir, "detached-pid")
      _, err, status = anchor.run!(argv: [ RbConfig.ruby, "-e", script, pidfile ], env: {}, chdir: dir, timeout: 5)
      assert_equal 0, status, err
      Timeout.timeout(5) { sleep 0.01 until File.size?(pidfile) }
      pid = Integer(File.read(pidfile))
      error = assert_raises(Hive::Verify::AdapterDefectError) { anchor.close! }
      assert_match(/descendant/, error.message)
      assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
    end
  ensure
    anchor&.close!
  end

  def test_real_linux_custody_uncached_launch_and_github_transport_journey
    skip "real_linux_custody requires Linux PR_SET_CHILD_SUBREAPER" unless RUBY_PLATFORM.include?("linux")
    with_vertical_source do |source, _cache|
      puts "[real_linux_custody] uncached default-timeout launch and GitHub transport journey"
      runner = Hive::Verify::Runner.new(source_root: source, config: {})
      assert_equal 120, runner.launch_timeout_sec

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      runner.launch!
      launch_elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_operator launch_elapsed, :<, 90, "uncached launch exceeded budget (#{launch_elapsed.round(1)}s)"
      assert runner.doctor!.fetch("ok")

      guidance = Hive::Web::GithubAuth::TRANSPORT_ERROR_MESSAGE
      rails_log = File.join(runner.data_dir, "control", "rails.log")
      cookies = {}
      request_web = lambda do |method, path, form: nil, accept: "text/html"|
        Net::HTTP.start("127.0.0.1", runner.allocated_port, nil, open_timeout: 5, read_timeout: 15) do |http|
          req = method == :post ? Net::HTTP::Post.new(path) : Net::HTTP::Get.new(path)
          req["Accept"] = accept
          req["Cookie"] = cookies.map { |k, v| "#{k}=#{v}" }.join("; ") unless cookies.empty?
          req.set_form_data(form) if form
          res = http.request(req)
          Array(res.get_fields("set-cookie")).each do |raw|
            key, value = raw.split(";", 2).first.split("=", 2)
            cookies[key] = value
          end
          res
        end
      end
      csrf = ->(html) { html[/name="csrf-token"\s+content="([^"]+)"/, 1] }
      warnings = -> { File.readlines(rails_log).select { |line| line.include?("github_transport_error") }.map { |line| JSON.parse(line) } }

      # 1. Unreachable device sign-in renders 422 guidance and emits one untagged JSON warning.
      login_page = request_web.call(:get, "/login")
      assert_equal "200", login_page.code
      auth_fail = request_web.call(:post, "/auth/github", form: { "authenticity_token" => csrf.call(login_page.body) })
      assert_equal "422", auth_fail.code
      assert_includes CGI.unescapeHTML(auth_fail.body), guidance
      refute_includes auth_fail.body, "SSLError"
      assert_equal [
        { "event" => "github_transport_error", "operation" => "github_device_authorization",
          "reason" => "tls_failure", "error_class" => "OpenSSL::SSL::SSLError" }
      ], warnings.call

      # 2. Second sign-in succeeds via loopback proxy, then /repos renders inline error banner.
      login_retry = request_web.call(:get, "/login")
      auth_ok = request_web.call(:post, "/auth/github", form: { "authenticity_token" => csrf.call(login_retry.body) })
      assert_equal "302", auth_ok.code
      assert_includes auth_ok["location"], "/auth/github/wait"
      wait_res = request_web.call(:get, "/auth/github/wait")
      assert_equal "302", wait_res.code

      repos_res = request_web.call(:get, "/repos")
      assert_equal "200", repos_res.code
      assert_includes CGI.unescapeHTML(repos_res.body), guidance
      assert_equal 2, warnings.call.length
      assert_equal(
        { "event" => "github_transport_error", "operation" => "github_api_repositories",
          "reason" => "connection_reset", "error_class" => "Errno::ECONNRESET" },
        warnings.call.last
      )

      # 3. Publication refresh failure caches network_failed guidance; cache-only GET & JSON emit zero new warnings.
      net_slug = runner.env.fetch("HIVE_VERIFY_PUBLICATION_NETWORK_SLUG")
      net_task = request_web.call(:get, "/tasks/#{runner.env.fetch("HIVE_VERIFY_PROJECT")}/#{net_slug}")
      assert_equal "200", net_task.code
      assert_includes net_task.body, "Refresh GitHub"
      pub_post = request_web.call(
        :post,
        "/tasks/#{runner.env.fetch("HIVE_VERIFY_PROJECT")}/#{net_slug}/publication",
        form: { "authenticity_token" => csrf.call(net_task.body) }
      )
      assert_equal "200", pub_post.code
      assert_includes CGI.unescapeHTML(pub_post.body), guidance
      assert_equal 3, warnings.call.length
      assert_equal(
        { "event" => "github_transport_error", "operation" => "github_api_pull_request",
          "reason" => "connection_reset", "error_class" => "Errno::ECONNRESET" },
        warnings.call.last
      )

      pub_get = request_web.call(:get, "/tasks/#{runner.env.fetch("HIVE_VERIFY_PROJECT")}/#{net_slug}/publication")
      assert_equal "200", pub_get.code
      assert_includes CGI.unescapeHTML(pub_get.body), guidance
      pub_json = request_web.call(
        :get, "/tasks/#{runner.env.fetch("HIVE_VERIFY_PROJECT")}/#{net_slug}/publication.json",
        accept: "application/json"
      )
      assert_equal "200", pub_json.code
      cached_diag = JSON.parse(pub_json.body).fetch("diagnostics").find do |row|
        row["source"] == "publication_cache" && row["reason"] == "network_failed"
      end
      refute_nil cached_diag
      assert_equal "GithubApi::ReadError", cached_diag.fetch("message")
      assert_equal 3, warnings.call.length

      # 4. Non-network 429 keeps humanized "Rate limited" label without emitting a transport warning.
      rl_slug = runner.env.fetch("HIVE_VERIFY_PUBLICATION_RATE_LIMIT_SLUG")
      rl_task = request_web.call(:get, "/tasks/#{runner.env.fetch("HIVE_VERIFY_PROJECT")}/#{rl_slug}")
      rl_post = request_web.call(
        :post,
        "/tasks/#{runner.env.fetch("HIVE_VERIFY_PROJECT")}/#{rl_slug}/publication",
        form: { "authenticity_token" => csrf.call(rl_task.body) }
      )
      assert_equal "200", rl_post.code
      assert_includes rl_post.body, "Rate limited"
      refute_includes CGI.unescapeHTML(rl_post.body), guidance
      assert_equal 3, warnings.call.length

      # 5. Restart preserves session and cached publication guidance; cleanup leaves zero descendants.
      runner.restart!
      after_restart = request_web.call(:get, "/tasks/#{runner.env.fetch("HIVE_VERIFY_PROJECT")}/#{net_slug}/publication")
      assert_equal "200", after_restart.code
      assert_includes CGI.unescapeHTML(after_restart.body), guidance
      assert_equal 3, warnings.call.length

      runner.cleanup!
      assert_empty run!("git", "-C", source, "status", "--porcelain", "--untracked-files=all")
    ensure
      runner&.cleanup! if runner&.active?
    end
  end

  private

  def with_vertical_source
    with_tmp_dir do |tmp|
      repo = Hive::Verify::SetupRepository.new(ROOT)
      source = repo.independent_checkout(File.join(tmp, "source"), repo.head)
      cache = ENV.fetch("HIVE_VERIFY_BUNDLE_CACHE_ROOT") { File.join(HIVE_TEST_USER_ROOT, "verification-bundles") }
      FileUtils.mkdir_p(cache, mode: 0o700)
      yield source.root, cache
    end
  end

  def build_runner(source, cache, **options)
    Hive::Verify::Runner.new(source_root: source, config: CONFIG, cache_root: cache, **options)
  end

  def vertical_cli(source, env, *arguments, input: "")
    child_env = { "RUBYOPT" => nil, "BUNDLE_GEMFILE" => File.join(source, "Gemfile") }.merge(env)
    out, err, status = Open3.capture3(child_env, RbConfig.ruby, File.join(source, "bin/hive"), *arguments, stdin_data: input, chdir: source)
    assert status.success?, "#{arguments.first} exited #{status.exitstatus}: #{err}\n#{out[0, 512]}"
    out
  end

  def command_doctor(source)
    if RUBY_PLATFORM.include?("linux")
      return JSON.parse(vertical_cli(source, {}, "verify", "doctor", source, "--json"))
    end
    require "hive/commands/verify"
    constructor = Hive::Verify::Runner.method(:new)
    with_replaced_singleton_method(Hive::Verify::Runner, :new, ->(**opts) { constructor.call(**opts, custody: VerticalProofCustody) }) do
      output = StringIO.new
      code = Hive::Commands::Verify.new("doctor", source, json: true, output: output).call
      assert_equal 0, code, output.string
      JSON.parse(output.string)
    end
  end

  def fetch_page(runner, path)
    Net::HTTP.new("127.0.0.1", runner.allocated_port, nil).start do |http|
      response = http.get(path)
      assert_equal "200", response.code, "#{path}: #{response.body[0, 512]}"
      response.body
    end
  end

  def lifecycle(runner)
    JSON.parse(File.read(File.join(runner.data_dir, "control", "runtime", "lifecycle.json")))
  end

  def check_receipt(source, runner, receipt)
    assert_equal run!("git", "-C", source, "rev-parse", "HEAD").strip, receipt.fetch("source_sha")
    assert_equal runner.allocated_port, receipt.fetch("port")
    assert_equal [ runner.env.fetch("HIVE_HOME"), runner.env.fetch("HIVE_VERIFY_FIXTURE_REPO") ].sort, runner.writable_paths.sort
    assert runner.writable_paths.all? { |dir| dir.start_with?(File.join(runner.data_dir, "workspace/")) }
    assert_equal receipt.values_at("source_sha", "instance_id"), JSON.parse(fetch_page(runner, "/health")).fetch("runtime").values_at("build_sha", "deployment_id")
  end

  def check_replacement(runner, previous)
    fresh = lifecycle(runner)
    refute_equal previous.fetch("pid"), fresh.fetch("pid")
    refute_equal previous.fetch("instance_id"), fresh.fetch("instance_id")
    assert_equal fresh.fetch("instance_id"), runner.receipt.fetch("instance_id")
    assert_equal fresh.fetch("instance_id"), JSON.parse(fetch_page(runner, "/health")).dig("runtime", "deployment_id")
    fresh
  end

  def with_service_sentinels(tmp)
    tools = File.join(tmp, "service-spies")
    home = File.join(tmp, "operator-home")
    FileUtils.mkdir_p([ tools, home ])
    calls = File.join(tmp, "service-calls")
    %w[systemctl launchctl].each do |command|
      path = File.join(tools, command)
      File.write(path, "#!/bin/sh\necho #{command} >> #{Shellwords.escape(calls)}\nexit 98\n")
      File.chmod(0o755, path)
    end
    with_env("PATH" => [ tools, ENV.fetch("PATH") ].join(File::PATH_SEPARATOR), "HOME" => home,
             "DBUS_SESSION_BUS_ADDRESS" => "unix:path=#{tmp}/forbidden", "SYSTEMD_BUS_ADDRESS" => "unix:path=#{tmp}/forbidden") do
      yield
    end
    assert_empty Dir.children(home)
    refute_path_exists calls
  end

  def offline_cache_guard(tmp, source)
    path = File.join(tmp, "offline_bundle.rb")
    File.write(path, <<~GUARD)
      $LOAD_PATH.unshift(#{File.join(source, "lib").inspect}, #{File.join(source, "components/agent-cli-runtime/lib").inspect})
      require "hive/web/source_bundle"
      class Hive::Web::SourceBundle
        def populate!(*)
          raise "offline restart attempted to install the web bundle"
        end
      end
    GUARD
    path
  end
end
