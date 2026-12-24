# frozen_string_literal: true

require "json"
require "fileutils"
require "net/http"
require "open3"
require "optparse"
require "rbconfig"
require "securerandom"
require "socket"
require "hive/web/capture_runtime"
require "hive/secret_patterns"
require_relative "fixture"

class HiveVerification
  SURFACES = %w[cli web].freeze
  CAPABILITIES = %w[launch doctor cleanup].freeze
  PreinstalledEntry = Data.define(:source_sha, :bundle_path, :bundler_executable)
  PreinstalledBundle = Data.define(:entry) do
    def ensure! = entry
  end

  def self.run(argv, source)
    verb, *args = argv
    options = {}
    parser = OptionParser.new do |p|
      p.on("--data-dir DIR") { |dir| options[:dir] = dir }
      p.on("--port PORT", Integer) { |port| options[:port] = port }
      p.on("--json") { }
    end
    parser.parse!(args)
    raise "unexpected adapter arguments" unless args.empty?
    if verb == "info"
      puts JSON.generate(schema: "hive-verify-adapter", schema_version: 1, surfaces: SURFACES, capabilities: CAPABILITIES)
      return 0
    end

    adapter = new(source, options.fetch(:dir), options[:port])
    case verb
    when "launch" then puts JSON.generate(adapter.launch)
    when "doctor"
      document = adapter.doctor
      puts JSON.generate(document)
      return document.fetch(:ok) ? 0 : 1
    when "cleanup" then adapter.cleanup
    else raise "unknown verification verb #{verb.inspect}"
    end
    0
  end

  def initialize(source, dir, port)
    @source = source
    @dir = File.expand_path(dir)
    @port = port
    @control = File.join(@dir, "control")
    @runtime_root = File.join(@control, "runtime")
    @workspace = File.join(@dir, "workspace")
    @fixture = Fixture.new(@workspace)
  end

  def launch
    raise "expected an allocated loopback port" unless (1..65_535).cover?(@port)
    private_directory!(@dir)
    if Dir.children(@dir).any? && !File.file?(File.join(@runtime_root, Hive::Web::CaptureRuntime::OWNER_FILE))
      raise "refusing unowned verification data directory"
    end
    FileUtils.mkdir_p(@control, mode: 0o700)
    private_directory!(@control)
    runtime, entry, using_preinstalled = prepare_runtime!
    proxy_env = start_github_proxy!(runtime)
    instance = "verify-#{SecureRandom.hex(8)}"
    server_env = build_server_env(runtime, entry, instance, proxy_env, using_preinstalled:)
    @fixture.seed!(isolated_environment)
    boot_rails!(runtime, entry, instance, server_env)
    raise "verification task is absent from operational status" unless visible_task?
    { schema: "hive-verify-launch", schema_version: 1, surfaces: SURFACES, source_sha: entry.source_sha,
      base_url: "http://127.0.0.1:#{@port}", port: @port, instance_id: instance,
      writable_paths: @fixture.writable_paths, env: @fixture.environment }
  rescue StandardError
    stop_github_proxy!(runtime) if runtime
    runtime&.cleanup_stale_lifecycle! if runtime&.claimed?
    raise
  end

  def doctor
    sha = IO.popen([ "git", "-C", @source, "rev-parse", "--verify", "HEAD" ], &:read).strip
    raise "source HEAD unavailable" unless $?.success?
    document = { schema: "hive-verify-adapter-doctor", schema_version: 1, source_sha: sha, ok: false, checks: [] }
    begin
      runtime = capture_runtime
      lifecycle = runtime.owned_lifecycle
      raise "no owned Puma lifecycle" unless lifecycle
      instance = lifecycle.fetch("instance_id")
      document.merge!(port: @port, instance_id: instance)
      check = lambda do |name, &probe|
        ok = !!probe.call
        document[:checks] << { name:, ok: }
        raise "#{name} check failed" unless ok
      end
      check.call("recorded source and port") { lifecycle["source_sha"] == sha && lifecycle["port"] == @port }
      check.call("owned Puma process") { owned_process_group?(lifecycle) }
      check.call("owned GitHub proxy") { healthy_github_proxy?(runtime) }
      check.call("deployment health") { healthy_endpoint?(sha, instance) }
      check.call("operational task") { visible_task? }
      check.call("task page") { response("/tasks/#{Fixture::PROJECT}/#{Fixture::SLUG}").code == "200" }
      check.call("publication task page") { response("/tasks/#{Fixture::PROJECT}/#{Fixture::PUBLICATION_NETWORK_SLUG}").code == "200" }
      document[:ok] = true
    rescue StandardError => error
      document[:checks] << { name: "verification fixture", ok: false, message: Hive::SecretPatterns.redact(error.message)[0, 512] }
    end
    document
  end

  def cleanup
    return unless File.exist?(@control)
    [ @dir, @control, @runtime_root ].each { |path| private_directory!(path) }
    runtime = capture_runtime
    runtime.verify_owner!
    stop_github_proxy!(runtime)
    runtime.cleanup_stale_lifecycle!
    FileUtils.remove_entry_secure(@workspace) if File.exist?(@workspace)
    FileUtils.remove_entry_secure(@control)
  end

  private

  def prepare_runtime!
    explicit_cache = ENV["HIVE_VERIFY_BUNDLE_CACHE_ROOT"].to_s
    manifest = ENV["HIVE_VERIFY_SELF_PROOF_MANIFEST"].to_s
    if explicit_cache.empty? && manifest.empty? && (preinstalled = preinstalled_web_bundle)
      runtime = capture_runtime(source_bundle: preinstalled, cache_root: nil)
      return [ runtime, runtime.prepare!, true ]
    end

    cache = File.expand_path(explicit_cache.empty? ? File.join(@control, "bundle-cache") : explicit_cache)
    if cache == @workspace || cache.start_with?(@workspace + "/") || @workspace.start_with?(cache + "/")
      raise "verification bundle cache overlaps the mutable workspace"
    end
    FileUtils.mkdir_p(cache, mode: 0o700)
    private_directory!(cache)
    options = { source_root: @source, cache_root: cache }
    options[:self_proof_manifest] = manifest unless manifest.empty?
    bundle = Hive::Web::SourceBundle.new(**options)
    runtime = capture_runtime(source_bundle: bundle, cache_root: cache)
    [ runtime, runtime.prepare!, false ]
  end

  def preinstalled_web_bundle
    gem_path = ENV["HIVE_VERIFY_RUBY_GEM_PATH"].to_s
    return nil if gem_path.empty?

    sha = validated_clean_source_sha!
    bundler = locked_web_bundler_executable
    return nil unless bundler

    config_dir = File.join(@control, "preinstalled-bundle-config")
    home_dir = File.join(@control, "preinstalled-bundle-home")
    FileUtils.mkdir_p([ config_dir, home_dir ], mode: 0o700)
    check_env = isolated_environment.merge(
      "GEM_PATH" => gem_path, "BUNDLE_GEMFILE" => File.join(@source, "web", "Gemfile"),
      "BUNDLE_FROZEN" => "1", "BUNDLE_APP_CONFIG" => config_dir, "BUNDLE_USER_HOME" => home_dir
    )
    ok = system(check_env, RbConfig.ruby, bundler, "check",
                chdir: File.join(@source, "web"), in: File::NULL, out: File::NULL, err: File::NULL, unsetenv_others: true)
    return nil unless ok

    entry = PreinstalledEntry.new(source_sha: sha, bundle_path: File.join(@control, "preinstalled-gems"), bundler_executable: bundler)
    PreinstalledBundle.new(entry: entry)
  end

  def validated_clean_source_sha!
    stat = File.lstat(@source)
    raise "source worktree must not be a symlink" if stat.symlink?
    raise "source worktree has foreign ownership" unless stat.uid == Process.uid

    env = { "GIT_CONFIG_NOSYSTEM" => "1" }
    top, err, status = Open3.capture3(env, "git", "-C", @source, "rev-parse", "--show-toplevel")
    raise "source is not a Git worktree: #{err.strip}" unless status.success?
    raise "source root does not match the Git worktree top level" unless File.realpath(top.strip) == File.realpath(@source)

    head, head_err, head_status = Open3.capture3(env, "git", "-C", @source, "rev-parse", "HEAD")
    raise "source HEAD is unavailable: #{head_err.strip}" unless head_status.success?
    sha = head.strip
    raise "source HEAD is invalid" unless sha.match?(/\A[0-9a-f]{40,64}\z/)

    dirty, dirty_err, dirty_status = Open3.capture3(env, "git", "-C", @source, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames")
    raise "source cleanliness check failed: #{dirty_err.strip}" unless dirty_status.success?
    raise "source worktree is dirty; capture requires an exact clean HEAD" unless dirty.empty?

    sha
  end

  def locked_web_bundler_executable
    lockfile = File.join(@source, "web", "Gemfile.lock")
    version = File.read(lockfile)[/^BUNDLED WITH\s*\n\s+(\S+)\s*$/m, 1].to_s
    return nil unless version.match?(/\A\d+(?:\.\d+){1,3}(?:[.-][0-9A-Za-z]+)*\z/)

    executable = Gem.bin_path("bundler", "bundle", "= #{version}")
    File.file?(executable) ? executable : nil
  rescue Gem::GemNotFoundException, Errno::ENOENT
    nil
  end

  def build_server_env(runtime, entry, instance, proxy_env, using_preinstalled:)
    server_env = runtime.environment(bundle_path: entry.bundle_path, port: @port)
    if using_preinstalled
      %w[BUNDLE_PATH BUNDLE_DEPLOYMENT BUNDLE_DISABLE_SHARED_GEMS].each { |key| server_env.delete(key) }
      server_env["GEM_PATH"] = ENV.fetch("HIVE_VERIFY_RUBY_GEM_PATH")
    end
    server_env.merge!(
      isolated_environment, proxy_env,
      "SECRET_KEY_BASE" => persistent_session_secret,
      "HIVE_RUNTIME_CHANNEL" => "dogfood", "HIVE_RUNTIME_BUILD_SHA" => entry.source_sha,
      "HIVE_RUNTIME_DEPLOYMENT_ID" => instance, "PORT" => @port.to_s,
      "BOOTSNAP_CACHE_DIR" => File.join(@control, "bootsnap"), "HIVE_WEB_LOCAL_LOOPBACK" => "1"
    )
    server_env
  end

  def boot_rails!(runtime, entry, instance, server_env)
    web = File.join(@source, "web")
    prefix = [ RbConfig.ruby, entry.bundler_executable, "exec" ]
    log = File.join(@control, "rails.log")
    prepared_marker = File.join(@control, "rails-prepared.sha")
    already_prepared = File.file?(prepared_marker) && File.read(prepared_marker).strip == entry.source_sha &&
                       File.directory?(server_env.fetch("HIVE_WEB_ASSETS_DIR")) &&
                       File.directory?(server_env.fetch("HIVE_WEB_STORAGE_DIR"))
    File.open(log, "a", 0o600) do |output|
      run_options = { chdir: web, in: File::NULL, out: output, err: output, unsetenv_others: true }
      unless already_prepared
        unless system(server_env, *prefix, "bin/rails", "assets:precompile", "db:prepare", **run_options)
          raise "verification Rails bootstrap failed: #{log_tail(log)}"
        end
        File.write(prepared_marker, "#{entry.source_sha}\n", perm: 0o600)
      end
      pid = Process.spawn(
        server_env, *prefix, RbConfig.ruby, "-e", "load Gem.bin_path('puma', 'puma')", "--",
        "--no-config", "--bind", "tcp://127.0.0.1:#{@port}", "config.ru", **run_options, pgroup: true
      )
      started = Hive::ProcessKill.process_start_time(pid)
      raise "Puma process identity unavailable" if started.to_s.empty?
      runtime.write_lifecycle!(pid:, process_group: pid, process_start_time: started, source_sha: entry.source_sha,
                               port: @port, instance_id: instance)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
      until healthy_endpoint?(entry.source_sha, instance)
        raise "verification Puma exited: #{log_tail(log)}" if Process.waitpid(pid, Process::WNOHANG)
        raise "verification Puma readiness deadline expired" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.1
      end
    end
  end

  def start_github_proxy!(runtime)
    stop_github_proxy!(runtime)
    ready_file = File.join(@control, "github-proxy-ready.json")
    ssl_dir = File.join(@control, "ssl-empty")
    FileUtils.rm_f(ready_file)
    FileUtils.mkdir_p(ssl_dir, mode: 0o700)
    log = File.join(@control, "github-proxy.log")
    pid = File.open(log, "a", 0o600) do |output|
      Process.spawn(
        isolated_environment, RbConfig.ruby, File.join(__dir__, "github_proxy.rb"),
        "--control-dir", @control, "--ready-file", ready_file,
        in: File::NULL, out: output, err: output, unsetenv_others: true, pgroup: true
      )
    end
    started = Hive::ProcessKill.process_start_time(pid)
    raise "GitHub proxy process identity unavailable" if started.to_s.empty?
    write_proxy_receipt(token: runtime.lifecycle_token, pid:, process_group: pid, process_start_time: started, port: nil, ca_cert: nil)

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    until File.file?(ready_file)
      raise "verification GitHub proxy exited: #{log_tail(log)}" if Process.waitpid(pid, Process::WNOHANG)
      raise "verification GitHub proxy readiness deadline expired" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.05
    end
    ready = JSON.parse(File.binread(ready_file, 4096))
    FileUtils.rm_f(ready_file)
    port = Integer(ready.fetch("port"))
    ca_cert = ready.fetch("ca_cert")
    write_proxy_receipt(token: runtime.lifecycle_token, pid:, process_group: pid, process_start_time: started, port:, ca_cert:)
    Socket.tcp("127.0.0.1", port, connect_timeout: 2, &:close)

    proxy_url = "http://127.0.0.1:#{port}"
    {
      "http_proxy" => proxy_url, "HTTP_PROXY" => proxy_url,
      "https_proxy" => proxy_url, "HTTPS_PROXY" => proxy_url,
      "no_proxy" => "127.0.0.1,localhost", "NO_PROXY" => "127.0.0.1,localhost",
      "SSL_CERT_FILE" => ca_cert, "SSL_CERT_DIR" => ssl_dir
    }
  end

  def stop_github_proxy!(runtime)
    document = owned_github_proxy(runtime)
    return unless document

    pid = Integer(document["pid"], exception: false)
    if pid && Hive::ProcessKill.pid_alive?(pid)
      result = Hive::ProcessKill.terminate_process_group(
        pid, recorded_start_time: document["process_start_time"], grace_seconds: 5
      )
      unless result.killed || result.skipped_reason == "not_alive"
        raise "refusing stale GitHub proxy cleanup: process ownership was not proven (#{result.skipped_reason})"
      end
    end
    FileUtils.rm_f(github_proxy_path)
    FileUtils.rm_f(File.join(@control, "github-proxy-ready.json"))
  end

  def owned_github_proxy(runtime)
    return nil unless File.exist?(github_proxy_path)

    stat = File.lstat(github_proxy_path)
    unless stat.file? && !stat.symlink? && stat.uid == Process.uid && (stat.mode & 0o077).zero?
      raise "unsafe GitHub proxy receipt"
    end
    document = JSON.parse(File.binread(github_proxy_path, 4096))
    raise "GitHub proxy receipt token mismatch" unless document["token"] == runtime.lifecycle_token
    document
  end

  def healthy_github_proxy?(runtime)
    document = owned_github_proxy(runtime)
    return false unless document && document["port"] && owned_process_group?(document)

    Socket.tcp("127.0.0.1", Integer(document.fetch("port")), connect_timeout: 1, &:close)
    true
  rescue StandardError
    false
  end

  def owned_process_group?(record)
    pid = record.fetch("pid")
    Hive::ProcessKill.captured_process_current?({ pid:, start_time: record["process_start_time"] }, require_identity: true) &&
      Process.getpgid(pid) == pid
  end

  def github_proxy_path = File.join(@control, "github-proxy.json")

  def write_proxy_receipt(document)
    tmp = "#{github_proxy_path}.tmp.#{Process.pid}"
    File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |file| file.write("#{JSON.generate(document)}\n") }
    File.rename(tmp, github_proxy_path)
  ensure
    FileUtils.rm_f(tmp) if tmp
  end

  def persistent_session_secret
    path = File.join(@control, "session-secret")
    return File.binread(path, 256).strip if File.file?(path)

    secret = SecureRandom.hex(64)
    File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write("#{secret}\n") }
    secret
  end

  def private_directory!(path)
    stat = File.lstat(path)
    unless File.realpath(path) == path && stat.directory? && stat.uid == Process.uid && (stat.mode & 0o077).zero?
      raise "expected a private, owner-matched directory: #{path}"
    end
  end

  def capture_runtime(**options)
    token = ENV["HIVE_VERIFY_RUN_ID"]
    if token.to_s.empty?
      owner = File.join(@runtime_root, Hive::Web::CaptureRuntime::OWNER_FILE)
      token = File.exist?(owner) ? JSON.parse(File.binread(owner, 4096)).fetch("token") : SecureRandom.hex(16)
    end
    Hive::Web::CaptureRuntime.new(source_root: @source, runtime_root: @runtime_root, lifecycle_token: token, **options)
  end

  # Child CLIs and Rails see only the tools needed to run the fixture. There is
  # no service manager, GitHub client, user bus, or operator configuration.
  def isolated_environment
    home = File.join(@control, "home")
    tools = File.join(@control, "tools")
    FileUtils.mkdir_p([ home, tools ], mode: 0o700)
    { "git" => "/usr/bin/git", "ruby" => RbConfig.ruby, "ps" => "/bin/ps" }.each do |name, target|
      link = File.join(tools, name)
      File.symlink(target, link) unless File.exist?(link)
    end
    env = { "PATH" => tools, "HOME" => home, "HIVE_HOME" => @fixture.environment.fetch("HIVE_HOME"),
            "GIT_CONFIG_NOSYSTEM" => "1", "LANG" => "C.UTF-8" }
    %w[XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_RUNTIME_DIR TMPDIR].each do |key|
      env[key] = File.join(home, key.downcase)
      FileUtils.mkdir_p(env.fetch(key), mode: 0o700)
    end
    env
  end

  def visible_task?
    env = isolated_environment.merge("GEM_PATH" => Gem.path.join(File::PATH_SEPARATOR))
    out, err, status = Open3.capture3(env, RbConfig.ruby, File.join(@source, "bin/hive"), "status", "--operational",
                                      "--project", Fixture::PROJECT, "--json", unsetenv_others: true)
    raise "fixture status failed: #{err[0, 512]}" unless status.success?
    JSON.parse(out).fetch("tasks").any? do |row|
      row.dig("identity", "slug") == Fixture::SLUG && row.dig("position", "stage") == "2-brainstorm" &&
        row.dig("position", "marker").to_s.downcase == "waiting"
    end
  end

  def response(path)
    Net::HTTP.start("127.0.0.1", @port, nil, open_timeout: 1, read_timeout: 5) { |http| http.get(path) }
  end

  def healthy_endpoint?(sha, instance)
    result = response("/health")
    return false unless result.code == "200"
    body = JSON.parse(result.body)
    body["ok"] == true && body.dig("runtime", "build_sha") == sha && body.dig("runtime", "deployment_id") == instance
  rescue JSON::ParserError, SystemCallError, IOError, Timeout::Error
    false
  end

  def log_tail(path)
    File.open(path, "rb") do |io|
      io.seek([ io.size - 1024, 0 ].max)
      Hive::SecretPatterns.redact(io.read.to_s.scrub)
    end
  end
end
