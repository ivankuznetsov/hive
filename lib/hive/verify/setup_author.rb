require "erb"
require "hive/agent"
require "hive/invocation_process_custody"
require "hive/stages/base"
require "hive/verify/setup_repository"

module Hive
  module Verify
    # Setup runs outside a stage or task journal. Use the normal profile
    # compiler and bounded child transport without creating a workflow task.
    module SetupAgent
      module_function

      def run(request, cwd:, environment:, timeout:)
        invocation = Hive::AgentRuntime.compile(request)
        transport = Hive::Agent.new(profile: request.profile, task: nil, cwd:, prompt: request.prompt,
                                    log_label: "verify-init", max_budget_usd: request.max_budget_usd, timeout_sec: timeout)
        custody = Hive::InvocationProcessCustody.new
        run = transport.capture_process(
          argv: invocation.argv, stdin_data: invocation.stdin_data,
          environment: environment.merge(custody.environment),
          stdout_limit: 8 * 1024 * 1024, stderr_limit: 32 * 1024, forward_signals: true
        )
        unless run.termination.exit_code == 0 && !run.termination.timed_out && !run.termination.cancelled
          detail = Hive::SecretPatterns.redact(run.stderr.to_s.scrub).byteslice(0, 512)
          raise Hive::ConfigError, "verification setup #{request.profile.name} failed: #{detail}"
        end
        raise Hive::ConfigError, "verification setup agent output exceeded its limit" if run.stdout_truncated
        run.stdout
      ensure
        custody&.cleanup!
      end
    end

    class SetupAuthor
      SANDBOX = "/usr/bin/bwrap"
      HOME_DIR = "/author-home"
      AUTH = {
        codex: ".codex/auth.json", claude: ".claude/.credentials.json", pi: ".pi/agent/auth.json",
        grok: ".grok/auth.json", muse: ".config/muse/auth.json",
        opencode: ".local/share/opencode/auth.json", agy: ".gemini/antigravity-cli/antigravity-oauth-token"
      }.freeze

      def self.call(checkout:, output:, config:, agent:, manifest:)
        new(checkout, output, config, agent, manifest).call
      end

      def initialize(checkout, output, config, agent, manifest)
        @checkout, @output, @manifest = checkout, output, manifest
        @config = config.merge("project_root" => checkout.root)
        @profile = Hive::AgentProfiles.lookup(agent, cfg: @config)
        @protected = [ manifest.source_root, manifest.state_root ].flat_map do |path|
          repo = SetupRepository.new(path)
          [ path, repo.git("rev-parse", "--path-format=absolute", "--git-common-dir").strip,
            repo.git("rev-parse", "--absolute-git-dir").strip ]
        end.map { |path| File.realpath(path) }.uniq
      end

      def call
        unless RUBY_PLATFORM.include?("linux") && File.executable?(SANDBOX)
          raise Hive::ConfigError, "verification author confinement requires Linux bubblewrap"
        end
        @protected.each do |path|
          if overlap?(path, @checkout.root) || overlap?(path, @output.root)
            raise Hive::ConfigError, "verification author directories overlap the live checkout"
          end
        end
        if overlap?(@checkout.root, @output.root)
          raise Hive::ConfigError, "verification author needs a separate output directory"
        end

        Dir.mktmpdir("hive-verify-author-", "/tmp") do |home|
          install_credential(home)
          prefix, executable = sandbox(home)
          request = Hive::AgentRuntime::Request.new(
            profile: @profile, executable:, command_prefix: prefix, prompt: prompt,
            permission_arguments: @profile.name == :opencode ? [] : @profile.permission_flags,
            trusted_cli_arguments: isolation_flags,
            **Hive::Stages::Base.model_launch_arguments(@config, "execute_implementation", @profile, current: @config["execute"]),
            max_budget_usd: @config.dig("budget_usd", "execute_implementation")
          )
          SetupAgent.run(request, cwd: @checkout.root, environment: {},
                         timeout: @config.dig("timeout_sec", "execute_implementation") || 14_400)
        end
        true
      rescue SystemCallError => e
        raise Hive::ConfigError, "verification author confinement unavailable: #{e.message}"
      end

      private

      def prompt
        schemas = %w[hive-verify-adapter hive-verify-launch hive-verify-adapter-doctor].map do |name|
          File.read(Hive::Schemas.schema_path(name))
        end
        Hive::Stages::Base.render("verify_init_prompt.md.erb", Hive::Stages::Base::TemplateBindings.new(
          adapter: @manifest.adapter, directory: @manifest.directory, dedicated: @manifest.dedicated?, schemas:
        ))
      end

      def overlap?(left, right)
        left == right || left.start_with?(right + "/") || right.start_with?(left + "/") || [ left, right ].include?("/")
      end

      def checked_mount(path)
        resolved = File.realpath(path)
        if @protected.any? { |root| overlap?(root, resolved) }
          raise Hive::ConfigError, "verification author mount overlaps live project or Git state"
        end
        resolved
      end

      def install_credential(home)
        relative = AUTH.fetch(@profile.name) { raise Hive::ConfigError, "unknown credential layout for verification author" }
        path = case @profile.name
        when :codex then File.join(@profile.configuration_directory, "auth.json")
        when :pi then File.join(@profile.configuration_directory, "auth.json")
        when :claude then File.join(@profile.configuration_directory, ".credentials.json")
        else Hive::AgentSupport.for(@profile).credential_path
        end
        return unless File.exist?(path) || File.symlink?(path)

        absolute = checked_mount(path)
        stat = File.lstat(absolute)
        unless absolute == File.expand_path(path) && stat.file? && stat.uid == Process.uid &&
               stat.nlink == 1 && stat.size <= 1024 * 1024
          raise Hive::ConfigError, "unsafe verification author credential file"
        end
        target = File.join(home, relative)
        FileUtils.mkdir_p(File.dirname(target), mode: 0o700)
        File.open(absolute, File::RDONLY | File::NOFOLLOW) do |file|
          Hive::AtomicFile.write(target, file.read(1024 * 1024 + 1), mode: 0o600)
        end
      end

      def sandbox(home)
        # Do not run a configured binary (even its version or doctor probe)
        # until the kernel has installed the private mount/PID namespaces.
        exe = Hive::Agent.new(task: nil, profile: @profile, prompt: "", cwd: @checkout.root,
                              log_label: "verify-init", timeout_sec: 0, max_budget_usd: nil)
                         .isolated_executable(@profile.bin)
        host_exe = checked_mount(File.absolute_path?(exe) ? exe : File.expand_path(exe, @checkout.root))
        raise Hive::ConfigError, "verification author executable unavailable" unless File.file?(host_exe) && File.executable?(host_exe)

        prefix = [ checked_mount(SANDBOX), "--unshare-all", "--share-net", "--die-with-parent", "--new-session",
                   "--clearenv", "--cap-drop", "ALL", "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp" ]
        %w[/usr /lib /lib64 /bin /sbin /etc/ssl /etc/ca-certificates /etc/resolv.conf /etc/hosts /etc/nsswitch.conf
           /etc/passwd /etc/group /etc/ld.so.cache].each do |system_path|
          next unless File.exist?(system_path)
          prefix.concat([ "--ro-bind", checked_mount(system_path), system_path ])
        end
        # Packaged Codex and Pi carry sibling runtime assets. Never mount an
        # arbitrary executable's parent (which may be the user's home).
        guest_exe = "/author-runtime/bin/#{@profile.name}"
        prefix.concat([ "--ro-bind", host_exe, guest_exe ])
        if @profile.name == :codex
          package = File.dirname(File.dirname(host_exe))
          %w[codex-resources codex-path].each do |name|
            path = File.join(package, name)
            next unless File.directory?(path)
            prefix.concat([ "--ro-bind", checked_mount(path), "/author-runtime/#{name}" ])
          end
        elsif @profile.name == :pi
          theme = File.join(File.dirname(host_exe), "theme")
          prefix.concat([ "--ro-bind", checked_mount(theme), "/author-runtime/bin/theme" ]) if File.directory?(theme)
        end
        prefix.concat([ "--ro-bind", @checkout.root, "/source", "--bind", @output.root, "/output",
                        "--bind", checked_mount(home), HOME_DIR, "--setenv", "HOME", HOME_DIR,
                        "--setenv", "PATH", "/author-runtime/bin:/usr/bin:/bin", "--setenv", "LANG", "C.UTF-8",
                        "--setenv", "GIT_CONFIG_NOSYSTEM", "1", "--chdir", "/source", "--" ])
        [ prefix, guest_exe ]
      end

      def isolation_flags
        case @profile.name
        when :codex
          [ "--ephemeral", "--ignore-user-config", "--ignore-rules", *Hive::AgentSupport::Codex::Runtime::ISOLATION_ARGUMENTS ]
        when :claude then [ "--safe-mode" ]
        when :pi then %w[--no-extensions --no-skills --no-prompt-templates --no-context-files]
        when :opencode then [ "--standalone" ]
        else []
        end
      end
    end
  end
end
