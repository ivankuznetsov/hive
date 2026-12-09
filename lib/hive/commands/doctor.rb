require "json"
require "open3"
require "timeout"

require "hive"
require "hive/config"
require "hive/runtime_control_plane/storage_attributes"
require "hive/invoked_binary"
require "hive/agent_profiles"
require "hive/agent_skills"
require "hive/web/environment"
require "hive/stages/base"
require "hive/plan_review/planner_identity"
require "hive/verify"

module Hive
  module Commands
    # `hive doctor` is the read-only renderer for AgentSkills::Inspector.
    # Managed skill rows combine filesystem-only native inventory with the
    # exact filesystem resolver used at runtime; legacy auth/QMD/config advisories
    # remain separate. `--json` emits the typed hive-doctor.v2 envelope.
    class Doctor
      EXIT_SUCCESS = 0
      EXIT_MISSING_SKILL = 65
      EXIT_CONFIG_ERROR = 78
      MANAGED_HEALTH_PRECEDENCE =
        %w[conflicting incompatible unavailable stale missing healthy].freeze

      # Exposes the row set after `#call` has run. Lets in-process callers
      # read the probe results directly without re-running the renderer or
      # the JSON encoder. Returns `nil` before `#call` has populated it.
      attr_reader :rows

      # `mcp_discover` compares personal agent MCP configs with Hive's catalog
      # by running each agent's read-only listing; in-process tests skip it.
      def initialize(project_root:, config: nil, json: false, output: $stdout,
                     inspector: nil, environment: ENV,
                     mcp_discover: defined?(Minitest) ? nil : :default)
        @verification_root = registered_verification_root(project_root)
        @project_root = @verification_root || project_root
        @config = @verification_root ? Hive::Config.load(@verification_root) : config || Hive::Config.load(@project_root)
        @json = json
        @output = output
        @inspector = inspector
        @environment = environment
        @mcp_discover = mcp_discover
        @rows = nil
      end

      def call
        legacy_rows = check_claude_auth + check_claude_config + check_llm_wiki_qmd + check_project_config +
                      check_plan_review_independence + check_web_environment_aliases +
                      check_runtime_storage + check_runtime_control_plane + check_mcp + verification_checks
        managed_rows = managed_skill_rows
        @rows = legacy_rows + managed_rows
        if @json
          @output.puts JSON.generate(envelope(legacy_rows, managed_rows))
        else
          render_table(@rows)
        end

        @rows.any? { |row| failing_row?(row) } ? EXIT_MISSING_SKILL : EXIT_SUCCESS
      rescue Hive::ConfigError, KeyError, ArgumentError => e
        if @json
          @output.puts JSON.generate(error: e.message)
        else
          @output.puts "hive doctor: #{e.message}"
        end
        EXIT_CONFIG_ERROR
      end

      private

      def verification_checks
        rows = check_deprecated_browser_test(@config)
        rows << check_verify_contract(@verification_root, @config) if @verification_root
        rows
      end

      # Init registers the main checkout. A linked worktree can locate its
      # main checkout through Git, but only the registered checkout supplies
      # the executable and config for a general diagnostic.
      def registered_verification_root(directory)
        return unless directory
        git_env = ENV.keys.grep(/\AGIT_/).to_h { |key| [ key, nil ] }
        out, _, status = Open3.capture3(git_env, "git", "-C", directory, "rev-parse",
          "--path-format=absolute", "--show-toplevel", "--git-common-dir")
        return unless status.success?
        checkout, common_dir = out.lines.map(&:chomp)
        return unless common_dir && File.basename(common_dir) == ".git"

        root = File.dirname(File.realpath(common_dir))
        entry = Hive::Config.project_for_path(root)
        return unless entry && File.realpath(entry.fetch("path")) == root
        state = Hive::Config.project_hive_state_path(entry)
        config_path = File.join(root, ".hive-state", "config.yml")
        return unless File.directory?(state) && File.identical?(state, File.dirname(config_path)) &&
                      File.file?(config_path) && File.realpath(config_path) == config_path
        return root if File.realpath(checkout) == root

        list, _, status = Open3.capture3(git_env, "git", "-C", root, "worktree", "list", "--porcelain", "-z")
        root if status.success? && list.split("\0").include?("worktree #{File.realpath(checkout)}")
      rescue SystemCallError
        nil
      end

      def check_verify_contract(root, config)
        verify = config.fetch("verify")
        row = { stage: "verify", label: "verify/contract", agent: "hive", configured_skill: "verify.path",
                skill: verify.fetch("path"), kind: "dependency" }
        if verify.fetch("mode") == "disabled"
          return row.merge(status: "not_applicable", message: "Project verification is disabled")
        end

        doctor = Hive::Verify::Doctor.new(source_root: root, config: config)
        optional_absence = verify.fetch("mode") == "auto" && doctor.unconfigured?
        report = doctor.call
        row[:skill] = report.fetch("path")
        failures = report.fetch("checks").reject { |check| check.fetch("ok") }
        return row.merge(status: "present", message: "Project verification contract passed") if failures.empty?
        if optional_absence && failures.all? { |check| %w[adapter documents].include?(check.fetch("name")) }
          return row.merge(kind: "warning", status: "warning",
            message: "No verification adapter at #{report.fetch('path')}. Run hive verify init to set one up.")
        end

        row.merge(status: "missing", message: failures.map { |check| "#{check.fetch('name')}: #{check.fetch('message')}" }.join(". "))
      end

      def check_deprecated_browser_test(config)
        return [] unless config.dig("review", "browser_test", "enabled") == true

        [ warning_row(stage: "review", label: "review/browser_test", agent: "hive",
          configured_skill: "review.browser_test.enabled", skill: ".hive-state/config.yml",
          message: "review.browser_test is deprecated. Move browser journeys into project verification features.") ]
      end

      def check_mcp
        require "hive/mcp/doctor_check"
        discover = @mcp_discover
        if discover == :default
          require "hive/mcp/discovery"
          discover = ->(root) { Hive::Mcp::Discovery.discover(cwd: root || Dir.pwd) }
        end
        Hive::Mcp::DoctorCheck.rows(
          config: @config, environment: @environment, project_root: @project_root, discover: discover
        )
      end

      def check_runtime_storage
        evidence = Hive::RuntimeControlPlane::StorageAttributes.new.inspect_storage
        fields = { stage: "runtime", label: "runtime/sqlite-storage", agent: "hive",
                   skill: "NOCOW", configured_skill: "btrfs", message: evidence[:message] }
        row = case evidence[:outcome]
        when "warning", "indeterminate" then warning_row(**fields)
        when "healthy" then fields.merge(kind: "dependency", status: "present")
        else fields.merge(kind: "dependency", status: "not_applicable")
        end
        [ row.merge(evidence) ]
      end

      def check_runtime_control_plane
        require "hive/runtime_control_plane"
        require "hive/runtime_control_plane/installation"
        path = Hive::Paths.runtime_control_plane_path
        begin
          File.lstat(path)
        rescue Errno::ENOENT
          return []
        rescue SystemCallError
          # Installation supplies the typed diagnosis for inaccessible storage.
        end

        status = Hive::RuntimeControlPlane::Installation.status(state_home: Hive::Paths.state_home, non_creating: true)
        diagnosis = status.fetch("database")
        healthy = status.fetch("phase") == "active" && diagnosis.fetch("status") == "ok"
        [ {
          kind: "dependency", stage: "runtime", label: "runtime/sqlite",
          agent: "hive", configured_skill: "schema #{Hive::RuntimeControlPlane::SCHEMA_VERSION}",
          skill: "sqlite", status: healthy ? "present" : "missing",
          message: healthy ? "runtime control plane is healthy" :
            "runtime control plane is #{status.fetch('phase')} (#{diagnosis.fetch('status')})",
          remediation: healthy ? nil :
            "run hive runtime status; use hive setup for a new installation"
        } ]
      rescue Hive::RuntimeControlPlane::Error => error
        [ {
          kind: "dependency", stage: "runtime", label: "runtime/sqlite",
          agent: "hive", configured_skill: "schema #{Hive::RuntimeControlPlane::SCHEMA_VERSION}",
          skill: "sqlite", status: "missing", message: "#{error.code}: #{error.message}",
          remediation: error.action
        } ]
      end

      def failing_status?(status)
        status == "missing" || status == "version_too_old"
      end

      def failing_row?(row)
        return failing_status?(row[:status]) unless row[:kind] == "managed_skill"

        %w[missing stale incompatible conflicting].include?(row[:health])
      end

      def managed_skill_rows
        inspector = @inspector || Hive::AgentSkills.hive_inspector(
          config: @config,
          project_root: @project_root,
          environment: @environment,
          include_openclaw: true,
          native_commands: false
        )
        inspector.inspect.map { |inspection| managed_row(inspection) }
      end

      def managed_row(inspection)
        target = inspection.target
        label = target.surfaces.join(",")
        row = {
          kind: "managed_skill",
          stage: target.surfaces.first,
          label: label,
          agent: target.agent,
          capability: target.capability_id,
          managed: target.managed,
          configured_skill: target.configured_skill,
          skill: target.invocation,
          status: inspection.health,
          health: inspection.health,
          severity: inspection.severity,
          message: inspection.explanation,
          remediation: inspection.remediation,
          expected: inspection.expected,
          native: inspection.native,
          resolution: inspection.resolution
        }
        row[:name] = label.delete_prefix("6-review/") if label.start_with?("6-review/")
        row
      end

      def check_llm_wiki_qmd
        return [] unless @project_root && File.directory?(File.join(@project_root, ".llm-wiki"))

        qmd = find_qmd
        unless qmd
          return [ warning_row(
            stage: "wiki",
            label: "wiki/qmd",
            agent: "qmd",
            configured_skill: "@tobilu/qmd",
            skill: "qmd",
            message: "qmd is not installed or not discoverable; install Node.js/npm then run " \
                     "`npm install --global --prefix \"${XDG_DATA_HOME:-$HOME/.local/share}/hive/qmd\" @tobilu/qmd` " \
                     "(`hive update` also repairs qmd on bash-channel installs), or set HIVE_QMD_BIN to an executable qmd"
          ) ]
        end

        begin
          out, err, status = Timeout.timeout(15) do
            Open3.capture3(@environment.to_h, qmd, "--version", unsetenv_others: true)
          end
        rescue Timeout::Error, SystemCallError => e
          return [ warning_row(
            stage: "wiki",
            label: "wiki/qmd",
            agent: "qmd",
            configured_skill: "@tobilu/qmd",
            skill: "qmd",
            message: "qmd at #{qmd} timed out or could not be executed (#{e.message}); reinstall with " \
                     "`npm install --global --prefix \"${XDG_DATA_HOME:-$HOME/.local/share}/hive/qmd\" @tobilu/qmd` " \
                     "(or rebuild better-sqlite3 with `npm rebuild better-sqlite3`)"
          ) ]
        end

        if status.success?
          return [ {
            kind: "dependency",
            stage: "wiki",
            label: "wiki/qmd",
            agent: "qmd",
            configured_skill: "@tobilu/qmd",
            skill: "qmd",
            status: "present",
            message: [ qmd, out.strip ].reject(&:empty?).join(" ")
          } ]
        end

        diagnostic = first_diagnostic_line(err, out)
        detail = diagnostic.empty? ? "" : " (#{diagnostic})"
        [ warning_row(
          stage: "wiki",
          label: "wiki/qmd",
          agent: "qmd",
          configured_skill: "@tobilu/qmd",
          skill: "qmd",
          message: "qmd is installed at #{qmd} but failed to start#{detail}; " \
                   "reinstall with `npm install --global --prefix \"${XDG_DATA_HOME:-$HOME/.local/share}/hive/qmd\" " \
                   "@tobilu/qmd`, or rebuild the active npm install with `npm rebuild better-sqlite3` " \
                   "(`hive update` also repairs qmd on bash-channel installs)"
        ) ]
      end

      def find_qmd
        env_qmd = @environment["HIVE_QMD_BIN"].to_s
        return File.absolute_path(env_qmd) if !env_qmd.empty? && File.executable?(env_qmd)

        path_qmd = which("qmd")
        return path_qmd if path_qmd

        home = @environment["HOME"].to_s
        home_data = File.join(home, ".local", "share") unless home.empty?
        data_home = @environment["XDG_DATA_HOME"].to_s
        data_home = home_data if data_home.empty?
        candidates = []
        candidates << File.join(data_home, "hive", "qmd", "bin", "qmd") if data_home
        candidates << File.join(home_data, "hive", "qmd", "bin", "qmd") if home_data

        prefix_file = File.join(data_home, "hive", "install-prefix") if data_home
        if prefix_file && File.file?(prefix_file) && File.readable?(prefix_file)
          prefix = File.read(prefix_file).lines.first.to_s.strip
          candidates << File.join(prefix, "hive", "qmd", "bin", "qmd") unless prefix.empty?
        end

        candidates.uniq.find { |candidate| File.file?(candidate) && File.executable?(candidate) }
      end

      def which(name)
        Hive::InvokedBinary.which(name, env: @environment)
      end

      def first_diagnostic_line(*parts)
        parts.join("\n").lines.map(&:strip).find { |line| !line.empty? }.to_s
      end

      def check_project_config
        return [] unless config_yml_unreadable?

        [ warning_row(
          stage: "config", label: ".hive-state/config.yml", agent: "config",
          configured_skill: "config.yml", skill: ".hive-state/config.yml",
          message: "could not parse .hive-state/config.yml (#{@config_yml_error})"
        ) ]
      end

      # Adversarial plan-review coverage requires a reviewer from a different
      # model family than the planner (`RouteResolver#independence`). A route
      # sharing the plan agent's family fails every plan review with
      # `same_model_family`, which otherwise surfaces only after each plan is
      # written and reviewed. Warning only: it never changes the exit code.
      def check_plan_review_independence
        settings = @config["plan_review"]
        return [] unless settings.is_a?(Hash)

        route = settings.dig("routes", "adversarial")
        return [] unless route.is_a?(Hash)

        planner = Hive::Stages::Base.stage_profile(@config, "plan").name.to_s
        planner_family = Hive::PlanReview::PlannerIdentity.family(planner)
        reviewer_family = (route["family"] ||
                           Hive::PlanReview::PlannerIdentity.family(route["agent"].to_s)).to_s.strip.downcase
        return [] if [ planner_family, reviewer_family ].any? { |family| family.empty? || family == "unknown" }
        return [] unless planner_family == reviewer_family

        [ warning_row(
          stage: "plan_review",
          label: "plan_review/independence",
          agent: route["agent"].to_s,
          configured_skill: "plan_review.routes.adversarial",
          skill: ".hive-state/config.yml",
          message: "plan_review.routes.adversarial uses the #{reviewer_family} family, the same as the plan " \
                   "stage agent (#{planner}); adversarial coverage needs an independent model family, so every " \
                   "plan review will fail with same_model_family. Route the adversary to another provider."
        ) ]
      rescue Hive::ConfigError
        []
      end

      def check_web_environment_aliases
        Hive::Web::Environment.warnings(environment: @environment).map do |warning|
          warning_row(
            stage: "web",
            label: "web/environment",
            agent: "environment",
            configured_skill: warning.fetch("alias"),
            skill: warning.fetch("replacement"),
            message: warning.fetch("message")
          ).merge(
            alias: warning.fetch("alias"),
            replacement: warning.fetch("replacement"),
            ignored: warning.fetch("ignored")
          )
        end
      end

      def config_yml_unreadable?
        return @config_yml_unreadable unless @config_yml_unreadable.nil?

        @config_yml_unreadable =
          if @project_root
            path = File.join(@project_root, ".hive-state", "config.yml")
            if File.exist?(path)
              begin
                YAML.safe_load(File.read(path))
                false
              rescue Psych::SyntaxError, Errno::EACCES, Errno::EISDIR => e
                @config_yml_error = "#{e.class.name.split('::').last}: #{e.message}"
                true
              end
            else
              false
            end
          else
            false
          end
      end

      # Emits a `kind: "warning"` row — it does NOT contribute to the missing-skill
      # exit code, but renders in the human table with a "!" marker and in
      # the JSON envelope under `summary.warning`.
      #
      # Hive unsets `ANTHROPIC_API_KEY` and `CLAUDE_API_KEY` before launching
      # Claude, but an exported value hints the operator may be confused about
      # the billing-auth boundary — flag it so subscription vs API-key billing
      # intent is explicit.
      def check_claude_auth
        leaked = %w[ANTHROPIC_API_KEY CLAUDE_API_KEY].select { |key| !@environment[key].to_s.empty? }
        return [] if leaked.empty?

        [ warning_row(
          stage: "claude",
          label: "claude/auth",
          agent: "claude",
          configured_skill: "billing-auth",
          skill: leaked.join(","),
          message: "#{leaked.join(' and ')} is exported in this shell; Hive unsets it before launching Claude, " \
                   "so Claude bills your subscription, not the API key"
        ) ]
      end

      # `claude.mode` is retired (Claude always launches headless). Config
      # loading tolerates and ignores the key, so a leftover line is harmless
      # but misleading — nudge the operator to delete it. Warning only: it
      # never changes doctor's exit code.
      def check_claude_config
        return [] unless Hive::Config.obsolete_claude_mode_key?(@config)

        [ warning_row(
          stage: "claude",
          label: "claude/config",
          agent: "claude",
          configured_skill: "claude.mode",
          skill: ".hive-state/config.yml",
          message: "claude.mode is obsolete and ignored (Claude always runs headless); " \
                   "delete the claude.mode line from .hive-state/config.yml"
        ) ]
      end

      def warning_row(label:, agent:, configured_skill:, skill:, message:, stage: "claude")
        {
          kind: "warning",
          stage: stage,
          label: label,
          agent: agent,
          configured_skill: configured_skill,
          skill: skill,
          status: "warning",
          message: message
        }
      end

      def envelope(legacy_rows, managed_rows)
        health_counts = MANAGED_HEALTH_PRECEDENCE.to_h do |health|
          [ health, managed_rows.count { |row| row[:health] == health } ]
        end
        {
          "schema" => "hive-doctor.v2",
          "schema_version" => 2,
          "managed_skills" => managed_rows,
          "checks" => legacy_rows,
          "summary" => {
            "managed" => health_counts,
            "legacy_failures" => legacy_rows.count { |row| failing_status?(row[:status]) },
            "warnings" => legacy_rows.count { |row| row[:status] == "warning" }
          }
        }
      end

      def render_table(rows)
        widths = compute_widths(rows)
        @output.puts header(widths)
        @output.puts separator(widths)
        rows.each { |r| @output.puts row_line(r, widths) }
        @output.puts
        rows.each do |r|
          next if %w[present healthy].include?(r[:status])

          @output.puts "[#{r[:label]}/#{r[:agent]}] #{r[:message]}"
          @output.puts "  remediation: #{r[:remediation]}" if r[:remediation]
        end
      end

      def compute_widths(rows)
        {
          label: column_width(rows, :label, "stage"),
          agent: column_width(rows, :agent, "agent"),
          skill: column_width(rows, :skill, "skill"),
          status: column_width(rows, :status, "status")
        }
      end

      def column_width(rows, key, header)
        ([ header.length ] + rows.map { |r| r[key].to_s.length }).max
      end

      def header(widths)
        format("%-#{widths[:label]}s  %-#{widths[:agent]}s  %-#{widths[:skill]}s  %-#{widths[:status]}s",
               "stage", "agent", "skill", "status")
      end

      def separator(widths)
        format("%-#{widths[:label]}s  %-#{widths[:agent]}s  %-#{widths[:skill]}s  %-#{widths[:status]}s",
               "-" * widths[:label], "-" * widths[:agent], "-" * widths[:skill], "-" * widths[:status])
      end

      def row_line(row, widths)
        display_status = row[:kind] == "managed_skill" && row[:status] == "healthy" ? "present" : row[:status]
        marker = case row[:status]
        when "present" then "✓"
        when "healthy" then "✓"
        when "missing" then "✗"
        when "stale" then "✗"
        when "incompatible" then "✗"
        when "conflicting" then "✗"
        when "unavailable" then "—"
        when "version_too_old" then "✗"
        when "not_applicable" then "—"
        when "warning" then "!"
        else "?"
        end
        format("%-#{widths[:label]}s  %-#{widths[:agent]}s  %-#{widths[:skill]}s  #{marker} %-#{widths[:status]}s",
               row[:label], row[:agent], row[:skill], display_status)
      end
    end
  end
end
