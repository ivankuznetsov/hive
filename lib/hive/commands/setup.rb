require "json"
require "open3"

require "hive/config"
require "hive/daily_digest/migration"
require "hive/invoked_binary"
require "hive/paths"
require "hive/runtime_control_plane/storage_attributes"
require "hive/setup/diagnostics"
require "hive/setup/qmd_probe"
require "hive/web/app_bundle"
require "hive/commands/setup_agents"
require "hive/web/environment"
require "hive/web/service_status"
require "hive/runtime_control_plane/command_schema_installation"
require "hive/runtime_control_plane/command_schema_writer_guard"
require "hive/runtime_control_plane/dogfood_rollback_deployment"
require "hive/runtime_identity"

module Hive
  module Commands
    class Setup
      # Pre-dispatch usage errors for `hive setup` ride the versioned
      # hive-setup envelope with the native web bootstrap context: the mode
      # reflects how the requested argv opted in or out of bootstrap and
      # service installation.
      def self.usage_error_payload(error, argv: [])
        require "hive/commands/web"
        context = Hive::Commands::Web.error_context(environment: ENV)
        mode = if argv.any? { |arg| %w[--no-bootstrap --skip-bootstrap --bootstrap=false].include?(arg) }
          "diagnose_only"
        elsif argv.any? { |arg| %w[--no-service --skip-service --service=false].include?(arg) }
          "service_opt_out"
        else
          "managed_service"
        end
        Hive::Schemas::ErrorEnvelope.build(
          schema: "hive-setup", error: error, error_kind: "usage",
          extras: {
            "mode" => mode,
            "url" => context.fetch("url"),
            "service" => context.slice(
              "platform", "unit_path", "service_installed", "service_enabled",
              "service_running", "service_manager_available", "url", "ready", "readiness"
            ),
            "warnings" => context.fetch("warnings")
          }
        )
      end

      def initialize(json: false, service: true, no_bootstrap: false,
                     no_init: false, install_command_receipts: false,
                     yes: false, input: $stdin, output: $stdout,
                     error: $stderr, environment: ENV, setup_agents_factory: nil,
                     rollback_package: Hive::RuntimeControlPlane::CommandSchemaInstallation::PUBLISHED_ROLLBACK_PACKAGE,
                     command_schema_writer_guard: Hive::RuntimeControlPlane::CommandSchemaWriterGuard,
                     dogfood_rollback_resolver: Hive::RuntimeControlPlane::DogfoodRollbackDeployment,
                     mcp_import_offer: !defined?(Minitest))
        @json = json
        @service = service
        @no_bootstrap = no_bootstrap
        @no_init = no_init
        @install_command_receipts = install_command_receipts
        @yes = yes
        @input = input
        @output = output
        @error = error
        @environment = environment
        @web_service_platform_exception = false
        @setup_agents_factory = setup_agents_factory || lambda do |**kwargs|
          Hive::Commands::SetupAgents.new(**kwargs)
        end
        @rollback_package = rollback_package
        @command_schema_writer_guard = command_schema_writer_guard
        @dogfood_rollback_resolver = dogfood_rollback_resolver
        @mcp_import_offer = mcp_import_offer == true
        @phases = []
        @storage_warnings = {}
      end

      def call
        if @install_command_receipts && !@no_bootstrap
          begin
            validate_receipt_installation_preconditions!
            add_phase("command_receipts_preconditions", true, "status" => "ready")
          rescue Hive::ConfigError => error
            add_phase(
              "command_receipts_preconditions", false,
              "message" => "#{error.class}: #{error.message}"
            )
            diagnostics = Hive::Setup::Diagnostics::Aggregate.new(results: [])
            add_web_phase
            emit(diagnostics)
            return error.exit_code
          end
        end
        Hive::Web::Environment.emit_warnings(
          environment: @environment,
          output: @error || $stderr,
          prefix: "hive setup"
        )
        return refuse_unattended_setup if unattended_without_yes? && !@no_bootstrap

        diagnostics = Hive::Setup::Diagnostics.new.run
        add_phase("diagnostics", diagnostics.ok?, diagnostics.to_h)

        # `--no-bootstrap` is diagnose-only (U6): it must provision NOTHING —
        # not the qmd/web bundles, and not the daemon/babysitter/web services or project
        # enrollment either. Otherwise a "diagnose" run silently force-installs
        # the daemon and enrolls the cwd.
        unless @no_bootstrap
          emit_receipt_installation_disclosure if @install_command_receipts
          setup_agent_skills
          offer_mcp_import
          unless agent_setup_refused?
            prepare_runtime_storage(path: Hive::Paths.runtime_control_plane_path)
            bootstrap_qmd_if_missing(diagnostics)
            web_bundle = bootstrap_web_bundle
            enroll_project unless @no_init
            runtime_phase = bootstrap_runtime_control_plane
            if runtime_phase["ok"]
              install_daemon
              install_babysitter
              if @service
                if web_config_error
                  # A malformed global `web` block must never be silently
                  # replaced by defaults for a real mutation: leave the service
                  # untouched and record why; add_web_phase fails the run below.
                  observe_web_service(
                    mutation: "blocked",
                    ok: false,
                    message: "web service not installed because #{web_config_error.message}"
                  )
                elsif web_bundle["ok"]
                  install_web_service
                else
                  observe_web_service(
                    mutation: "blocked",
                    ok: false,
                    message: "web service not installed because web_bundle failed"
                  )
                end
              else
                observe_web_service
              end
              initialize_daily_digest
            end
          end
        end
        add_web_phase

        emit(diagnostics)
        successful?(diagnostics) ? 0 : 1
      end

      private

      def validate_receipt_installation_preconditions!
        require "hive/runtime_control_plane/command_schema_installation"
        require "hive/runtime_control_plane/command_schema_writer_guard"
