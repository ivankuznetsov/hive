require "test_helper"
require "json"
require "net/http"
require "open3"
require "rbconfig"
require "socket"
require "timeout"

class VerifyGithubProxyTest < Minitest::Test
  include HiveTestHelper

  PROXY_SCRIPT = File.expand_path("../../../.hive/verify/github_proxy.rb", __dir__)

  def test_proxy_cycles_device_tls_failure_connect_repos_reset_graphql_and_clean_sigterm
    with_tmp_dir do |dir|
      File.chmod(0o700, dir)
      ready_file = File.join(dir, "ready.json")
      log_file = File.join(dir, "proxy.log")
      pid = File.open(log_file, "w", 0o600) do |log|
        Process.spawn(
          RbConfig.ruby, PROXY_SCRIPT,
          "--control-dir", dir, "--ready-file", ready_file,
          in: File::NULL, out: log, err: log, pgroup: true
        )
      end

      Timeout.timeout(10) { sleep 0.02 until File.file?(ready_file) }
      ready = JSON.parse(File.read(ready_file))
      port = Integer(ready.fetch("port"))
      ca_cert = ready.fetch("ca_cert")
      assert_path_exists ca_cert
      refute_includes File.read(ca_cert), "PRIVATE KEY"

      proxy_url = "http://127.0.0.1:#{port}"
      ssl_dir = File.join(dir, "ssl-empty")
      Dir.mkdir(ssl_dir, 0o700)
      child_env = {
        "http_proxy" => proxy_url, "HTTP_PROXY" => proxy_url,
        "https_proxy" => proxy_url, "HTTPS_PROXY" => proxy_url,
        "no_proxy" => "127.0.0.1,localhost", "NO_PROXY" => "127.0.0.1,localhost",
        "SSL_CERT_FILE" => ca_cert, "SSL_CERT_DIR" => ssl_dir
      }

      script = <<~'RUBY'
        require "json"
        require "net/http"
        results = {}

        # Non-GitHub host must be rejected with 403.
        begin
          Net::HTTP.start("example.com", 443, use_ssl: true) { |h| h.get("/") }
        rescue => e
          results["foreign_host"] = e.class.name
        end

        # First github.com connection fails TLS handshake.
        begin
          Net::HTTP.start("github.com", 443, use_ssl: true) { |h| h.post("/login/device/code", "client_id=test") }
        rescue => e
          results["device_first"] = e.class.name
        end

        # Second github.com connection succeeds for device code + token + /user.
        device = Net::HTTP.start("github.com", 443, use_ssl: true) { |h| h.post("/login/device/code", "client_id=test") }
        token = Net::HTTP.start("github.com", 443, use_ssl: true) { |h| h.post("/login/oauth/access_token", "device_code=verify-device-code-01") }
        user = Net::HTTP.start("api.github.com", 443, use_ssl: true) { |h| h.get("/user") }
        results["device_second"] = [device.code, JSON.parse(device.body)["interval"]]
        results["token"] = [token.code, JSON.parse(token.body)["access_token"]]
        results["user"] = [user.code, JSON.parse(user.body)]

        # After /user completes, github.com cycles back to TLS failure.
        begin
          Net::HTTP.start("github.com", 443, use_ssl: true) { |h| h.post("/login/device/code", "client_id=test") }
        rescue => e
          results["device_rearmed"] = e.class.name
        end

        # /user/repos resets connection.
        begin
          Net::HTTP.start("api.github.com", 443, use_ssl: true) { |h| h.get("/user/repos?per_page=100&page=1") }
        rescue => e
          results["repos"] = e.class.name
        end

        # /graphql PR #42 resets connection; PR #43 returns 429 Retry-After: 60.
        begin
          Net::HTTP.start("api.github.com", 443, use_ssl: true) do |h|
            h.post("/graphql", JSON.generate("variables" => { "number" => 42 }), { "Content-Type" => "application/json" })
          end
        rescue => e
          results["pr42"] = e.class.name
        end

        pr43 = Net::HTTP.start("api.github.com", 443, use_ssl: true) do |h|
          h.post("/graphql", JSON.generate("variables" => { "number" => 43 }), { "Content-Type" => "application/json" })
        end
        results["pr43"] = [pr43.code, pr43["retry-after"]]

        puts JSON.generate(results)
      RUBY

      out, err, status = Open3.capture3(child_env, RbConfig.ruby, "-e", script, unsetenv_others: true)
      assert status.success?, "proxy client script failed: #{err}\n#{out}"
      observed = JSON.parse(out)

      assert_equal "Net::HTTPClientException", observed.fetch("foreign_host")
      assert_equal "OpenSSL::SSL::SSLError", observed.fetch("device_first")
      assert_equal [ "200", 0 ], observed.fetch("device_second")
      assert_equal [ "200", "verify-local-session-grant" ], observed.fetch("token")
      assert_equal [ "200", { "login" => "verify-operator", "id" => 424_242 } ], observed.fetch("user")
      assert_equal "OpenSSL::SSL::SSLError", observed.fetch("device_rearmed")
      assert_equal "Errno::ECONNRESET", observed.fetch("repos")
      assert_equal "Errno::ECONNRESET", observed.fetch("pr42")
      assert_equal [ "429", "60" ], observed.fetch("pr43")

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Process.kill("TERM", pid)
      _, wait_status = Timeout.timeout(3) { Process.waitpid2(pid) }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert wait_status.success?, "proxy did not exit cleanly on SIGTERM: #{wait_status.inspect}"
      assert_operator elapsed, :<, 2.0, "proxy SIGTERM exit should be prompt (took #{elapsed.round(2)}s)"
      pid = nil
    ensure
      if pid
        Process.kill("KILL", -pid) rescue nil
        Process.waitpid(pid) rescue nil
      end
    end
  end
end
