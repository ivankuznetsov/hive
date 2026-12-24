# frozen_string_literal: true

require "json"
require "fileutils"
require "net/http"
require "open3"
require "optparse"
require "rbconfig"
require "securerandom"
require "hive/web/capture_runtime"
require "hive/betterleaks"
require "hive/invoked_binary"
require "hive/secret_patterns"
require_relative "fixture"

class HiveVerification
  SURFACES = %w[cli web].freeze
  CAPABILITIES = %w[launch doctor cleanup].freeze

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
    cache = File.expand_path(ENV.fetch("HIVE_VERIFY_BUNDLE_CACHE_ROOT") { File.join(@control, "bundle-cache") })
    if cache == @workspace || cache.start_with?(@workspace + "/") || @workspace.start_with?(cache + "/")
      raise "verification bundle cache overlaps the mutable workspace"
    end
    FileUtils.mkdir_p(cache, mode: 0o700)
    private_directory!(cache)
    options = { source_root: @source, cache_root: cache }
    manifest = ENV["HIVE_VERIFY_SELF_PROOF_MANIFEST"]
    options[:self_proof_manifest] = manifest if manifest
    bundle = Hive::Web::SourceBundle.new(**options)
    runtime = capture_runtime(source_bundle: bundle, cache_root: cache)
    entry = runtime.prepare!
    instance = "verify-#{SecureRandom.hex(8)}"
    server_env = runtime.environment(bundle_path: entry.bundle_path, port: @port)
    server_env.merge!(isolated_environment, "HIVE_RUNTIME_CHANNEL" => "dogfood", "HIVE_RUNTIME_BUILD_SHA" => entry.source_sha,
                      "HIVE_RUNTIME_DEPLOYMENT_ID" => instance, "PORT" => @port.to_s,
                      "BOOTSNAP_CACHE_DIR" => File.join(@control, "bootsnap"), "HIVE_WEB_LOCAL_LOOPBACK" => "1")
    @fixture.seed!(isolated_environment)
    web = File.join(@source, "web")
    prefix = [ RbConfig.ruby, entry.bundler_executable, "exec" ]
    log = File.join(@control, "rails.log")
    File.open(log, "a", 0o600) do |output|
      run_options = { chdir: web, in: File::NULL, out: output, err: output, unsetenv_others: true }
      unless system(server_env, *prefix, "bin/rails", "assets:precompile", "db:prepare", **run_options)
        raise "verification Rails bootstrap failed: #{log_tail(log)}"
      end
      pid = Process.spawn(server_env, *prefix, "puma", "--no-config", "--bind", "tcp://127.0.0.1:#{@port}",
                          "config.ru", **run_options, pgroup: true)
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
    raise "verification tasks are absent from operational status" unless visible_tasks?
    { schema: "hive-verify-launch", schema_version: 1, surfaces: SURFACES, source_sha: entry.source_sha,
      base_url: "http://127.0.0.1:#{@port}", port: @port, instance_id: instance,
      writable_paths: @fixture.writable_paths, env: @fixture.environment }
  rescue StandardError
    runtime&.cleanup_stale_lifecycle! if runtime&.claimed?
    raise
  end

  def doctor
    sha = IO.popen([ "git", "-C", @source, "rev-parse", "--verify", "HEAD" ], &:read).strip
    raise "source HEAD unavailable" unless $?.success?
    document = { schema: "hive-verify-adapter-doctor", schema_version: 1, source_sha: sha, ok: false, checks: [] }
    begin
      lifecycle = capture_runtime.owned_lifecycle
      raise "no owned Puma lifecycle" unless lifecycle
      instance = lifecycle.fetch("instance_id")
      document.merge!(port: @port, instance_id: instance)
      check = lambda do |name, &probe|
        ok = !!probe.call
        document[:checks] << { name:, ok: }
        raise "#{name} check failed" unless ok
      end
      check.call("recorded source and port") { lifecycle["source_sha"] == sha && lifecycle["port"] == @port }
      check.call("owned Puma process") do
        pid = lifecycle.fetch("pid")
        Hive::ProcessKill.captured_process_current?({ pid:, start_time: lifecycle["process_start_time"] }, require_identity: true) &&
          Process.getpgid(pid) == pid
      end
      check.call("deployment health") { healthy_endpoint?(sha, instance) }
      check.call("operational tasks") { visible_tasks? }
      check.call("task page") { response("/tasks/#{Fixture::PROJECT}/#{Fixture::SLUG}").code == "200" }
      check.call("plan review task page") { response("/tasks/#{Fixture::PROJECT}/#{PlanReviewFixture::SLUG}").code == "200" }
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
    runtime.cleanup_stale_lifecycle!
    FileUtils.remove_entry_secure(@workspace) if File.exist?(@workspace)
    FileUtils.remove_entry_secure(@control)
  end

  private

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
    allowed = { "git" => "/usr/bin/git", "ruby" => RbConfig.ruby, "ps" => "/bin/ps" }
    scanner = Hive::Betterleaks.executable
    scanner = Hive::InvokedBinary.which(scanner) unless File.absolute_path?(scanner)
    allowed["betterleaks"] = scanner if scanner

    allowed.each do |name, target|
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

  def visible_tasks?
    env = isolated_environment.merge("GEM_PATH" => Gem.path.join(File::PATH_SEPARATOR))
    out, err, status = Open3.capture3(env, RbConfig.ruby, File.join(@source, "bin/hive"), "status", "--operational",
                                      "--project", Fixture::PROJECT, "--json", unsetenv_others: true)
    raise "fixture status failed: #{err[0, 512]}" unless status.success?
    tasks = JSON.parse(out).fetch("tasks")
    { Fixture::SLUG => "2-brainstorm", PlanReviewFixture::SLUG => "3-plan" }.all? do |slug, stage|
      tasks.any? do |row|
        row.dig("identity", "slug") == slug && row.dig("position", "stage") == stage &&
          row.dig("position", "marker").to_s.downcase == "waiting"
      end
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