require "hive/runtime_control_plane/dogfood_rollback_deployment"
require "hive/runtime_identity"
        # The dogfood channel has no published release to fall back to; its
        # rollback target is the newest retained receipt-aware deployment.
        identity = Hive::RuntimeIdentity.new(environment: @environment).to_h
        @rollback_package = @dogfood_rollback_resolver.resolve!(identity: identity) if
          identity.fetch("channel") == "dogfood"
        Hive::RuntimeControlPlane::CommandSchemaInstallation.validate_coordinates!(@rollback_package)
        @command_schema_writer_guard.verify!(
          state_home: Hive::Paths.state_home, web_running: method(:managed_web_running?)
        )
      end

      def emit_receipt_installation_disclosure
        coordinates = @rollback_package.transform_keys(&:to_sym)
        target = if Hive::RuntimeControlPlane::DogfoodRollbackDeployment.dogfood?(coordinates)
          "Rollback target: dogfood deployment #{coordinates.fetch(:deployment_id)} at " \
            "#{coordinates.fetch(:path)} (build #{coordinates.fetch(:build_sha)}, " \
            "#{coordinates.fetch(:digest_scope)} sha256 #{coordinates.fetch(:sha256)})."
        else
          "Rollback package: #{coordinates.fetch(:version)} at #{coordinates.fetch(:location)} " \
            "(sha256 #{coordinates.fetch(:sha256)})."
        end
        message = "hive setup: command receipt installation changes the shared host control-plane " \
          "database for every project/service, even while namespace intake gates are disabled; " \
          "unmodified pre-compatibility builds will refuse it. #{target}"
        @error.puts(message) unless @json
      end

      # Digest initialization is advisory to setup: failure keeps the feature
      # disabled and must not undo unrelated daemon/Web provisioning. The
      # explicit migrate command surfaces the same typed failure as a hard
      # remediation gate when the operator chooses to enable the feature.
      def initialize_daily_digest
        Hive::DailyDigest::Migration.ensure!
      rescue Hive::DailyDigest::Migration::InitializationError => error
        @error.puts("hive setup: daily digest remains disabled: #{error.message}") if @error
        nil
      end

      # Refuse before diagnostics or agent discovery. Even version/list probes
      # can make upstream CLIs or version managers initialize state, so the
      # zero-mutation unattended contract has to sit at the outermost setup
      # boundary rather than immediately before Hive's own writes.
      def refuse_unattended_setup
        diagnostics = Hive::Setup::Diagnostics::Aggregate.new(results: [])
        add_phase(
          "diagnostics", true,
          "ok" => true, "results" => [], "skipped" => true,
          "reason" => "consent_required"
        )
        add_phase(
          "agent_skills", false,
          "classification" => "consent_required",
          "consent" => {
            "granted" => false,
            "provenance" => @json ? "json_requires_yes" : "non_tty"
          },
          "targets" => [],
          "operation_results" => [],
          "final_health" => [],
          "setup_agents_exit_code" => Hive::ExitCodes::USAGE
        )
        add_phase("web", true, "url" => web_url)
        emit(diagnostics)
        1
      end

      # Setup succeeded only if BOTH diagnostics have no hard failure AND every
      # recorded phase (diagnostics / qmd / web_bundle / daemon_service /
      # enroll / web_service / web) reported ok. The exit code AND the --json
      # `ok` field both derive from this, so automation branching on either
      # (AE5) is never told a half-provisioned setup succeeded.
      def successful?(diagnostics)
        hard_failures = diagnostics.results.reject { |row| row.ok? || row.bootstrappable }
        hard_failures.empty? && all_phases_ok?
      end

      def all_phases_ok?
        @phases.all? { |phase| phase["ok"] }
      end

      def add_phase(name, ok, data = {})
        row = { "name" => name, "ok" => ok }.merge(data)
        @phases << row
        row
      end

      # Run one provisioning phase. The block returns [ok, data]; ANY raise
      # is recorded as a failed phase (→ non-zero exit) instead of aborting
      # `hive setup` with a raw backtrace before `emit` — the --json envelope
      # must still emit for automation branching on it (AE5). Provisioning
      # raises more than Hive::Error: OpenURI::HTTPError (404), SocketError /
      # Errno::ECONNREFUSED (offline), Zlib errors (corrupt asset), and
      # permission-denied writes from the service installers.
      def phase(name)
        ok, data = yield
        add_phase(name, ok, data)
      rescue StandardError => e
        add_phase(name, false, "message" => "#{e.class}: #{e.message}")
      end

      def bootstrap_qmd_if_missing(diagnostics)
        row = diagnostics.results.find { |result| result.name == "qmd" }
        return unless row&.bootstrappable && row.status == "missing"

        phase("qmd") do
          prefix = File.join(Hive::Paths.data_home, "qmd")
          # Capture npm's stderr so a failed install records WHY on the phase,
          # instead of a bare ok:false with no reason for the operator or
          # automation to act on.
          _out, err, status = Open3.capture3("npm", "install", "--global", "--prefix", prefix, "@tobilu/qmd")
          data = { "prefix" => prefix }
          unless status.success?
            data["message"] = err.strip
            next [ false, data ]
          end

          qmd = File.join(prefix, "bin", "qmd")
          unless File.executable?(qmd)
            data["message"] = "npm install succeeded but no executable was found at #{qmd}"
            next [ false, data ]
          end

          qmd_out, qmd_err, qmd_status = Hive::Setup::QmdProbe.call(qmd)
          unless qmd_status.success?
            detail = Hive::Setup::QmdProbe.diagnostic(qmd_err, qmd_out)
            data["message"] = "qmd was installed but failed to start" \
                              "#{detail.empty? ? "" : ": #{detail}"}"
          end
          [ qmd_status.success?, data ]
        end
      end

      def bootstrap_web_bundle
        phase("web_bundle") do
          @web_bundle_refreshed = !Hive::Web::AppBundle.present? ||
                                  Hive::Web::AppBundle.stale? ||
                                  !Hive::Web::AppBundle.assets_ready?
          Hive::Web::AppBundle.ensure!
          [ true, { "path" => Hive::Web::AppBundle.app_dir } ]
        end
      end

      def install_daemon
        phase("daemon_service") do
          require "hive/commands/daemon/service_installer"
          installer = Hive::Commands::Daemon::ServiceInstaller.new(binary_path: Hive::InvokedBinary.path)
          outcome = installer.install!(autostart: true, force: true)
          [ outcome.success?, {
            "outcome" => outcome.wire_outcome,
            "target_path" => installer.target_path,
            "messages" => installer.messages
          } ]
        end
      end

      def prepare_runtime_storage(path:)
        evidence = Hive::RuntimeControlPlane::StorageAttributes.prepare(path: path, on_warning: nil)
        if evidence[:remediation]
          key = [ File.dirname(path), evidence[:outcome] ]
          @storage_warnings[key] ||= "#{evidence[:message]} #{evidence[:remediation]}"
        end
        evidence
      end

      def bootstrap_runtime_control_plane
        phase("runtime_control_plane") do
          require "hive/runtime_control_plane/installation"
          status = Hive::RuntimeControlPlane::Installation.setup(
            install_command_receipts: @install_command_receipts,
            rollback_package: @rollback_package,
            writer_guard: @command_schema_writer_guard,
            web_running: method(:managed_web_running?),
            prepare_storage: method(:prepare_runtime_storage)
          )
          # enroll_project runs before this phase, so on a fresh install its
          # registration found no database to sync into.
          Hive::Config.sync_runtime_projects!
          details = {
            "phase" => status.fetch("phase"),
            "database" => status.fetch("database").fetch("path"),
            "command_receipts_requested" => @install_command_receipts
          }
          if @install_command_receipts
            details["shared_installation_impact"] = true
            details["namespace_intake_default"] = "disabled"
            details["rollback_package"] = @rollback_package.transform_keys(&:to_s)
            receipts = status["command_receipts"]
            details["command_receipts"] = receipts if receipts
            if receipts && receipts["record_error"] && !@json
              @error&.puts("hive setup: command receipts installed but the rollback record was not written: " \
                          "#{receipts['record_error']}")
            end
          end
          [ true, details ]
        end.tap do |row|
          row["storage_warnings"] = @storage_warnings.values unless @storage_warnings.empty?
        end
      end

      def install_babysitter
        phase("babysitter_service") do
          require "hive/commands/babysit"
          require "hive/commands/babysit/service_installer"
          installer = Hive::Commands::Babysit::ServiceInstaller.new(
            binary_path: Hive::InvokedBinary.path
          )
          outcome = installer.install!(autostart: true, force: true)
          [ outcome.success?, {
            "outcome" => outcome.wire_outcome,
            "target_path" => installer.target_path,
            "messages" => installer.messages
          } ]
        end
      end

      def enroll_project
        phase("enroll") do
          require "hive/commands/init"
          begin
            Hive::Commands::Init.new(
              Dir.pwd, force: true, json: false, agent_skill_preflight: false
            ).call
          rescue Hive::AlreadyInitialized
            require "hive/commands/daemon"
            Hive::Commands::Daemon.new("enable", current_project_name).call
          end
          [ true, { "path" => Dir.pwd } ]
        end
      end

      def setup_agent_skills
        phase("agent_skills") do
          config = Hive::Config.load(Dir.pwd)
          coordinator = @setup_agents_factory.call(
            config: config,
            project_root: Dir.pwd,
            yes: @yes,
            json: @json,
            input: @input,
            output: @output,
            error: @error
          )
          result = coordinator.run
          @agent_setup_result = result
          [ result.exit_code.zero?, {
            "classification" => result.classification,
            "consent" => result.consent,
            "targets" => setup_target_states(result.preview),
            "operation_results" => result.operation_results.map(&:to_h),
            "final_health" => result.final_health.map(&:to_h),
            "setup_agents_exit_code" => result.exit_code
          } ]
        end
      end

      # Ask once, in a terminal without --yes, to import personal MCP servers
      # (plan 2026-10-15-001). Not a setup phase: declining changes nothing.
      def offer_mcp_import
        return if !@mcp_import_offer || unattended_without_yes? || @yes

        require "hive/mcp/import_offer"
        Hive::Mcp::ImportOffer.run(cwd: Dir.pwd, input: @input, output: @output, error: @error)
      end

      def unattended_without_yes?
        return false if @yes
        return true if @json
        !(@input.respond_to?(:tty?) && @input.tty?)
      rescue IOError
        true
      end

      def agent_setup_refused?
        @agent_setup_result&.classification == "refused"
      end

      def setup_target_states(plan)
        plan.inspections.map do |row|
          operation = plan.operations.find do |candidate|
            candidate.agent == row.agent && candidate.capabilities.include?(row.capability_id)
          end
          state = case row.health
          when "healthy" then "unchanged"
          when "unavailable" then "unavailable"
          when "stale" then "drifted"
          when "missing" then operation ? "would_write" : "failed"
          else "failed"
          end
          {
            "agent" => row.agent,
            "capability" => row.capability_id,
            "state" => state,
            "health" => row.health,
            "operation_id" => operation&.id,
            "message" => row.explanation
          }.freeze
        end.freeze
      end

      def install_web_service
        require "hive/commands/web/service_installer"
        installer = nil
        @web_service_platform_exception = false
        begin
          installer = Hive::Commands::Web::ServiceInstaller.new(
            binary_path: Hive::InvokedBinary.path,
            environment: @environment,
            config: web_config
          )
          # Ordinary setup is intentionally drift-safe. A customized unit is
          # observed and preserved; explicit `hive web install --force` owns
          # the backup-producing repair path.
          outcome = installer.install!(
            autostart: true,
            force: false,
            restart_if_running: @web_bundle_refreshed
          )
          restarted = outcome.restarted
          state = setup_web_service_snapshot(installer: installer, wait_for_running: true)
          @web_service = state
          @web_service_platform_exception = outcome.success? &&
                                            outcome.wire_outcome == "unsupported" &&
                                            state["readiness"] == "manager_unavailable"
          ok = outcome.success? && (state["ready"] || web_service_platform_exception?)
          data = {
            "mutation" => "attempted",
            "outcome" => outcome.wire_outcome,
            "restarted" => restarted,
            "target_path" => installer.target_path,
            "messages" => installer.messages
          }.merge(state)
          unless ok
            data["message"] = if outcome.wire_outcome == "drifted"
              "customized web service preserved; repair explicitly with `hive web install --force`"
            else
              "web service did not reach installed, enabled, running, and ready state"
            end
          else
            data["message"] = "managed Hive web autostart is unavailable on this host; " \
                              "use foreground `hive web` or enable systemd in WSL" \
                              if web_service_platform_exception?
          end
          add_phase("web_service", ok, data)
        rescue StandardError => e
          @web_service_platform_exception = false
          state = setup_web_service_snapshot(installer: installer)
          @web_service = state
          add_phase(
            "web_service", false,
            {
              "mutation" => "attempted",
              "message" => "#{e.class}: #{e.message}",
              "messages" => installer&.messages || []
            }.merge(state)
          )
        end
      end

      def managed_web_running?
        require "hive/commands/web/service_installer"
        installer = Hive::Commands::Web::ServiceInstaller.new(
          binary_path: Hive::InvokedBinary.path,
          environment: @environment,
          config: web_config
        )
        state = if installer.respond_to?(:service_lifecycle_state)
          installer.service_lifecycle_state
        else
          installer.service_state
        end
        state["service_running"] == true
      rescue Hive::Error, SystemCallError, IOError => error
        raise Hive::ConfigError,
              "cannot verify managed Hive web writer liveness: #{error.message}"
      end

      def observe_web_service(mutation: "opted_out", ok: true, message: nil)
        @web_service_platform_exception = false
        begin
          require "hive/commands/web/service_installer"
          installer = Hive::Commands::Web::ServiceInstaller.new(
            binary_path: Hive::InvokedBinary.path,
            environment: @environment,
            config: web_config
          )
          state = setup_web_service_snapshot(installer: installer)
          @web_service = state
          data = { "mutation" => mutation, "messages" => installer.messages }.merge(state)
          data["message"] = message if message
          add_phase("web_service", ok, data)
        rescue StandardError => e
          state = setup_web_service_snapshot(installer: nil)
          @web_service = state
          add_phase(
            "web_service", false,
            { "mutation" => mutation, "message" => "#{e.class}: #{e.message}", "messages" => [] }.merge(state)
          )
        end
      end

      def current_project_name
        current = File.realpath(Dir.pwd)
        entry = Hive::Config.registered_projects.find do |project|
          File.exist?(project["path"].to_s) && File.realpath(project["path"].to_s) == current
        end
        entry ? entry.fetch("name") : File.basename(current)
      rescue Hive::ConfigError, SystemCallError => e
        # A corrupt registry or a realpath/stat failure is recoverable — fall
        # back to the directory name — but surface it so `daemon enable`
        # running against a guessed name isn't silent. Programming errors are
        # NOT swallowed: they propagate.
        warn "hive setup: could not resolve registered project name " \
             "(#{e.class}: #{e.message}); using directory name #{File.basename(Dir.pwd)}"
        File.basename(Dir.pwd)
      end

      def web_url
        Hive::Web::ServiceStatus.effective_url(web_config, environment: @environment)
      end

      # The web URL is resolved inside `call` (add_web_phase) and AGAIN in
      # `emit` — after the last chance to record a phase — plus on the
      # consent-refusal path. Loading and validating the global `web` block is
      # fallible (Hive::ConfigError on a malformed global config), so letting
      # that raise propagate aborts `hive setup` with a raw backtrace BEFORE
      # `emit` and no --json envelope at all. Resolve once, remember any
      # ConfigError, and fall back to the documented defaults so the URL stays
      # resolvable everywhere; the remembered error fails the web phase (→
      # ok:false, exit 1) via add_web_phase instead of crashing.
      def web_config
        @web_config ||= begin
          Hive::Config.load_global_web
        rescue Hive::ConfigError => e
          @web_config_error = e
          Hive::Config.global_web_defaults
        end
      end

      def web_config_error
        web_config # force resolution so the error is recorded before emit
        @web_config_error
      end

      # Runtime identifies the producer reached by `hive web status`; it is
      # not part of the older strict setup/install service-state contracts.
      def setup_web_service_snapshot(installer:, wait_for_running: false)
        Hive::Web::ServiceStatus.snapshot(
          installer: installer, config: web_config, environment: @environment,
          wait_for_running: wait_for_running
        ).except("runtime")
      end

      def add_web_phase
        config_error = web_config_error

        if @no_bootstrap
          row = add_phase(
            "web", config_error.nil?,
            "url" => web_url,
            "available" => false,
            "readiness" => "not_observed",
            "mutation" => "diagnose_only"
          )
          row["message"] = config_error.message if config_error
          return
        end

        state = @web_service || {
          "url" => web_url,
          "ready" => false,
          "readiness" => "not_observed"
        }
        managed = @service
        ok = (managed ? state["ready"] == true || web_service_platform_exception? : true) &&
             config_error.nil?
        row = add_phase(
          "web", ok,
          "url" => state["url"],
          "available" => state["ready"] == true,
          "readiness" => state["readiness"]
        )
        row["message"] = config_error.message if config_error
      end

      def web_service_platform_exception?
        @web_service_platform_exception == true
      end

      def emit(diagnostics)
        # `ok` derives from successful? (the same predicate the exit code uses)
        # so the JSON envelope and the process exit status can never disagree —
        # a hard diagnostic failure must not report "ok": true while exiting 1.
        mode = if @no_bootstrap
          "diagnose_only"
        elsif @service
          "managed_service"
        else
          "service_opt_out"
        end
        payload = {
          "schema" => "hive-setup",
          "schema_version" => Hive::Schemas::SCHEMA_VERSIONS.fetch("hive-setup"),
          "ok" => successful?(diagnostics),
          "mode" => mode,
          "url" => web_url,
          "service" => @web_service,
          "warnings" => Hive::Web::Environment.warnings(environment: @environment),
          "phases" => @phases
        }
        if @json
          @output.puts JSON.generate(payload)
        else
          @phases.each do |phase|
            @output.puts "hive setup: #{phase["name"]} #{phase["ok"] ? "ok" : "needs attention"}"
            @output.puts "hive setup: #{phase["name"]} mutation=#{phase["mutation"]}" if phase["mutation"]
            @output.puts "hive setup: #{phase["name"]} #{phase["message"]}" if phase["message"]
            Array(phase["storage_warnings"]).each { |message| @output.puts "hive setup: #{message}" }
          end
          diagnostics.results.each do |row|
            next if row.ok? || row.bootstrappable || row.fix_command.to_s.empty?

            @output.puts "fix #{row.name}: #{row.fix_command}"
          end
          if @web_service
            @output.puts "hive setup: Hive web service " \
                         "manager_available=#{@web_service["service_manager_available"]} " \
                         "installed=#{@web_service["service_installed"]} " \
                         "enabled=#{@web_service["service_enabled"]} " \
                         "running=#{@web_service["service_running"]} " \
                         "ready=#{@web_service["ready"]} " \
                         "readiness=#{@web_service["readiness"]}"
          end
          if @web_service && @web_service["ready"]
            @output.puts "hive setup: Hive web ready at #{@web_service["url"]}"
          elsif @service && web_service_platform_exception?
            @output.puts "hive setup: Hive web autostart is unavailable on this host; " \
                         "foreground command: `hive web`, or enable systemd in WSL"
          elsif @service && !@no_bootstrap
            @output.puts "hive setup: Hive web is not ready at #{web_url}; inspect `hive web status`"
          else
            @output.puts "hive setup: Hive web configured at #{web_url}; foreground command: `hive web`"
          end
        end
      end
    end
  end
end

# The pre-dispatch JSON usage contract for this command boundary: Thor
# rejections ride the versioned hive-setup envelope with the native web
# bootstrap context this boundary owns (see Hive::CliUsageContracts).
require "hive/cli_usage_contracts"

Hive::CliUsageContracts.declare(
  "setup",
  { schema: "hive-setup", error_kind: "usage",
    payload: ->(error, argv: []) { Hive::Commands::Setup.usage_error_payload(error, argv: argv) } }
)
