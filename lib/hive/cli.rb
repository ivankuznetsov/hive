require "json"
require "digest"
require "thor"
require "hive/plan_review"
require "hive/stages"
require "hive/workflows/registry"
require "hive/task_closure_contract"
require "hive/cli_receipt_options"

module Hive
  class CLI < Thor
    def self.exit_on_failure?
      true
    end

    # Programmatic callers get the same target boundary as the executable.
    # bin/hive performs it earlier, before runtime registration and repair.
    def self.start(given_args = ARGV, config = {})
      require "hive/remote/command_policy"
      require "hive/remote/dispatcher"
      return super if Hive::Remote::CommandPolicy.current_invocation

      contexts = Hive::Remote::Dispatcher.contexts
      invocation = Hive::Remote::CommandPolicy.preflight!(given_args, contexts: contexts,
        dispatcher: Hive::Remote::Dispatcher.new(contexts: contexts))
      return invocation.result if invocation.handled?

      Hive::Remote::CommandPolicy.with_invocation(invocation) { super(invocation.argv, config) }
    end

    # Stage vocabulary embedded in `--from`/`--to`/`--stage` option help so
    # `hive help run|approve|status` still advertises the valid stages to an
    # agent reading `--help`. R1 dropped Thor's static `enum:` (it couldn't
    # hold runtime workflows and auto-generated a "Possible values:" list), so
    # this derives the same list from the default coding workflow descriptor —
    # no literal stage dirs in source, so it stays in sync with a renumber.
    STAGE_VOCABULARY = "stages: #{Hive::Stages::DIRS.join(', ')}".freeze

    # Built-in workflow names embedded in the `--workflow` help on both `init`
    # and `new`. Frozen at class load, when only built-ins are registered;
    # project workflows load later via Workflows::Project.load!, so this stays
    # built-ins-only by design. The static tail in .workflow_option_desc covers
    # project-authored workflows; making the list project-aware later means
    # editing only that one method.
    WORKFLOW_VOCABULARY = Hive::Workflows::Registry.ids.join(", ").freeze
    INIT_SCHEMA_ID = "hive-init.v#{Hive::Schemas::SCHEMA_VERSIONS.fetch("hive-init")}".freeze

    # The one place the `--workflow` help is composed, shared by `init` and
    # `new` so they stay symmetric.
    def self.workflow_option_desc
      "#{WORKFLOW_VOCABULARY}, or any project-authored workflow " \
        "(author one with `hive workflow new ID`)"
    end

    # `--json` is honoured by `version`, `init`, `status`, `run`, `approve`, `findings`,
    # `accept-finding`, `reject-finding`, `plan-review`, `pairing`, and the workflow verbs
    # (`brainstorm`, `plan`, `develop`, `pr`, `archive`). `new` accepts
    # the flag silently so an automated caller can pass it uniformly. Most
    # emitting commands produce a typed JSON document on success and a
    # structured error envelope on every failure path; init currently
    # publishes the success envelope while precondition failures keep the
    # legacy stderr + exit-code contract. `watch` deliberately rejects this
    # document mode because it is a stream; use its --json-lines option.
    class_option :json, type: :boolean, default: false,
                        desc: "emit a single JSON document on stdout (commands that support it)"
    class_option :context, type: :string, desc: "use named installation context for this invocation"
    check_unknown_options! only: :verify

    FINDING_SEVERITY_ENUM = %w[high medium low nit].freeze

    desc "context [ACTION] [NAME]", "Add, list, select, or inspect installation contexts"
    long_desc <<~DESC
      Add a verified HTTPS installation with:
        hive context add NAME --url https://hive.example --token-stdin

      Use `hive context list`, `hive context show [NAME]`, and
      `hive context use NAME` to inspect or select a target. Show/use display
      fresh scopes, project limits and expiry. The reserved local target uses
      unrestricted local operator authority. `--context NAME` overrides the
      saved selection for one invocation. Context configuration works before
      local Hive setup and never accepts a bearer as a literal argument.
    DESC
    option :url, type: :string, desc: "HTTPS installation URL (context add only)"
    option :token_stdin, type: :boolean, default: false, desc: "read the bearer from stdin (context add only)"
    def context(action = "list", name = nil)
      require "hive/commands/context"
      require "hive/remote/dispatcher"
      Hive::Commands::Context.new(action, name, url: options[:url], token_stdin: options[:token_stdin],
        json: options[:json], contexts: Hive::Remote::Dispatcher.contexts).call
    end

    desc "token [ACTION] [ID]", "Create, list, or revoke server-local API tokens"
    option :scopes, type: :string, desc: "comma-separated independent read,create,act,answer scopes"
    option :projects, type: :string, desc: "comma-separated exact registered project names"
    option :all_projects, type: :boolean, default: false, desc: "explicitly grant every registered project"
    option :name, type: :string, desc: "token display name"
    option :expires_at, type: :string, desc: "absolute expiry timestamp"
    def token(action = "list", id = nil)
      require "hive/commands/token"
      Hive::Commands::Token.new(action, id, scopes: options[:scopes], projects: options[:projects],
        all_projects: options[:all_projects], name: options[:name] || "personal",
        expires_at: options[:expires_at], json: options[:json]).call
    end

    desc "operation ID --project PROJECT", "Inspect a durable remote command and linked task progress"
    option :project, type: :string, desc: "exact authorized project name"
    def operation(id)
      require "hive/commands/operation"
      Hive::Commands::Operation.new(id, project: options[:project], json: options[:json]).call
    end

    desc "version", "Print hive version"
    def version
      if options[:json]
        puts JSON.generate({
          "schema" => "hive-version",
          "schema_version" => Hive::Schemas::SCHEMA_VERSIONS.fetch("hive-version"),
          "ok" => true,
          "runtime" => Hive::RuntimeIdentity.new.to_h
        })
      else
        puts Hive::VERSION
      end
    end
    map "--version" => :version

    desc "init [PROJECT_PATH]", "Bootstrap .hive-state (orphan hive/state branch); TTY-prompts for agents + limits"
    long_desc <<~DESC
      Initialises hive in PROJECT_PATH (defaults to the current directory):
      creates the orphan `hive/state` branch, attaches it as a worktree at
      `<project>/.hive-state/`, scaffolds stage folders, ignores
      `.hive-state/` on master, bootstraps managed llm-wiki project
      context with Codex as the headless wiki refresher, and registers
      the project globally.

      On a TTY, init asks the operator the following questions before
      writing anything to disk:

        0. Workflow (when >1 workflow is registered)             — default coding
        1. Planning agent (drives 2-brainstorm + 3-plan)         — default claude
        2. Claude permission mode (all Claude-backed stages)     — default bypassPermissions
           (one of bypassPermissions/auto/default/acceptEdits/dontAsk/plan)
        3. Development agent (drives 4-execute)                  — default codex
        4. Review agents (multi-select over 3 default reviewers) — default all
        5. Patrol PR review agents                               — default codex only
        6. Triage bias (courageous / safetyist)                  — default courageous
        7. Per-stage budget+timeout (10 stage/role pairs)        — default generous
        8. Daemon enrollment                                     — default enabled
        9. Hive babysitter enrollment                            — default enabled
       10. Daemon autostart                                      — default disabled

      Each prompt accepts a name (e.g. `codex`, `claude-ce-code-review`)
      OR a 1-based index. Blank input takes the default. Answer `n` at
      the final confirmation to abort with no disk side effects.

      The Workflow step (item 0) is shown only when the project has more
      than one workflow registered; it lists the workflow ids plus an
      `author a new workflow` entry. A bare Enter keeps the current
      default — `coding` on a fresh init, the project's existing
      `default_workflow` on a re-init — so it never silently downgrades a
      non-coding default. Choosing the author entry prompts for a new id
      and scaffolds it through the same path as `--new-workflow` (below)
      before the remaining questions resume.

      On non-TTY (CI, pipes, scripted callers) the prompts are skipped
      and a one-line summary is emitted to stdout so the caller can see
      which defaults landed:

        hive: using defaults — planning=claude,
        claude_permission_mode=bypassPermissions, dev=codex, reviewers=all3,
        patrol_reviewers=codex-native-review, triage=courageous, limits=defaults,
        daemon=enabled, babysitter=enabled, daemon_autostart=disabled

      With --json, init suppresses that prose and emits a single
      #{INIT_SCHEMA_ID} success payload containing the resolved answers plus
      project path, default branch, hive-state path, and worktree root.
      When used with --new-workflow, the payload also includes
      descriptor_path and instruction_path.

      After project creation, interactive init diagnoses the enabled managed
      agent skills and offers to invoke the same consent-safe engine as
      `hive setup-agents`. Declining prints standalone remediation. Non-TTY
      and --json init never offer or mutate agent state, and optional setup
      failure never rolls back the initialized project.

      To bootstrap a new custom workflow in one pass, use:

        hive init --new-workflow writing ~/Dev/writing

      This scaffolds `.hive-state/workflows/writing.yml` plus
      `.hive-state/workflows/writing/work.md`, binds
      `default_workflow: "writing"`, and prints the paths to edit before
      running `hive new` without --workflow. The descriptor and the
      `config.yml` binding are committed together on `hive/state` on both the
      fresh and already-initialized paths, so the bound default survives a
      hive-state reset. `--new-workflow` is mutually exclusive with
      `--workflow`, reuses `hive workflow new`'s reserved-id checks, and on an
      already-initialized project scaffolds the workflow and rebinds the
      default in one hive-state commit.

      Workflow creators can inspect the neutral fresh-project plan without
      writes, then execute that exact automation-disabled profile after an
      explicit confirmation:

        hive init --new-workflow editorial --minimal --preview --json
        hive init --new-workflow editorial --minimal --json

      Minimal init is fresh-target only, rejects --force, and disables patrol,
      architecture patrol, ad-hoc auto-fix, daemon dispatch/autostart,
      babysitting, optional reviewers, and service/timer installation. It
      retains the core hive/state worktree, global project registration, and
      required llm-wiki/context hooks.

      Headless callers can explicitly select architecture discovery before
      any state is written with --refactor-patrol or --no-refactor-patrol;
      omitting both keeps the fresh-project default enabled. Set other
      non-default values after init in `.hive-state/config.yml` (see
      `wiki/modules/config.md` for the schema). Existing projects reject both
      selectors rather than silently ignoring them during a workflow rebind.
      Legacy Compound Engineering skill values such as
      `/compound-engineering:ce-brainstorm` are normalized to the current
      `/ce-brainstorm` form before prompts are rendered. Piped STDIN is
      intentionally NOT consumed.

      Exit codes:
        0  — initialised successfully
        1  — generic / unexpected error
        2  — already initialised (`hive/state` branch already exists)
        64 — user aborted at the confirmation prompt

      See `wiki/commands/init.md` for the full prompt flow and ADR-023.
    DESC
    option :force, type: :boolean, default: false, desc: "skip clean-tree check"
    option :workflow, type: :string, desc: workflow_option_desc
    option :new_workflow, type: :string,
                          desc: "scaffold custom workflow ID, bind it as this project's default, and print paths to edit"
    option :minimal, type: :boolean, default: false,
                     desc: "with --new-workflow on a fresh project: use the neutral automation-disabled profile"
    option :preview, type: :boolean, default: false,
                     desc: "with --minimal: report the resolved initialization plan without writing"
    option :refactor_patrol, type: :boolean, default: nil,
                             desc: "enable or disable post-merge architecture discovery before init writes state"
    def init(project_path = Dir.pwd)
      require "hive/commands/init"
      Hive::Commands::Init.new(
        project_path,
        force: options[:force],
        json: options[:json],
        workflow: options[:workflow],
        new_workflow: options[:new_workflow],
        refactor_patrol: options[:refactor_patrol],
        minimal: options[:minimal],
        preview: options[:preview]
      ).call
    end

    desc "forget NAME", "Remove a project from the global registry (inverse of `hive init`)"
    long_desc <<~DESC
      Drops the entry whose `name` matches NAME from the global registry
      (`~/.config/hive/config.yml` by default, or `HIVE_HOME/config.yml`
      when overridden).
      The project's .hive-state directory on disk (if any) is left alone.

      An unknown name is a USAGE error (64), mirroring `hive metrics
      --project NAME`. Pass --if-exists when a retry-safe cleanup script
      should exit 0 if the entry is already absent. To bulk-remove every
      entry whose path no longer exists, use `hive prune` instead.

      Exit codes: 0 success; 64 unknown project / missing NAME positional;
      70 internal error; 78 bad config (malformed config.yml or typoed
      $HIVE_HOME).

      Examples:

        hive forget demo                  # remove the entry named 'demo'
        hive forget demo --json           # same, machine-readable envelope
        hive forget demo --if-exists      # exit 0 even when demo is already absent
        hive forget nonexistent --json    # error envelope w/ error_kind: unknown_project
    DESC
    option :if_exists, type: :boolean, default: false, desc: "exit 0 if NAME is already absent"
    def forget(name = nil)
      require "hive/commands/forget"
      Hive::Commands::Forget.new(name, json: options[:json], if_exists: options[:if_exists]).call
    end

    desc "prune", "Drop stale, retargeted, or malformed registry entries"
    long_desc <<~DESC
      Walks the global config.yml and removes every `registered_projects`
      entry whose `path` is not a directory on disk, whose stored
      `real_path` no longer matches the current target, OR whose row shape
      is invalid (non-Hash, missing `path`, etc. — hand-edit accidents).
      Useful after running `hive init` against `mktemp -d` directories
      that have since been cleaned up — the entries linger forever
      otherwise and the TUI's project list keeps showing them as
      `(missing)`.

      With `--dry-run` the registry is not rewritten; the would-be-removed
      list is printed (or returned via --json) for review.

      Exit codes: 0 success; 70 internal error; 78 bad config.

      Examples:

        hive prune                        # write; print one-line summary
        hive prune --dry-run              # preview; do not write
        hive prune --json                 # write; emit hive-prune.v1 envelope
        hive prune --dry-run --json       # preview as JSON for agent review
    DESC
    option :dry_run, type: :boolean, default: false, desc: "preview without writing"
    def prune
      require "hive/commands/prune"
      Hive::Commands::Prune.new(dry_run: options[:dry_run], json: options[:json]).call
    end

    desc "receipt SUBCOMMAND [IDENTIFIER]", "Preview or perform durable command-receipt maintenance"
    long_desc <<~DESC
      Inspects or maintains durable idempotency receipts. Public prune previews
      are read-only; destructive actions require --confirm plus the operation's
      generation, evidence, force, or reason guard.

      Subcommands: prune, retire, release-pin, abandon-batch, and enroll.
      Orphaned-owner recovery is selected with `receipt retire --orphaned-owner`.
      Receipt failures use exit 20 for conflicts, 21 for work
      still in progress, 22 for unresolved outcomes, 75 for transient prune
      contention or storage pressure, and 78 for configuration failures.

      Examples:

        hive receipt prune --project demo --json
        hive receipt prune --namespace-id UUID --confirm --reason "capacity cleanup"
        hive receipt retire RECEIPT --expected-generation 3 --settle-without-result --confirm --reason "operator reconciliation"
        hive receipt release-pin PIN --expected-generation 1 --force --confirm --reason "caller intent closed"
        hive receipt enroll --project demo --new-identity --previous-identity UUID --expected-generation 4 --confirm
    DESC
    Hive::CLIReceiptOptions.apply(self)
    def receipt(subcommand, identifier = nil)
      require "hive/commands/receipt"
      Hive::Commands::Receipt.new(
        subcommand, identifier, project: options[:project], namespace_id: options[:namespace_id],
        expected_generation: options[:expected_generation], confirm: options[:confirm],
        limit: options[:limit], cursor: options[:cursor], idempotency_key: options[:idempotency_key],
        settle_without_result: options[:settle_without_result], orphaned_owner: options[:orphaned_owner],
        evidence: options[:evidence], force: options[:force], reason: options[:reason],
        new_identity: options[:new_identity], previous_identity: options[:previous_identity],
        json: options[:json]
      ).call
    end

    desc "verify SUBCOMMAND [PROJECT_PATH]", "Set up or check a project's verification adapter"
    long_desc <<~DESC
      `hive verify doctor [PROJECT_PATH]` checks adapter permissions, the info
      response, feature documentation and the configured evidence producer.
      Use --json for the hive-verify-doctor report. A failed check exits 65.

      `hive verify init [PROJECT_PATH]` uses the selected authoring agent to
      prepare and prove the adapter before publishing the verification files.
      Both commands default to the current directory.
    DESC
    option :agent, type: :string, desc: "authoring agent for verify init"
    option :force, type: :boolean, default: false, desc: "allow verify init with unrelated local edits"
    option :commit, type: :boolean, default: false, desc: "commit the proved verification files"
    def verify(subcommand, project_path = nil)
      require "hive/commands/verify"
      exit Hive::Commands::Verify.new(subcommand, project_path, agent: options[:agent], force: options[:force],
        commit: options[:commit], json: options[:json]).call
    end

    desc "doctor", "Inspect managed agent skill health and project verification"
    long_desc <<~DESC
      Resolves the effective enabled stages, named reviewers, browser hooks,
      and their configured agent profiles (claude / codex / pi / grok)
      against Hive's packaged agent-skills manifest. For each managed
      capability it combines bounded native CLI inventory with the exact
      filesystem path that would win at runtime. Custom skills and capabilities
      unsupported by the manifest remain visible but unmanaged.

      The manifest currently maps Compound Engineering (`/ce-*`), llm-wiki
      planning (`/plan`, `/llm-wiki:wiki-plan`, or `/skill:wiki-plan`), and
      Claude's PR Review Toolkit. `hive doctor` catches missing, stale,
      incompatible, or shadowed installs before a stage spawns.

      Per-agent search rules:
      - claude: `~/.claude/{commands/<name>.md, skills/<name>/SKILL.md}`
        for plain `/<name>`; `~/.claude/plugins/marketplaces/<plug>*/skills/...`
        for `/<plug>:<name>`. Project-level paths checked too.
      - codex: `~/.codex/skills/<name>/SKILL.md` (and `.system/`) for
        plain; `~/.codex/plugins/cache/*/<plug>/*/skills/...` for
        plug-namespaced.
      - pi: `/skill:<name>` only. Probes (in order) `~/.pi/agent/skills`
        (recursive, plus root `<name>.md`), `~/.agents/skills` (recursive,
        cross-agent), `<project>/.pi/skills` (recursive), every ancestor
        `<dir>/.agents/skills` up to the nearest `.git`, paths listed in
        `~/.pi/agent/settings.json` and `<project>/.pi/settings.json`
        (`skills`/`packages` keys, jailed under settings dir / home /
        project), `npm root -g`, `~/.pi/npm/node_modules/*/skills`,
        `~/.pi/agent/git` repos (host/user/repo bounded prefix), and any package-root
        whose `package.json#pi.skills` lists a path (jailed under
        package_root). Each row's `message` field is the authoritative
        install hint.

      Managed rows report healthy, missing, stale, incompatible, conflicting,
      or unavailable with native inventory and resolver-path evidence. An
      unavailable CLI is a visible non-blocking warning; other unresolved
      managed rows include an exact `hive setup-agents --agent ... --skill ...`
      remediation. Doctor never installs or writes agent state.

      In a registered project, doctor also checks the canonical checkout's
      verification adapter. An absent adapter warns in auto mode and fails
      in required mode. Disabled mode skips the adapter.

      --json emits the versioned hive-doctor.v2 envelope. The v1 schema file
      remains packaged for consumers pinned to the former resolution-only
      contract.

      Exit codes: 0 all available managed skills healthy (unavailable-only is
      non-blocking); 65 actionable skill/dependency failure; 78 config error.

      Examples:

        hive doctor                       # tabular output
        hive doctor --json                # machine-readable envelope
    DESC
    def doctor
      require "hive/commands/doctor"
      exit Hive::Commands::Doctor.new(
        project_root: Dir.pwd,
        json: options[:json]
      ).call
    end

    desc "setup-agents", "Provision managed skills for configured Claude, Codex, Pi, Grok, OpenCode, Muse, and Agy agents"
    long_desc <<~DESC
      Inspects every enabled, manifest-managed coding workflow capability,
      prints one aggregate plan of native commands and Hive-owned files, and
      performs the plan only after explicit consent. The plan is revalidated
      immediately before execution and each independent agent/package
      continues if another operation fails.

      Without --yes, stdin must be a TTY and the operator must confirm. JSON
      mode never prompts, so --json requires --yes before native inspection or
      provisioning. Non-TTY mode has the same boundary. Without consent Hive
      returns a typed refusal before launching agent CLIs. Repeat
      --agent/--skill values (or pass several values after one flag) to scope
      setup to effective managed targets.

      Exit codes: 0 healthy/no-op; 1 attempted or residual failure;
      64 consent required/refused; 78 invalid manifest/config/filter.
    DESC
    option :yes, type: :boolean, default: false, desc: "accept the revalidated aggregate plan"
    option :agent, type: :array, desc: "scope to configured agent name(s)"
    option :skill, type: :array, desc: "scope to managed capability id(s)"
    def setup_agents
      require "hive/config"
      require "hive/commands/setup_agents"
      cfg = Hive::Config.load(Dir.pwd)
      exit Hive::Commands::SetupAgents.new(
        config: cfg,
        project_root: Dir.pwd,
        yes: options[:yes],
        json: options[:json],
        agents: options[:agent],
        skills: options[:skill]
      ).call
    end

    desc "setup", "Provision Hive web, daemon service, and project enrollment"
    option :yes, type: :boolean, default: false, desc: "confirm the complete setup and fresh runtime bootstrap plan"
    option :service, type: :boolean, default: true,
                     desc: "install and start the managed Hive web service (use --no-service to opt out)"
    option :no_bootstrap, type: :boolean, default: false, desc: "diagnose only; do not install qmd or web bundle"
    option :no_init, type: :boolean, default: false, desc: "do not initialize or enroll the current project"
    option :install_command_receipts, type: :boolean, default: false,
              desc: "explicitly install the shared command-receipt schema; requires a published rollback package (dogfood: a retained previous receipt-aware deployment)"
    def setup
      require "hive/commands/setup"
      exit Hive::Commands::Setup.new(
        json: options[:json],
        service: options[:service],
        no_bootstrap: options[:no_bootstrap],
        no_init: options[:no_init],
        install_command_receipts: options[:install_command_receipts],
        yes: options[:yes]
      ).call
    end

    desc "update", "Update hive via the install channel that installed it"
    long_desc <<~DESC
      Reads the install-channel marker written by the installer and delegates
      to the native updater:

        brew  → brew upgrade ivankuznetsov/hive/hive
        aur   → yay -Syu hive-bin (or paru when yay is unavailable)
        bash  → download the pinned install.sh to a tempfile, then run it
        dev   → prints git pull && bundle install && hive runtime status guidance

      Hive never guesses across channels. After the package manager finishes,
      the installed binary validates the current runtime with `hive runtime status`.
      Historical formats require the standalone agent migration guide.
    DESC
    option :dry_run, type: :boolean, default: false, desc: "print the selected updater command without executing it"
    def update
      require "hive/commands/update"
      Hive::Commands::Update.new(dry_run: options[:dry_run]).call
    end

    desc "connect SERVICE", "Connect an external service (screenote)"
    long_desc <<~DESC
      Runs the OAuth 2.1 setup flow for SERVICE (currently only `screenote`).
      Discovers Screenote OAuth/MCP metadata, opens an authorize URL in the
      browser via a loopback redirect + PKCE, lists Screenote projects over
      MCP, prompts for a default project, and stores the credential at
      `~/.config/hive/screenote.json` (mode 0600). The loopback waits up to
      300s for the browser callback before timing out, so an automated driver
      should set an outer deadline above that.

      --base-url overrides the resolved Screenote base URL (config /
      HIVE_SCREENOTE_BASE_URL / default https://screenote.ai).

      --json streams structured lines: an `authorize` line carrying the
      `authorize_url` (the fallback when the browser cannot auto-open),
      followed by a success document with `issuer`, `client_id`,
      `project_id`, `base_url`, and `credential_path`. A lone project is
      auto-selected; when several projects exist and no default can be chosen
      non-interactively, connect instead emits a `{ "ok": false, "stage":
      "needs_project_selection", "projects": [...] }` line and exits non-zero
      — re-run connect interactively (without --json) to pick the default.
    DESC
    option :base_url, type: :string, desc: "Screenote base URL (defaults to config or https://screenote.ai)"
    def connect(service)
      require "hive/commands/connect"
      Hive::Commands::Connect.new(service, base_url: options[:base_url], json: options[:json]).call
    end

    desc "disconnect SERVICE", "Disconnect an external service (screenote)"
    long_desc <<~DESC
      Revokes the stored token for SERVICE (currently only `screenote`) when
      possible and clears the local credential at
      `~/.config/hive/screenote.json`. Missing credentials are an idempotent
      no-op; a revoke failure (or unreachable endpoint) is warned about but
      still clears the local file.

      --json emits `{ "disconnected": ..., "revoked": ..., "reason": ... }`.
      Revocation is idempotent (RFC 7009), so when `revoked` is false the
      `reason` is `no_token`, `unreadable_credential`, or the raw revoke
      error message.
    DESC
    def disconnect(service)
      require "hive/commands/disconnect"
      Hive::Commands::Disconnect.new(service, json: options[:json]).call
    end

    desc "mcp SUBCOMMAND [SERVER]", "Import personal MCP servers into Hive's catalog, or sign an agent in to one"
    long_desc <<~DESC
      Hive-launched agents use only the MCP servers Hive grants them. `hive mcp
      import` reads the servers configured in Codex, Claude, OpenCode, Pi and
      Grok (names, transports, URLs and argv; credential values are never
      copied) and writes the chosen ones to the global catalog
      (`mcp.servers` in ~/.config/hive/config.yml). Grant them per project or
      stage with `mcp: { use: [name] }`.

        hive mcp import                    # interactive table and selection
        hive mcp import --dry-run --json   # plan only, machine-readable
        hive mcp import --all --yes        # every new server
        hive mcp import --only linear,docs --yes
        hive mcp import --all --update --yes   # also replace drifted entries
        hive mcp login linear --agent codex    # sign Codex in for Hive launches

      Without a terminal a write needs --all or --only plus --yes. Literal
      credentials become environment-variable names the command lists for
      export. `login` is interactive and supports codex and claude.

      Exit codes: 0 success; 1 sign-in failed; 64 usage or consent required;
      78 malformed global config.
    DESC
    option :all, type: :boolean, default: false, desc: "import every new server"
    option :only, type: :string, desc: "comma-separated server names or row ids to import"
    option :dry_run, type: :boolean, default: false, desc: "preview without writing"
    option :yes, type: :boolean, default: false, desc: "write without asking"
    option :update, type: :boolean, default: false, desc: "replace catalog entries whose source changed"
    option :agent, type: :string, desc: "agent to sign in (login): codex or claude"
    def mcp(subcommand = nil, server = nil)
      require "hive/commands/mcp"
      exit Hive::Commands::Mcp.new(
        subcommand, server,
        json: options[:json], all: options[:all], only: options[:only], dry_run: options[:dry_run],
        yes: options[:yes], update: options[:update], agent: options[:agent]
      ).call
    end

    desc "uninstall", "Remove hive user registrations and runtime files without destroying work"
    long_desc <<~DESC
      Stops and deregisters the per-user daemon service, removes hive config
      and cache directories, and removes versioned bash-install payloads.
      It preserves accumulated work under XDG state and project .hive-state
      directories by default.

      --purge is non-interactive for CI but still preserves accumulated work.
      --force-purge-state is the explicit destructive escape hatch.
    DESC
    option :purge, type: :boolean, default: false, desc: "non-interactive cleanup; still preserves state"
    option :force_purge_state, type: :boolean, default: false,
                               desc: "also remove XDG state and registered project .hive-state directories"
    def uninstall
      require "hive/commands/uninstall"
      Hive::Commands::Uninstall.new(
        purge: options[:purge],
        force_purge_state: options[:force_purge_state]
      ).call
    end

    desc "runtime ACTION", "Inspect the runtime database and registry read-only (status, projects, payloads), or create it (init)"
    long_desc <<~DESC
      Read-only actions (nothing is created, migrated, or repaired):
        status      Validate the current runtime database (exit 1 when absent).
        projects    List registered projects with their path, real_path and
                    hive_state_path from the global registry.
        payloads    List runtime payload references (kind, state, task/attempt
                    id, relative_path and the absolute path resolved under the
                    payload root). Missing storage reports phase "absent".

      Bootstrap:
        init        Create the runtime database when it is missing (an
                    existing one is validated, never repaired) and record every
                    registered project in it, then report status. This is the
                    runtime step of `hive setup` alone: no services, agent
                    skills, bundles or project enrollment, for containers and
                    hosts without a user service manager. Idempotent.

      --json emits the hive-runtime-maintenance envelope.
    DESC
    def runtime(action = "status")
      require "hive/commands/runtime"
      exit Hive::Commands::Runtime.new(action, json: options[:json]).call
    end

    desc "wiki SUBCOMMAND", "Manage generated wiki artifacts (compile-log)"
    long_desc <<~DESC
      Subcommands:
        compile-log [PROJECT_PATH]    Rebuild wiki/log.md from wiki/log.d/*.md
                                      fragments plus the legacy log body.

      PRs should add a uniquely named fragment under wiki/log.d/ instead of
      editing wiki/log.md directly; run this command after merge/rebase when a
      concrete checkout needs the compiled changelog.
    DESC
    option :check, type: :boolean, default: false,
                   desc: "exit non-zero when wiki/log.md is not the generated output"
    def wiki(subcommand, project_path = Dir.pwd)
      require "hive/commands/wiki"
      Hive::Commands::Wiki.new(
        subcommand,
        project_path,
        check: options[:check]
      ).call
    end

    desc "proposal SUBCOMMAND [TARGET]", "Track and inspect skill/workflow proposals"
    long_desc <<~DESC
      Source commands use or create a durable proposal-bound task attempt:
        submit TASK --input FILE --kind KIND --subject REF --revision REV
        evaluate TASK --input FILE --proposal-id ID --evaluator ID

      Live discovery reads canonical hive/state projections:
        list [PROJECT_PATH]
        show PROPOSAL_ID
        filter [PROJECT_PATH] [--kind KIND] [--status STATUS]

      Lifecycle actions are tracking-only and require a fresh observed head:
        decide PROPOSAL_ID --input FILE --authority ID --policy-fingerprint SHA \
          --expected-head-version N --expected-head-digest SHA
        supersede PROPOSAL_ID ...
        rollback PROPOSAL_ID ...

      Generated-view maintenance runs through the managed llm-wiki boundary:
        refresh [PROJECT_PATH]
        refresh [PROJECT_PATH] --check

      --compile-only, --source-ref, and --output-root form the internal pinned
      compiler boundary used by the managed refresh worktree.
    DESC
    option :input, type: :string, desc: "JSON artifact for source or lifecycle mutation commands"
    option :project, type: :string, desc: "scope task lookup to one registered project"
    option :kind, type: :string, desc: "filter by skill or workflow"
    option :subject, type: :string, desc: "filter by exact subject reference"
    option :revision, type: :string, desc: "filter by revision"
    option :status, type: :string, desc: "filter by effective lifecycle status"
    option :relation, type: :string, desc: "filter by related proposal ID"
    option :evaluator, type: :string, desc: "filter by evaluator identity"
    option :proposal_id, type: :string,
                         desc: "target proposal ID for an evaluation source command"
    option :method, type: :string, desc: "filter by evaluation method"
    option :include_drafts, type: :boolean, default: false,
                            desc: "include valid drafts in discovery output"
    option :include_quarantine, type: :boolean, default: false,
                                desc: "include safe quarantine diagnostics"
    option :expected_head_version, type: :string,
                                   desc: "observed lifecycle head version"
    option :expected_head_digest, type: :string,
                                  desc: "observed lifecycle head digest"
    option :considered_evaluations, type: :array, default: [],
                                     desc: "observed EVENT_ID:RESULT_DIGEST pairs considered by a decision"
    option :authority, type: :string, desc: "configured lifecycle authority identity"
    option :policy_fingerprint, type: :string,
                                desc: "observed lifecycle authority policy fingerprint"
    option :check, type: :boolean, default: false,
                   desc: "verify generated proposal views without publishing"
    option :compile_only, type: :boolean, default: false, hide: true
    option :source_ref, type: :string, hide: true
    option :output_root, type: :string, hide: true
    def proposal(subcommand = nil, target = nil)
      require "hive/commands/proposal"
      filters = %i[kind subject revision status relation evaluator method].to_h do |key|
        [ key.to_s, options[key] ]
      end.compact
      Hive::Commands::Proposal.new(
        subcommand, target, input: options[:input], project: options[:project],
        json: options[:json], check: options[:check], compile_only: options[:compile_only],
        source_ref: options[:source_ref], output_root: options[:output_root],
        project_root: Dir.pwd, filters:, include_drafts: options[:include_drafts],
        include_quarantine: options[:include_quarantine],
        expected_head_version: options[:expected_head_version],
        expected_head_digest: options[:expected_head_digest],
        considered_evaluations: options[:considered_evaluations],
        authority_identity: options[:authority], policy_fingerprint: options[:policy_fingerprint],
        proposal_id: options[:proposal_id]
      ).call
    end

    desc "workflow SUBCOMMAND [ID]", "Manage project workflows and reviewed Honeycomb packages"
    long_desc <<~DESC
      Subcommands:
        new ID    Scaffold a per-project workflow descriptor under
                  <hive_state_path>/workflows/ID.yml plus its stage
                  instruction(s) under <hive_state_path>/workflows/ID/.
        validate ID  Read and validate the normalized workflow graph without writes.
        commit ID    Commit a validated owner-authored graph under Hive's state lock.
        install honeycomb/NAME[@VERSION]  Verify and install a reviewed package.
        install ID --from REPOSITORY      Import an owner-selected authored workflow from Git.
        list                              Inspect built-in, authored, and managed workflows.
        update NAME                       Diff and advance a managed package.
        remove NAME                       Disable a managed package for new tasks.
        publish ID                        Package an authored workflow and open a registry PR.

      By default `new` scaffolds the blank `inbox -> work -> done` stub. Pass
      `--template NAME` to seed from a richer sample workflow instead (e.g.
      research). Either way: edit the scaffolded stage instruction(s),
      then run `hive new PROJECT --workflow ID "<your idea>"`.
    DESC
    option :template, type: :string,
                      desc: "for `new`: seed from a named sample workflow (e.g. research) instead of the blank stub"
    option :yes, type: :boolean, default: false,
                 desc: "confirm update/remove in JSON or non-interactive mode"
    option :dry_run, type: :boolean, default: false,
                     desc: "for workflow mutations: validate and report without changing project or remote state"
    option :allow_escalation, type: :boolean, default: false,
                              desc: "for `update`: separately allow unbounded or increased capabilities"
    option :mapping, type: :array, default: [],
                     desc: "for `install`/`update`: SLOT=AGENT[,model=MODEL][,effort=EFFORT] overrides"
    option :input_binding, type: :array, default: [],
                           desc: "for `install`/`update`: optional input NAME=ENV_NAME bindings"
    option :version, type: :string,
                     desc: "for `publish`: semantic package version"
    option :expected_release_digest, type: :string,
                                         desc: "for `publish`: require the exact confirmed dry-run release digest"
    option :from, type: :string, desc: "for `install ID`: import an authored workflow from a private or public Git repository"
    option :ref, type: :string, desc: "for `install --from`: Git ref to resolve and record (default HEAD)"
    def workflow(subcommand = nil, id = nil)
      require "hive/commands/workflow"
      Hive::Commands::Workflow.new(
        subcommand,
        id,
        project_root: Dir.pwd,
        json: options[:json],
        template: options[:template],
        yes: options[:yes],
        dry_run: options[:dry_run],
        allow_escalation: options[:allow_escalation],
        mapping_overrides: options[:mapping],
        input_bindings: options[:input_binding],
        version: options[:version],
        expected_release_digest: options[:expected_release_digest],
        from: options[:from], ref: options[:ref]
      ).call
    end

    desc "module SUBCOMMAND [SOURCE_OR_NAME]", "Manage reviewed project-local modules"
    long_desc <<~DESC
      Subcommands:
        install honeycomb/NAME[@VERSION]  Preview or activate a reviewed module.
        update NAME                       Preview or activate its reviewed update.
        enable NAME                       Resume future trigger admission.
        disable NAME                      Fence new trigger admission.
        uninstall NAME                    Stop dispatch while retaining history.
        list                              List installed modules for this project.
        inspect NAME                      Inspect installed or retained history.
        status [NAME]                     Show the shared redacted status model.
        doctor NAME                       Diagnose without repairing state.
        dry-run NAME                      Evaluate a supplied event without writes.
      Lifecycle mutations are preview-bound. Run with --dry-run first, review
      every hook, setting, binding, and grant, then repeat with --yes and the
      exact --receipt value. Non-interactive callers must explicitly provide
      every install setting and hook choice. Grants are repeated CATEGORY=VALUE
      values; repository_write is the only boolean grant.
    DESC
    option :yes, type: :boolean, default: false,
                 desc: "apply a reviewed module preview"
    option :dry_run, type: :boolean, default: false,
                     desc: "build a read-only preview receipt"
    option :receipt, type: :string,
                     desc: "exact receipt emitted by the matching --dry-run"
    option :setting, type: :array, default: [],
                     desc: "module setting choice NAME=VALUE (repeatable)"
    option :hook, type: :array, default: [],
                  desc: "module hook choice ID=enabled|disabled (repeatable)"
    option :grant, type: :array, default: [],
                   desc: "module permission grant CATEGORY=VALUE (repeatable)"
    option :mapping, type: :array, default: [],
                     desc: "legacy Honeycomb actor mapping SLOT=AGENT[,model=...][,effort=...]"
    option :input_binding, type: :array, default: [],
                           desc: "legacy Honeycomb optional input binding NAME=ENV_VAR"
    option :allow_escalation, type: :boolean, default: false,
                              desc: "separately approve a legacy Honeycomb security escalation"
    option :event, type: :string,
                   desc: "for `dry-run`: schedule or a supported named event"
    option :schedule, type: :string,
                      desc: "for schedule dry-run: exact five-field cron binding"
    option :occurred_at, type: :string,
                         desc: "for `dry-run`: ISO 8601 occurrence time"
    define_method(:module) do |subcommand = nil, subject = nil|
      require "hive/commands/module"
      Hive::Commands::Module.new(
        subcommand, subject, project_root: Dir.pwd, json: options[:json],
        yes: options[:yes], dry_run: options[:dry_run], receipt: options[:receipt],
        settings: options[:setting], hooks: options[:hook], grants: options[:grant],
        mappings: options[:mapping], input_bindings: options[:input_binding],
        allow_escalation: options[:allow_escalation],
        event_name: options[:event], schedule: options[:schedule], occurred_at: options[:occurred_at]
      ).call
    end

    desc "bench SUBCOMMAND [SLUG]", "Contribute to hive-bench: `bench submit SLUG` extracts a 9-done task and opens a PR"
    long_desc <<~DESC
      Subcommands:

        submit SLUG    Extract the completed (9-done) task SLUG into a hive-bench
                       corpus entry and open a submission PR. Locates the
                       hive-bench checkout via HIVE_BENCH_PATH (default
                       ~/Dev/hive-bench). Runs a local secret/PII preflight and
                       aborts before opening a PR if anything is found.
    DESC
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    def bench(subcommand, slug = nil)
      require "hive/commands/bench_submit"
      case subcommand
      when "submit"
        Hive::Commands::BenchSubmit.new(slug, project: options[:project], json: options[:json]).call
      else
        warn "hive bench: unknown subcommand '#{subcommand}' (expected: submit)"
        exit Hive::ExitCodes::USAGE
      end
    end

    desc "new PROJECT TEXT", "Create a new task in PROJECT"
    long_desc <<~DESC
      Create a new task in PROJECT from the free-text TEXT. By default, the task
      uses the project's default workflow; pass --workflow to pin a registered
      workflow for this task. (Options may also follow the text.)

      --json prints exactly one hive-new.v1 document on stdout, on success and
      on error, with or without --idempotency-key. Notices and diagnostics go
      to stderr.

      --idempotency-key makes retries state-wide and machine-safe. Hive stores
      the opaque key with a fingerprint of the input and resolved workflow,
      returns the original task after it moves stages, and rejects reuse for
      different input. Use it whenever a caller may retry the same request.

      One --depends-on stacks this task on a prerequisite: the daemon holds
      auto-advance until it reaches the project's configured dependency gate.
      Repeat --depends-on to require every prerequisite. A repeated declaration
      is scheduling-only, branches from the project default branch instead of
      stacking, and requires every prerequisite to reach 9-done. Adding a
      second occurrence changes the first edge to that list policy too. Use a
      task id or slug, or project:slug for an explicit cross-project dependency.

      --base selects the GitHub base branch for a workflow whose terminal agent
      declares workspace: worktree and handoff: draft_pr. When omitted, Hive
      records the project's exact default-branch name. Base selection is task
      metadata; Hive never infers it from the free-text request.

      Examples:

        hive new myproj --workflow content "write the launch post"

        hive new myproj --depends-on 42 "add export button"

        hive new myproj --depends-on add-export-endpoint-260618-ab12 "wire up export API"

        hive new myproj --depends-on api:add-export-endpoint-260618-ab12 "wire up export UI"

        hive new myproj --depends-on api-task --depends-on ui-task "release export"

        hive new myproj --workflow content --idempotency-key creator:launch:v1 --json "write the launch post"
    DESC
    option :depends_on, type: :string, repeatable: true,
                        desc: "repeat for scheduling-only prerequisites at 9-done; one occurrence " \
                              "retains scalar stacking and the configured gate"
    option :base, type: :string,
                  desc: "base branch for a worktree/draft-PR workflow"
    option :workflow, type: :string, desc: workflow_option_desc
    option :idempotency_key, type: :string,
                             desc: "return the original task on a retry with identical input; reject conflicting reuse"
    def new_task(project, *text_parts)
      require "hive/commands/new"
      # An empty TEXT is rejected inside New#call so `--json` reports it as a
      # hive-new.v1 error document like every other failure.
      text = text_parts.join(" ")
      occurrences = Array(options[:depends_on])
      declaration = occurrences.length == 1 ? occurrences.first : occurrences
      declaration = nil if occurrences.empty?
      result = Hive::Commands::New.new(
        project,
        text,
        base: options[:base],
        depends_on: declaration,
        workflow: options[:workflow],
        idempotency_key: options[:idempotency_key],
        json: options[:json]
      ).call
      if occurrences.length >= 2
        warn "hive: note: multiple --depends-on values are scheduling-only, require 9-done, " \
             "and this task branches from the project default without stacking on a prerequisite"
      end
      result
    end
    map "new" => :new_task

    desc "generate-name TARGET", "Generate a human-readable display name for TARGET"
    option :project, type: :string, desc: "scope lookup to one registered project"
    option :stage, type: :string,
                   desc: "scope lookup to one stage, full or short form (#{STAGE_VOCABULARY})"
    def generate_name(target)
      require "hive/commands/generate_name"
      Hive::Commands::GenerateName.new(
        target,
        project: options[:project],
        stage: options[:stage]
      ).call
    end
    map "generate-name" => :generate_name

    desc "stack TARGET (--on PREREQUISITE... | --clear)",
         "Set or clear TARGET's prerequisite task at any unfinished stage"
    long_desc <<~DESC
      Change an existing task's dependency without recreating it. --on takes
      the same references as `hive new --depends-on`: a task id or slug, or
      project:slug for an explicit cross-project dependency. One --on stacks
      TARGET on that prerequisite; repeat --on to require every prerequisite
      (scheduling-only, each must reach 9-done). --clear removes the
      dependency.

      The new declaration gates scheduling immediately: status, the daemon,
      `hive run`, and forward `hive approve` hold TARGET until it is satisfied.
      A same-project single prerequisite also becomes the branch base the next
      time execute creates a worktree or open-pr opens a PR. An existing
      worktree branch is never rebased.

      Hive refuses a reference that would close a cycle, a finished task, a
      draft-PR workflow, and a value that disagrees with TARGET's own plan.md
      frontmatter. A missing or blocked prerequisite is written anyway and
      reported, because admission holds TARGET until it resolves. While a
      stage agent is running for TARGET the change waits for its task lease
      (exit 75).

      Examples:

        hive stack 1702 --on 1695

        hive stack wire-up-export-260618-ab12 --on api:add-export-endpoint-260618-ab12

        hive stack release-export --on api-task --on ui-task

        hive stack 1702 --clear --json
    DESC
    option :on, type: :string, repeatable: true,
                desc: "prerequisite task id, slug, or project:slug (repeat for a scheduling-only list)"
    option :clear, type: :boolean, default: false, desc: "remove TARGET's dependency"
    option :project, type: :string, desc: "scope TARGET lookup to one registered project"
    def stack(target)
      require "hive/commands/stack"
      Hive::Commands::Stack.new(
        target,
        on: options[:on],
        clear: options[:clear],
        project: options[:project],
        json: options[:json]
      ).call
    end

    desc "run TARGET", "Run the stage agent for TARGET (slug or task folder)"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :stage, type: :string,
                   desc: "scope slug lookup to one stage, full or short form (#{STAGE_VOCABULARY})"
    option :no_rebase, type: :boolean, default: false,
                       desc: "skip the auto-rebase pre-step for this run only (one-off override of cfg.rebase.enabled)"
    def run_task(target)
      require "hive/commands/run"
      Hive::Commands::Run.new(
        target,
        project: options[:project],
        stage: options[:stage],
        json: options[:json],
        no_rebase: options[:no_rebase],
        durable: true
      ).call
    end
    map "run" => :run_task

    desc "rebase-status TARGET", "Print the auto-rebase status for TARGET without running anything (read-only)"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :stage, type: :string,
                   desc: "scope slug lookup to one stage, full or short form (#{STAGE_VOCABULARY})"
    def rebase_status(target)
      require "hive/commands/rebase_status"
      Hive::Commands::RebaseStatus.new(
        target,
        project: options[:project],
        stage: options[:stage],
        json: options[:json]
      ).call
    end
    map "rebase-status" => :rebase_status

    desc "publication-reconcile TARGET", "Adopt an inspected PR revision into the local publication record (no push)"
    option :project, type: :string, desc: "scope lookup to one registered project"
    option :pr, type: :string, required: true, desc: "verified task PR URL"
    option :head, type: :string, required: true, desc: "full inspected current PR HEAD"
    def publication_reconcile(target)
      require "hive/commands/publication_reconcile"
      Hive::Commands::PublicationReconcile.new(
        target, project: options[:project], pr: options[:pr], head: options[:head], json: options[:json]
      ).call
    end
    map "publication-reconcile" => :publication_reconcile

    desc "review-grant TARGET", "Grant 1–3 extra fix passes to one final-fix-unverified review"
    long_desc <<~DESC
      Record an operator decision for an evidenced final_fix_unverified review.
      Get --evidence-token from `hive status --operational --json`. This token
      differs from `hive act --observation`. The reason is required, stripped,
      bounded to 1024 UTF-8 bytes, control-free and secret-scanned.
      Identical decisions replay without adding passes. Verification is free
      and mandatory after the final fix. Other scheduler and recovery holds apply.
    DESC
    option :project, type: :string, required: true, desc: "registered project"
    option :passes, type: :string, required: true, desc: "explicit integer from 1 through 3"
    option :reason, type: :string, required: true, desc: "operator audit reason"
    option :evidence_token, type: :string, required: true, desc: "grant evidence token from operational status"
    def review_grant(target)
      require "hive/commands/review_grant"
      Hive::Commands::ReviewGrant.new(target, project: options[:project],
        passes: options[:passes], reason: options[:reason],
        evidence_token: options[:evidence_token], json: options[:json]).call
    end
    map "review-grant" => :review_grant

    desc "worktree SUBCOMMAND TARGET", "Inspect or repair task-owned worktree residue"
    long_desc <<~DESC
      Subcommands:
        status TARGET             Inspect exact porcelain residue without writes.
        commit-residue TARGET     Scope-check, safety-check, and commit residue.
        discard-residue TARGET    Discard only --paths or marker-recorded residue.
        repair TARGET             Run commit/discard via --strategy.

      Mutation is admitted only for `ensure_clean_on_exit_failed` or
      `dirty_worktree` recovery markers and is serialized by the task lock.
      It never clears the marker directly: refresh `hive status --operational --json`, then
      invoke the emitted generation-guarded workflow.retry action.
    DESC
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :stage, type: :string,
                   desc: "scope slug lookup to one stage, full or short form (#{STAGE_VOCABULARY})"
    option :paths, type: :array,
                   desc: "repository-relative residue paths to discard (space-separated)"
    option :message, type: :string,
                     desc: "one-line commit subject for commit-residue"
    option :complete_execute, type: :boolean, default: false,
                              desc: "complete a validated 4-execute dirty-residue recovery"
    option :strategy, type: :string, enum: %w[commit discard],
                      desc: "for repair: commit or discard"
    def worktree(subcommand = nil, target = nil)
      require "hive/commands/worktree"
      Hive::Commands::Worktree.new(
        subcommand,
        target,
        project: options[:project],
        stage: options[:stage],
        json: options[:json],
        paths: options[:paths],
        message: options[:message],
        complete_execute: options[:complete_execute],
        strategy: options[:strategy]
      ).call
    end

    desc "evidence SUBCOMMAND [ARGS...]", "Recover or capture outcome evidence"
    long_desc <<~DESC
      Subcommands:
        recover TARGET --generation SHA256 --recovery-digest SHA256
        rework TARGET --generation SHA256 --recovery-digest SHA256
        terminal NAME -- COMMAND...
        server COMMAND -- ARGS...
        restart [--json]
        browser COMMAND [ARG...]

      Recovery is admitted only when both values match the current immutable
      blocked package and its semantic ERROR marker. It preserves the exhausted
      generation, advances a controller-owned epoch once, and instructs the
      operator to use the normal generation-guarded workflow.retry action.

      Rework is daemon-runnable only for a reviewer-issued implementation
      rework pointer. It exact-matches both digests, records one of two bounded
      controller receipts, and returns the same task/worktree to 4-execute.

      `terminal` is a controller-scoped producer primitive. It is available
      only inside an outcome-evidence producer environment and records one argv
      command as `<NAME>.cast` plus a bounded plain-text review.

      `browser` is the controller-scoped agent-browser gateway. It exposes the
      issued origin and a closed interaction vocabulary while Hive confines
      screenshot and recording output to the current attempt.

      `restart` restarts an adapter-managed runtime and waits for its doctor check.

      `server` starts one repository executable on the issued application port
      inside an attempt-owned credential-free sandbox and tears it down with
      the capture session.
    DESC
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :stage, type: :string,
                   desc: "scope slug lookup to one stage, full or short form (#{STAGE_VOCABULARY})"
    option :generation, type: :string, desc: "exact blocked package generation SHA-256"
    option :recovery_digest, type: :string, desc: "exact blocked package recovery SHA-256"
    def evidence(subcommand = nil, target = nil, *command)
      require "hive/commands/evidence"
      arguments = {
        project: options[:project], stage: options[:stage], json: options[:json],
        generation: options[:generation], recovery_digest: options[:recovery_digest]
      }
      arguments[:command] = command unless command.empty?
      Hive::Commands::Evidence.new(
        subcommand, target, **arguments
      ).call
    end

    desc "brainstorm TARGET", "Move an inbox task into brainstorm, or run an existing brainstorm task"
    option :from, type: :string,
                  desc: "expected current stage; use to disambiguate same-slug tasks (#{STAGE_VOCABULARY})"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :idempotency_key, type: :string, desc: "durably replay an identical stage action"
    option :retry_horizon_expires_at, type: :string,
                                      desc: "absolute UTC retry horizon for keyed durable dispatch"
    def brainstorm(target)
      run_stage_action("brainstorm", target)
    end

    desc "plan TARGET", "Move a completed brainstorm task into plan, or run an existing plan task"
    option :from, type: :string,
                  desc: "expected current stage; use to disambiguate same-slug tasks (#{STAGE_VOCABULARY})"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :review_level, type: :string, enum: %w[standard mandatory],
                          desc: "raise this plan's minimum critique level (raise-only)"
    option :idempotency_key, type: :string, desc: "durably replay an identical stage action"
    option :retry_horizon_expires_at, type: :string,
                                      desc: "absolute UTC retry horizon for keyed durable dispatch"
    def plan(target)
      validate_retry_horizon_key!
      if options[:review_level] && options[:idempotency_key]
        raise Hive::UsageError,
              "--review-level is a separate policy mutation and cannot be combined with --idempotency-key"
      end
      if options[:review_level]
        require "hive/commands/plan_review"
        Hive::Commands::PlanReview.persist_raise_for_target!(
          target, level: options[:review_level], project: options[:project],
          stage: options[:from], reason: "hive plan --review-level"
        )
      end
      run_stage_action("plan", target)
    end

    desc "plan-review TARGET ACTION", "Apply a freshness-bound plan critique action"
    long_desc <<~DESC
      Applies one typed action to the current plan critique. Copy the review,
      generation, policy, target, and observation identities from
      `hive plan-review TARGET show --json` (read live from the task; `hive
      status` may serve a daemon-cached snapshot); stale or conflicting actions
      are rejected without mutation. Each successful action returns the next
      observation digest.

      Actions: show (read-only), approve-finding, decline-finding, answer-finding, waive-coverage,
      downgrade-level, raise-level, retry, request-review, restart. `restart`
      applies only to a stale review (its task generation, plan, or policy
      changed) and starts a linked review for the current generation.

      For an open gated finding, use decline-finding --reason TEXT and
      optionally --alternative TEXT. Without an alternative the planner
      preserves the existing approach.
    DESC
    option :review_id, type: :string, desc: "current logical review id"
    option :task_generation, type: :string, desc: "current task/plan generation"
    option :policy_fingerprint, type: :string, desc: "current policy fingerprint"
    option :expected_artifact_digest, type: :string,
                                      desc: "current plan-review observation digest"
    option :target_fingerprint, type: :string,
                                desc: "exact finding or coverage fingerprint"
    option :answer, type: :string, desc: "answer for a manual finding, or the chosen alternative for a gated one"
    option :alternative, type: :string, desc: "optional replacement approach for a declined gated finding"
    option :coverage, type: :string, desc: "named coverage item being waived"
    option :level, type: :string, enum: Hive::PlanReview::LEVELS,
                   desc: "new level for raise or audited downgrade"
    option :reason, type: :string, desc: "required reason for decline, waiver, or downgrade"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    def plan_review(target, action)
      if action.to_s == "show"
        require "hive/commands/plan_review_show"
        return Hive::Commands::PlanReviewShow.new(
          target, project: options[:project], json: options[:json]
        ).call
      end

      require "hive/commands/plan_review"
      Hive::Commands::PlanReview.new(
        target, action, review_id: options[:review_id],
        task_generation: options[:task_generation],
        policy_fingerprint: options[:policy_fingerprint],
        expected_artifact_digest: options[:expected_artifact_digest],
        target_fingerprint: options[:target_fingerprint], answer: options[:answer], alternative: options[:alternative],
        coverage: options[:coverage], level: options[:level], reason: options[:reason],
        project: options[:project], json: options[:json]
      ).call
    end
    map "plan-review" => :plan_review

    desc "plan-review-run TARGET", "Start or resume plan critique without operator authority"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    def plan_review_run(target)
      require "hive/commands/plan_review_run"
      Hive::Commands::PlanReviewRun.new(target, project: options[:project]).call
    end
    map "plan-review-run" => :plan_review_run

    desc "develop TARGET", "Move a completed plan task into execute, or run an existing execute task"
    option :from, type: :string,
                  desc: "expected current stage; use to disambiguate same-slug tasks (#{STAGE_VOCABULARY})"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :idempotency_key, type: :string, desc: "durably replay an identical stage action"
    option :retry_horizon_expires_at, type: :string,
                                      desc: "absolute UTC retry horizon for keyed durable dispatch"
    def develop(target)
      run_stage_action("develop", target)
    end

    desc "open-pr TARGET", "Move a completed execute task into open-pr, or run an existing open-pr task"
    option :from, type: :string,
                  desc: "expected current stage; use to disambiguate same-slug tasks (#{STAGE_VOCABULARY})"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :idempotency_key, type: :string, desc: "durably replay an identical stage action"
    option :retry_horizon_expires_at, type: :string,
                                      desc: "absolute UTC retry horizon for keyed durable dispatch"
    def open_pr(target)
      run_stage_action("open-pr", target)
    end
    map "open-pr" => :open_pr
    map "pr" => :open_pr

    desc "review [TARGET]", "Move a completed open-pr task into review, run an existing review task, or --pr PR"
    option :from, type: :string,
                  desc: "expected current stage; use to disambiguate same-slug tasks (#{STAGE_VOCABULARY})"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :pr, type: :string, desc: "run an ad-hoc review for PR number, #number, or GitHub PR URL"
    option :idempotency_key, type: :string, desc: "durably replay an identical stage action"
    option :retry_horizon_expires_at, type: :string,
                                      desc: "absolute UTC retry horizon for keyed durable dispatch"
    def review(target = nil)
      if options[:pr]
        emit_review_usage_error("hive review: pass either TARGET or --pr, not both") if target
        # `--from` only disambiguates same-slug tasks for a TARGET lookup; an
        # ad-hoc `--pr` review resolves a deterministic slug and never consults
        # it. Refuse the combo (mirroring the TARGET + `--pr` guard above)
        # rather than silently dropping the flag.
        emit_review_usage_error("hive review: --from is not valid with --pr") if options[:from]
        emit_review_usage_error(
          "hive review: --idempotency-key is not valid with --pr; key the resulting task stage action"
        ) if options[:idempotency_key]
        emit_review_usage_error(
          "hive review: --retry-horizon-expires-at is not valid with --pr"
        ) if options[:retry_horizon_expires_at]

        require "hive/commands/adhoc_review"
        require "hive/commands/stage_action"
        # AdhocReview emits its own --json error envelope on create-phase
        # failures and re-raises. On success it returns the resolved project
        # name; forward it (not the raw, possibly-nil options[:project]) so
        # StageAction resolves the slug against the same project AdhocReview
        # used, never a same-named slug in another registered repo.
        result = Hive::Commands::AdhocReview.new(
          pr: options[:pr],
          project: options[:project],
          json: options[:json]
        ).enqueue
        return Hive::Commands::StageAction.new(
          "review",
          result.fetch(:slug),
          project: result.fetch(:project),
          json: options[:json],
          durable: true
        ).call
      end

      emit_review_usage_error("hive review: missing TARGET (or pass --pr PR)") unless target

      run_stage_action("review", target)
    end

    desc "artifacts TARGET", "Move a completed review task into artifacts, or run an existing artifacts task"
    option :from, type: :string,
                  desc: "expected current stage; use to disambiguate same-slug tasks (#{STAGE_VOCABULARY})"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :idempotency_key, type: :string, desc: "durably replay an identical stage action"
    option :retry_horizon_expires_at, type: :string,
                                      desc: "absolute UTC retry horizon for keyed durable dispatch"
    def artifacts(target)
      run_stage_action("artifacts", target)
    end

    desc "finalize TARGET", "Move a completed artifacts task into finalize, or run an existing finalize task"
    option :from, type: :string,
                  desc: "expected current stage; use to disambiguate same-slug tasks (#{STAGE_VOCABULARY})"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :idempotency_key, type: :string, desc: "durably replay an identical stage action"
    option :retry_horizon_expires_at, type: :string,
                                      desc: "absolute UTC retry horizon for keyed durable dispatch"
    def finalize(target)
      run_stage_action("finalize", target)
    end

    desc "archive [TARGET]", "List done tasks, or move a completed finalize task into done"
    # wrap: false keeps the per-reason list and the example's line breaks.
    long_desc <<~DESC, wrap: false
      With no TARGET, lists every task currently in 9-done across registered
      projects. Pass --json for the same archive-scoped status payload.

      With TARGET and no --reason, it runs at once, with no preview or prompt
      (--json only shapes the output): a completed finalize task moves into
      done and its done stage runs, or an existing done task runs again.

      --reason (with --evidence, --successor, or --attestation as the reason
      requires) closes an active task outside its ordinary path. Hive verifies
      and prints a preview, asks y/N, then archives; --yes skips the prompt.

        already_delivered  --evidence: merged PRs or default-branch commits
                           in the task's own repository.
        superseded         --successor project:slug, the registered task that
                           replaces this one, and --attestation. --evidence is
                           optional; when given it is verified the same way
                           and may come from another repository. Without it
                           the successor is the proof and nothing was
                           delivered: Hive keeps the worktree and branch for
                           the successor, skips the done stage, and
                           dependents must depend on the successor instead.
                           A successor that was itself closed without
                           delivery is refused.
        cancelled          --attestation only. Keeps the worktree and branch.

      With --json, stdout is exactly one document. For a --reason closure,
      --json alone is a read-only preview and archives nothing:
      hive-task-closure-input with "mode": "preview", "applied": false, and
      a "next" command that applies it.
      --json --yes verifies and archives, then prints hive-task-closure-result
      with "mode": "apply", "applied": true, and the receipt_digest. Any
      failure prints a hive-task-closure-result document with "ok": false.

      Examples:

        hive archive 42 --reason superseded --successor app:rails-port \\
          --attestation "The Rails port replaces this task" --json

        hive archive 42 --reason cancelled --attestation "Not wanted" --json

        hive archive 42 --reason cancelled --attestation "Not wanted" --yes --json
    DESC
    option :from, type: :string,
                  desc: "expected current stage; use to disambiguate same-slug tasks (#{STAGE_VOCABULARY})"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :reason, type: :string, enum: Hive::TaskClosureContract::REASONS,
                    desc: "operator closure reason: already_delivered, superseded or cancelled"
    option :evidence, type: :array,
                      desc: "immutable GitHub PR/commit evidence (repeat values after the flag); " \
                            "optional for superseded"
    option :successor, type: :string,
                       desc: "registered project:slug that supersedes this task; " \
                             "enough on its own for superseded"
    option :attestation, type: :string,
                         desc: "operator reason for cancellation or superseded/cross-repository delivery"
    option :yes, type: :boolean, default: false,
                 desc: "confirm an evidence closure without the y/N prompt; with --json, apply instead of preview"
    option :idempotency_key, type: :string,
                             desc: "durably replay an identical targeted archive; invalid for listing"
    option :retry_horizon_expires_at, type: :string,
                                      desc: "absolute UTC retry horizon for keyed durable dispatch"
    def archive(target = nil)
      if target.nil?
        if options[:idempotency_key]
          raise Hive::UsageError, "--idempotency-key requires an archive TARGET"
        end
        if options[:retry_horizon_expires_at]
          raise Hive::UsageError, "--retry-horizon-expires-at requires an archive TARGET"
        end
        if closure_options?
          raise Hive::InvalidTaskPath,
                "closure options require an archive TARGET"
        end
        if options[:from]
          warn "hive archive: --from is ignored when listing; it only disambiguates same-slug tasks for `hive archive TARGET`"
        end
        require "hive/commands/status"
        return Hive::Commands::Status.new(json: options[:json], project: options[:project], archive: true).call
      end

      if closure_options?
        return with_closure_json_errors do
          if options[:retry_horizon_expires_at] && !options[:idempotency_key]
            raise Hive::UsageError, "--retry-horizon-expires-at requires --idempotency-key"
          end
          close_task_interactively(target)
        end
      end

      run_stage_action("archive", target)
    end

    desc "drop TARGET", "Hard-delete a task: kill agent, remove folder(s)/worktree/branch, close draft PR"
    long_desc <<~DESC
      TARGET is a task folder path or a bare slug. A bare slug is resolved
      across registered projects; pass --project to disambiguate cross-project
      collisions and --from to assert the source stage on retry.

      Drop is irreversible: there is no archive/dropped bucket, no undo, no
      reason prompt. Cleanup is idempotent — re-running drop after an interrupt
      completes the remaining steps.

      Tasks already at 9-done are refused with exit code 64 and
      error_kind: already_archived.

      Exit codes:
        0  — dropped successfully
        1  — generic / uncategorised failure (error_kind: error)
        4  — --from did not match the task's current stage (wrong_stage)
        64 — unknown slug, ambiguous slug, or already archived
              (invalid_task_path / ambiguous_slug / already_archived)
        70 — internal, git, or worktree failure during cleanup
              (internal / git / worktree)
        75 — hive/state commit-lock contention (retryable; error_kind: error)
        78 — malformed project or global config (config)
    DESC
    option :from, type: :string,
                  desc: "expected current stage; raises WRONG_STAGE on mismatch (#{STAGE_VOCABULARY})"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    def drop(target)
      require "hive/commands/drop"
      Hive::Commands::Drop.new(
        target,
        project: options[:project],
        from: options[:from],
        json: options[:json]
      ).call
    end

    desc "patrol PROJECT", "Run a patrol cycle or list recorded findings"
    long_desc <<~DESC
      Maps the registered project's repository into language-neutral
      component slices under <project>/.hive-state/patrol/, asks the
      configured patrol agent for bounded, source-verified production defects
      across a persisted rotating feature batch,
      globally ranks semantic root causes above the alpha gate, requires
      an independently observed fail-before/pass-after proof on a fresh base,
      validates configured commands, and opens ready
      (non-draft) PRs for validated fixes (set patrol.draft_prs: true for
      draft PRs). By default, each opened patrol PR is also handed to the
      standard 6-review flow as a visible "Patrol: ..." task; set
      patrol.review_prs: false to keep PR-only output.

      Use --list for a bounded, read-only finding summary shared with Hive Web.
      Accepted findings are recorded for the shared patrol-fix workflow;
      this command never edits code, pushes branches, or opens PRs. Use
      --dry-run to map and review without persisting findings. With --json, a
      cycle emits hive-patrol.v3; --list emits hive-patrol-findings.v1.
    DESC
    option :dry_run, type: :boolean, default: false,
                     desc: "map and review without persisting findings"
    option :list, type: :boolean, default: false,
                  desc: "list bounded recorded finding health without running Patrol"
    option :once, type: :boolean, default: false,
                  desc: "run one scheduler pass and emit hive-one-shot.v1"
    def patrol(project)
      require "hive/commands/patrol"
      if options[:once] && options[:list]
        raise Hive::InvalidTaskPath, "hive patrol: --once cannot be combined with --list"
      end
      result = Hive::Commands::Patrol.new(
        project,
        json: options[:json],
        dry_run: options[:dry_run],
        list: options[:list],
        once: options[:once]
      ).call
      finish_one_shot(result) if options[:once]
      result
    end

    desc "refactor-patrol PROJECT", "Discover routed refactor theses for a registered project"
    long_desc <<~DESC
      Maps the registered project's repository into feature slices, asks the
      configured refactor-patrol agent for evidence-backed architecture
      theses, verifies their evidence and risks, and emits explicit
      fix/discuss/dismiss routes. On-demand reporting does not edit worktrees,
      open PRs, or enqueue review tasks.

      Scope hints use precedence --feature, then --entrypoint, then --path.
      --changed-since is only a filter paired with --feature, --entrypoint, or
      --path; it cannot be used on its own. With --json, emits
      hive-refactor-patrol.v4.

      Use --pr with a merged PR number or URL to analyze only its immutable
      changed-path manifest from a clean registered default-branch checkout.
      PR mode requires --json, cannot be combined with legacy scope hints, and
      emits hive-refactor-patrol.v4 through an enforceable read-only agent.

      Use --list or --show JOB_ID to inspect the authoritative durable job
      ledger without enqueueing, claiming, replaying, or resuming work. With
      --json these operations emit hive-refactor-patrol-jobs.v2. List output is
      paginated with --limit/--cursor. Show output bounds retry/publication
      histories by --limit unless --full explicitly requests every entry.

      Use --archive JOB_ID only for historical action-era jobs already fenced
      by authority revocation after their findings entered Patrol Fix. Archive
      preserves dispositions and audit evidence while making pending legacy
      actions terminal.
    DESC
    option :dry_run, type: :boolean, default: false,
                     desc: "preview without persisting refactor-patrol state"
    option :feature, type: :string, desc: "only review matching mapped feature id"
    option :entrypoint, type: :string, desc: "only review the feature owning this entrypoint"
    option :path, type: :string, desc: "only review features with owned files under this path"
    option :changed_since, type: :string,
                           desc: "git ref filter paired with --feature/--entrypoint/--path"
    option :pr, type: :string, desc: "analyze one merged PR number or URL with the v4 read-only contract"
    option :job_manifest, type: :string,
                          desc: "analyze one immutable merge-intake manifest (daemon/internal)"
    option :result_file, type: :string,
                         desc: "write daemon completion envelope to a fenced result file (internal)"
    option :list, type: :boolean, default: false,
                  desc: "list durable architecture-patrol jobs without changing state"
    option :show, type: :string,
                  desc: "show one durable architecture-patrol job without changing state"
    option :archive, type: :string,
                     desc: "archive one authority-revoked legacy action job"
    option :limit, type: :numeric,
                   desc: "query page/history limit (1-100; default: 100)"
    option :cursor, type: :string,
                    desc: "continue a --list query from an opaque cursor"
    option :full, type: :boolean, default: false,
                  desc: "include complete unbounded histories with --show"
    option :once, type: :boolean, default: false,
                  desc: "run one scheduler pass and emit hive-one-shot.v1"
    def refactor_patrol(project)
      require "hive/commands/refactor_patrol"
      if options[:once] && [ options[:feature], options[:entrypoint], options[:path],
                            options[:changed_since], options[:pr], options[:job_manifest],
                            options[:result_file], options[:show], options[:archive],
                            options[:limit], options[:cursor] ].any?
        raise Hive::InvalidTaskPath,
              "hive refactor-patrol: --once cannot be combined with manual selectors"
      end
      if options[:once] && (options[:list] || options[:full])
        raise Hive::InvalidTaskPath,
              "hive refactor-patrol: --once cannot be combined with query selectors"
      end
      result = Hive::Commands::RefactorPatrol.new(
        project,
        json: options[:json],
        dry_run: options[:dry_run],
        feature: options[:feature],
        entrypoint: options[:entrypoint],
        path: options[:path],
        changed_since: options[:changed_since],
        pr: options[:pr],
        job_manifest: options[:job_manifest],
        result_file: options[:result_file],
        list: options[:list],
        show: options[:show],
        archive: options[:archive],
        limit: options[:limit],
        cursor: options[:cursor],
        full: options[:full],
        once: options[:once]
      ).call
      finish_one_shot(result) if options[:once]
      result
    end

    desc "refactor-patrol-scheduled PROJECT",
         "Review one periodic current-main architecture slice (daemon/internal)", hide: true
    option :result_file, type: :string, required: true
    def refactor_patrol_scheduled(project)
      require "hive/commands/refactor_patrol_scheduled"
      result = Hive::Commands::RefactorPatrolScheduled.new(
        project, result_file: options[:result_file]
      ).call
      exit 1 unless result.fetch("ok")
    end

    desc "refactor-patrol-classify PROJECT",
         "Run one queued merge classifier (daemon/internal)", hide: true
    option :occurrence_id, type: :string, required: true
    option :reservation_id, type: :string, required: true
    option :result_file, type: :string, required: true
    def refactor_patrol_classify(project)
      require "hive/commands/refactor_patrol_classify"
      Hive::Commands::RefactorPatrolClassify.new(
        project,
        occurrence_id: options[:occurrence_id],
        reservation_id: options[:reservation_id],
        result_file: options[:result_file]
      ).call
    end

    desc "__patrol-fix-semantic-decision PROJECT",
         "Run one reserved Patrol Fix semantic gate (daemon/internal)", hide: true
    option :source, type: :string, required: true
    option :occurrence_id, type: :string, required: true
    option :reservation_id, type: :string, required: true
    def __patrol_fix_semantic_decision(project)
      require "hive/commands/patrol_fix_semantic_decision"
      exit Hive::Commands::PatrolFixSemanticDecision.new(
        project, source: options[:source], occurrence_id: options[:occurrence_id],
        reservation_id: options[:reservation_id]
      ).call
    end

    desc "answer TARGET", "Inventory or persist one identity-bound brainstorm answer"
    long_desc <<~DESC, wrap: false
      With no --binding, reads TARGET at 2-brainstorm and returns every question
      slot in physical document order. Each slot includes its task-local ordinal,
      round, source question number, answered state, normalized fingerprint, and
      opaque binding. This inventory path is read-only and publishes no task lock.

      With --binding TOKEN, reads the final literal answer from stdin, re-resolves
      the exact project/task/stage/generation under a creation-disabled task lock,
      and writes only the bound slot. A renumbered slot relocates only when exactly
      one unanswered normalized-text fingerprint matches. Stale, ambiguous,
      conflicting, idempotent, and lock-busy outcomes are closed JSON values.

      The command never recommends an answer and never dispatches or advances a
      stage. Callers should take a fresh status snapshot after a successful write
      and leave advancement to normal Hive/daemon policy.

      Examples:
        hive answer TASK --project PROJECT --json
        printf '%s' "$ANSWER" | hive answer TASK --project PROJECT --binding TOKEN --json
    DESC
    option :project, type: :string, desc: "scope task lookup to one registered project"
    option :binding, type: :string, desc: "opaque slot binding returned by a fresh inventory"
    option :idempotency_key, type: :string,
                             desc: "durably replay an identical answer write; valid only with --binding"
    def answer(target)
      require "hive/commands/answer"
      kwargs = { project: options[:project], binding: options[:binding], json: options[:json] }
      kwargs[:idempotency_key] = options[:idempotency_key] if options[:idempotency_key]
      Hive::Commands::Answer.new(target, **kwargs).call
    end

    desc "answer-digest", "Send a daily digest of tasks waiting on human input"
    # wrap: false so the Examples / Exit codes blocks keep their line breaks.
    long_desc <<~DESC, wrap: false
      Fetches the global hive status snapshot, filters it to tasks waiting on
      human input, and sends one Telegram message with inline buttons for each
      listed task. Empty snapshots are silent and still exit successfully.

      --date does NOT scope the waiting set (always the live snapshot) and does
      NOT dedup sends — it is only echoed into the JSON `date` field. Scheduler
      idempotency (once per local day) lives in the daemon's
      answer_digest_state.json, not this command.

      With --json, emits the hive-answer-digest (v1) envelope. The SuccessPayload
      carries `sent` (true only on a real send), `reason`
      (null=sent / "empty" / "dry_run"), `chat_id`, `button_count` (capped at the
      10-task display cap), `count` (the true waiting total), and `tasks[]` (one
      `{project,slug,id,title,stage,pr}` per waiting task, present even on a real
      send). The ErrorPayload carries `error_kind`: `config` (bad --date / missing
      chat), `status_unavailable` (status snapshot unusable — retryable),
      `usage` (bad flags), or `internal`.

      Agent read path: `--dry-run --json` is side-effect-free — it loads no .env,
      resolves no chat/token, and sends NOTHING to Telegram — so an agent may run
      it purely to READ the waiting set (count / tasks[]). Omitting --dry-run
      SENDS a Telegram message as a side effect.

      To persist an exact brainstorm answer safely, use the separate `hive answer`
      inventory/binding command. Native bot/web Answer buttons remain literal
      surfaces backed by BrainstormAnswerWriter.

      Examples:
        hive answer-digest
        hive answer-digest --date 2026-06-27 --json
        hive answer-digest --dry-run --json   # side-effect-free read

      Exit codes:
        0  sent / nothing waiting (empty is silent) / dry-run
        64 bad flags / malformed invocation (error_kind=usage)
        69 status snapshot unavailable (error_kind=status_unavailable, retryable)
        70 internal error (error_kind=internal)
        78 bad --date or missing chat config (error_kind=config)
    DESC
    option :date, type: :string,
                  desc: "local calendar date echoed into the JSON `date` field; does not scope data or dedup (YYYY-MM-DD)"
    option :dry_run, type: :boolean, default: false, desc: "print the digest instead of sending Telegram"
    def answer_digest
      require "hive/commands/answer_digest"
      Hive::Commands::AnswerDigest.new(
        date: options[:date],
        dry_run: options[:dry_run],
        json: options[:json]
      ).call
    end

    desc "digest [ACTION]", "Read or explicitly manage Hive's durable daily activity digest"
    long_desc <<~DESC, wrap: false
      Reads today's persisted host-global activity record without refreshing it
      or sending Telegram. Use --date and --project for a filtered historical
      view, --json for the stable hive-digest.v1 agent contract, or --open-web
      to explicitly open the same selected record in Hive Web.

      Mutations are separate explicit actions:
        hive digest refresh [--date DATE]
        hive digest send --date DATE [--retry]
        hive digest prune --before DATE (--dry-run | --yes)

      `hive digest` never calls Telegram, advances delivery state, or repairs a
      stale record. The existing `hive answer-digest` is a different, sendful
      pending-answer command.
    DESC
    option :date, type: :string, desc: "persisted digest identity (YYYY-MM-DD)"
    option :project, type: :string, desc: "filter the selected global record by historical project"
    option :open_web, type: :boolean, default: false, desc: "open the selected digest in Hive Web"
    option :before, type: :string, desc: "for prune: select closed records before DATE"
    option :dry_run, type: :boolean, default: false, desc: "for prune: preview without deleting projection bytes"
    option :yes, type: :boolean, default: false, desc: "for prune: explicitly confirm projection deletion"
    option :retry, type: :boolean, default: false, desc: "for send: explicitly retry a failed or unknown delivery"
    def digest(action = nil)
      validate_digest_action_options!(action) if [ nil, "refresh", "send", "prune" ].include?(action)
      case action
      when nil
        require "hive/commands/digest"
        Hive::Commands::Digest.new(
          date: options[:date], project: options[:project], json: options[:json],
          open_web: options[:open_web]
        ).call
      when "refresh"
        require "hive/commands/digest_refresh"
        Hive::Commands::DigestRefresh.new(date: options[:date], json: options[:json]).call
      when "send"
        require "hive/commands/digest_send"
        Hive::Commands::DigestSend.new(
          date: options[:date], retry: options[:retry], json: options[:json]
        ).call
      when "prune"
        require "hive/commands/digest_prune"
        Hive::Commands::DigestPrune.new(
          before: options[:before], dry_run: options[:dry_run],
          confirm: options[:yes], json: options[:json]
        ).call
      else
        error = Hive::UsageError.new(
          "unknown digest action #{action.inspect} (expected: refresh, send, prune)"
        )
        if options[:json]
          puts JSON.generate(
            Hive::Schemas::ErrorEnvelope.build(
              schema: "hive-digest", error: error, error_kind: "usage"
            )
          )
        end
        raise error
      end
    end

    desc "status", "Show daemon health and currently running tasks"
    long_desc <<~DESC
      Default: prints a bounded daemon-health and currently-running-task
      snapshot without building the complete workflow graph. Combine with
      --json to emit `hive-running-status` v2; the document is capped at 32
      rows and 64 KiB and reports truncation explicitly.

      Use --operational for the broader active-work snapshot with blocker
      ownership and recovery actions. Add --project NAME to scope that view,
      text or --json, to one registered project; an unknown name is a usage
      error. Inspect one task in depth with `hive task TARGET --json`; use
      `hive archive --json` for terminal history.

      With --context REMOTE, status returns a bounded authorized task page.
      Use --cursor HANDLE from data.continuation for the next page, retaining
      the same --project filter. Remote status does not support --operational;
      select --context local for the local operational view.

      --diagnose <slug>: switch to the `hive-status-diagnose` envelope
      (schema v2) and emit the diagnostic for a single task. Useful
      for agents that want to inspect one row without paying the
      fleet-scan cost. Pair with --project / --stage to disambiguate
      when the same slug exists across multiple projects or stages.

      --diagnose <slug> --write: spawn the project's configured execute
      AgentProfile to write `<task.folder>/diagnostics/red-status.md`,
      then return the path. The agent run is bounded (default 600s,
      $5 budget) and does NOT claim the task lock or touch markers.
      A freshness gate (marker_signature SHA256) refuses to write
      stale diagnoses when the marker rotates mid-spawn.

      --write requires --diagnose AND a task in a red recovery state
      (recover_review / error / recover_execute); green tasks emit a
      structured error rather than burning agent budget on a healthy
      row. When a previous agent-written artifact already matches the
      current marker_signature, --write short-circuits and returns
      the existing path without re-spawning; pass --force to bypass
      that idempotency check. Empty --diagnose values are rejected.
    DESC
    option :diagnose, type: :string, desc: "diagnose one red task slug or folder"
    option :project, type: :string,
                     desc: "scope --operational, --diagnose, or remote status to one registered project"
    option :stage, type: :string,
                   desc: "scope --diagnose slug lookup to one stage (#{STAGE_VOCABULARY})"
    option :write, type: :boolean, default: false,
                   desc: "with --diagnose, write diagnostics/red-status.md using the configured execute agent"
    option :force, type: :boolean, default: false,
                   desc: "with --diagnose --write, re-spawn the agent even when a fresh agent-written artifact already exists"
    option :operational, type: :boolean, default: false,
                         desc: "emit the agent-first operational status view (combine with --json for its v5 envelope)"
    option :internal_task_graph, type: :boolean, default: false, hide: true,
                                 desc: "internal: emit the scheduler task graph"
    option :daemon_task, type: :array,
                         hide: true,
                         desc: "internal: emit bounded project:slug rows for a daemon fast tick"
    def status
      require "hive/commands/status"
      Hive::Commands::Status.new(
        json: options[:json],
        diagnose: options[:diagnose],
        project: options[:project],
        stage: options[:stage],
        write: options[:write],
        force: options[:force],
        operational: options[:operational],
        full: options[:internal_task_graph],
        daemon_tasks: options[:daemon_task]
      ).call
    end

    desc "task TARGET", "Inspect one task through the semantic read-only workspace"
    long_desc <<~DESC
      Resolves one exact task from registered projects and emits the same
      hive-task-workspace v2 semantic document as the authenticated Web
      workspace route. This command is read-only and does not expand the
      internal fleet task graph.

      Example:
        hive task TASK-SLUG --project PROJECT --json
        hive task TASK-SLUG --project PROJECT --log
    DESC
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :log, type: :boolean, default: false,
                 desc: "read the current receipt-correlated diagnostic log tail"
    option :diff, type: :boolean, default: false, desc: "remote context: retrieve the bounded task diff"
    option :artifacts, type: :boolean, default: false, desc: "remote context: list the bounded artifact manifest"
    option :artifact, type: :string, desc: "remote context: retrieve an opaque artifact ID from the manifest"
    option :output, type: :string, desc: "remote content: write to this explicit local destination"
    def task(target)
      require "hive/commands/task"
      Hive::Commands::Task.new(
        target, project: options[:project], json: options[:json], log: options[:log]
      ).call
    end

    desc "watch [TARGET...]", "Observe bounded semantic task transitions"
    long_desc <<~DESC
      Watches one or more tasks without mutating workflow state. TARGET may be
      PROJECT:SLUG, a globally unique bare slug, or a slug scoped by --project.
      With --project and no TARGET, the active task set is selected once at
      startup. Selection never expands while the command runs and is capped at
      100 tasks.

      The default human stream prints the initial state, meaningful transitions,
      source warnings, and exactly one final record. --json-lines emits one
      independently valid hive-watch-event.v1 object per line. The global
      --json option is rejected because it promises one JSON document.

      --until settled returns when every selected task needs operator attention,
      needs repair, or is ready for completion. --until completion is stricter:
      every task must be observed by its exact task projection as archived. A
      task disappearing from status is never treated as completion.

      The observer is bounded by --timeout and --max-events. Three consecutive
      source failures or unexplained task absences fail with exit 69. SIGINT and
      SIGTERM emit a final record before preserving exit 130 or 143.
    DESC
    option :project, type: :string, desc: "scope bare slugs, or select this project's active tasks"
    option :until, type: :string, default: "settled", enum: %w[settled completion],
                   desc: "terminal condition: settled or verified completion"
    option :timeout, type: :numeric, default: 1_800,
                     desc: "maximum watch duration in seconds"
    option :max_events, type: :numeric, default: 100,
                        desc: "maximum non-final events; one final event is always reserved"
    option :interval, type: :numeric, default: 15,
                      desc: "status polling interval in seconds"
    option :json_lines, type: :boolean, default: false,
                        desc: "emit one hive-watch-event.v1 JSON object per line"
    def watch(*targets)
      require "hive/commands/watch"
      Hive::Commands::Watch.new(
        targets: targets,
        project: options[:project],
        until_condition: options[:until],
        timeout: options[:timeout],
        max_events: options[:max_events],
        interval: options[:interval],
        json_lines: options[:json_lines],
        json: options[:json]
      ).call
    end

    desc "act ACTION_ID TARGET", "Execute a fresh confirmation-free action emitted by operational status"
    long_desc <<~DESC
      ACTION_ID and TARGET must come from the same fresh
      `hive status --operational --json` task action. Pass its opaque token as
      --observation. Hive resolves the task again and revalidates identity,
      stage, marker, action, and task-generation evidence while holding the
      normal mutation lock. Stale or elevated recommendations never mutate.

      `hive act` accepts only Hive's closed confirmation-free routine action
      registry. It never executes a command string or shell argv from status.
      Destructive, administrative, destination-changing, release, and
      publication actions must use their direct commands after operator
      confirmation.

      The one operator-attested exception is `workflow.secret_rework`, which
      operational status advertises on a Patrol Fix task whose publication the
      secret policy blocked. It re-runs the publication commit scan: findings
      return the patch to Fix as a new generation with redacted findings, and a
      clean range reopens Publish in a new generation. It runs only locally and
      requires --confirm.
    DESC
    # Commands::Act owns the typed usage error. Keeping this optional at the
    # Thor layer prevents the required-option banner from widening every help
    # row enough to truncate unrelated command summaries.
    option :observation, type: :string,
                         desc: "opaque observation token from operational status"
    option :project, type: :string, desc: "scope target lookup to one registered project"
    option :idempotency_key, type: :string, desc: "durably replay an identical operational action"
    option :confirm, type: :boolean, default: false,
                     desc: "attest an operator action whose descriptor requires confirmation"
    def act(action_id, target)
      require "hive/commands/act"
      kwargs = { observation: options[:observation], json: options[:json] }
      kwargs[:confirm] = true if options[:confirm]
      kwargs[:project] = options[:project] if options[:project]
      kwargs[:idempotency_key] = options[:idempotency_key] if options[:idempotency_key]
      Hive::Commands::Act.new(action_id, target, **kwargs).call
    end

    desc "approve TARGET", "Move a task to the next stage (or --to <stage>); agent-callable equivalent of `mv`"
    long_desc <<~DESC
      TARGET is either a task folder path or a bare slug. A bare slug is
      resolved across registered projects; if the slug appears in two
      projects, pass --project to disambiguate. Multi-stage hits inside one
      project are also flagged as ambiguous — pass an absolute folder path.

      Forward auto-advance requires a terminal marker (:complete or
      :execute_complete). Use --to <stage> for an explicit destination
      (including backward moves for recovery), or --force to bypass the
      terminal-marker check.

      Pass --from <stage> on retry to assert the task is at the named stage
      before advancing — a previously successful call would fail with exit
      code 4 (WRONG_STAGE) instead of silently advancing a second stage.
    DESC
    option :to, type: :string,
                desc: "destination stage, full or short form; default: next stage (#{STAGE_VOCABULARY})"
    option :from, type: :string,
                  desc: "expected current stage; raises WRONG_STAGE on mismatch, idempotency (#{STAGE_VOCABULARY})"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :force, type: :boolean, default: false, desc: "skip terminal-marker check on forward move"
    option :generation, type: :string, desc: "remote approval: fresh approval_generation from task details"
    option :idempotency_key, type: :string, desc: "durably replay an identical approval"
    def approve(target)
      require "hive/commands/approve"
      kwargs = {
        to: options[:to],
        from: options[:from],
        project: options[:project],
        force: options[:force],
        json: options[:json]
      }
      kwargs[:idempotency_key] = options[:idempotency_key] if options[:idempotency_key]
      Hive::Commands::Approve.new(target, **kwargs).call
    end

    desc "decide TARGET OUTCOME", "Apply a named outcome to a durable human workflow stage"
    long_desc <<~DESC
      TARGET is a task slug or folder currently waiting at a descriptor-declared
      human stage. OUTCOME must be one of that stage's closed named outcomes.

      --from and --decision-id are required and identify the expected human-stage
      visit. Repeating the same decision is a no-op; a conflicting or stale
      decision fails with WRONG_STAGE instead of changing the moved task.
    DESC
    option :from, type: :string, required: true,
                  desc: "expected human stage, full or short form"
    option :decision_id, type: :string,
                         desc: "required decision identity reported by run/status for this visit"
    option :note, type: :string, desc: "optional audit note recorded with the decision"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    def decide(target, outcome)
      require "hive/commands/decide"
      Hive::Commands::Decide.new(
        target,
        outcome,
        from: options[:from],
        decision_id: options[:decision_id],
        note: options[:note],
        project: options[:project],
        json: options[:json]
      ).call
    end

    desc "findings TARGET", "List findings in the latest reviews/ce-review-NN.md (or --pass N)"
    long_desc <<~DESC
      TARGET is either a 4-execute task folder path or a bare slug. Findings
      are GFM-checkbox lines in the review file written by the execute-stage
      reviewer; an unchecked `[ ]` finding is pending, a checked `[x]` will
      be re-injected into the next implementation pass via
      `Hive::Stages::Execute#collect_accepted_findings`.

      Use `hive accept-finding TARGET ID...` (or --all / --severity) to tick
      `[x]`, `hive reject-finding TARGET ID...` to untick.
    DESC
    option :pass, type: :numeric, desc: "review pass to inspect (default: latest on disk)"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :stage, type: :string,
                   desc: "scope slug lookup to one stage, default any (#{STAGE_VOCABULARY})"
    def findings(target)
      require "hive/commands/findings"
      Hive::Commands::Findings.new(
        target,
        pass: options[:pass],
        project: options[:project],
        stage: options[:stage],
        json: options[:json]
      ).call
    end

    desc "accept-finding TARGET [ID...]", "Tick `[x]` on review findings (toggle to accepted)"
    long_desc <<~DESC
      Toggle one or more review findings to `[x]` so they are re-injected
      into the next implementation pass. IDs are 1-based and listed by
      `hive findings`. Combine `ID...` positionals with `--severity high`
      (accept all of one severity) or `--all` (accept everything in the
      review file).
    DESC
    option :all, type: :boolean, default: false, desc: "accept every finding in the review file"
    option :severity, type: :string, enum: FINDING_SEVERITY_ENUM,
                      desc: "accept all findings of the given severity"
    option :pass, type: :numeric, desc: "review pass to edit (default: latest on disk)"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :stage, type: :string,
                   desc: "scope slug lookup to one stage, default any (#{STAGE_VOCABULARY})"
    def accept_finding(target, *ids)
      require "hive/commands/finding_toggle"
      Hive::Commands::FindingToggle.new(
        Hive::Commands::FindingToggle::ACCEPT,
        target, ids: ids, all: options[:all], severity: options[:severity],
                pass: options[:pass], project: options[:project], stage: options[:stage], json: options[:json]
      ).call
    end
    map "accept-finding" => :accept_finding

    desc "reject-finding TARGET [ID...]", "Untick `[x]` on review findings (toggle to rejected)"
    long_desc <<~DESC
      Inverse of `accept-finding`: returns a finding to the unchecked `[ ]`
      state so it is NOT re-injected into the next implementation pass.
      Same flags: positional IDs, `--severity`, `--all`.
    DESC
    option :all, type: :boolean, default: false, desc: "reject every finding in the review file"
    option :severity, type: :string, enum: FINDING_SEVERITY_ENUM,
                      desc: "reject all findings of the given severity"
    option :pass, type: :numeric, desc: "review pass to edit (default: latest on disk)"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :stage, type: :string,
                   desc: "scope slug lookup to one stage, default any (#{STAGE_VOCABULARY})"
    def reject_finding(target, *ids)
      require "hive/commands/finding_toggle"
      Hive::Commands::FindingToggle.new(
        Hive::Commands::FindingToggle::REJECT,
        target, ids: ids, all: options[:all], severity: options[:severity],
                pass: options[:pass], project: options[:project], stage: options[:stage], json: options[:json]
      ).call
    end
    map "reject-finding" => :reject_finding

    desc "markers SUBCOMMAND FOLDER", "Manage state-file markers (clear)"
    long_desc <<~DESC
      Subcommands:
        clear FOLDER --name <NAME>    Remove the named marker from the task's state file.

      Allowed marker names (recovery markers only):
        REVIEW_STALE  REVIEW_CI_STALE  REVIEW_ERROR  EXECUTE_STALE  ERROR

      Terminal-success markers (REVIEW_COMPLETE / EXECUTE_COMPLETE / COMPLETE)
      cannot be cleared this way — use `hive approve` to advance the task or
      move the folder backward via `hive approve --to <stage>`.

      Examples:
        hive markers clear FOLDER --name REVIEW_STALE
        hive markers clear my-task-slug --name REVIEW_CI_STALE --project myproj
        hive markers clear FOLDER --name REVIEW_ERROR --json
        hive markers clear FOLDER --name ERROR --match-attr marker_id=abc123
        hive markers clear FOLDER --name ERROR --match-attr reason=exit_code,exit_code=143

      Use --match-attr KEY=VALUE, or comma-separated KEY=VALUE pairs, to refuse
      the clear unless the current marker carries the named attributes. The TUI
      prefers generated ERROR marker_id attrs when available, with observed
      reason/exit_code attrs as the legacy fallback, so stale recovery workers
      cannot erase a fresh ERROR marker that landed between observation and heal.

      Exit codes: 0 success; 4 marker mismatch / attr mismatch / not in
      allowlist; 64 unknown subcommand or unknown task; 70 internal error.
    DESC
    option :name, type: :string, required: true,
                  desc: "marker name to remove (e.g. REVIEW_STALE)"
    option :project, type: :string, desc: "scope slug lookup to one registered project"
    option :match_attr, type: :string,
                        desc: "refuse clear unless marker has attr(s): KEY=VALUE[,KEY=VALUE]"
    def markers(subcommand, target = nil)
      require "hive/commands/markers"
      Hive::Commands::Markers.new(
        subcommand,
        target,
        name: options[:name],
        project: options[:project],
        match_attr: options[:match_attr],
        json: options[:json]
      ).call
    end

    desc "babysit SUBCOMMAND [PROJECT]", "Manage the experimental PR babysitter"
    long_desc <<~DESC
      Subcommands:
        start [--detach] [--dry-run]      Run the babysitter loop.
        stop                              Send SIGTERM to the running babysitter.
        restart [--detach] [--dry-run]   Stop then start the babysitter.
        status                            Show running / not-running.
        reload                            Send SIGHUP to reload config/log settings.
        tail                              Stream babysitter.log.
        install [--force]                 Install and start the platform-native
                                          per-user babysitter service.
        sweep PROJECT [--dry-run] [--json] Run a deterministic PR sweep pass for PROJECT.

      One-shot:
        hive babysit --once PROJECT       Run one babysitter pass for PROJECT.
        hive babysit --once --all         Run one pass for every enabled project.

      The babysitter is separate from `hive daemon`. It walks open PRs in
      projects whose `.hive-state/config.yml` has `babysitter.enabled: true`
      and asks the configured development agent to keep them mergeable.
    DESC
    option :once, type: :boolean, default: false,
                  desc: "run one pass and exit; PROJECT positional required unless --all"
    option :detach, type: :boolean, default: false, desc: "fork to background after start"
    option :dry_run, type: :boolean, default: false,
                     desc: "run with babysitter dry-run side-effect guards"
    option :all, type: :boolean, default: false,
                 desc: "with --once, run one pass for every enabled project"
    option :force, type: :boolean, default: false,
                   desc: "for install: overwrite an existing unit (saves <path>.bak)"
    def babysit(subcommand = nil, *targets)
      require "hive/commands/babysit"
      if options[:once] && Hive::Commands::Babysit::VALID_SUBCOMMANDS.include?(subcommand.to_s)
        raise Hive::InvalidTaskPath,
              "hive babysit: --once is a mode, not a modifier for #{subcommand.inspect}; " \
              "use `hive babysit --once PROJECT`"
      end
      if targets.length > 1
        raise Hive::InvalidTaskPath,
              "hive babysit #{subcommand}: too many positional arguments #{targets.inspect}; expected one PROJECT"
      end
      if options[:force] && subcommand != "install"
        raise Hive::InvalidTaskPath,
              "hive babysit #{subcommand}: --force only applies to `install`; " \
              "drop it or use `hive babysit install --force`"
      end
      if options[:dry_run] && subcommand == "install"
        raise Hive::InvalidTaskPath,
              "hive babysit install: --dry-run does not apply to service installation"
      end
      if options[:once] && (options[:detach] || options[:force])
        raise Hive::InvalidTaskPath,
              "hive babysit --once: --detach and --force are service-only options"
      end

      target = options[:once] ? (targets.first || subcommand) : targets.first
      result = Hive::Commands::Babysit.new(
        options[:once] ? nil : subcommand,
        target,
        detach: options[:detach],
        dry_run: options[:dry_run],
        once: options[:once],
        all: options[:all],
        force: options[:force],
        json: options[:json]
      ).call
      finish_one_shot(result) if options[:once]
      result
    end

    desc "daemon SUBCOMMAND [PROJECT]", "Manage the hive daemon (start / stop / status / quiesce / resume / reload / tail / install / enable / disable / queue / clear-hold)"
    long_desc <<~DESC
      Subcommands:
        start [--detach] [--dry-run]      Run the dispatcher loop. Without
                                          --detach, runs in the foreground.
        stop [--json]                     Send SIGTERM to the running daemon.
                                          --json emits hive-daemon-stop.v1.
        status [--json]                   Show running / not-running.
        quiesce [--timeout SECONDS]       Close admission, drain owned work,
                                          flush SQLite, and acknowledge only
                                          a verified paused generation.
        resume [--timeout SECONDS]        Reconcile the closed generation,
                                          reopen admission, then restore
                                          previously running managed services.
        reload [--json]                   Send SIGHUP to reload config.
                                          --json emits hive-daemon-reload.v1.
        tail                              Stream daemon.log.
        install [--force] [--json]        (Re)write the platform-native unit
                                          file. Without --force, refuses to
                                          overwrite a pre-existing unit and
                                          exits 64 (USAGE). With --force,
                                          saves the previous file to a
                                          timestamped <path>.bak-<UTC-stamp>
                                          (never overwritten) and restarts
                                          the running daemon so new
                                          Environment= lines take effect.
                                          --json emits hive-daemon-install.v1.
        enable  PROJECT|--all [--json]    Set daemon.enabled: true in
                                          <project>/.hive-state/config.yml.
                                          --all = every registered project;
                                          --json emits hive-daemon-enroll.v1.
        disable PROJECT|--all [--json]    Set daemon.enabled: false there.
        clear-hold PROJECT [SLUG]         Clear the persisted dropped-project
                                          hold, or only SLUG's quarantine.
                                          The daemon must be stopped first.
        queue [list|show <id>|prune]      Inspect the dispatch-request queue
                                          the bot writes and the daemon
                                          consumes. `list` (default) shows
                                          pending requests with age + verb;
                                          `show <id>` dumps one request;
                                          `prune` removes expired/malformed
                                          files. --json emits
                                          hive-daemon-queue.v1.

      The daemon polls an internal task-graph projection periodically and dispatches
      workflow verbs (`hive plan` / `develop` / `review` / `pr`) on tasks
      ready to advance, plus auto-archives the finalize stage after PR merge (gated on
      `gh pr view --json state`). Stops at human-input gates (waiting
      markers, recovery markers).

      Per-project enrollment is asked at `hive init` (default Y) for new
      projects; for projects that pre-date the daemon, run
      `hive daemon enable <project>` (or `--all`).

      Exit codes: 0 success; 1 daemon-not-running — `reload` exits 1 when
      no daemon is up (caller MUST start one first); `stop` is idempotent
      and exits 0 in the same condition (re-running stop is always safe);
      `status` exits 1 to make it scriptable as a precondition probe.
      64 (USAGE) for `enable`/`disable` against an
      unknown project, missing PROJECT, conflicting PROJECT+--all, or an
      uninitialised project; 70 (SOFTWARE) for uncategorised internal
      errors; 75 (TEMPFAIL) when `start` finds an existing live daemon;
      78 (CONFIG) when `enable`/`disable` reads malformed config.yml or
      rejects an inline-flow / non-2-space-indented `daemon:` block.

      `queue` exit codes: `list` and `prune` exit 0; `show <id>` exits 0
      when the request is found and 1 when it isn't; any `queue` action
      exits 64 (USAGE) on an unknown action or a missing `show` REQUEST_ID,
      and 70 (SOFTWARE) on an internal IO/parse error (the `--json`
      hive-daemon-queue.v1 error envelope carries the same `error_kind`).

      See `wiki/commands/daemon.md`, `wiki/operating.md`, and ADR-024.
    DESC
    option :detach, type: :boolean, default: false, desc: "fork to background after start"
    option :dry_run, type: :boolean, default: false,
                     desc: "log dispatch decisions without spawning real children"
    option :all, type: :boolean, default: false,
                 desc: "for enable/disable: apply to every registered project"
    option :force, type: :boolean, default: false,
                   desc: "for install: overwrite an existing unit (saves <path>.bak)"
    option :timeout, type: :numeric,
                     desc: "for quiesce/resume: finite positive overall deadline (default 600s)"
    option :once, type: :boolean, default: false,
                  desc: "run one project-scoped dispatch pass and emit hive-one-shot.v1"
    def daemon(subcommand = nil, *targets)
      require "hive/commands/daemon"
      if options[:once]
        if Hive::Commands::Daemon::VALID_SUBCOMMANDS.include?(subcommand.to_s)
          raise Hive::InvalidTaskPath,
                "hive daemon: --once is a mode, not a modifier for #{subcommand.inspect}"
        end
        if targets.length > 1 || (subcommand && targets.any?)
          raise Hive::InvalidTaskPath,
                "hive daemon --once: expected exactly one PROJECT"
        end
        if options[:detach] || options[:all] || options[:force] || options[:timeout]
          raise Hive::InvalidTaskPath,
                "hive daemon --once: --detach, --all, --force, and --timeout are incompatible"
        end
        target = targets.first || subcommand
        result = Hive::Commands::Daemon.new(
          nil, target, dry_run: options[:dry_run], json: options[:json], once: true
        ).call
        finish_one_shot(result)
        return result
      end
      # Argv-shape errors raise BEFORE Hive::Commands::Daemon.new, so
      # call_with_envelope inside the command can't catch them. Emit
      # the hive-daemon-enroll ErrorPayload inline under --json so
      # agents get the same structured envelope as in-command failures.
      if subcommand.nil?
        emit_daemon_argv_error(
          subcommand: nil,
          message: "hive daemon: missing SUBCOMMAND " \
                   "(expected: #{Hive::Commands::Daemon::VALID_SUBCOMMANDS.join(', ')})",
          error_kind: Hive::Schemas::EnrollErrorKind::MISSING_PROJECT
        )
      end
      # `queue` and `clear-hold` take up to two positionals (e.g.
      # `queue show <id>`, `clear-hold PROJECT SLUG`); `quiesce` and `resume`
      # take none; every other subcommand takes at most one (PROJECT or --all).
      max_targets = if %w[queue clear-hold].include?(subcommand)
        2
      elsif %w[quiesce resume].include?(subcommand)
        0
      else
        1
      end
      if targets.length > max_targets
        message = if subcommand == "queue"
          "hive daemon queue: too many positional arguments #{targets.inspect}; " \
            "expected `queue [list|show <id>|prune]`"
        elsif %w[quiesce resume].include?(subcommand)
          "hive daemon #{subcommand}: unexpected positional arguments " \
            "#{targets.inspect}; this command takes no PROJECT"
        elsif subcommand == "clear-hold"
          "hive daemon clear-hold: too many positional arguments #{targets.inspect}; " \
            "expected `clear-hold PROJECT [SLUG]`"
        else
          "hive daemon #{subcommand}: too many positional arguments " \
            "#{targets.inspect}; expected exactly one PROJECT (or --all)"
        end
        if subcommand == "queue"
          emit_daemon_queue_argv_error(action: targets.first, message: message)
        elsif %w[quiesce resume].include?(subcommand)
          emit_daemon_lifecycle_argv_error(action: subcommand, message: message)
        else
          emit_daemon_argv_error(
            subcommand: subcommand,
            message: message,
            error_kind: Hive::Schemas::EnrollErrorKind::PROJECT_AND_ALL
          )
        end
      end
      if options[:force] && subcommand != "install"
        emit_daemon_argv_error(
          subcommand: subcommand,
          message: "hive daemon #{subcommand}: --force only applies to `install`; " \
                   "drop it or use `hive daemon install --force`",
          error_kind: Hive::Schemas::EnrollErrorKind::WRONG_SUBCOMMAND_FLAG
        )
      end
      if options[:timeout] && !%w[quiesce resume].include?(subcommand)
        emit_daemon_argv_error(
          subcommand: subcommand,
          message: "hive daemon #{subcommand}: --timeout only applies to `quiesce` or `resume`",
          error_kind: Hive::Schemas::EnrollErrorKind::WRONG_SUBCOMMAND_FLAG
        )
      end
      Hive::Commands::Daemon.new(
        subcommand, targets.first,
        detach: options[:detach],
        dry_run: options[:dry_run],
        all: options[:all],
        json: options[:json],
        force: options[:force],
        timeout: options[:timeout],
        queue_args: targets
      ).call
    end

    no_commands do
      def finish_one_shot(result)
        return result unless result.respond_to?(:exit_code) && result.exit_code != Hive::ExitCodes::SUCCESS

        raise Hive::OneShot::Result::ReportedError, result
      end

      # Emit a hive-daemon-enroll ErrorPayload to stdout when --json is
      # set, then raise so the bin/hive top-level rescue maps to the
      # right exit code. UsageError carries the closed error_kind so
      # the envelope matches every other --json failure on this surface.
      def emit_daemon_argv_error(subcommand:, message:, error_kind:)
        require "hive/commands/daemon"
        require "json"
        error = Hive::Commands::Daemon::UsageError.new(message, error_kind: error_kind)
        if options[:json]
          payload = Hive::Schemas::ErrorEnvelope.build(
            schema: "hive-daemon-enroll",
            error: error,
            error_kind: error_kind
          )
          begin
            puts JSON.generate(payload)
          rescue Errno::EPIPE, JSON::GeneratorError
            # caller went away or payload not serialisable — fall
            # through to the bare-text rescue path below.
          end
        else
          warn message
        end
        raise error
      end

      def emit_daemon_lifecycle_argv_error(action:, message:)
        require "hive/commands/daemon"
        error = Hive::UsageError.new(message)
        if options[:json]
          puts JSON.generate(Hive::Schemas::ErrorEnvelope.build(
            schema: "hive-daemon-#{action}", error: error, error_kind: "usage",
            extras: {
              "action" => action, "runtime_code" => "usage",
              "next_action" => nil, "details" => {}
            }
          ))
        else
          warn message
        end
        raise error
      end

      # `hive review` raises usage errors from inside the method body: the
      # optional TARGET (so `--pr` can stand alone) and the
      # both/neither-given checks surface as Hive::Error, not the Thor::Error
      # that bin/hive's JSON usage envelope keys on. Emit the same
      # hive-stage-action envelope StageAction emits for `hive review <slug>
      # --json` so every `hive review --json` failure stays symmetric, then
      # raise so bin/hive maps the exit code (and prints the stderr line).
      # AdhocReview and StageAction own their own envelopes, so neither is
      # wrapped by this helper — no double emit.
      def emit_review_usage_error(message)
        require "json"
        error = Hive::InvalidTaskPath.new(message)
        if options[:json]
          payload = Hive::Schemas::ErrorEnvelope.build(
            schema: "hive-stage-action",
            error: error,
            error_kind: "invalid_task_path",
            extras: { "verb" => "review" }
          )
          begin
            puts JSON.generate(payload)
          rescue Errno::EPIPE
            # caller went away — fall through to the bare-text rescue in bin/hive.
          rescue JSON::GeneratorError => e
            # A non-serialisable payload is a bug, not a closed pipe — surface
            # it rather than hide it (the bare-text rescue in bin/hive still
            # carries the failure for the exit code + stderr line).
            warn "[hive.review] review usage-error envelope was not serialisable: #{e.class}: #{e.message}"
          end
        end
        raise error
      end

      def emit_daemon_queue_argv_error(action:, message:)
        require "hive/commands/daemon"
        require "json"
        if options[:json]
          puts JSON.generate(
            "schema" => "hive-daemon-queue",
            "schema_version" => Hive::Schemas::SCHEMA_VERSIONS.fetch("hive-daemon-queue"),
            "ok" => false,
            "action" => action,
            "error_kind" => "invalid_arguments",
            "message" => message
          )
        else
          warn message
        end
        raise Hive::InvalidTaskPath, message
      end

      def emit_bot_argv_error(message:, error_kind:)
        require "hive/commands/bot"
        require "json"
        error = Hive::InvalidTaskPath.new(message)
        if options[:json]
          payload = Hive::Commands::Bot.json_usage_error_payload(
            error: error,
            error_kind: error_kind
          )
          begin
            puts JSON.generate(payload)
          rescue Errno::EPIPE, JSON::GeneratorError
            nil
          end
        end
        raise error
      end
    end

    desc "bot SUBCOMMAND", "Manage the Telegram bot (start / stop / status / reload / tail / install)"
    long_desc <<~DESC
      Subcommands:
        start [--foreground] [--dry-run]  Run the Telegram long-poll bot in the background.
                                          Use --foreground for systemd/launchd/debugging.
        stop [--json]                     Send SIGTERM to the running bot.
                                          --json emits hive-bot-stop.v1.
        status [--json]                   Show running / not-running.
                                          --json emits hive-bot-status.v1.
        reload [--json]                   Send SIGHUP to reload bot config.
                                          --json emits hive-bot-reload.v1.
        tail                              Stream bot.log.
        install [--force] [--json]        (Re)write the platform-native unit
                                          file and enable autostart. Without
                                          --force, refuses to overwrite a
                                          pre-existing unit and exits 64
                                          (USAGE). With --force, saves the
                                          previous file to a timestamped
                                          <path>.bak-<UTC-stamp> (never
                                          overwritten) and restarts the
                                          running bot. Autostart is opt-in:
                                          `hive install` never touches it.
                                          --json emits hive-bot-install.v1;
                                          branch on its `outcome`
                                          (written/upgraded/unchanged/
                                          unsupported/drifted/failed) rather
                                          than parsing prose — on `drifted`,
                                          re-run with --force.

      The bot reads the global `bot:` block from ~/.config/hive/config.yml.
      Its Telegram token comes only from HIVE_TELEGRAM_BOT_TOKEN. Incoming
      updates from chat IDs outside bot.chat_id_allowlist are ignored.

      Exit codes: 0 success; 1 bot-not-running for status/reload; 64 usage
      (also `install` drift without --force — retry with --force); 70
      internal error (also `install` service-manager failure); 75 TEMPFAIL
      when start finds a live bot; 78 CONFIG when runtime config or
      HIVE_TELEGRAM_BOT_TOKEN is missing.
    DESC
    option :foreground, type: :boolean, default: false,
                        desc: "run in the foreground instead of backgrounding"
    option :detach, type: :boolean, default: false, hide: true,
                    desc: "deprecated; start already backgrounds by default"
    option :dry_run, type: :boolean, default: false,
                     desc: "log/send would-be actions without spawning child commands"
    option :force, type: :boolean, default: false,
                   desc: "for install: overwrite an existing unit (saves <path>.bak)"
    def bot(subcommand = nil)
      require "hive/commands/bot"
      if options[:foreground] && options[:detach]
        emit_bot_argv_error(
          message: "hive bot start: --detach is the default; do not combine it with --foreground",
          error_kind: "wrong_subcommand_flag"
        )
      end
      if options[:force] && subcommand != "install"
        emit_bot_argv_error(
          message: "hive bot #{subcommand}: --force only applies to `install`; " \
                   "drop it or use `hive bot install --force`",
          error_kind: "wrong_subcommand_flag"
        )
      end

      Hive::Commands::Bot.new(
        subcommand,
        foreground: options[:foreground],
        dry_run: options[:dry_run],
        json: options[:json],
        force: options[:force]
      ).call
    end

    desc "pairing SUBCOMMAND", "Approve Telegram pairing requests (list / approve)"
    long_desc <<~DESC
      Subcommands:
        list [--json]                         Show pending Telegram pairing requests.
                                              --json emits hive-pairing-list.v1.
        approve telegram <CODE> [--json]      Approve a pending Telegram pairing code.
                                              The platform argument is the fixed
                                              literal `telegram`.
                                              --json emits hive-pairing-approve.v1.

      Pairing requests are created when an unknown Telegram DM sends /start and
      bot.pairing_enabled is true. Approval appends the chat_id to the global
      bot.chat_id_allowlist, requests a live bot reload when a live bot PID is
      present, and queues an approval DM for the running bot to send.

      Exit codes: 0 success; 64 invalid arguments; 78 bad global bot config;
      1 is a catch-all for every other failure (unknown/expired code, but also
      a failed approval-notice write, an unreadable pairing store, or an
      internal error). With --json, branch on the `error_kind` field — not the
      exit code — to tell these apart (e.g. `unknown_code`, `expired_code`,
      `notice_write_failed`, `store_read_failed`, `internal_error`).
    DESC
    def pairing(subcommand = nil, *pairing_args)
      require "hive/commands/pairing"
      Hive::Commands::Pairing.new(
        subcommand,
        args: pairing_args,
        json: options[:json]
      ).call
    end

    desc "web [SUBCOMMAND]", "Run or manage the hive web UI"
    option :bind, type: :string, desc: "override web.bind"
    option :port, type: :numeric, desc: "override web.port"
    option :no_bootstrap, type: :boolean, default: false, desc: "do not install or refresh the managed web app"
    option :unsafe, type: :boolean, default: false, desc: "allow non-loopback bind without configured owner"
    option :allow_public, type: :boolean, default: false, desc: "alias for --unsafe"
    option :force, type: :boolean, default: false,
                   desc: "for install: refresh managed bundle and overwrite differing service unit"
    option :detach, type: :boolean, default: false, desc: "for start: start the managed service instead of foreground Rails"
    option :source_root, type: :string, desc: "for capture/capture-server: exact clean source worktree"
    option :runtime_root, type: :string, desc: "for capture-server: isolated private runtime directory"
    option :lifecycle_token, type: :string, desc: "for capture-server: recorder ownership token"
    option :control_fd, type: :numeric, desc: "for capture-server: inherited lifecycle control file descriptor"
    option :task_folder, type: :string, desc: "for capture: artifacts-stage task folder"
    def web(subcommand = nil)
      if options[:json]
        unless %w[install status capture-server capture].include?(subcommand.to_s)
          require "json"
          require "hive/commands/web"
          message = "hive web has no JSON output for foreground server commands. " \
                    "Use 'hive web status --json' or 'hive status --json'."
          error = Hive::InvalidTaskPath.new(message)
          puts JSON.generate(
            Hive::Schemas::ErrorEnvelope.build(
              schema: "hive-web-status",
              error: error,
              error_kind: "invalid_task_path",
              extras: Hive::Commands::Web.status_error_context(environment: ENV)
            )
          )
          raise error
        end
      end

      require "hive/commands/web"
      # Every option defaults to false/nil, so there is no present-vs-defaulted
      # distinction to preserve — pass them straight through (subcommand is nil
      # for the foreground server, which is the constructor's default).
      Hive::Commands::Web.new(
        subcommand,
        bind: options[:bind],
        port: options[:port],
        no_bootstrap: options[:no_bootstrap],
        unsafe: options[:unsafe] || options[:allow_public],
        force: options[:force],
        json: options[:json],
        detach: options[:detach],
        source_root: options[:source_root],
        runtime_root: options[:runtime_root],
        lifecycle_token: options[:lifecycle_token],
        control_fd: options[:control_fd],
        task_folder: options[:task_folder]
      ).call
    end

    desc "tui", "Open the live, keystroke-driven dashboard for every active task"
    long_desc <<~DESC
      Opens a full-screen Charm bubbletea + lipgloss dashboard over `hive status`.
      Polls the same data source at 1Hz, groups rows by action label, and
      dispatches every workflow verb (`brainstorm` / `plan` / `develop` /
      `review` / `pr` / `archive`) as a fresh subprocess on a single
      keystroke. `?` inside the TUI opens the full per-mode keybinding
      cheatsheet; `q` quits.

      Modes (each with its own keymap):

        grid (default)
          b/p/d/r/P/F/a dispatch hive brainstorm/plan/develop/review/open-pr/finalize/archive
          j/k or Down/Up cursor up/down (jumps across projects at edges)
          Enter         contextual: agent_running opens log tail,
                        recoverable errors rerun, ready_* dispatches
          o             open the focused task folder in $EDITOR for browse-only inspection
          s             steer the focused task manually in the configured dev agent;
                        marks MANUAL_STEERING and archives it on agent exit
          n             open the new-idea prompt
          /             open the slug-filter prompt
          1-9           scope to the Nth registered project; 0 clears scope
          ?             open this help overlay
          q             quit

        log_tail (entered via Enter on agent_running / error rows)
          q / Esc       back to grid

        filter (entered via /)
          printable     append to the buffer
          Backspace     delete one char
          Enter         commit the typed buffer as the active filter
          Esc           cancel and clear the buffer (preserves any prior filter)

      Human-only — `hive tui --json` is rejected with EX_USAGE (64).
      Agent-callable surfaces stay JSON via `hive status` and the
      typed verbs.

      See `wiki/commands/tui.md` for modes, bindings, and limits.
    DESC
    def tui
      if options[:json]
        require "json"
        message = "hive tui has no JSON output (it is human-only). " \
                  "Use 'hive status --json' for current liveness or " \
                  "'hive status --operational --json' for workflow state."
        # TUI does not have a registered hive-* schema; emit an envelope with the
        # standard error fields except `schema` so JSON consumers see structured
        # error data without a SCHEMA_VERSIONS bump.
        puts JSON.generate(
          "ok" => false,
          "error_class" => "InvalidTaskPath",
          # Match the error_kind value other InvalidTaskPath emit
          # sites use across the CLI (markers/findings/run/etc.) so
          # JSON consumers can switch on a single canonical value
          # rather than special-casing TUI's previous "unsupported_flag".
          "error_kind" => "invalid_task_path",
          "exit_code" => Hive::ExitCodes::USAGE,
          "message" => message
        )
        raise Hive::InvalidTaskPath, message
      end

      require "hive/tui"
      Hive::Tui.run
    end

    desc "metrics SUBCOMMAND", "Report metrics across registered projects (rollback-rate)"
    long_desc <<~DESC
      Subcommands:
        rollback-rate    Fraction of hive fix-agent commits later reverted.

      A high rollback rate signals the triage bias is too courageous for the
      project; a low rate validates the autonomous loop. Trailers emitted by
      fix-prompt / ci-fix-prompt templates (Hive-Fix-Pass, Hive-Triage-Bias,
      Hive-Fix-Phase) are the source of truth for what counts as a fix-agent
      commit.

      Examples:
        hive metrics rollback-rate
        hive metrics rollback-rate --days 30 --project writero --json

      --project NAME matches the 'name' field of a registered project (see
      hive status).
      --days N is a positive integer count of calendar days; the command
      walks 'git log --since="N days ago"'.

      Exit codes: 0 success; 64 unknown subcommand or project; 70 git failure.
    DESC
    option :days, type: :numeric, desc: "limit window to commits within N days"
    option :project, type: :string, desc: "scope to one registered project"
    def metrics(subcommand = "rollback-rate")
      require "hive/commands/metrics"
      Hive::Commands::Metrics.new(
        subcommand,
        days: options[:days],
        project: options[:project],
        json: options[:json]
      ).call
    end

    no_commands do
      def validate_digest_action_options!(action)
        allowed = {
          nil => %i[date project open_web],
          "refresh" => %i[date],
          "send" => %i[date retry],
          "prune" => %i[before dry_run yes]
        }.fetch(action)
        supplied = %i[date project open_web before dry_run yes retry].select do |key|
          value = options[key]
          value == true || (!value.nil? && value != false && !value.to_s.empty?)
        end
        invalid = supplied - allowed
        return if invalid.empty?

        label = action || "read"
        error = Hive::UsageError.new(
          "hive digest #{label} does not accept #{invalid.map { |key| "--#{key.to_s.tr('_', '-')}" }.join(', ')}"
        )
        if options[:json]
          schema = {
            nil => "hive-digest", "refresh" => "hive-digest-refresh",
            "send" => "hive-digest-send", "prune" => "hive-digest-prune"
          }.fetch(action)
          puts JSON.generate(
            Hive::Schemas::ErrorEnvelope.build(
              schema: schema, error: error, error_kind: "usage"
            )
          )
        end
        raise error
      end

      def closure_options?
        options[:reason] || options[:evidence] || options[:successor] || options[:attestation]
      end

      def close_task_interactively(target)
        if options[:idempotency_key]
          if closure_json_preview?
            raise Hive::UsageError,
                  "--idempotency-key applies to confirmed archive closure, not read-only JSON preview; " \
                  "add --yes to apply the closure"
          end
          require "hive/command_operation"
          result = Hive::CommandOperation.new(
            key: options[:idempotency_key], command: "archive", mode: "target",
            target: target,
            request: {
              "from" => options[:from], "project" => options[:project],
              "reason" => options[:reason],
              "evidence_sha256" => Array(options[:evidence]).map {
                |value| ::Digest::SHA256.hexdigest(value.to_s)
              },
              "successor" => options[:successor],
              "attestation_sha256" => options[:attestation] &&
                ::Digest::SHA256.hexdigest(options[:attestation].to_s)
            },
            project_roots: lambda {
              Hive::CommandOperation.registered_project_roots(
                target: target, project: options[:project]
              )
            },
            project_root: -> { resolve_closure_task(target).project_root },
            json: true, structured: true, display_json: false,
            retry_horizon_expires_at: options[:retry_horizon_expires_at]
          ).call { close_task_interactively_unwrapped(target, emit_success: false) }
          emit_closure_success(result)
          return result
        end
        close_task_interactively_unwrapped(target, emit_success: true)
      end

      def close_task_interactively_unwrapped(target, emit_success:)
        require "hive/task_closure"
        require "hive/task_resolver"
        unless options[:json] || options[:yes] || $stdin.tty?
          raise Hive::TaskClosure::Unauthorized,
                "evidence closure needs confirmation: answer the y/N prompt or pass --yes"
        end
        task = resolve_closure_task(target)
        project = options[:project] || Hive::Config.registered_projects.find do |entry|
          File.expand_path(entry.fetch("path")) == task.project_root
        end&.fetch("name")
        raise Hive::TaskClosure::Unauthorized, "task is not in a registered project" unless project

        input = {
          "reason" => options[:reason],
          "evidence" => Array(options[:evidence]),
          "successor" => options[:successor],
          "attestation" => options[:attestation]
        }
        preview = Hive::TaskClosure.preview(task: task, project: project, input: input)
        if closure_json_preview?
          require "hive/task_closure_result"
          payload = Hive::TaskClosureResult.preview(
            preview.to_h, next_command: (closure_apply_command(target) if preview.valid?)
          )
          emit_closure_json(payload)
          return payload
        end
        if options[:json]
          # `--json --yes` prints one result document; a failure carries this.
          @closure_preview = preview.to_h
        else
          puts JSON.pretty_generate(preview.to_h)
          preview.blockers.each { |entry| puts Hive::TaskClosure.format_diagnostic(entry) }
        end
        unless preview.valid?
          raise Hive::TaskClosure::VerificationFailed,
                "closure preview failed; correct its field errors and blockers"
        end

        unless options[:yes]
          $stdout.print "Archive #{task.slug} as #{options[:reason]}? [y/N] "
          $stdout.flush
          unless %w[y yes].include?($stdin.gets.to_s.strip.downcase)
            raise Hive::TaskClosure::Unauthorized, "closure not confirmed; task left active"
          end
        end
        operator = ENV["USER"].to_s.strip
        operator = "local-operator" if operator.empty?
        receipt = Hive::TaskClosure.confirm!(
          task: task, project: project, input: input,
          preview_digest: preview.preview_digest,
          operator: operator, channel: "cli", authorized: true
        )
        emit_closure_success(receipt, slug: task.slug) if emit_success
        receipt
      end

      def resolve_closure_task(target)
        require "hive/task_resolver"
        Hive::TaskResolver.new(
          target, project_filter: options[:project], stage_filter: options[:from]
        ).resolve
      end

      # `--json` alone previews; `--json --yes` applies (see `hive help archive`).
      def closure_json_preview?
        options[:json] && !options[:yes]
      end

      def closure_apply_command(target)
        require "shellwords"
        argv = [ "hive", "archive", target ]
        argv.push("--reason", options[:reason]) if options[:reason]
        argv.push("--evidence", *options[:evidence]) if Array(options[:evidence]).any?
        { "--successor" => :successor, "--attestation" => :attestation,
          "--project" => :project, "--from" => :from }.each do |flag, key|
          argv.push(flag, options[key]) if options[key]
        end
        Shellwords.join(argv.push("--yes", "--json"))
      end

      def emit_closure_json(payload)
        puts JSON.generate(payload)
        @closure_json_emitted = true
      end

      # Every closure JSON invocation ends with exactly one stdout document,
      # failures included. Human mode keeps bin/hive's stderr-only rendering.
      def with_closure_json_errors
        yield
      rescue Hive::Error => error
        emit_closure_failure(error) if options[:json]
        raise
      rescue StandardError => error
        raise unless options[:json]

        wrapped = Hive::InternalError.wrap(error)
        emit_closure_failure(wrapped)
        raise wrapped
      end

      def emit_closure_failure(error)
        return if @closure_json_emitted

        require "hive/task_closure_result"
        mode = options[:yes] ? Hive::TaskClosureResult::APPLY : Hive::TaskClosureResult::PREVIEW
        emit_closure_json(Hive::TaskClosureResult.failed(error, mode: mode, preview: @closure_preview))
      rescue Errno::EPIPE, JSON::GeneratorError
        nil
      end

      def emit_closure_success(receipt, slug: nil)
        if options[:json]
          require "hive/task_closure_result"
          return emit_closure_json(Hive::TaskClosureResult.applied(receipt))
        end

        slug ||= receipt.dig("task", "slug") || receipt["task_slug"] || "task"
        puts "hive: archived #{slug} as #{receipt.fetch('reason')}"
        puts "  receipt: #{receipt.fetch('receipt_digest')}"
        if (command_receipt = receipt["command_receipt"])
          puts "  command receipt: #{command_receipt.fetch('id')} generation " \
               "#{command_receipt.fetch('generation')} (#{command_receipt.fetch('state')})"
        end
      end

      def run_stage_action(verb, target)
        require "hive/commands/stage_action"
        kwargs = {
          project: options[:project],
          from: options[:from],
          json: options[:json]
        }
        kwargs[:idempotency_key] = options[:idempotency_key] if options[:idempotency_key]
        kwargs[:retry_horizon_expires_at] = options[:retry_horizon_expires_at] if options[:retry_horizon_expires_at]

        Hive::Commands::StageAction.new(
          verb,
          target,
          **kwargs,
          durable: true
        ).call
      end

      def validate_retry_horizon_key!
        if options[:retry_horizon_expires_at] && !options[:idempotency_key]
          raise Hive::UsageError, "--retry-horizon-expires-at requires --idempotency-key"
        end
      end
    end
  end
end
