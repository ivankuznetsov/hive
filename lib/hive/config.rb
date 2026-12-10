require "yaml"
require "fileutils"
require "securerandom"
require "digest"
require "time"
require "pathname"
require "set"
require "json"
require "hive/agent_profiles"
require "hive/attempts/memory_limit"
require "hive/babysitter/interval"
require "hive/permission_scope"
require "hive/paths"
require "hive/repository_identity"
require "hive/model_routing"
require "hive/plan_review"
require "hive/plan_review/finding"
require "hive/provider_routing"
require "hive/screenote/oauth_client"
require "hive/conditions/migration"
require "hive/warnings"
require "hive/proposals/config_validator"
require "tzinfo"

module Hive
  module Config
    PROJECT_UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i
    DEFAULTS = {
      "hive_state_path" => ".hive-state",
      "worktree_root" => nil,
      "default_branch" => nil,
      "default_workflow" => "coding",
      "honeycomb" => {
        "repository" => "ivankuznetsov/honeycomb",
        "base_branch" => "main"
      },
      "dependency_gate_stage" => "8-finalize", # coding-scoped: default dependency gate is the coding finalize stage
      # Durable task-attempt timers are top-level because a detached wrapper
      # enforces them even when no daemon exists.
      "attempt_heartbeat_sec" => 5,
      "attempt_stale_sec" => 30,
      "attempt_launch_timeout_sec" => 30,
      "attempt_first_heartbeat_timeout_sec" => 30,
      "attempt_bookkeeping_timeout_sec" => 30,
      # Tag every Podman container an attempt creates with
      # `hive.attempt=<id>` and remove it when the attempt ends. Set false for
      # projects that keep containers across attempts on purpose; they get
      # neither the tag nor the reap. See Hive::Attempts::ContainerReaper.
      "attempt_reap_containers" => true,
      "project_name" => nil,
      # Project-wide default for per-stage permission scoping. "yolo"
      # preserves today's launch behavior; narrower scopes are opt-in.
      "permissions" => Hive::PermissionScope::YOLO,
      # Hive-owned MCP grants (plan 2026-10-15-001). Servers are defined only
      # in the global catalog (`mcp.servers` in the XDG config.yml); a project
      # grants catalog names with `mcp.use` and a stage block's own `mcp.use`
      # replaces that grant. `inherit_user: true` restores each agent CLI's
      # personal MCP config. Hive::Mcp::Settings resolves the effective policy.
      "mcp" => {
        "inherit_user" => false,
        "use" => []
      },
      "command_receipts" => {
        "keyed_intake_enabled" => false,
        "nonterminal_limit" => 1_000,
        "concurrency_limit" => 32,
        "byte_admission_limit" => 67_108_864,
        "staffing" => {
          "operator_count" => 1,
          "response_business_days" => 1,
          "minutes_per_namespace_per_day" => nil
        }
      },
      "claude" => {
        "permission_mode" => "bypassPermissions",
        # Model + reasoning effort for hive-launched claude sessions.
        # "default" is a live Claude Code alias tracking ITS recommended
        # model (Opus-class today) — no hardcoded model name, and pipeline
        # runs stop inheriting the operator's interactive (often pricier)
        # selection. "inherit" (or blank) omits the flag entirely. Any other
        # value passes through verbatim — model aliases and effort tiers are
        # Claude Code's vocabulary and change without notice.
        "model" => "default",
        # "default" omits --effort: the session keeps Claude Code's own
        # default tier (high today).
        "effort" => "default"
      },
      # Budget and timeout caps are GENEROUS sanity caps for runaway agents,
      # not cost targets. Most tasks finish well within them; a stuck loop
      # still gets cut off. Bumped ~5x from the original conservative values
      # in plan 2026-05-04-001 (per ADR-023). The deprecated `execute_review`
      # key was dropped here — 6-review owns reviewer budgets per ADR-014, so
      # nothing reads it. Existing project configs that still set it survive
      # via deep-merge but the key is no longer rendered for fresh projects.
      "budget_usd" => {
        "brainstorm" => 50,
        "plan" => 100,
        "execute_implementation" => 500,
        "open_pr" => 50,
        "artifacts" => 100,
        "finalize" => 50,
        "review_ci" => 100,
        "review_triage" => 75,
        "review_fix" => 500,
        "review_browser" => 100,
        "patrol" => 100
      },
      "timeout_sec" => {
        "brainstorm" => 1800,
        "plan" => 3600,
        "execute_implementation" => 14400,
        "open_pr" => 1800,
        "artifacts" => 3600,
        "finalize" => 1800,
        "review_ci" => 3600,
        "review_triage" => 1800,
        "review_fix" => 14400,
        "review_browser" => 3600,
        "patrol" => 3600
      },
      # Stage-level agents remain for independently owned stages. Execute is
      # captured once per generation; open_pr plus review ci/fix intentionally
      # omit identity defaults so the persisted owner applies. Triage,
      # browser-test, and reviewer identities remain independent. The recommended-default
      # for execute is `codex` only at the rendered-template level, not in
      # DEFAULTS itself, to avoid silently flipping the implementer for old
      # projects on next load.
      # The `skill` field per stage names the slash-command the agent
      # is told to invoke inside its prompt. Per-project overrides via
      # `<stage>.skill` in config.yml pick a different skill without
      # touching templates/. When the field is absent, stage runners use
      # `stage_skill` below so agent-specific defaults can follow each
      # CLI's installed skill names.
      "brainstorm" => {
        "agent" => "claude",
        "skill" => "/ce-brainstorm"
      },
      "plan" => {
        "agent" => "claude",
        "skill_by_agent" => {
          "claude" => "/plan",
          "codex" => "/llm-wiki:wiki-plan",
          "pi" => "/llm-wiki:wiki-plan",
          "opencode" => "/ce-plan",
          "muse" => "/ce-plan",
          "agy" => "/ce-plan",
          "default" => "/llm-wiki:wiki-plan"
        }
      },
      "plan_review" => {
        "enabled" => true,
        "classifier_version" => Hive::PlanReview::CLASSIFIER_VERSION,
        "minimum_level" => "skip",
        "coding" => { "minimum_level" => "skip" },
        "skip" => { "max_files" => 5, "max_bytes" => 262_144 },
        "protected_paths" => [
          ".github/workflows/**", "config/**", "db/migrate/**", "packaging/**",
          "Gemfile", "Gemfile.lock", "hive.gemspec", "install.sh"
        ],
        # 900s killed real reviews mid-thought: a reviewer reading a 33KB plan
        # was cut off and recorded as exit_code=1, which reads like a defect in
        # the reviewer rather than our own stopwatch. This cap exists to stop a
        # runaway agent, not to bound how long legitimate review may take.
        "attempts" => { "max_transient" => 2, "timeout_sec" => 1800 },
        "coverage" => { "required" => %w[whole_document adversarial], "optional" => [] },
        # The adversarial plan lens runs only at or above this effective
        # level (standard|mandatory). At lower levels the review needs only
        # whole-document coverage; adversarial plan findings mostly grew
        # plans without changing code-review outcomes.
        "adversarial_min_level" => "mandatory",
        # Planner revision rounds after verification, per effective level.
        "max_revision_rounds" => { "standard" => 1, "mandatory" => 3 },
        "adapter" => "ce_doc_review",
        "reviewers" => {
          "primary" => "plan_review",
          "adversarial" => "plan_review_adversarial",
          "verification" => "plan_review_verification"
        },
        "routes" => {
          "primary" => {
            "agent" => "codex", "model" => "gpt-5.6-sol", "family" => "openai",
            "effort" => "high", "route" => "native_codex"
          },
          "adversarial" => {
            "agent" => "grok", "model" => "grok-4.6", "family" => "grok",
            "effort" => "high", "route" => "native_grok_build"
          },
          "verification" => {
            "agent" => "codex", "model" => "gpt-5.6-sol", "family" => "openai",
            "effort" => "high", "route" => "native_codex"
          },
          "fallbacks" => []
        },
        "approval_policies" => []
      },
      "execute" => { "agent" => "claude" },
      "conditions" => {
        "authority" => "markers",
        "stages" => {}
      },
      "open_pr" => {},
      "verify" => {
        "mode" => "auto",
        "path" => ".hive/verify/run",
        "launch_timeout_sec" => 120
      },
      "artifacts" => {
        "agent" => "claude",
        "evidence" => {
          "max_recaptures" => 2,
          "inference" => { "permissions" => "read-only" },
          # Producer writes are controller-scoped at run time to the active
          # generation workspace. Projects cannot weaken that boundary.
          "producer" => { "agent" => "codex" },
          "reviewer" => {
            "permissions" => "read-only",
            "capabilities" => {
              "proof_kinds" => %w[screenshot video terminal document],
              "temporal_video" => true
            }
          }
        },
        # Legacy providers can supply media for a verified runtime.
        "capture" => { "provider" => nil }
      },
      "finalize" => { "agent" => "claude" },
      # Opt-in substitute agent for the implementation stages (execute,
      # open_pr, artifacts, finalize) whose primary provider hits a classified
      # usage/credit limit. Same shape and rules as `review.limit_fallback`;
      # the substitution holds for the attempt that made it only, and the
      # task's pinned implementation identity is never rewritten. Disabled by
      # default: no substitution ever happens unless `enabled: true`.
      "implementation" => {
        "limit_fallback" => {
          "enabled" => false,
          "min_wait_sec" => 3600,
          "agents" => {}
        }
      },
      # Per-CLI agent profiles. Each project may override `bin`,
      # `env_override`, or `min_version` to pin to a different binary or
      # version. Adding a new top-level profile is not yet supported here
      # — register custom profiles in Ruby via Hive::AgentProfiles.register.
      "agents" => {
        "claude" => {
          "bin" => "claude",
          "env_override" => "HIVE_CLAUDE_BIN",
          "min_version" => "2.1.118"
        },
        "codex" => {
          "bin" => "codex",
          "env_override" => "HIVE_CODEX_BIN",
          "min_version" => "0.125.0"
        },
        "pi" => {
          "bin" => "pi",
          "env_override" => "HIVE_PI_BIN",
          # 1.0.4 added `--no-mcp`, which Hive passes on every Pi launch.
          "min_version" => "1.0.4"
        },
        "grok" => {
          "bin" => "grok",
          "env_override" => "HIVE_GROK_BIN",
          "min_version" => "0.2.90"
        },
        "opencode" => {
          "bin" => "opencode",
          "env_override" => "HIVE_OPENCODE_BIN",
          "min_version" => "1.18.16",
          "credential_env" => [],
          "plugins" => []
        },
        "muse" => {
          "bin" => "muse",
          "env_override" => "HIVE_MUSE_BIN",
          "min_version" => "1.4.14"
        },
        "agy" => {
          "bin" => "agy",
          "env_override" => "HIVE_AGY_BIN",
          "min_version" => "1.5.17"
        }
      },
      # Configuration for the 6-review stage's autonomous loop. Each role
      # (ci, reviewers, triage, fix, browser_test) takes an `agent` profile
      # name (must resolve via Hive::AgentProfiles.lookup) and an optional
      # `prompt_template` path under templates/.
      #
      # `reviewers` is an Array; the deep-merge rule REPLACES it wholesale
      # when a project sets it (the alternative — per-element merge — has
      # ambiguous semantics for ordered lists). Hive's recommended set ships
      # in templates/project_config.yml.erb (live, not commented), so a
      # fresh `hive init` produces a populated config.
      "review" => {
        "ci" => {
          "command" => nil,
          "max_attempts" => 3,
          "prompt_template" => "ci_fix_prompt.md.erb"
        },
        "reviewers" => [],
        # Ad-hoc PR reviews (`hive review --pr N`). `reviewers` is a load-bearing
        # tri-state: nil (the default) INHERITS `review.reviewers`, while an
        # explicit `[]` runs ZERO reviewers. An operator who sets `[]` expecting
        # "inherit" gets a silently unreviewed PR — use nil/omit to inherit.
        # `fix` gates whether the fix agent runs + auto-commits on ad-hoc tasks
        # (default false: review-only).
        "adhoc" => {
          "reviewers" => nil,
          "fix" => false
        },
        # Opt-in substitute agent for review roles (reviewers, triage, fix,
        # CI fix) whose primary provider hits a classified usage/credit
        # limit. `agents` maps a primary profile to its fallback profile;
        # `min_wait_sec` skips the fallback when the provider's explicit
        # reset hint is sooner than that. Disabled by default: no
        # substitution ever happens unless `enabled: true`.
        "limit_fallback" => {
          "enabled" => false,
          "min_wait_sec" => 3600,
          "agents" => {}
        },
        "triage" => {
          "enabled" => true,
          "agent" => "claude",
          "bias" => "courageous",
          "prompt_template" => nil,
          "custom_prompt" => nil
        },
        "fix" => {
          "prompt_template" => "fix_prompt.md.erb",
          "auto_commit" => {
            "sign_policy" => "inherit",
            "scope_check" => {
              "enabled" => true,
              "allowed_paths" => [
                "app/**",
                "app/**/*",
                "lib/**",
                "lib/**/*",
                "src/**",
                "src/**/*",
                "test/**",
                "test/**/*",
                "tests/**",
                "tests/**/*",
                "spec/**",
                "spec/**/*",
                "docs/**",
                "docs/**/*",
                "wiki/**",
                "wiki/**/*",
                # Framework configuration and database definitions are
                # executable product source, not controller configuration.
                # Review findings routinely require routes, initializers,
                # environment policy, migrations, and schema updates. Keep
                # credential-bearing config paths denied below and let the
                # post-fix guardrail inspect the resulting code diff.
                "config/**",
                "config/**/*",
                "db/**",
                "db/**/*",
                # Nested project roots (monorepo layout): a Rails/JS app under
                # `web/` keeps its source in `web/app`, `web/lib`, `web/test`,
                # etc. Mirror the top-level source/test/docs categories under
                # `web/` so the fix-phase auto-commit can land legitimate web
                # changes. Nested framework config/database roots remain an
                # explicit project override rather than a recursive wildcard.
                "web/app/**",
                "web/app/**/*",
                "web/lib/**",
                "web/lib/**/*",
                "web/src/**",
                "web/src/**/*",
                "web/test/**",
                "web/test/**/*",
                "web/tests/**",
                "web/tests/**/*",
                "web/spec/**",
                "web/spec/**/*",
                "web/docs/**",
                "web/docs/**/*",
                "README",
                "README.*",
                "CHANGELOG",
                "CHANGELOG.*",
                "LICENSE",
                "LICENSE.*",
                "Gemfile",
                "*.gemspec",
                "Rakefile",
                "Makefile",
                "package.json",
                "pyproject.toml",
                "requirements.txt",
                "requirements-*.txt",
                "go.mod",
                "Cargo.toml",
                "composer.json",
                "mix.exs"
              ],
              "denied_paths" => [
                ".hive/verify/**",
                ".hive/verify/**/*",
                ".verify/**",
                ".verify/**/*",
                ".git/**",
                ".git/**/*",
                "bin/**",
                "bin/**/*",
                "config/master.key",
                "config/credentials/**",
                "config/credentials/**/*",
                ".github/**",
                ".github/**/*",
                ".gitlab-ci.yml",
                ".gitlab-ci.yaml",
                ".circleci/**",
                ".circleci/**/*",
                "Jenkinsfile",
                "bitbucket-pipelines.yml",
                "bitbucket-pipelines.yaml",
                ".azure-pipelines.yml",
                ".azure-pipelines.yaml",
                ".travis.yml",
                ".env",
                ".env.*",
                "**/.env",
                "**/.env.*",
                "**/secrets.yml",
                "**/secrets.yaml",
                "**/secret.yml",
                "**/secret.yaml",
                "**/credentials.yml",
                "**/credentials.yaml",
                "**/credentials.yml.enc",
                "**/credentials.yaml.enc",
                "**/.npmrc",
                "**/.pypirc",
                "Gemfile.lock",
                "package-lock.json",
                "pnpm-lock.yaml",
                "pnpm-lock.yml",
                "yarn.lock",
                "Cargo.lock",
                "go.sum",
                "poetry.lock",
                "Pipfile.lock",
                "composer.lock",
                "uv.lock",
                "**/Gemfile.lock",
                "**/package-lock.json",
                "**/pnpm-lock.yaml",
                "**/pnpm-lock.yml",
                "**/yarn.lock",
                "**/Cargo.lock",
                "**/go.sum",
                "**/poetry.lock",
                "**/Pipfile.lock",
                "**/composer.lock",
                "**/uv.lock"
              ]
            }
          }
        },
        # Deprecated. New projects drive browser journeys with the verify adapter.
        # Deprecated. Project verification journeys now run in 7-artifacts.
        "browser_test" => {
          "enabled" => false,
          "agent" => "claude",
          "prompt_template" => "browser_test_prompt.md.erb",
          "max_attempts" => 2
        },
        "github_publish" => {
          "enabled" => true,
          "max_attempts" => 2
        },
        # Exact-head hosted checks are a completion invariant, independent of
        # reviewer-comment publication. Set false only for repositories whose
        # PR checks are intentionally managed outside Hive.
        "github_checks" => {
          "enabled" => true
        },
        # Two fix passes plus one verify-only pass. Later passes mostly
        # surfaced new adjacent edge cases rather than real defects, and
        # each fix commit became fresh review surface.
        "max_passes" => 2,
        # From this pass on, only High-severity findings with concrete
        # evidence are fixed; Medium/Low/Nit findings are DEFERRED (see
        # Hive::Stages::Review::Convergence). nil disables the gate.
        "severity_gate_from_pass" => 2,
        # Outer wall-clock budget for the whole reviewers phase. Sized to
        # fit a couple of Claude reviewers each running up to their
        # per-reviewer `timeout_sec` (default 7200s / 2h) — a deep code
        # review legitimately takes 1-2h. Each reviewer is bounded by its
        # own timeout, NOT by an even split of this budget, so this only
        # needs to cover the sum (raise it if you run more reviewers).
        "max_wall_clock_sec" => 28_800
      },
      # Hive daemon settings (ADR-024). The daemon polls
      # Hive's internal task graph, dispatches workflow verbs on tasks the
      # classifier marks safe, and stops only at human-input gates.
      #
      # Per-project `daemon.enabled` is rendered into a project's
      # `.hive-state/config.yml` by `hive init` (TTY prompt, default Y).
      # The `Config::DEFAULTS["daemon"]["enabled"]` value is the LEGACY
      # FALLBACK for projects whose YAML doesn't carry the `daemon:`
      # key at all — same "do not silently flip legacy projects"
      # pattern ADR-023 used for stage agents. Default `false` here
      # means existing projects need an explicit one-line config edit
      # before the daemon will touch them.
      "daemon" => {
        "enabled" => false,
        "autostart" => false,
        "auto_retry" => {
          "enabled" => true
        },
        "poll_interval_sec" => 30,
        "fast_poll_sec" => 1,
        "edit_debounce_sec" => 30,
        "pr_merge_poll_interval_sec" => 300,
        "max_concurrent_runs" => 3,
        "max_concurrent_per_project" => 3,
        "max_runs_per_day_per_project" => 50,
        # Patrol scans (`hive patrol PROJECT`) run on their own budget so a
        # long codex-backed scan never consumes a task-dispatch slot.
        "max_concurrent_patrol_scans" => 1,
        "transient_retry_backoff_sec" => 60,
        "shutdown_grace_sec" => 600,
        # R-02: per-child wall-clock timeout for daemon-spawned `hive`
        # children. `child_timeout_sec` is the default cap (0 disables —
        # children run unbounded, the historical behaviour). Operators can
        # set a project/global cap when they want the daemon to reap genuinely
        # wedged children. `child_verb_timeouts` overrides the default per hive verb
        # (e.g. {"review" => 10800}). `child_kill_grace_sec` is the
        # SIGTERM→SIGKILL escalation window — a MINIMUM, not a precise
        # timer: timeouts are enforced once per `poll_interval_sec` tick, so
        # the actual SIGKILL can land up to one poll interval late, and
        # `child_kill_grace_sec: 0` does NOT mean immediate KILL (it means
        # "KILL on the next tick after TERM"). (#266)
        #
        # The daemon-owned digest command families ship non-zero DEFAULT caps
        # (every other verb stays at child_timeout_sec=0/disabled). A
        # black-holed Telegram socket must not pin answer, daily-record, or
        # daily-delivery capacity until a restart; the ledger turns an
        # interrupted daily recap into `unknown`.
        "child_timeout_sec" => 0,
        "child_kill_grace_sec" => 30,
        "child_verb_timeouts" => { "answer-digest" => 3600, "digest" => 3600 },
        "child_stage_timeouts" => {
          "daily_digest_refresh" => 900,
          "daily_digest_close" => 3600,
          "daily_digest_delivery" => 300
        },
        "log_max_bytes" => 10_485_760,
        "log_max_files" => 5,
        # Memory cap for each durable attempt's transient systemd user scope
        # (`hive-attempt-*.scope`, Linux with a user manager only; a no-op on
        # macOS or plain-spawn hosts). The scope holds the agent CLI and
        # every tool, probe, test, and CI command it starts, so one cap bounds
        # a runaway child before it pushes a small shared host into
        # systemd-oomd. 6G clears observed agent peaks with headroom while
        # stopping a runaway probe (seen at 4-4.6 GB within seconds) well
        # short of a 16 GB host; swap 0 makes the cap bite immediately rather
        # than after a long swap storm. Values use systemd size syntax
        # ("6G", "512M", "50%", "infinity") or bytes; `false` disables.
        # The swap cap applies only together with a memory cap.
        "attempt_memory_max" => "6G",
        "attempt_memory_swap_max" => "0"
      },
      # Update flow (plan 2026-05-27-002). The daemon checks the latest
      # release on a throttled cadence and, on the install.sh channel,
      # auto-updates when idle; brew/AUR get a nudge. Both knobs default
      # ON during the dev period — `check: false` disables the probe
      # entirely; `auto: false` keeps checks/nudges but never self-updates.
      "update" => {
        "check" => true,
        "auto" => true
      },
      "web" => {
        "bind" => "127.0.0.1",
        "port" => 4567,
        "origin" => "http://127.0.0.1:4567",
        "local_loopback" => true,
        "github" => {
          "owner" => nil,
          "owner_id" => nil,
          # The shared Hive web OAuth app (device flow only — public by
          # design, no client secret exists). Operators can override with
          # their own app's client_id; "Enable Device Flow" must be checked.
          "client_id" => "Ov23liYChIkP5PU4bvo1"
        },
        "session_secret_file" => nil
      },
      # Optional hosted screenshot publishing for 7-artifacts visual
      # manifests. OAuth credentials are stored by `hive connect screenote`;
      # this block only selects the Screenote base URL. The default is the
      # OAuth client's DEFAULT_BASE_URL so the two can't drift.
      "screenote" => {
        "base_url" => Hive::Screenote::OAuthClient::DEFAULT_BASE_URL
      },
      # Experimental PR babysitter. This is intentionally separate
      # from the pipeline daemon: it polls open GitHub PRs and asks a
      # development agent to keep them mergeable.
      "babysitter" => {
        "enabled" => false,
        "interval" => "10m",
        "max_concurrent_prs" => 2,
        "labels_ignore" => %w[wip do-not-merge draft],
        "dry_run" => false,
        # Auto-rebase green-but-BEHIND PRs onto their base and force-push so
        # strict "branch must be up-to-date" protection can merge them.
        # Conflicting rebases are left for a human. Set to false to disable.
        "auto_rebase" => true,
        "budget_minutes" => 30,
        "budget_usd" => 50,
        # Conservative periodic PR sweep mode. Safe by default: opt-in,
        # dry-run only (writes local reports/events without GitHub mutations),
        # deterministic-only (zero LLM spend), and auto-close disabled.
        "sweep" => {
          "enabled" => false,
          "interval" => "6h",
          "dry_run" => true,
          "max_prs_per_sweep" => 10,
          "max_llm_evals_per_sweep" => 3,
          "llm_eval" => false,
          "agent" => nil,
          "budget_minutes" => 5,
          "budget_usd" => 2,
          "post_comments" => true,
          "post_ready_cards" => false,
          "stale_days" => 14,
          "draft_stale_days" => 21,
          "max_changed_lines" => 5000,
          "sensitive_paths" => [
            ".github/workflows/release*.yml",
            ".github/actions/**",
            "packaging/**"
          ],
          "auto_close" => {
            "enabled" => false,
            "allowed_verdicts" => [ "SUPERSEDED" ],
            "human_cooldown_hours" => 72,
            "proposal_wait_hours" => 24,
            "never_close_authors" => [],
            "require_deterministic_proof" => true
          }
        }
      },
      # Repository patrol is opt-in per managed project. When enabled,
      # the daemon schedules `hive patrol PROJECT` scans that map
      # semantic code slices, review them with an agent, attempt fixes
      # in isolated worktrees, validate configured commands, and surface
      # successful fixes only as GitHub PRs.
      "patrol" => {
        "mode" => "medium",
        "enabled" => false,
        "trigger" => "continuous",
        "poll_interval_sec" => 600,
        "agent" => "claude",
        # The unified Patrol Fix workflow may use a different implementation
        # identity from discovery. Agent, model, and effort stay together so a
        # provider change cannot inherit a discovery model accidentally.
        "fix" => {},
        "min_confidence_to_fix" => "medium",
        "min_alpha_to_fix" => 70,
        "max_findings_per_feature" => 3,
        "max_features_per_cycle" => 12,
        "max_fixes_per_feature_per_cycle" => 1,
        "max_fix_attempts_per_cycle" => 6,
        "max_prs_per_cycle" => 3,
        # The lightweight Patrol Fix reviewer may request two complete
        # fix/validate loops. At the cap the controller removes `rework` from
        # the semantic gate's allowed routes.
        "max_rework_cycles" => 2,
        # Independent ceiling for each scheduled discovery engine. This is a
        # closed mode-derived projection; legacy shared launch overrides are
        # accepted as inert input but never alter discovery admission.
        "scheduled_discovery_launches_per_engine_per_day" => 4,
        # Open ready (non-draft) PRs by default so the babysitter — which
        # skips draft PRs — picks them up. Set `draft_prs: true` per project
        # to revert to draft PRs that need a manual "ready" toggle first.
        "draft_prs" => false,
        "review_prs" => true,
        "include" => [],
        "exclude" => [ "node_modules", "dist", "build", "vendor", ".git" ],
        "commands" => {
          "docs" => nil,
          "format" => nil,
          "lint" => nil,
          "typecheck" => nil,
          "test" => nil
        },
        "review" => {
          # Keep one ordinary review slice small enough for the low 40k tier.
          # Architecture patrol has its own wider slice below.
          "max_context_files" => 4,
          "max_owned_files" => 4,
          # Patrol PRs flow into 6-review the same as human PRs, but patrol
          # opens many PRs per cycle — running the multi-persona
          # ce-code-review fan-out (6–18 subagents) on each is expensive.
          # The patrol default is therefore the single-pass native
          # `codex review` adapter (kind: codex_review): one tuned,
          # read-only review whose stdout is captured into the GFM-checkbox
          # findings file, leaving the triage/fix loop unchanged. Human PRs
          # keep the richer review.reviewers set. Override per project via
          # patrol.review.reviewers in <hive-state>/config.yml.
          "reviewers" => [
            {
              "name" => "codex-native-review",
              "kind" => "codex_review",
              "agent" => "codex",
              "output_basename" => "codex-native-review",
              "prompt_template" => "reviewer_codex_native_review.md.erb",
              "timeout_sec" => 5400
            }
          ]
        }
      },
      # Refactor patrol remains effect-free for legacy/missing configuration.
      # Fresh initialization writes the recommended full policy explicitly;
      # defaults here must not grant mutation authority to an older partial
      # config that enabled discovery before auto-fix existed.
      "refactor_patrol" => {
        "enabled" => false,
        "auto_fix" => {
          "enabled" => false
          # Fix agents need a real root-confined write sandbox. Discovery may
          # use any configured reviewer, but only the Codex profile currently
          # advertises workspace-write enforcement.
        },
        "issue_filing" => {
          "enabled" => false
        },
        "min_confidence" => "medium",
        "max_theses_per_feature" => 1,
        "max_theses_per_run" => 10,
        # One architecture-discovery child must never multiply the per-agent
        # timeout by every mapped feature. The reviewer passes the remaining
        # whole-run budget into each spawn and checkpoints unfinished features
        # for a later daemon child.
        "max_review_seconds_per_run" => 3600,
        "include" => [],
        "exclude" => [ "node_modules", "dist", "build", "vendor", ".git" ],
        "commands" => {
          "docs" => nil,
          "format" => nil,
          "lint" => nil,
          # Optional project-owned API/contract compatibility check. When a
          # language has no built-in declaration adapter, a passing command is
          # required before architecture patrol may publish an automatic fix.
          "public_contract" => nil,
          "typecheck" => nil,
          "test" => nil
        },
        "caps" => {
          # Refactoring often removes duplicated ownership across mapped
          # feature boundaries. Guard contracts and dependencies instead of
          # treating cross-feature scope or patch size as risky by itself.
          "single_feature_only" => false,
          "allow_dependency_bumps" => false,
          "allow_public_api_changes" => false,
          "allow_cross_feature" => true
        },
        "review" => {
          "max_context_files" => 6,
          "max_owned_files" => 6
        }
      },
      # Daily pending-answer digest. The daemon schedules one global
      # `hive answer-digest` subprocess at/after the configured local hour;
      # the subprocess is silent when no task is waiting on human input.
      "answer_digest" => {
        "enabled" => false,
        "hour" => 9
      },
      # Hive-owned local activity record. The daemon initializes coverage before
      # generating records; external delivery requires a separate opt-in.
      "daily_digest" => {
        "enabled" => true,
        "time_zone" => nil,
        "coverage_started_at" => nil,
        "initial_membership" => nil,
        "first_interval" => nil,
        "materialization_interval_sec" => 300,
        "freshness_budget_sec" => 900,
        "telegram" => { "enabled" => false, "hour" => 9 }
      },
      # Global Telegram bot settings. The bot is an operator surface
      # across every registered project, so runtime code loads these
      # from the global config via load_global_bot. The token lives
      # only in HIVE_TELEGRAM_BOT_TOKEN and is never persisted.
      "bot" => {
        "enabled" => false,
        "pairing_enabled" => false,
        "chat_id_allowlist" => [],
        "poll_interval_sec" => 30,
        "long_poll_timeout_sec" => 25,
        # alert_state_file is intentionally omitted from DEFAULTS — the
        # path is state_home-derived and resolved at runtime by
        # `global_bot_defaults` / `Config.load` so a HIVE_HOME / XDG
        # override propagates correctly. A hardcoded developer-specific
        # path here would be misleading for direct DEFAULTS readers.
        "recovery_reminder_window_sec" => 28_800,
        "recovery_grace_sec" => 60,
        "conversation_ttl_sec" => 3600,
        "idea_attachment_max_bytes" => 20 * 1024 * 1024,
        "idea_attachment_max_count" => 10,
        "idea_draft_ttl_sec" => 900,
        "transcription" => {
          "enabled" => true,
          "endpoint" => "https://api.openai.com/v1/audio/transcriptions",
          "model" => "whisper-1",
          "api_key_env" => "HIVE_WHISPER_API_KEY",
          "max_retries" => 3,
          "retry_backoff_sec" => 2,
          "timeout_sec" => 120,
          # Bound the TCP connect separately from the overall request. Without
          # it a hung connect is unbounded and stalls the serial poll thread
          # well past timeout_sec.
          "open_timeout_sec" => 10,
          "no_speech_threshold" => 0.6,
          "supported_languages" => %w[en ru]
        },
        "shutdown_grace_sec" => 60,
        "pid_file" => "~/Dev/hive/.bot.pid",
        "log_file" => "~/Dev/hive/logs/bot.log",
        "log_max_bytes" => 10_485_760,
        "log_max_files" => 5,
        "last_seen_state_file" => "~/Dev/hive/.bot.last_seen_update_id"
      },
      # Tracking-only skill/workflow proposal history. Empty actor maps make
      # evaluator and lifecycle mutation authority opt-in; evidence defaults
      # to digest-only restricted storage.
      "proposals" => {
        "evaluators" => {},
        "authorities" => {},
        "evidence" => {
          "visibility" => "restricted",
          "retention" => "task",
          "allowed_link_schemes" => [ "https" ]
        },
        "limits" => {
          "max_pending_sources" => 256,
          "max_project_events" => 10_000,
          "max_proposal_events" => 1_000,
          "max_project_bytes" => 67_108_864,
          "max_proposal_bytes" => 8_388_608,
          "max_sources_per_actor_per_hour" => 100
        },
        "context" => { "max_items" => 20, "max_bytes" => 2_048 }
      },
      # Stage-level invariants enforced by `Hive::Stages::Base.with_stage_events`.
      # `ensure_clean_on_exit` (default true) makes worktree-owning stages
      # — `4-execute`, `6-review`, `8-finalize` — fail loudly when they
      # leave residue at stage exit. Residue that passes
      # `review.fix.auto_commit.scope_check` is auto-committed as
      # `chore(<stage>): commit residual worktree changes`; out-of-scope
      # residue surfaces as `:error reason=ensure_clean_on_exit_failed`.
      # Set to `false` to opt the entire invariant out (not recommended
      # outside legacy projects).
      "stages" => {
        "ensure_clean_on_exit" => true
      },
      # Auto-rebase pre-step for `hive run` (plan
      # docs/plans/2026-05-14-001-feat-hive-auto-rebase-stale-worktree-plan.md).
      # Detects drift behind origin/<default_branch>, fetches, attempts
      # rebase, dispatches the project's execute-stage agent to resolve
      # conflicts. Fail-soft: any failure aborts the rebase and the
      # stage runner proceeds against the (stale) base. The hardcoded
      # max-conflict-resolutions cap (5) lives on
      # `Hive::Rebase::MAX_CONFLICT_RESOLUTIONS`, not config — projects
      # with persistently high-conflict branches should investigate the
      # underlying drift, not raise the cap.
      "rebase" => {
        "enabled" => true,
        "conflict_resolution_timeout_sec" => 2700
      }
    }.freeze

    # Roles that take an `agent` profile-name field. Used by validation to
    # check each role's value resolves to a registered AgentProfile.
    ROLE_AGENT_PATHS = [
      %w[brainstorm agent],
      %w[plan agent],
      %w[execute agent],
      %w[open_pr agent],
      %w[artifacts agent],
      %w[artifacts evidence inference agent],
      %w[artifacts evidence producer agent],
      %w[artifacts evidence reviewer agent],
      %w[finalize agent],
      %w[review ci agent],
      %w[review triage agent],
      %w[review fix agent],
      %w[review browser_test agent],
      %w[babysitter agent]
    ].freeze

    # `/plan` was Hive's original wiki-first planning alias. It remains the
    # Claude default because Claude supports user-level slash commands. Codex
    # and Pi receive llm-wiki's canonical skill name unless a project chooses
    # a non-legacy override.
    LEGACY_WIKI_PLAN_ALIAS = "/plan"
    CLAUDE_PERMISSION_MODES = %w[acceptEdits auto bypassPermissions default dontAsk plan].freeze
    AUTO_COMMIT_SIGN_POLICIES = %w[inherit bypass fail].freeze
    # Accepted reviewer `kind` values in config. "agent" (default) and
    # "codex_review" are dispatchable adapters; "linter" is accepted at
    # config-load time but rejected at dispatch with a pointer to
    # review.ci.command (Hive::Reviewers.dispatch).
    REVIEWER_KINDS = %w[agent codex_review linter].freeze
    # The agent backends `hive setup` can persist globally, in canonical
    # listing/storage order. Every method that filters or reorders a
    # selection iterates this list so the on-disk order is stable
    # regardless of the order the operator typed. The names are frozen so
    # callers that receive them back from `normalize_global_agents` cannot
    # mutate the shared constant in place.
    GLOBAL_AGENT_BACKENDS = %w[claude codex pi grok opencode muse agy].map(&:freeze).freeze
    # Recommended default selection when the operator accepts the prompt
    # default or runs non-interactively — Claude + Codex; Pi is opt-in.
    DEFAULT_GLOBAL_AGENTS = %w[claude codex].map(&:freeze).freeze
    # Boot-time parity guard, the analogue of Init::Prompts' CHOICES/MODES
    # check (init/prompts.rb): a recommended default that isn't also a
    # known backend would let `default_global_agents` emit a value that
    # `normalize_global_agents`/`write_global_agents!` then reject. Enforce
    # the subset here rather than letting it surface only as a runtime
    # ConfigError. Single-line modifier (like the sibling guard) so the
    # never-taken raise stays on the evaluated line for the coverage gate.
    raise "DEFAULT_GLOBAL_AGENTS must be a subset of GLOBAL_AGENT_BACKENDS: #{(DEFAULT_GLOBAL_AGENTS - GLOBAL_AGENT_BACKENDS).inspect} not in #{GLOBAL_AGENT_BACKENDS.inspect}" unless (DEFAULT_GLOBAL_AGENTS - GLOBAL_AGENT_BACKENDS).empty?
    # The last two stages of `Hive::Stages::DIRS` (lib/hive/stages.rb).
    # Kept as an explicit policy literal rather than derived via
    # `Hive::Stages::DIRS.last(2)` so a stage rename/addition is a
    # deliberate review point here, not a silent propagation — if DIRS
    # changes, update this list to match.
    DEPENDENCY_GATE_STAGES = %w[8-finalize 9-done].freeze # coding-scoped: coding dependency-gate stages (last two of Stages::DIRS)
    OBSOLETE_CLAUDE_MODE_KEY = :__hive_obsolete_claude_mode
    EXPLICIT_RESOURCE_LIMITS_KEY = :__hive_explicit_resource_limits
    IMPLEMENTATION_IDENTITY_PROVENANCE_KEY = :__hive_implementation_identity_provenance
    # The project's raw `mcp.inherit_user` (nil when unset), so resolution can
    # let an explicit project value beat the global one without mistaking the
    # merged default for a project choice.
    MCP_INHERIT_USER_PROVENANCE_KEY = :__hive_mcp_inherit_user
    # The project's raw `verify.path` (nil when omitted), so auto-discovery can
    # distinguish an explicit operator pin from the merged default.
    VERIFY_PATH_PROVENANCE_KEY = :__hive_verify_path
    IMPLEMENTATION_IDENTITY_PATHS = {
      "execute" => %w[execute],
      "open_pr" => %w[open_pr],
      "review.fix" => %w[review fix],
      "review.ci" => %w[review ci]
    }.freeze
    IMPLEMENTATION_IDENTITY_FIELDS = %w[agent model effort].freeze
    RESOURCE_LIMIT_FIELDS = %w[budget_usd timeout_sec].freeze
    ResourceLimitResolution = Data.define(:field, :value, :unit, :source, :scope, :stage)
    # Project sections supported by consumers but intentionally absent from
    # DEFAULTS. Keep this list explicit so a newly rendered section cannot
    # silently become an unvalidated extension namespace.
    PROJECT_KEYS_WITHOUT_DEFAULTS = Set.new(%w[gh models]).freeze

    module_function

    def hive_home
      Hive::Paths.config_home
    end

    def global_config_path
      File.join(hive_home, "config.yml")
    end

    # Single source of the registry's string representation. The agent
    # registry keys on symbols, but setup prompts compare against backend-name
    # strings.
    def registered_agent_names
      AgentProfiles.registered_names.map(&:to_s)
    end

    def hive_state_dir(project_root, hive_state_name = ".hive-state")
      File.join(project_root, hive_state_name)
    end

    def explicit_verify_path(cfg)
      return nil unless cfg.is_a?(Hash)

      configured = cfg.dig("verify", "path")
      if cfg.key?(VERIFY_PATH_PROVENANCE_KEY)
        raw = cfg[VERIFY_PATH_PROVENANCE_KEY]
        return configured if raw
        return configured if configured && configured != DEFAULTS.dig("verify", "path")

        return nil
      end

      configured
    end

    def with_explicit_verify_path(cfg, path)
      verify = cfg.fetch("verify", {}).merge("path" => path)
      cfg.merge("verify" => verify, VERIFY_PATH_PROVENANCE_KEY => path)
    end

    def load(project_root)
      project_root = File.expand_path(project_root)
      candidate, data = read_project_config(project_root)
      build_project_config(project_root, candidate, data)
    end

    # Shared raw reader for Config.load and the project-workflow loader. Keeping
    # parsing here lets Project.load! resolve hive_state_path without calling
    # Config.load back through Loader.workflow_dir and forming a reverse load
    # cycle. Validation still happens through build_project_config below.
    def read_project_config(project_root)
      project_root = File.expand_path(project_root)
      candidate = File.join(project_root, ".hive-state", "config.yml")
      config_present = begin
        File.lstat(candidate)
        true
      rescue Errno::ENOENT
        false
      rescue SystemCallError, IOError => e
        raise ConfigError, "config.yml at #{candidate} is not readable: #{e.message}"
      end
      data = if config_present
               parsed = begin
                 YAML.safe_load(File.read(candidate)) || {}
               rescue Psych::Exception => e
                 raise ConfigError, "config.yml at #{candidate} is not valid YAML: #{e.message}"
               rescue SystemCallError, IOError => e
                 raise ConfigError, "config.yml at #{candidate} is not readable: #{e.message}"
               end
               raise ConfigError, "config.yml at #{candidate} must be a hash" unless parsed.is_a?(Hash)

               parsed
      else
               {}
      end
      [ candidate, data ]
    end

    def build_project_config(project_root, source_path, data, stage_names: nil)
      project_root = File.expand_path(project_root)
      validate_project_top_level_keys!(data, source_path, project_root, stage_names: stage_names)
      data = normalize_models_config(data, source_path)
      # Nested review actors execute inside one durable review/patrol attempt.
      # Reject their routing keys before consulting global provider config so
      # an unsupported pool cannot appear valid or produce a misleading
      # missing-global-providers error.
      reject_nested_provider_routing!(data, source_path)
      resolve_patrol_mode!(data)
      merged = merge_defaults(data).merge("project_root" => project_root)
      merged[OBSOLETE_CLAUDE_MODE_KEY] = nested_key?(data, "claude", "mode")
      merged[EXPLICIT_RESOURCE_LIMITS_KEY] = explicit_resource_limits(data)
      merged[IMPLEMENTATION_IDENTITY_PROVENANCE_KEY] = implementation_identity_provenance(data)
      merged[MCP_INHERIT_USER_PROVENANCE_KEY] =
        nested_key?(data, "mcp", "inherit_user") ? data["mcp"]["inherit_user"] : nil
      merged[VERIFY_PATH_PROVENANCE_KEY] =
        nested_key?(data, "verify", "path") ? data["verify"]["path"] : nil
      if provider_routing_configured?(data)
        merged[Hive::ProviderRouting::PROVIDER_ACCOUNTS_KEY] = load_global_provider_accounts
      end
      inject_bot_runtime_path_defaults!(merged)
      validate!(merged, source_path)
      validate_mcp_grants_against_catalog!(merged, source_path)
      merged
    end

    def normalize_models_config(data, source_path)
      return data unless data.key?("models")

      normalized = deep_dup(data)
      normalized["models"] = Hive::ModelRouting.parse(
        data["models"], source: describe_source(source_path)
      )
      normalized
    end

    def validate_project_top_level_keys!(data, source_path, project_root, stage_names: nil)
      supported = DEFAULTS.keys.to_set | PROJECT_KEYS_WITHOUT_DEFAULTS
      candidates = data.keys.reject { |key| supported.include?(key) }
      return if candidates.empty?

      stage_names ||= supported_project_stage_names(data, project_root)
      supported |= stage_names.to_set
      unknown = data.keys.reject { |key| supported.include?(key) }
      return if unknown.empty?

      findings = unknown.sort_by { |key| project_key_sort_key(key) }.map do |key|
        "Unknown top-level key #{render_project_key(key)}."
      end
      raise UnsupportedProjectConfigError,
            "Unsupported top-level project configuration in #{describe_source(source_path)}:\n" \
            "#{findings.map { |finding| "- #{finding}" }.join("\n")}"
    end

    def supported_project_stage_names(data, project_root)
      require "hive/workflows"

      hive_state_path = data["hive_state_path"]
      hive_state_path = DEFAULTS.fetch("hive_state_path") unless hive_state_path.is_a?(String)
      Hive::Workflows::Project.stage_names_for_config(
        project_root, hive_state_path: hive_state_path
      )
    rescue ArgumentError
      # An unresolvable tilde or NUL path cannot contain a discoverable project
      # workflow vocabulary. This helper is entered only after unsupported
      # dynamic candidates were found, so the root-key diagnostic is terminal.
      validate_project_top_level_keys!(data, project_config_path(project_root), project_root, stage_names: [])
    end

    def project_config_path(project_root)
      File.join(File.expand_path(project_root), ".hive-state", "config.yml")
    end

    def project_key_sort_key(key)
      return [ 0, key ] if key.is_a?(String)

      [ 1, key.class.name, safe_project_key_inspect(key) ]
    end

    def render_project_key(key)
      return "`#{key}`" if key.is_a?(String) && key.match?(/\A[a-zA-Z0-9_.-]+\z/)

      safe_project_key_inspect(key)
    end

    def safe_project_key_inspect(key)
      key.inspect
    rescue StandardError
      "<#{key.class}>"
    end

    private_class_method :supported_project_stage_names, :project_config_path,
                         :project_key_sort_key, :render_project_key, :safe_project_key_inspect

    # DEFAULTS["bot"] intentionally omits state_home-derived path keys
    # so direct readers cannot get a stale developer-specific path. We
    # fill those in here after merge so the consumer-facing cfg always
    # carries the same path that `global_bot_defaults` would resolve.
    def inject_bot_runtime_path_defaults!(cfg)
      # Skip when "bot" is not a Hash — `validate!` runs next and turns
      # the malformed scalar into a proper ConfigError. Injecting first
      # would crash with IndexError on String#[]= and lose that signal.
      bot = cfg["bot"]
      return unless bot.is_a?(Hash)

      bot["alert_state_file"] ||= File.join(Hive::Paths.state_home, ".bot.alert_state.json")
    end

    # argv fragment for hive-launched claude: ["--model", m, "--effort", e].
    # Semantics: model "inherit"/blank omits the flag (operator's interactive
    # default applies); anything else — including the live alias "default" — passes
    # through. effort "default"/"inherit"/blank omits the flag (Claude
    # Code's own tier applies); any other tier Claude Code accepts passes
    # through verbatim (low/medium/high/xhigh/max as of CC 2.1.x — the init
    # questionnaire offers the common three, the config key is open).
    def claude_cli_flags(cfg, model: nil, effort: nil)
      model, effort = claude_identity(cfg, model: model, effort: effort)
      flags = []
      flags.concat([ "--model", model ]) if model
      flags.concat([ "--effort", effort ]) if effort
      flags
    end

    # The model and effort a Claude launch passes, after per-stage values
    # override the project-wide claude.* pins. nil means the flag is
    # omitted and Claude picks its own.
    def claude_identity(cfg, model: nil, effort: nil)
      model = (model || cfg.dig("claude", "model") || DEFAULTS.dig("claude", "model")).to_s.strip
      effort = (effort || cfg.dig("claude", "effort") || DEFAULTS.dig("claude", "effort")).to_s.strip
      [
        (model unless model.empty? || model == "inherit"),
        (effort unless effort.empty? || [ "default", "inherit" ].include?(effort))
      ]
    end

    def claude_permission_mode(cfg)
      raw = cfg.dig("claude", "permission_mode")
      raw = DEFAULTS.dig("claude", "permission_mode") if raw.nil?
      return raw if CLAUDE_PERMISSION_MODES.include?(raw)

      raise ConfigError,
            "claude.permission_mode must be one of #{CLAUDE_PERMISSION_MODES.inspect}; got #{raw.inspect}"
    end

    def nested_key?(hash, *path)
      cursor = hash
      path.each do |key|
        return false unless cursor.is_a?(Hash)
        return false unless cursor.key?(key)

        cursor = cursor[key]
      end
      true
    end

    def implementation_identity_fields(cfg, stage)
      stage = stage.to_s
      path = IMPLEMENTATION_IDENTITY_PATHS[stage]
      raise ConfigError, "unknown implementation identity stage #{stage.inspect}" unless path

      if cfg.key?(IMPLEMENTATION_IDENTITY_PROVENANCE_KEY)
        return cfg.fetch(IMPLEMENTATION_IDENTITY_PROVENANCE_KEY).fetch(stage, {})
      end

      block = path.reduce(cfg) { |memo, key| memo.is_a?(Hash) ? memo[key] : nil }
      return {} unless block.is_a?(Hash)

      IMPLEMENTATION_IDENTITY_FIELDS.each_with_object({}) do |field, fields|
        fields[field] = block[field] if block.key?(field)
      end.freeze
    end

    def implementation_identity_provenance(raw)
      IMPLEMENTATION_IDENTITY_PATHS.to_h do |stage, path|
        block = path.reduce(raw) { |memo, key| memo.is_a?(Hash) ? memo[key] : nil }
        fields = IMPLEMENTATION_IDENTITY_FIELDS.each_with_object({}) do |field, selected|
          selected[field] = deep_dup(block[field]) if block.is_a?(Hash) && block.key?(field)
        end
        [ stage.freeze, deep_freeze(fields) ]
      end.freeze
    end

    def deep_freeze(value)
      case value
      when Hash
        value.each { |key, child| key.freeze; deep_freeze(child) }
      when Array
        value.each { |child| deep_freeze(child) }
      end
      value.freeze
    end

    # Resolve a workflow descriptor's per-stage resource default without
    # mistaking values injected by merge_defaults for project-authored
    # overrides. Config.load records the raw key provenance above; synthetic
    # hashes used by callers/tests retain the historical "present means
    # explicit" behavior because they carry no provenance marker.
    def stage_resource_limit(cfg, field, stage_name, descriptor_default:, fallback: nil)
      stage_resource_limit_resolution(
        cfg, field, stage_name,
        descriptor_default: descriptor_default, fallback: fallback
      ).value
    end

    def stage_resource_limit_resolution(cfg, field, stage_name,
                                        descriptor_default:, fallback: nil)
      provenance = cfg[EXPLICIT_RESOURCE_LIMITS_KEY]
      explicit =
        if provenance.is_a?(Hash)
          Array(provenance[field]).include?(stage_name)
        else
          nested_key?(cfg, field, stage_name)
        end
      project_value = cfg.dig(field, stage_name)
      value, source = if explicit && !project_value.nil?
        [ project_value, "project_config" ]
      elsif !descriptor_default.nil?
        [ descriptor_default, "workflow_descriptor" ]
      elsif !project_value.nil?
        [ project_value, "merged_default" ]
      elsif !fallback.nil?
        [ fallback, "runtime_fallback" ]
      else
        [ nil, "unavailable" ]
      end
      ResourceLimitResolution.new(
        field: field.to_s, value: value,
        unit: field.to_s == "budget_usd" ? "usd" : "seconds",
        source: source, scope: "stage", stage: stage_name.to_s
      ).freeze
    end

    # The stage budget the project's own config sets, or nil when only the
    # built-in default applies. A config without load provenance (a plain
    # Hash) counts every value it carries as set.
    def configured_budget_usd(cfg, stage_name)
      value = cfg.dig("budget_usd", stage_name)
      provenance = cfg[EXPLICIT_RESOURCE_LIMITS_KEY]
      return value unless provenance.is_a?(Hash)

      Array(provenance["budget_usd"]).include?(stage_name) ? value : nil
    end

    def explicit_resource_limits(data)
      RESOURCE_LIMIT_FIELDS.to_h do |field|
        values = data[field]
        stage_names = values.is_a?(Hash) ? values.keys.map(&:to_s).freeze : [].freeze
        [ field, stage_names ]
      end.freeze
    end

    def resolve_patrol_mode!(data)
      unless data.key?("patrol")
        data["patrol"] = {}
      end

      patrol = data["patrol"]
      return unless patrol.is_a?(Hash)

      # Patrol is OPT-IN: only derive/inject mode knobs when `mode` is
      # EXPLICITLY present in the raw config. An unset mode must fall
      # through to DEFAULTS["patrol"] (`enabled: false`) — `medium` is the
      # `hive init` PROMPT default (which writes an explicit `mode:`), never
      # a config-resolution default. Returning here keeps a config with no
      # `mode` from silently inheriting `medium`'s `enabled: true` knob.
      return unless nested_key?(data, "patrol", "mode")

      mode = patrol["mode"]
      mode = "off" if mode == false
      return unless PATROL_MODES.include?(mode)

      PATROL_MODE_KNOBS.fetch(mode).each do |key, value|
        if key == "scheduled_discovery_launches_per_engine_per_day"
          patrol[key] = value
        elsif !nested_key?(data, "patrol", key) || patrol[key].nil?
          patrol[key] = value
        end
      end
      patrol["mode"] = mode
    end

    # `claude.mode` is a retired key: Claude launches headless-only. A config
    # that still sets it (any value) loads and the value is ignored. Only
    # `Config.load` sees the raw YAML, so it records whether the key was
    # present; `hive doctor` reads this flag to suggest deleting it. A cfg
    # synthesised in-process without the flag reads as "absent".
    def obsolete_claude_mode_key?(cfg)
      cfg[OBSOLETE_CLAUDE_MODE_KEY] == true
    end

    def stage_skill(cfg, stage)
      stage_cfg = cfg.fetch(stage, {})
      agent_name = (stage_cfg["agent"] || DEFAULTS.dig(stage, "agent") || "claude").to_s
      configured_skill = stage_cfg["skill"]

      return configured_skill if configured_skill && !unsupported_legacy_wiki_plan_alias?(stage, agent_name, configured_skill)

      skills_by_agent = {}
      default_skills_by_agent = DEFAULTS.dig(stage, "skill_by_agent")
      skills_by_agent.merge!(default_skills_by_agent) if default_skills_by_agent.is_a?(Hash)
      configured_skills_by_agent = stage_cfg["skill_by_agent"]
      skills_by_agent.merge!(configured_skills_by_agent) if configured_skills_by_agent.is_a?(Hash)

      if !skills_by_agent.empty?
        skills_by_agent[agent_name] || skills_by_agent["default"] || configured_skill
      else
        configured_skill || DEFAULTS.dig(stage, "skill")
      end
    end

    def unsupported_legacy_wiki_plan_alias?(stage, agent_name, skill)
      support = Hive::AgentSupport.for(agent_name)
      stage == "plan" &&
        skill.to_s == LEGACY_WIKI_PLAN_ALIAS &&
        !(support&.respond_to?(:legacy_wiki_plan_alias?) && support.legacy_wiki_plan_alias?)
    end

    # Surface a misconfigured HIVE_HOME loudly on READ paths only.
    # When ENV["HIVE_HOME"] is explicitly set to a path that doesn't exist
    # (e.g., a user typo), `registered_projects` returning [] silently hid
    # the typo and made the internal task graph falsely report `ok: true`
    # under nonexistent-HIVE_HOME smoke runs. Fire only when explicitly set
    # AND missing — leave the default unset path lazy-creatable by
    # `register_project` (which does its own mkdir_p), and accept the
    # legitimate "directory exists but config.yml not yet written" first-run
    # state.
    def validate_hive_home!
      env = ENV["HIVE_HOME"]
      return if env.nil? || env.empty?
      return if File.directory?(env)

      raise ConfigError, "HIVE_HOME is set to a path that does not exist: #{env}"
    end

    def registered_projects
      registered_project_entries(preserve_invalid: false)
    end

    def registered_project_entries(preserve_invalid:)
      validate_hive_home!
      path = global_config_path
      return [] unless File.exist?(path)

      data = load_global_config(path)
      raise ConfigError, "global config at #{path} must be a hash" unless data.is_a?(Hash)

      registered_project_entries_from_data(data, preserve_invalid: preserve_invalid)
    end

    def registered_project_entries_from_data(data, preserve_invalid: false)
      # Tolerate hand-edit accidents: a non-Hash row, a row missing
      # `name`, or a row whose `path` isn't a String would previously
      # raise here and brick every command (status / forget / prune /
      # the TUI) until the operator hand-fixed config.yml. Treat such
      # rows as invisible at the loader level so the rest of the
      # surface stays usable; `hive prune` operates on the raw entries
      # below the loader and is the cleanup verb for this case.
      Array(data["registered_projects"]).each_with_object([]) do |entry, out|
        unless valid_registry_entry?(entry)
          out << entry if preserve_invalid
          next
        end

        abs_path = File.expand_path(entry["path"])
        project = {
          "name" => entry["name"],
          "path" => abs_path,
          "real_path" => registry_real_path(entry),
          "hive_state_path" => entry["hive_state_path"],
          "repository_identity" => entry["repository_identity"],
          "project_id" => registry_project_id(entry),
          "registration_id" => entry["registration_id"],
          "registered_at" => entry["registered_at"]
        }
        project["hive_state_path"] = project_hive_state_path(project)
        out << project
      end
    end

    # One-time, locked registry migration. It deliberately emits no module
    # event: historical projects did not have a durable registration
    # occurrence and must not receive a synthetic bootstrap replay.
    def ensure_project_identities!(now: Time.now.utc)
      return false unless File.exist?(global_config_path)

      changed = false
      with_global_config_lock do
        data = load_global_config(global_config_path)
        raise ConfigError, "global config at #{global_config_path} must be a hash" unless data.is_a?(Hash)

        changed = normalize_project_identities!(data, now: now)
        write_global_config_atomic!(data) if changed
      end
      changed
    end

    # Mutates only the supplied config, so callers can persist identities and
    # dependent snapshots together under their existing global config lock.
    def normalize_project_identities!(data, now:)
      changed = false
      Array(data["registered_projects"]).each do |entry|
        next unless valid_registry_entry?(entry)

        unless valid_project_id?(entry["project_id"])
          entry["project_id"] = registry_project_id(entry)
          changed = true
        end
        if entry["registration_id"].nil?
          entry["registration_id"] = "legacy:#{entry.fetch('project_id')}"
          changed = true
        end
        if entry["registered_at"].nil?
          entry["registered_at"] = now.utc.iso8601(6)
          changed = true
        end
        if entry["real_path"].nil?
          real_path = realpath_or_nil(File.expand_path(entry.fetch("path")))
          if real_path
            entry["real_path"] = real_path
            changed = true
          end
        end
      end
      changed
    end

    # Provider accounts are global because their external credential/config
    # contexts and concurrency are shared across projects. This reader is
    # intentionally called only after a project declares routing.pool; a
    # legacy project never consults or validates this opt-in registry.
    def load_global_provider_accounts
      validate_hive_home!
      path = global_config_path
      data = File.exist?(path) ? load_global_config(path) : {}
      raise ConfigError, "global config at #{path} must be a hash" unless data.is_a?(Hash)

      raw = data["providers"]
      return {}.freeze if raw.nil?

      Hive::ProviderRouting::Configuration.normalize_accounts(
        raw,
        source: describe_source(path)
      )
    end

    # Shape gate shared by the loader and `prune`'s predicate so the
    # two surfaces agree on what counts as a valid registry row.
    # Without this, the loader would silently skip a corrupted entry
    # while prune would also fail to drop it (its old predicate only
    # matched `!File.directory?` on rows that already had a String
    # path), and the entry would persist forever.
    def valid_registry_entry?(entry)
      entry.is_a?(Hash) && entry["name"].is_a?(String) && entry["path"].is_a?(String)
    end

    # YAML.safe_load can raise more than `Psych::SyntaxError`:
    # `Psych::DisallowedClass` (e.g. `!ruby/object:Object` in a hand-edited
    # config) and `Psych::AliasesNotEnabled` (anchor + alias) are also
    # "operator wrote bad YAML" cases that used to leak as InternalError
    # (exit 70) despite the documented exit 78 contract. Rescue
    # `Psych::Exception` so every malformed-YAML shape funnels through the
    # same `error_kind: "config"` envelope the TUI's narrow rescue catches.
    #
    # EACCES specifically is the most user-facing of the IO group:
    # `chmod 000` on the global config file (or running as a different
    # user) used to surface as `internal error: Errno::EACCES: ...`
    # at exit 70. The root cause is configuration access, not a Hive
    # bug — exit 78 is the right shape.
    def load_global_config(path)
      YAML.safe_load(File.read(path)) || {}
    rescue Psych::Exception => e
      raise ConfigError, "global config at #{path} is not valid YAML: #{e.message}"
    rescue Errno::EACCES, Errno::EISDIR, Errno::ENOENT => e
      # ENOENT closes the narrow TOCTOU on every `File.exist?(path) ?
      # load_global_config(path) : {}` reader: a config deleted between the
      # existence check and the read here surfaces as exit-78 ConfigError
      # instead of an exit-70 InternalError.
      raise ConfigError, "global config at #{path} is not readable: #{e.message}"
    end

    GLOBAL_CONFIG_WRITE_ERRORS = [
      Errno::EACCES, Errno::EPERM, Errno::EROFS, Errno::ENOSPC, Errno::EXDEV,
      Errno::EDQUOT, Errno::ENOMEM, Errno::EIO, Errno::ENOENT, Errno::EISDIR,
      Errno::ENOTDIR, Errno::EEXIST, Errno::ELOOP, Errno::ENAMETOOLONG
    ].freeze

    # Locked read-modify-write helper for the XDG global config.yml. The
    # sibling lock file serializes writers across File.rename, unlike
    # locking config.yml itself whose inode changes on every atomic
    # replace.
    def update_global_config!
      FileUtils.mkdir_p(hive_home)
      with_global_config_lock do
        path = global_config_path
        data = File.exist?(path) ? load_global_config(path) : {}
        raise ConfigError, "global config at #{path} must be a hash" unless data.is_a?(Hash)

        result = yield data
        write_global_config_atomic!(data)
        result
      end
    end

    # Atomic + filesystem-error-aware writer for the XDG global config.yml.
    # Direct callers get the same lock discipline as read-modify-write helpers;
    # methods that already hold the lock call write_global_config_atomic!
    # directly to keep the whole mutation in one critical section.
    def write_global_config!(data)
      FileUtils.mkdir_p(hive_home)
      with_global_config_lock { write_global_config_atomic!(data) }
    end

    def with_global_config_lock
      lock_path = "#{global_config_path}.lock"
      lock = begin
        File.open(lock_path, File::RDWR | File::CREAT, 0o600)
      rescue *GLOBAL_CONFIG_WRITE_ERRORS => e
        raise ConfigError, "global config at #{global_config_path} could not be locked: #{e.message}"
      end

      begin
        lock.flock(File::LOCK_EX)
      rescue *GLOBAL_CONFIG_WRITE_ERRORS => e
        lock.close
        raise ConfigError, "global config at #{global_config_path} could not be locked: #{e.message}"
      end

      begin
        yield
      ensure
        lock.close
      end
    end

    def write_global_config_atomic!(data)
      path = global_config_path
      dir = File.dirname(path)
      mode = File.exist?(path) ? File.stat(path).mode & 0o7777 : 0o644
      tmp = File.join(dir, ".#{File.basename(path)}.tmp.#{Process.pid}.#{::SecureRandom.hex(4)}")
      renamed = false

      File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, mode, encoding: "UTF-8") do |f|
        f.chmod(mode)
        f.write(data.to_yaml)
        f.flush
        f.fsync
      end
      File.rename(tmp, path)
      renamed = true
      fsync_parent_dir(dir)
      data
    rescue *GLOBAL_CONFIG_WRITE_ERRORS => e
      raise ConfigError, "global config at #{path} could not be written: #{e.message}"
    ensure
      if !renamed && tmp && File.exist?(tmp)
        begin
          File.delete(tmp)
        rescue StandardError
          # Best-effort cleanup must not mask the original write error.
        end
      end
    end

    def fsync_parent_dir(dir)
      File.open(dir, File::RDONLY) { |f| f.fsync }
    rescue Errno::EINVAL, NotImplementedError
      # Filesystem does not support fsync on directories.
    end

    def find_project(name)
      registered_projects.find { |p| p["name"] == name }
    end

    def project_for_path(dir)
      expanded_dir = File.expand_path(dir)
      registered_projects
        .select { |entry| path_prefix?(expanded_dir, entry["path"]) }
        .max_by { |entry| File.expand_path(entry["path"]).length }
    end

    def registered_project!(name: nil, cwd:)
      project = if name && !name.to_s.strip.empty?
        find_project(name.to_s)
      else
        project_for_path(cwd)
      end

      unless project
        raise ConfigError,
              "not a hive-invited repo — run `hive init` here first, or pass --project NAME"
      end

      hive_state_path = project_hive_state_path(project)
      return project if File.directory?(hive_state_path)

      # The project IS registered but its hive state directory is gone — a
      # different failure from "not invited". `hive init` here still repairs
      # it, but say so accurately rather than implying the repo was never
      # invited.
      raise ConfigError,
            "project #{project.fetch('name').inspect} is registered but its hive state directory " \
            "#{hive_state_path} is missing — run `hive init` in #{project.fetch('path')} to repair it"
    end

    def path_prefix?(path, prefix)
      expanded_prefix = File.expand_path(prefix)
      path == expanded_prefix || path.start_with?("#{expanded_prefix}#{File::SEPARATOR}")
    end

    def project_hive_state_path(project)
      configured = project["hive_state_path"]
      return File.join(project.fetch("path"), ".hive-state") if configured.nil? || configured.to_s.empty?
      return File.expand_path(configured) if Pathname.new(configured).absolute?

      File.expand_path(configured, project.fetch("path"))
    end

    # Load and validate the global `daemon` block from
    # the global config.yml under `Hive::Paths.config_home`. Returns the merged Hash (operator
    # overrides on top of `Config::DEFAULTS["daemon"]`). Used by
    # `hive daemon start` / `reload` so operator knobs in the global
    # config (max_concurrent_runs, poll_interval_sec, log_*, etc.)
    # actually take effect at runtime.
    #
    # Returns the bare DEFAULTS["daemon"] when no global config is
    # present (first-run scenario, no projects registered yet).
    def load_global_daemon
      validate_hive_home!
      path = global_config_path
      data = File.exist?(path) ? load_global_config(path) : {}
      raise ConfigError, "global config at #{path} must be a hash" unless data.is_a?(Hash)
      validate_removed_digest!(data, path)

      override = data["daemon"] || {}
      unless override.is_a?(Hash)
        raise ConfigError,
              "daemon in #{describe_source(path)} must be a Hash; got #{override.class}"
      end

      merged = deep_merge(deep_dup(DEFAULTS["daemon"]), override)
      # Re-use the existing validator by wrapping the daemon block in a
      # cfg-shaped hash. validate_daemon! is idempotent and operates on
      # cfg["daemon"].
      validate_daemon!({ "daemon" => merged }, path)
      merged
    end

    # Load the global `update` block (auto/check) from the XDG config
    # path, merged over DEFAULTS["update"]. Used by `hive daemon start`
    # so an operator's opt-out actually takes effect at runtime. Returns
    # the bare defaults when no global config exists.
    def load_global_update
      validate_hive_home!
      path = global_config_path
      data = File.exist?(path) ? load_global_config(path) : {}
      raise ConfigError, "global config at #{path} must be a hash" unless data.is_a?(Hash)

      override = data["update"] || {}
      unless override.is_a?(Hash)
        raise ConfigError,
              "update in #{describe_source(path)} must be a Hash; got #{override.class}"
      end

      merged = deep_merge(deep_dup(DEFAULTS["update"]), override)
      validate_update!(merged, path)
      merged
    end

    # Shared loader for a single named global config block such as
    # `answer_digest`: runs the validate_hive_home!/path +
    # shape-check preamble, deep-merges the override over DEFAULTS[key], runs the
    # block's own validator, and returns the merged hash. An optional block
    # receives (merged, data, override) and returns the merged hash to validate.
    def load_global_block(key, validator:)
      validate_hive_home!
      path = global_config_path
      data = File.exist?(path) ? load_global_config(path) : {}
      raise ConfigError, "global config at #{path} must be a hash" unless data.is_a?(Hash)

      override = data[key] || {}
      unless override.is_a?(Hash)
        raise ConfigError,
              "#{key} in #{describe_source(path)} must be a Hash; got #{override.class}"
      end

      merged = deep_merge(deep_dup(DEFAULTS[key]), override)
      merged = yield(merged, data, override) if block_given?
      send(validator, { key => merged }, path)
      merged
    end

    # The global MCP server catalog. `servers` lives only here; the project
    # default `use` list is not a global field, so the block merges over its
    # own base instead of DEFAULTS["mcp"].
    def load_global_mcp
      load_global_block("mcp", validator: :validate_global_mcp!) do |_merged, _data, override|
        deep_merge({ "inherit_user" => false, "servers" => {} }, override)
      end
    end

    # An unreadable global config is a doctor warning plus a launch notice
    # for MCP, not a load failure: the catalog is optional until a grant
    # needs it.
    def global_mcp_catalog_readable?
      path = global_config_path
      !File.exist?(path) || File.readable?(path)
    end

    def load_global_answer_digest_block
      load_global_block("answer_digest", validator: :validate_answer_digest!)
    end

    def load_global_daily_digest
      load_global_block("daily_digest", validator: :validate_daily_digest!)
    end

    def load_global_project_membership_history
      validate_hive_home!
      path = global_config_path
      data = File.exist?(path) ? load_global_config(path) : {}
      raise ConfigError, "global config at #{path} must be a hash" unless data.is_a?(Hash)

      Array(data["project_membership_history"])
    end

    def load_global_web
      validate_hive_home!
      path = global_config_path
      data = File.exist?(path) ? load_global_config(path) : {}
      raise ConfigError, "global config at #{path} must be a hash" unless data.is_a?(Hash)

      override = data["web"] || {}
      unless override.is_a?(Hash)
        raise ConfigError,
              "web in #{describe_source(path)} must be a Hash; got #{override.class}"
      end

      merged = deep_merge(global_web_defaults, override)
      validate_web_config!({ "web" => merged }, path)
      merged
    end

    def load_global_screenote
      validate_hive_home!
      path = global_config_path
      data = File.exist?(path) ? load_global_config(path) : {}
      raise ConfigError, "global config at #{path} must be a hash" unless data.is_a?(Hash)

      override = data["screenote"] || {}
      unless override.is_a?(Hash)
        raise ConfigError,
              "screenote in #{describe_source(path)} must be a Hash; got #{override.class}"
      end

      merged = deep_merge(deep_dup(DEFAULTS["screenote"]), override)
      apply_screenote_env_overrides!(merged)
      validate_screenote!({ "screenote" => merged }, path)
      merged
    end

    # The resolved global Screenote base URL. `connect` (when no --base-url
    # is given) and `disconnect` (when the stored credential has no base_url)
    # both need it, so the `load_global_screenote.fetch("base_url")` lookup
    # lives here once instead of being duplicated in two commands.
    def global_screenote_base_url
      load_global_screenote.fetch("base_url")
    end

    def apply_screenote_env_overrides!(screenote)
      if ENV.key?("HIVE_SCREENOTE_BASE_URL")
        screenote["base_url"] = ENV["HIVE_SCREENOTE_BASE_URL"]
      end
      screenote
    end

    def global_web_defaults
      defaults = deep_dup(DEFAULTS["web"])
      defaults["session_secret_file"] = File.join(Hive::Paths.state_home, ".web.session_secret")
      defaults
    end

    def validate_update!(merged, path)
      %w[check auto].each do |key|
        value = merged[key]
        next if [ true, false ].include?(value)

        raise ConfigError,
              "update.#{key} in #{describe_source(path)} must be true or false; got #{value.inspect}"
      end
    end

    # Load and validate the global `bot` block from the XDG config path.
    # `require_runtime: true` is used by `hive bot start` so the opt-in
    # credentials fail loudly there without making read-only commands like
    # `hive status` require a Telegram token.
    def load_global_bot(require_runtime: false)
      validate_hive_home!
      path = global_config_path
      data = File.exist?(path) ? load_global_config(path) : {}
      raise ConfigError, "global config at #{path} must be a hash" unless data.is_a?(Hash)

      override = data["bot"] || {}
      unless override.is_a?(Hash)
        raise ConfigError,
              "bot in #{describe_source(path)} must be a Hash; got #{override.class}"
      end

      merged = deep_merge(global_bot_defaults, override)
      validate_bot_config!({ "bot" => merged }, path)
      validate_bot_runtime!(merged, path) if require_runtime
      merged
    end

    def telegram_bot_token!(env: ENV)
      token = env["HIVE_TELEGRAM_BOT_TOKEN"].to_s
      return token unless token.strip.empty?

      raise ConfigError, "HIVE_TELEGRAM_BOT_TOKEN must be set for Telegram delivery"
    end

    def telegram_chat_id!(bot = load_global_bot)
      chat_id = Array(bot["chat_id_allowlist"]).first
      return chat_id unless chat_id.nil? || (chat_id.respond_to?(:empty?) && chat_id.empty?)

      raise ConfigError, "bot.chat_id_allowlist[0] must be configured before sending Telegram"
    end

    def global_bot_defaults
      defaults = deep_dup(DEFAULTS["bot"])
      defaults["pid_file"] = File.join(Hive::Paths.state_home, ".bot.pid")
      defaults["log_file"] = File.join(Hive::Paths.state_home, "logs", "bot.log")
      defaults["alert_state_file"] = File.join(Hive::Paths.state_home, ".bot.alert_state.json")
      defaults["last_seen_state_file"] = File.join(Hive::Paths.state_home, ".bot.last_seen_update_id")
      defaults
    end

    class ProjectRegistrationCollision < ConfigError
      attr_reader :name, :existing_path

      def initialize(message, name:, existing_path:)
        super(message)
        @name = name
        @existing_path = existing_path
      end

      def exit_code = Hive::ExitCodes::USAGE
    end

    def register_project(name:, path:, repository_identity: :detect, replace_existing: true,
                         now: Time.now.utc)
      entry = nil
      update_global_config! do |data|
        data["registered_projects"] = Array(data["registered_projects"])
        abs_path = File.expand_path(path)
        hive_state_path = File.join(abs_path, ".hive-state")
        existing = data["registered_projects"].find { |p| p.is_a?(Hash) && p["name"] == name }
        retired = inactive_runtime_project_identity(name: name, state_root_path: hive_state_path) unless existing
        project_id = if existing
          registry_project_id(existing)
        else
          retired&.fetch(:project_id) || SecureRandom.uuid
        end
        timestamp = normalize_membership_time(now)
        existing_path = File.expand_path(existing.fetch("path")) if existing
        replacing_registration = existing && existing_path != abs_path
        retired_same_path = retired &&
          File.expand_path(retired.fetch(:state_root_path).to_s) == File.expand_path(hive_state_path)
        registration_id, registered_at = if existing && !replacing_registration
          [ existing["registration_id"] || SecureRandom.uuid, existing["registered_at"] || timestamp ]
        elsif retired_same_path
          [ retired[:registration_id] || SecureRandom.uuid, retired[:registered_at] || timestamp ]
        else
          [ SecureRandom.uuid, timestamp ]
        end
        entry = {
          "name" => name, "path" => abs_path, "hive_state_path" => hive_state_path,
          "project_id" => project_id,
          "registration_id" => registration_id, "registered_at" => registered_at
        }
        identity = repository_identity == :detect ? Hive::RepositoryIdentity.current(abs_path) : repository_identity
        entry["repository_identity"] = identity if identity
        real_path = realpath_or_nil(abs_path)
        entry["real_path"] = real_path if real_path
        assert_registration_state_root_available!(
          entry,
          data["registered_projects"],
          replacing: existing
        )
        if existing
          if !replace_existing && existing_path != abs_path
            raise ProjectRegistrationCollision.new(
              "project #{name.inspect} is already registered at #{existing.fetch('path')}",
              name: name, existing_path: existing.fetch("path")
            )
          end
          before = membership_snapshot(existing)
          changed = membership_snapshot(entry) != before
          existing.replace(entry)
          append_membership_history!(
            data, kind: "replaced", occurred_at: timestamp,
            before: before, after: membership_snapshot(entry)
          ) if changed
        else
          data["registered_projects"] << entry
          append_membership_history!(
            data, kind: "registered", occurred_at: timestamp,
            before: nil, after: membership_snapshot(entry)
          )
        end
      end
      sync_runtime_projects!
      entry
    end

    # Mirrors the global registry into the runtime database's project rows.
    # Registration syncs only when the database already exists, so whatever
    # creates the database (`hive setup`, `hive runtime init`) calls this
    # afterwards: projects registered before that would otherwise have no row,
    # and their tasks cannot be dispatched as attempts.
    def sync_runtime_projects!
      path = Hive::Paths.runtime_control_plane_path
      # Without the registry's directory nothing was ever registered under
      # this home and its lock cannot be taken. A missing registry file in an
      # existing directory still deactivates every runtime project.
      return unless File.file?(path) && File.directory?(File.dirname(global_config_path))

      require "hive/runtime_control_plane"
      with_global_config_lock do
        entries = if File.exist?(global_config_path)
          data = load_global_config(global_config_path)
          raise ConfigError, "global config at #{global_config_path} must be a hash" unless data.is_a?(Hash)
          Array(data["registered_projects"]).select { |entry| valid_registry_entry?(entry) }
        else
          []
        end
        timestamp = Time.now.utc.iso8601(6)
        Hive::RuntimeControlPlane.database.transaction(operation: "config.sync_runtime_projects") do |db|
          installation_id = db[:installations].get(:installation_id)
          active_ids = entries.map do |entry|
            project_id = registry_project_id(entry)
            values = {
              project_id: project_id, installation_id: installation_id,
              registration_id: entry["registration_id"] || "legacy:#{project_id}",
              name: entry.fetch("name"), observed_path: File.expand_path(entry.fetch("path")),
              state_root_path: project_hive_state_path(entry),
              active: 1, registered_at: entry.fetch("registered_at", timestamp),
              last_observed_at: timestamp
            }
            updates = values.reject { |key, _value| %i[project_id installation_id registered_at].include?(key) }
            db[:projects].insert_conflict(target: :project_id, update: updates).insert(values)
            project_id
          end
          inactive = db[:projects].where(installation_id: installation_id)
            .exclude(project_id: "global-maintenance")
          inactive = inactive.exclude(project_id: active_ids) unless active_ids.empty?
          inactive.update(active: 0, last_observed_at: timestamp)
        end
      end
    rescue Hive::RuntimeControlPlane::Error, Sequel::Error => error
      raise ConfigError, "runtime project registry synchronization failed: #{error.message}"
    end

    def inactive_runtime_project_identity(name:, state_root_path:)
      return unless File.file?(Hive::Paths.runtime_control_plane_path)

      require "hive/runtime_control_plane"
      canonical = canonical_registration_state_path(state_root_path)
      rows = Hive::RuntimeControlPlane.database.read do |db|
        db[:projects].where(active: 0).where(
          Sequel.|({ name: name.to_s }, { state_root_path: canonical })
        ).exclude(project_id: "global-maintenance").all
      end
      if rows.length > 1
        raise ConfigError, "retired runtime project identity is ambiguous for #{name.inspect}"
      end
      rows.first
    rescue Hive::RuntimeControlPlane::Error, Sequel::Error => error
      raise ConfigError, "retired runtime project identity is unavailable: #{error.message}"
    end
    private_class_method :inactive_runtime_project_identity

    def assert_registration_state_root_available!(
      candidate, registrations, replacing:
    )
      candidate_key =
        canonical_registration_state_path(
          candidate.fetch("hive_state_path")
        )
      candidate_project_id = candidate.fetch("project_id")
      Array(registrations).each do |other|
        next unless other.is_a?(Hash)
        next if replacing && other.equal?(replacing)
        next unless other["path"].is_a?(String)

        other_state = other["hive_state_path"]
        other_state = File.join(other.fetch("path"), ".hive-state") unless
          other_state.is_a?(String) && !other_state.empty?
        next unless
          canonical_registration_state_path(other_state) == candidate_key

        other_project_id = registry_project_id(other)
        next if other_project_id == candidate_project_id

        raise ProjectRegistrationCollision.new(
          "project #{candidate.fetch('name').inspect} would share Hive " \
          "state with #{other.fetch('name', 'another registration').inspect}",
          name: candidate.fetch("name"),
          existing_path: other.fetch("path")
        )
      rescue KeyError, ArgumentError
        next
      end
    end

    def canonical_registration_state_path(path)
      candidate = File.expand_path(path)
      suffix = []
      loop do
        begin
          canonical = File.realpath(candidate)
          stat = File.lstat(canonical)
          unless stat.directory? || stat.file?
            raise ConfigError,
                  "cannot register a project through an unsafe Hive state path"
          end
          return File.join(canonical, *suffix)
        rescue Errno::ENOENT, Errno::ENOTDIR
          parent = File.dirname(candidate)
          if parent == candidate
            raise ConfigError,
                  "cannot establish the Hive state path identity"
          end
          suffix.unshift(File.basename(candidate))
          candidate = parent
        end
      end
    rescue SystemCallError => error
      raise ConfigError,
            "cannot establish the Hive state path identity " \
            "(#{error.class}: #{error.message})"
    end

    def valid_project_id?(value)
      value.is_a?(String) && PROJECT_UUID.match?(value)
    end

    def registry_project_id(entry)
      return entry["project_id"] if valid_project_id?(entry["project_id"])

      digest = ::Digest::SHA256.hexdigest(
        [ "hive-project-id-v1", entry["name"], File.expand_path(entry["path"]) ].join("\0")
      )
      "#{digest[0, 8]}-#{digest[8, 4]}-4#{digest[13, 3]}-a#{digest[17, 3]}-#{digest[20, 12]}"
    end

    # Inverse of register_project: remove the entry whose name matches.
    # Returns the removed Hash entry, or nil if no entry matched. Does
    # not touch the project's `.hive-state` directory on disk — the
    # registry and the on-disk state are independent, and a deregister
    # may target a project whose path is gone (the common case) or one
    # the user simply no longer wants tracked.
    #
    # Validates $HIVE_HOME first so a typoed env var surfaces as
    # ConfigError (exit 78) rather than masquerading as `unknown_project`
    # / exit 64 — without this, an operator with a bad HIVE_HOME saw
    # "no entry named foo" and would chase a non-existent registry typo
    # instead of fixing the env var.
    #
    # Index-based delete (not Array#- subtraction): two registry rows
    # with the same name and content are equal under `Hash#==`, so
    # `entries - [removed]` would clear BOTH. delete_at on the matched
    # index removes exactly the row the operator named.
    def unregister_project(name:, now: Time.now.utc)
      validate_hive_home!
      return nil unless File.exist?(global_config_path)

      removed = nil
      with_global_config_lock do
        if File.exist?(global_config_path)
          data = load_global_config(global_config_path)
          raise ConfigError, "global config at #{global_config_path} must be a hash" unless data.is_a?(Hash)

          # Stringify both sides of the name match. CLI passes argv as a
          # String; hand-edited registry entries can carry an Integer
          # "name" (e.g. `name: 42` in YAML), which would never match
          # `Integer == "42"` and silently exit `unknown_project`.
          key = name.to_s
          entries = Array(data["registered_projects"])
          idx = entries.index { |p| p.is_a?(Hash) && p["name"].to_s == key }
          if idx
            removed = entries[idx]
            remaining = entries.dup
            remaining.delete_at(idx)
            data["registered_projects"] = remaining
            append_membership_history!(
              data, kind: "unregistered", occurred_at: normalize_membership_time(now),
              before: membership_snapshot(removed), after: nil
            )
            write_global_config_atomic!(data)
          end
        end
      end
      sync_runtime_projects!
      removed
    end

    # Drop every registry entry whose `path` no longer points at a
    # directory on disk, whose stored realpath no longer matches the
    # current target, OR whose row shape is invalid (non-Hash / missing
    # / non-String name or path). Used by `hive prune` and the TUI stale-
    # project drop key. The filesystem check is `File.directory?` (not
    # `exist?`) so a stray leftover file at the registered path does not
    # masquerade as live. Pass `dry_run: true` to compute the would-be-
    # removed list without rewriting global_config_path.
    #
    # Returns a Hash:
    #   {
    #     removed: Array<Hash>,    # entries dropped (or that would be)
    #     kept_count: Integer      # entries remaining after the drop
    #   }
    #
    # Computing kept_count from the in-memory `entries` array (rather
    # than re-reading via `registered_projects.size`) closes the
    # consistency window where a concurrent register/forget between the
    # two reads produced inconsistent counts.
    def prune_missing_projects!(dry_run: false, now: Time.now.utc)
      validate_hive_home!
      return { removed: [], kept_count: 0 } unless File.exist?(global_config_path)

      result = { removed: [], kept_count: 0 }
      with_global_config_lock do
        if File.exist?(global_config_path)
          data = load_global_config(global_config_path)
          raise ConfigError, "global config at #{global_config_path} must be a hash" unless data.is_a?(Hash)

          entries = Array(data["registered_projects"])
          removed, kept = entries.partition { |entry| droppable_registry_entry?(entry) }
          result = { removed: removed, kept_count: kept.size }
          if removed.any? && !dry_run
            data["registered_projects"] = kept
            occurred_at = normalize_membership_time(now)
            removed.each do |entry|
              append_membership_history!(
                data, kind: "pruned", occurred_at: occurred_at,
                before: membership_snapshot(entry), after: nil
              )
            end
            write_global_config_atomic!(data)
          end
        end
      end
      sync_runtime_projects! unless dry_run
      result
    end

    # Predicate for prune: drops invalid rows, rows whose path is
    # gone, AND rows whose stored realpath no longer matches the current
    # path target. The shape branch and the filesystem branches are all
    # true for "this row should not be in the registry", so corrupted
    # rows surface in the prune output and removed_count exactly like
    # missing-path rows.
    #
    # `File.expand_path` mirrors `registered_projects` (which expands
    # before exposing the row to the rest of the surface). Without it,
    # a hand-edited row like `path: ~/project` would be dropped as stale
    # because `File.directory?` does not expand `~`.
    def droppable_registry_entry?(entry)
      return true unless valid_registry_entry?(entry)

      path = File.expand_path(entry["path"])
      return true unless File.directory?(path)

      registered_real_path = registry_real_path(entry)
      return false unless registered_real_path

      current_real_path = realpath_or_nil(path)
      current_real_path.nil? || current_real_path != registered_real_path
    end

    def registry_real_path(entry)
      value = entry["real_path"]
      return nil unless value.is_a?(String) && !value.empty?

      expanded = File.expand_path(value)
      expanded == value ? expanded : nil
    rescue ArgumentError
      nil
    end

    MEMBERSHIP_FIELDS = %w[
      name project_id registration_id path real_path hive_state_path
      repository_identity registered_at
    ].freeze

    def membership_snapshot(entry)
      return {} unless entry.is_a?(Hash)

      MEMBERSHIP_FIELDS.each_with_object({}) do |key, out|
        value = entry[key]
        out[key] = value if value.is_a?(String) || value.is_a?(Numeric) ||
                            value == true || value == false
      end
    end

    def append_membership_history!(data, kind:, occurred_at:, before:, after:)
      event = {
        "schema" => "hive-project-membership",
        "schema_version" => 1,
        "kind" => kind,
        "occurred_at" => occurred_at,
        "before" => before,
        "after" => after
      }
      event["event_id"] = Digest::SHA256.hexdigest(
        JSON.generate(canonical_membership_value(event))
      )
      data["project_membership_history"] = Array(data["project_membership_history"])
      ids = data["project_membership_event_ids"]
      unless ids.is_a?(Hash)
        ids = data["project_membership_history"].each_with_object({}) do |row, index|
          index[row["event_id"]] = true if row.is_a?(Hash) && row["event_id"].is_a?(String)
        end
      end
      unless ids[event["event_id"]]
        data["project_membership_history"] << event
        ids[event["event_id"]] = true
      end
      data["project_membership_event_ids"] = ids
      event
    end

    def canonical_membership_value(value)
      case value
      when Hash
        value.keys.map(&:to_s).sort.to_h do |key|
          source = value.key?(key) ? key : value.keys.find { |candidate| candidate.to_s == key }
          [ key, canonical_membership_value(value.fetch(source)) ]
        end
      when Array then value.map { |child| canonical_membership_value(child) }
      else value
      end
    end

    def normalize_membership_time(value)
      (value.is_a?(Time) ? value : Time.iso8601(value.to_s)).utc.iso8601(6)
    rescue ArgumentError, TypeError
      raise ConfigError, "project membership time must be an ISO-8601 timestamp"
    end

    def realpath_or_nil(path)
      File.realpath(path)
    rescue SystemCallError, ArgumentError
      nil
    end

    # Recursive deep-merge: descends into nested Hashes so a partial
    # override like `review: { ci: { command: "bin/ci" } }` keeps every
    # other default at `review.ci.*` and at every other `review.*` key
    # intact. Arrays replace wholesale (no per-element merge) — this is
    # the explicit semantic for ordered lists like `review.reviewers`,
    # where per-element merge would have ambiguous semantics, and it
    # generalises to any Array-typed setting. Scalars override directly.
    #
    # Closes doc-review F3 (P0): the previous implementation was a
    # single-level Hash#merge that would wipe sibling keys whenever a
    # user override touched a 3+-deep nested path.
    def merge_defaults(data)
      deep_merge(deep_dup(DEFAULTS), data)
    end

    def deep_merge(base, override)
      return override unless base.is_a?(Hash) && override.is_a?(Hash)

      out = {}
      base.each { |k, v| out[k] = v }
      override.each do |k, v|
        out[k] = base.key?(k) ? deep_merge(base[k], v) : v
      end
      out
    end

    def deep_dup(obj)
      case obj
      when Hash then obj.each_with_object({}) { |(k, v), h| h[k] = deep_dup(v) }
      when Array then obj.map { |v| deep_dup(v) }
      else obj
      end
    end

    # Validate the merged config. Raises Hive::ConfigError on any issue
    # so callers see a single error class for "config is bad" regardless
    # of which field is at fault. Validation runs after merge so a
    # default value cannot be the cause of a failure — only user input
    # ever fails validation.
    def validate!(cfg, source_path)
      validate_hash_shaped_keys!(cfg, source_path)
      validate_models!(cfg, source_path)
      validate_plan_review!(cfg, source_path)
      reject_nested_provider_routing!(cfg, source_path)
      validate_stage_skill_by_agent!(cfg, source_path)
      validate_reviewers!(cfg, source_path)
      validate_review_adhoc!(cfg, source_path)
      validate_limit_fallback!(cfg, REVIEW_LIMIT_FALLBACK_PATH, source_path)
      validate_implementation!(cfg, source_path)
      validate_review_fix_auto_commit!(cfg, source_path)
      validate_artifact_evidence!(cfg, source_path)
      validate_role_agent_names!(cfg, source_path)
      validate_agent_overrides!(cfg, source_path)
      validate_provider_routing!(cfg, source_path)
      validate_claude_permission_mode!(cfg, source_path)
      validate_permissions!(cfg, source_path)
      validate_mcp!(cfg, source_path)
      validate_dependency_gate_stage!(cfg, source_path)
      validate_brainstorm_runtime!(cfg, source_path)
      validate_review_attempts!(cfg, source_path)
      validate_attempt_timers!(cfg, source_path)
      validate_proposals!(cfg, source_path)
      validate_conditions!(cfg, source_path)
      validate_artifact_capture!(cfg, source_path)
      validate_verify!(cfg, source_path)
      validate_daemon!(cfg, source_path)
      validate_web_config!(cfg, source_path)
      validate_screenote!(cfg, source_path)
      validate_babysitter!(cfg, source_path)
      validate_patrol!(cfg, source_path)
      validate_refactor_patrol!(cfg, source_path)
      validate_removed_digest!(cfg, source_path)
      validate_answer_digest!(cfg, source_path)
      validate_daily_digest!(cfg, source_path)
      validate_model_routing_capabilities!(cfg, source_path)
      validate_bot_config!(cfg, source_path)
      validate_rebase!(cfg, source_path)
      validate_command_receipts!(cfg, source_path)
    end

    # Top-level keys that MUST be Hashes when present. A scalar override
    # (e.g. YAML `brainstorm: claude` instead of `brainstorm: { agent: claude }`)
    # would otherwise survive deep_merge — `deep_merge(default_hash, "claude")`
    # returns the override unchanged, since override is not a Hash — and
    # crash later as TypeError/NoMethodError when stage code calls
    # `cfg.dig("brainstorm", "agent")`. Surface the shape mismatch loudly at
    # load time with a typed ConfigError instead.
    HASH_SHAPED_KEYS = %w[
      brainstorm
      claude
      mcp
      models
      plan
      plan_review
      execute
      conditions
      open_pr
      verify
      artifacts
      finalize
      implementation
      budget_usd
      timeout_sec
      review
      agents
      daemon
      web
      screenote
      babysitter
      patrol
      refactor_patrol
      answer_digest
      daily_digest
      bot
      proposals
      rebase
      command_receipts
    ].freeze

    COMMAND_RECEIPT_KEYS = %w[
      keyed_intake_enabled nonterminal_limit concurrency_limit byte_admission_limit staffing
    ].freeze
    COMMAND_RECEIPT_STAFFING_KEYS = %w[
      operator_count response_business_days minutes_per_namespace_per_day
    ].freeze

    def validate_command_receipts!(cfg, source_path)
      receipts = cfg.fetch("command_receipts")
      validate_closed_mapping!(receipts, COMMAND_RECEIPT_KEYS, "command_receipts", source_path)
      unless [ true, false ].include?(receipts["keyed_intake_enabled"])
        raise ConfigError,
              "command_receipts.keyed_intake_enabled in #{describe_source(source_path)} must be true or false"
      end
      %w[nonterminal_limit concurrency_limit byte_admission_limit].each do |key|
        validate_bounded_integer!(
          receipts[key], "command_receipts.#{key}", 1, 1_000_000_000_000, source_path
        )
      end
      staffing = receipts["staffing"]
      unless staffing.is_a?(Hash)
        raise ConfigError, "command_receipts.staffing in #{describe_source(source_path)} must be a Hash"
      end
      validate_closed_mapping!(
        staffing, COMMAND_RECEIPT_STAFFING_KEYS, "command_receipts.staffing", source_path
      )
      %w[operator_count response_business_days].each do |key|
        validate_bounded_integer!(
          staffing[key], "command_receipts.staffing.#{key}", 1, 100_000, source_path
        )
      end
      minutes = staffing["minutes_per_namespace_per_day"]
      unless minutes.nil? || (minutes.is_a?(Numeric) && minutes >= 0 && minutes.finite?)
        raise ConfigError,
              "command_receipts.staffing.minutes_per_namespace_per_day in " \
              "#{describe_source(source_path)} must be a nonnegative number or null"
      end
    end

    def validate_hash_shaped_keys!(cfg, source_path)
      HASH_SHAPED_KEYS.each do |key|
        next unless cfg.key?(key)

        value = cfg[key]
        next if value.is_a?(Hash)

        raise ConfigError,
              "#{key} in #{describe_source(source_path)} must be a Hash; " \
              "got #{value.inspect} (#{value.class}). Either remove the key " \
              "(defaults will apply) or supply `#{key}: { ... }` with the right shape."
      end
    end

    def validate_models!(cfg, source_path)
      return unless cfg.key?("models")

      cfg["models"] = Hive::ModelRouting.parse(
        cfg["models"],
        source: describe_source(source_path)
      )
    end

    PLAN_REVIEW_KEYS = %w[
      enabled classifier_version minimum_level coding skip protected_paths attempts
      coverage adapter reviewers routes approval_policies mcp adversarial_min_level
      max_revision_rounds
    ].freeze
    PLAN_REVIEW_NESTED_KEYS = {
      "coding" => %w[minimum_level],
      "skip" => %w[max_files max_bytes],
      "attempts" => %w[max_transient timeout_sec],
      "coverage" => %w[required optional],
      "max_revision_rounds" => %w[standard mandatory],
      "reviewers" => %w[primary adversarial verification],
      "routes" => %w[
        primary adversarial verification fallbacks decision_triage planner_revision_fallback
      ]
    }.freeze
    PLAN_REVIEW_ADAPTERS = %w[ce_doc_review].freeze
    PLAN_REVIEW_BENCHMARK_OPT_OUT_ENV = "HIVE_BENCH_ALLOW_DISABLED_PLAN_REVIEW"
    PLAN_REVIEW_NAME = /\A[a-z][a-z0-9_]{0,63}\z/
    PLAN_REVIEW_POLICY_KEYS = %w[
      id version action risk paths valid_from valid_until revoked
    ].freeze

    def validate_plan_review!(cfg, source_path)
      review = cfg.fetch("plan_review")
      validate_closed_mapping!(review, PLAN_REVIEW_KEYS, "plan_review", source_path)
      benchmark_opt_out = review["enabled"] == false &&
        ENV[PLAN_REVIEW_BENCHMARK_OPT_OUT_ENV] == "1"
      unless review["enabled"] == true || benchmark_opt_out
        raise ConfigError,
              "plan_review.enabled in #{describe_source(source_path)} must be true; " \
              "built-in coding review cannot be disabled"
      end

      validate_bounded_integer!(review["classifier_version"],
                                "plan_review.classifier_version", 1, 1_000_000, source_path)
      validate_plan_review_level!(review["minimum_level"], "plan_review.minimum_level", source_path)
      PLAN_REVIEW_NESTED_KEYS.each do |key, allowed|
        value = review[key]
        unless value.is_a?(Hash)
          raise ConfigError,
                "plan_review.#{key} in #{describe_source(source_path)} must be a Hash"
        end
        validate_closed_mapping!(value, allowed, "plan_review.#{key}", source_path)
      end
      validate_plan_review_level!(review.dig("coding", "minimum_level"),
                                  "plan_review.coding.minimum_level", source_path)
      # YAML 1.1 parses a bare `off` as false; accept it as the "off" level.
      review["adversarial_min_level"] = "off" if review["adversarial_min_level"] == false
      unless %w[standard mandatory off].include?(review["adversarial_min_level"])
        raise ConfigError,
              "plan_review.adversarial_min_level in #{describe_source(source_path)} must be " \
              "\"standard\", \"mandatory\" or \"off\"; got #{review['adversarial_min_level'].inspect}"
      end
      %w[standard mandatory].each do |level|
        validate_bounded_integer!(review.dig("max_revision_rounds", level),
                                  "plan_review.max_revision_rounds.#{level}", 1, 10, source_path)
      end
      validate_bounded_integer!(review.dig("skip", "max_files"),
                                "plan_review.skip.max_files", 1, 100, source_path)
      validate_bounded_integer!(review.dig("skip", "max_bytes"),
                                "plan_review.skip.max_bytes", 1_024, 1_048_576, source_path)
      validate_path_glob_list!(review["protected_paths"], "plan_review.protected_paths", source_path)
      validate_bounded_integer!(review.dig("attempts", "max_transient"),
                                "plan_review.attempts.max_transient", 0, 10, source_path)
      validate_bounded_integer!(review.dig("attempts", "timeout_sec"),
                                "plan_review.attempts.timeout_sec", 1, 7_200, source_path)

      unless PLAN_REVIEW_ADAPTERS.include?(review["adapter"])
        raise ConfigError,
              "plan_review.adapter in #{describe_source(source_path)} must be one of " \
              "#{PLAN_REVIEW_ADAPTERS.inspect}; got #{review['adapter'].inspect}"
      end
      review.fetch("reviewers").each do |key, route|
        next if Hive::ModelRouting.known?(route)

        raise ConfigError,
              "plan_review.reviewers.#{key} in #{describe_source(source_path)} must name a " \
              "registered model route; got #{route.inspect}"
      end
      validate_plan_review_routes!(review.fetch("routes"), source_path)
      validate_plan_review_coverage!(review.fetch("coverage"), source_path)
      validate_plan_review_approval_policies!(review.fetch("approval_policies"), source_path)
    end

    def validate_closed_mapping!(value, allowed, label, source_path)
      unknown = value.keys.map(&:to_s) - allowed
      return if unknown.empty?

      raise ConfigError,
            "#{label} in #{describe_source(source_path)} has unknown field(s): " \
            "#{unknown.sort.join(', ')}"
    end

    def validate_plan_review_level!(value, label, source_path)
      Hive::PlanReview.level!(value, label: "#{label} in #{describe_source(source_path)}")
    end

    def validate_bounded_integer!(value, label, min, max, source_path)
      return if value.is_a?(Integer) && value.between?(min, max)

      raise ConfigError,
            "#{label} in #{describe_source(source_path)} must be an Integer at least #{min} " \
            "and at most #{max}; got #{value.inspect}"
    end

    def validate_plan_review_coverage!(coverage, source_path)
      %w[required optional].each do |key|
        values = coverage[key]
        unless values.is_a?(Array) &&
               values.all? { |name| name.is_a?(String) && PLAN_REVIEW_NAME.match?(name) }
          raise ConfigError,
                "plan_review.coverage.#{key} in #{describe_source(source_path)} must be an Array " \
                "of lowercase coverage names"
        end
        if values.uniq.length != values.length
          raise ConfigError,
                "plan_review.coverage.#{key} in #{describe_source(source_path)} contains duplicates"
        end
      end
      overlap = coverage.fetch("required") & coverage.fetch("optional")
      return if overlap.empty?

      raise ConfigError,
            "plan_review coverage in #{describe_source(source_path)} cannot be both required and " \
            "optional: #{overlap.inspect}"
    end

    def validate_plan_review_routes!(routes, source_path)
      route_keys = %w[agent model family effort route]
      %w[primary adversarial verification].each do |role|
        row = routes[role]
        unless row.is_a?(Hash)
          raise ConfigError, "plan_review.routes.#{role} in #{describe_source(source_path)} must be a Hash"
        end
        validate_closed_mapping!(row, route_keys, "plan_review.routes.#{role}", source_path)
        validate_plan_review_route_row!(row, "plan_review.routes.#{role}", source_path)
      end
      fallbacks = routes["fallbacks"]
      unless fallbacks.is_a?(Array)
        raise ConfigError, "plan_review.routes.fallbacks in #{describe_source(source_path)} must be an Array"
      end
      fallbacks.each_with_index do |row, index|
        unless row.is_a?(Hash)
          raise ConfigError,
                "plan_review.routes.fallbacks[#{index}] in #{describe_source(source_path)} must be a Hash"
        end
        validate_closed_mapping!(row, route_keys, "plan_review.routes.fallbacks[#{index}]", source_path)
        validate_plan_review_route_row!(row, "plan_review.routes.fallbacks[#{index}]", source_path)
      end
      # Optional rows: decision triage (otherwise it uses the verification
      # route) and the planner revision fallback.
      %w[decision_triage planner_revision_fallback].each do |role|
        next unless routes.key?(role)

        row = routes[role]
        unless row.is_a?(Hash)
          raise ConfigError, "plan_review.routes.#{role} in #{describe_source(source_path)} must be a Hash"
        end
        validate_closed_mapping!(row, route_keys, "plan_review.routes.#{role}", source_path)
        validate_plan_review_route_row!(row, "plan_review.routes.#{role}", source_path)
      end
    end

    def validate_plan_review_route_row!(row, label, source_path)
      validate_agent_name!(row["agent"], "#{label}.agent", source_path)
      %w[model family route].each do |key|
        unless row[key].is_a?(String) && !row[key].strip.empty?
          raise ConfigError, "#{label}.#{key} in #{describe_source(source_path)} must be non-empty"
        end
      end
      unless Hive::ModelRouting::EFFORT_VALUES.include?(row["effort"])
        raise ConfigError,
              "#{label}.effort in #{describe_source(source_path)} must be one of " \
              "#{Hive::ModelRouting::EFFORT_VALUES.inspect}"
      end
    end

    def validate_plan_review_approval_policies!(policies, source_path)
      unless policies.is_a?(Array)
        raise ConfigError,
              "plan_review.approval_policies in #{describe_source(source_path)} must be an Array"
      end
      ids = Set.new
      policies.each_with_index do |policy, index|
        label = "plan_review.approval_policies[#{index}]"
        unless policy.is_a?(Hash)
          raise ConfigError, "#{label} in #{describe_source(source_path)} must be a Hash"
        end
        validate_closed_mapping!(policy, PLAN_REVIEW_POLICY_KEYS, label, source_path)
        id = policy["id"]
        unless id.is_a?(String) && PLAN_REVIEW_NAME.match?(id) && ids.add?(id)
          raise ConfigError,
                "#{label}.id in #{describe_source(source_path)} must be a unique lowercase identifier"
        end
        validate_bounded_integer!(policy["version"], "#{label}.version", 1, 1_000_000, source_path)
        unless policy["action"] == "approve_finding"
          raise ConfigError,
                "#{label}.action in #{describe_source(source_path)} must be approve_finding"
        end
        unless Hive::PlanReview::Finding::RISKS.include?(policy["risk"])
          raise ConfigError,
                "#{label}.risk in #{describe_source(source_path)} must be one of " \
                "#{Hive::PlanReview::Finding::RISKS.inspect}"
        end
        validate_path_glob_list!(policy["paths"], "#{label}.paths", source_path)
        unless policy["revoked"] == true || policy["revoked"] == false
          raise ConfigError, "#{label}.revoked in #{describe_source(source_path)} must be true or false"
        end
        %w[valid_from valid_until].each do |key|
          begin
            Time.iso8601(policy.fetch(key))
          rescue ArgumentError, TypeError, KeyError
            raise ConfigError,
                  "#{label}.#{key} in #{describe_source(source_path)} must be an ISO-8601 timestamp"
          end
        end
      end
    end

    def validate_provider_routing!(cfg, source_path)
      provider_routing_entries(cfg).each do |entry|
        next if entry.fetch(:routing).nil?

        Hive::ProviderRouting::Configuration.from(
          cfg: cfg,
          stage_name: entry.fetch(:stage),
          routing: entry.fetch(:routing),
          source: "#{entry.fetch(:label)}.routing in #{describe_source(source_path)}"
        )
      end
    end

    def provider_routing_configured?(cfg)
      provider_routing_entries(cfg).any? do |entry|
        explicit_provider_pool?(entry.fetch(:routing))
      end
    end

    def provider_routing_entries(cfg)
      entries = []
      {
        "brainstorm" => "brainstorm",
        "plan" => "plan",
        "execute" => "execute",
        "open_pr" => "open_pr",
        "artifacts" => "artifacts",
        "finalize" => "finalize",
        "rebase" => "rebase",
        "babysitter" => "babysitter",
        "patrol" => "patrol"
      }.each do |label, stage|
        block = cfg[label]
        entries << { label: label, stage: stage, routing: block["routing"] } if block.is_a?(Hash)
      end

      review = cfg["review"]
      if review.is_a?(Hash)
        entries << { label: "review", stage: "review", routing: review["routing"] }
      end
      entries.freeze
    end
    private_class_method :provider_routing_entries

    def explicit_provider_pool?(routing)
      routing.is_a?(Hash) && (routing.key?("pool") || routing.key?(:pool))
    end
    private_class_method :explicit_provider_pool?

    # Provider selection is persisted once for the enclosing durable attempt.
    # Review role/reviewer spawns cannot independently reserve or journal a
    # route, so accepting a nested pool would promise behavior that the
    # attempt record cannot enforce. Per-actor model/effort and permissions
    # remain supported; provider routing belongs at review.routing or
    # patrol.routing.
    def reject_nested_provider_routing!(cfg, source_path)
      nested = []
      review = cfg["review"]
      if review.is_a?(Hash)
        %w[ci triage fix browser_test].each do |role|
          block = review[role]
          nested << [ "review.#{role}", block, "review.routing" ]
        end
        Array(review["reviewers"]).each_with_index do |block, index|
          nested << [ "review.reviewers[#{index}]", block, "review.routing" ]
        end
        adhoc = review["adhoc"]
        if adhoc.is_a?(Hash)
          Array(adhoc["reviewers"]).each_with_index do |block, index|
            nested << [ "review.adhoc.reviewers[#{index}]", block, "review.routing" ]
          end
        end
      end

      patrol_review = cfg.dig("patrol", "review") if cfg["patrol"].is_a?(Hash)
      if patrol_review.is_a?(Hash)
        Array(patrol_review["reviewers"]).each_with_index do |block, index|
          nested << [ "patrol.review.reviewers[#{index}]", block, "patrol.routing" ]
        end
      end

      unsupported = nested.find do |_label, block, _supported|
        block.is_a?(Hash) && block.key?("routing")
      end
      return unless unsupported

      label, _block, supported = unsupported
      raise ConfigError,
            "#{label}.routing in #{describe_source(source_path)} cannot own provider routing; " \
            "the enclosing durable attempt owns one route, so configure #{supported} instead"
    end
    private_class_method :reject_nested_provider_routing!

    # Validate only routed controls that can reach a concrete built-in launch
    # under this merged project configuration. Structural validation happens
    # in validate_models!; this second pass resolves exact/coarse shadowing and
    # asks the selected AgentProfile about the effective field. It intentionally
    # performs no binary/version probe and therefore stays a pure load barrier.
    def validate_model_routing_capabilities!(cfg, source_path)
      models = cfg.fetch("models", Hive::ModelRouting::EMPTY_MODELS)
      return if models.empty?

      calls = reachable_model_routing_calls(cfg)
      Hive::ModelRouting.validate_effective!(models: models, calls: calls) do |control|
        control.profile.validate_routed_control!(
          control,
          source: describe_source(source_path)
        )
      end
    end

    def reachable_model_routing_calls(cfg)
      calls = []
      execute_agent = cfg.dig("execute", "agent") || "claude"

      add_model_routing_call(
        calls, cfg, "brainstorm", cfg.dig("brainstorm", "agent"),
        current: model_routing_current(cfg["brainstorm"])
      )
      add_model_routing_call(
        calls, cfg, "plan", cfg.dig("plan", "agent"),
        current: model_routing_current(cfg["plan"])
      )
      plan_review = cfg.fetch("plan_review")
      %w[primary adversarial verification].each do |role|
        route = plan_review.dig("routes", role)
        add_model_routing_call(
          calls, cfg, plan_review.dig("reviewers", role), route.fetch("agent"),
          current: model_routing_current(route)
        )
      end
      add_model_routing_call(
        calls, cfg, "execute_implementation", execute_agent,
        current: model_routing_current(cfg["execute"])
      )
      add_model_routing_call(
        calls, cfg, "open_pr", cfg.dig("open_pr", "agent") || execute_agent,
        current: model_routing_current(cfg["open_pr"])
      )
      add_model_routing_call(
        calls, cfg, "artifacts", artifacts_evidence_agent(cfg, "inference"),
        current: model_routing_current(cfg.dig("artifacts", "evidence", "inference"))
      )
      add_model_routing_call(
        calls, cfg, "artifacts", artifacts_evidence_agent(cfg, "producer"),
        current: model_routing_current(cfg.dig("artifacts", "evidence", "producer"))
      )
      add_model_routing_call(
        calls, cfg, "artifacts", artifacts_evidence_agent(cfg, "reviewer"),
        current: model_routing_current(cfg.dig("artifacts", "evidence", "reviewer"))
      )
      add_model_routing_call(
        calls, cfg, "finalize", cfg.dig("finalize", "agent"),
        current: model_routing_current(cfg["finalize"])
      )

      add_model_routing_call(
        calls, cfg, "rebase", execute_agent,
        enabled: cfg.dig("rebase", "enabled") == true,
        current: model_routing_current(cfg["rebase"])
      )
      # Diagnosis is operator-triggerable for every red implementation task;
      # it has no enable switch even when the daemon is disabled.
      add_model_routing_call(calls, cfg, "diagnose", execute_agent)
      add_model_routing_call(
        calls, cfg, "babysitter", cfg.dig("babysitter", "agent") || execute_agent,
        enabled: cfg.dig("babysitter", "enabled") == true,
        current: model_routing_current(cfg["babysitter"])
      )

      review = cfg.fetch("review")
      add_model_routing_call(
        calls, cfg, "review_ci", review.dig("ci", "agent") || execute_agent,
        enabled: command_configured?(review.dig("ci", "command")) ||
          review.dig("github_checks", "enabled") != false,
        current: model_routing_current(review["ci"])
      )
      add_model_routing_call(
        calls, cfg, "review_triage", review.dig("triage", "agent") || "claude",
        enabled: review.dig("triage", "enabled") == true,
        current: model_routing_current(review["triage"])
      )
      add_model_routing_call(
        calls, cfg, "review_fix", review.dig("fix", "agent") || execute_agent,
        current: model_routing_current(review["fix"])
      )
      add_model_routing_call(
        calls, cfg, "review_browser", review.dig("browser_test", "agent") || "claude",
        enabled: review.dig("browser_test", "enabled") == true,
        current: model_routing_current(review["browser_test"])
      )
      add_reviewer_model_routing_calls(calls, cfg, review["reviewers"])
      add_reviewer_model_routing_calls(calls, cfg, review.dig("adhoc", "reviewers"))

      patrol = cfg.fetch("patrol")
      patrol_enabled = patrol["enabled"] == true
      patrol_agent = patrol["agent"] || "claude"
      patrol_fix = patrol.fetch("fix")
      patrol_fix_agent = patrol_fix["agent"] || patrol_agent
      patrol_fix_current = model_routing_current(patrol)
      if patrol_fix["agent"] && patrol_fix_agent.to_s != patrol_agent.to_s
        patrol_fix_current = Hive::ModelRouting::EMPTY_MODELS
      end
      patrol_fix_current = patrol_fix_current.merge(model_routing_current(patrol_fix))
      add_model_routing_call(
        calls, cfg, "patrol_review", patrol_agent,
        enabled: patrol_enabled,
        current: model_routing_current(patrol)
      )
      add_model_routing_call(
        calls, cfg, "patrol_fix", patrol_fix_agent,
        enabled: patrol_enabled,
        current: patrol_fix_current
      )
      if patrol_enabled && patrol["review_prs"] == true
        add_reviewer_model_routing_calls(calls, cfg, patrol.dig("review", "reviewers"))
      end

      refactor = cfg.fetch("refactor_patrol")
      refactor_enabled = refactor["enabled"] == true
      refactor_review_agent = refactor["agent"] || execute_agent
      add_model_routing_call(
        calls, cfg, "patrol_review", refactor_review_agent,
        enabled: refactor_enabled,
        current: model_routing_current(refactor)
      )
      auto_fix = refactor.fetch("auto_fix")
      add_model_routing_call(
        calls, cfg, "patrol_fix", auto_fix["agent"] || refactor_review_agent,
        enabled: refactor_enabled && auto_fix["enabled"] == true,
        current: model_routing_current(refactor).merge(model_routing_current(auto_fix))
      )
      calls.freeze
    end
    private_class_method :reachable_model_routing_calls

    def add_reviewer_model_routing_calls(calls, cfg, reviewers)
      Array(reviewers).each do |spec|
        next unless spec.is_a?(Hash)
        next if spec["kind"].to_s == "linter"

        add_model_routing_call(
          calls, cfg, "review_reviewers", spec["agent"] || "claude",
          current: model_routing_current(spec)
        )
      end
    end
    private_class_method :add_reviewer_model_routing_calls

    def add_model_routing_call(calls, cfg, stage, agent, enabled: true, current: {})
      return unless enabled

      profile = Hive::AgentProfiles.lookup(agent || "claude", cfg: cfg)
      calls << {
        stage: stage,
        profile: profile,
        provider: profile.name,
        current: current
      }
    end
    private_class_method :add_model_routing_call

    def model_routing_current(block)
      return Hive::ModelRouting::EMPTY_MODELS unless block.is_a?(Hash)

      {
        model: block["model"],
        effort: block["effort"]
      }.compact
    end
    private_class_method :model_routing_current

    def command_configured?(command)
      return false if command.nil?
      return !command.strip.empty? if command.is_a?(String)

      !Array(command).empty?
    end
    private_class_method :command_configured?

    def validate_conditions!(cfg, source_path)
      settings = cfg.fetch("conditions", {})
      allowed = %w[authority stages]
      unknown = settings.keys - allowed
      unless unknown.empty?
        raise ConfigError,
              "conditions in #{describe_source(source_path)} has unknown keys: #{unknown.join(', ')}"
      end
      authority = settings.fetch("authority", "markers").to_s
      unless Hive::Conditions::Migration::MODES.include?(authority)
        raise ConfigError,
              "conditions.authority in #{describe_source(source_path)} must be markers, shadow, or conditions"
      end
      stages = settings.fetch("stages", {})
      unless stages.is_a?(Hash)
        raise ConfigError, "conditions.stages in #{describe_source(source_path)} must be a Hash"
      end
      stages.each do |stage, mode|
        unless Hive::Stages::DIRS.include?(stage.to_s)
          raise ConfigError, "conditions.stages has unknown stage #{stage.inspect}"
        end
        begin
          Hive::Conditions::Migration.validate_mode!(mode.to_s, stage.to_s)
        rescue Hive::Conditions::InvalidMigrationMode => e
          raise ConfigError, "conditions.stages.#{stage} in #{describe_source(source_path)}: #{e.message}"
        end
      end
    end

    def validate_verify!(cfg, source_path)
      verify = cfg.fetch("verify")
      validate_closed_mapping!(verify, DEFAULTS.fetch("verify").keys, "verify", source_path)
      unless %w[auto required disabled].include?(verify["mode"])
        raise ConfigError, "verify.mode in #{describe_source(source_path)} must be auto, required, or disabled"
      end

      path = verify["path"]
      unless path.is_a?(String) && !path.empty? && path.bytesize <= 4096 &&
             !path.match?(/[[:cntrl:]\\]|\A[A-Za-z]:/) &&
             path.split("/", -1).none? { |part| [ "", ".", ".." ].include?(part) }
        raise ConfigError, "verify.path in #{describe_source(source_path)} must be a project-relative executable path without traversal"
      end

      timeout = verify["launch_timeout_sec"]
      unless timeout.is_a?(Integer) && timeout.between?(10, 600)
        raise ConfigError, "verify.launch_timeout_sec in #{describe_source(source_path)} must be an integer between 10 and 600"
      end
    end

    def validate_artifact_capture!(cfg, source_path)
      capture = cfg.dig("artifacts", "capture")
      unless capture.is_a?(Hash)
        raise ConfigError,
              "artifacts.capture in #{describe_source(source_path)} must be a Hash; " \
              "got #{capture.inspect} (#{capture.class})"
      end

      unknown_capture = capture.keys - %w[provider]
      unless unknown_capture.empty?
        raise ConfigError,
              "artifacts.capture in #{describe_source(source_path)} has unknown keys: " \
              "#{unknown_capture.map(&:inspect).sort.join(', ')}"
      end

      provider = capture["provider"]
      return if provider.nil?

      unless provider.is_a?(Hash)
        raise ConfigError,
              "artifacts.capture.provider in #{describe_source(source_path)} must be a Hash or nil; " \
              "got #{provider.inspect} (#{provider.class})"
      end

      unknown_provider = provider.keys - %w[name command timeout_sec]
      unless unknown_provider.empty?
        raise ConfigError,
              "artifacts.capture.provider in #{describe_source(source_path)} has unknown keys: " \
              "#{unknown_provider.map(&:inspect).sort.join(', ')}"
      end

      name = provider["name"]
      unless name.is_a?(String) && name.match?(/\A[a-z][a-z0-9_-]{0,63}\z/)
        raise ConfigError,
              "artifacts.capture.provider.name in #{describe_source(source_path)} must match " \
              "[a-z][a-z0-9_-]{0,63}"
      end

      command = provider["command"]
      unless command.is_a?(Array) && command.length.between?(1, 32) &&
             command.all? { |part| part.is_a?(String) && !part.empty? && part.bytesize <= 4096 && !part.include?("\0") }
        raise ConfigError,
              "artifacts.capture.provider.command in #{describe_source(source_path)} must be an " \
              "Array of 1..32 non-empty String argv values"
      end
      command_bytes = command.sum { |part| part.bytesize + 1 }
      if command_bytes > Hive::PROJECT_CAPTURE_PROVIDER_MAX_COMMAND_BYTES
        raise ConfigError,
              "artifacts.capture.provider.command total argv in #{describe_source(source_path)} " \
              "must not exceed #{Hive::PROJECT_CAPTURE_PROVIDER_MAX_COMMAND_BYTES} bytes"
      end
      executable = command.first.tr("\\", "/")
      segments = executable.split("/", -1)
      if executable.start_with?("/") || executable.match?(/\A[A-Za-z]:\//) ||
         segments.any? { |segment| segment.empty? || segment == "." || segment == ".." }
        raise ConfigError,
              "artifacts.capture.provider.command[0] in #{describe_source(source_path)} must be a " \
              "project-relative executable path without traversal"
      end

      timeout = provider.fetch("timeout_sec", 120)
      return if timeout.is_a?(Integer) && timeout.between?(1, 600)

      raise ConfigError,
            "artifacts.capture.provider.timeout_sec in #{describe_source(source_path)} must be an " \
            "integer between 1 and 600"
    end

    def validate_artifact_evidence!(cfg, source_path)
      evidence = cfg.dig("artifacts", "evidence")
      unless evidence.is_a?(Hash)
        raise ConfigError, "artifacts.evidence in #{describe_source(source_path)} must be a Hash"
      end
      unknown = evidence.keys - %w[max_recaptures inference producer reviewer]
      unless unknown.empty?
        raise ConfigError, "artifacts.evidence has unknown roles: #{unknown.sort.join(', ')}"
      end

      max_recaptures = evidence["max_recaptures"]
      unless max_recaptures.is_a?(Integer) && max_recaptures.between?(0, 2)
        raise ConfigError,
              "artifacts.evidence.max_recaptures in #{describe_source(source_path)} " \
              "must be an integer from 0 through 2"
      end

      %w[inference producer reviewer].each do |role|
        block = evidence[role]
        unless block.is_a?(Hash)
          raise ConfigError, "artifacts.evidence.#{role} in #{describe_source(source_path)} must be a Hash"
        end
        allowed = %w[agent model effort]
        allowed << "permissions" unless role == "producer"
        allowed << "capabilities" if role == "reviewer"
        extra = block.keys - allowed
        unless extra.empty?
          raise ConfigError, "artifacts.evidence.#{role} has unknown keys: #{extra.sort.join(', ')}"
        end
        %w[model effort].each do |field|
          value = block[field]
          next if value.nil? || (value.is_a?(String) && !value.strip.empty?)

          raise ConfigError,
                "artifacts.evidence.#{role}.#{field} in #{describe_source(source_path)} " \
                "must be a non-empty String when present"
        end
      end

      capabilities = evidence.dig("reviewer", "capabilities")
      unless capabilities.is_a?(Hash) &&
             (capabilities.keys - %w[proof_kinds temporal_video]).empty?
        raise ConfigError, "artifacts.evidence.reviewer.capabilities must be a closed Hash"
      end
      kinds = capabilities["proof_kinds"]
      known = %w[screenshot video terminal document]
      unless kinds.is_a?(Array) && kinds.any? && kinds.uniq == kinds && (kinds - known).empty?
        raise ConfigError, "artifacts.evidence.reviewer.capabilities.proof_kinds is invalid"
      end
      unless [ true, false ].include?(capabilities["temporal_video"])
        raise ConfigError, "artifacts.evidence.reviewer.capabilities.temporal_video must be boolean"
      end
    end

    def artifacts_evidence_agent(cfg, role)
      cfg.dig("artifacts", "evidence", role, "agent") || cfg.dig("artifacts", "agent")
    end
    private_class_method :artifacts_evidence_agent

    def validate_stage_skill_by_agent!(cfg, source_path)
      %w[brainstorm plan].each do |stage|
        value = cfg.dig(stage, "skill_by_agent")
        next if value.nil?

        unless value.is_a?(Hash)
          raise ConfigError,
                "#{stage}.skill_by_agent in #{describe_source(source_path)} must be a Hash; " \
                "got #{value.inspect} (#{value.class})"
        end

        value.each do |agent, skill|
          unless skill.is_a?(String) || skill.is_a?(Symbol)
            raise ConfigError,
                  "#{stage}.skill_by_agent.#{agent} in #{describe_source(source_path)} must be a String; " \
                  "got #{skill.inspect} (#{skill.class})"
          end
        end
      end
    end

    # Numeric review-loop knobs that must be positive integers.
    #
    # Path        | Why must be ≥ 1
    # ------------|----------------
    # review.ci.max_attempts            | 0 → CiFix runs once and bails before spawning fix
    # review.browser_test.max_attempts  | 0 → BrowserTest writes browser-blocked.md without spawning
    # review.max_passes                 | 0 → pass loop exits before Phase 2 runs
    # review.max_wall_clock_sec         | 0 → wall_clock_exceeded? trips on first check
    POSITIVE_INTEGER_KEYS = [
      [ %w[review ci max_attempts], "review.ci.max_attempts" ],
      [ %w[review triage max_attempts], "review.triage.max_attempts" ],
      [ %w[review browser_test max_attempts], "review.browser_test.max_attempts" ],
      [ %w[review max_passes], "review.max_passes" ],
      [ %w[review severity_gate_from_pass], "review.severity_gate_from_pass" ],
      [ %w[review max_wall_clock_sec], "review.max_wall_clock_sec" ]
    ].freeze

    def validate_review_attempts!(cfg, source_path)
      POSITIVE_INTEGER_KEYS.each do |path, label|
        value = cfg.dig(*path)
        next if value.nil?

        unless value.is_a?(Integer) && value.positive?
          raise ConfigError,
                "#{label} in #{describe_source(source_path)} must be a positive integer (>= 1); " \
                "got #{value.inspect} (#{value.class})"
        end
      end
    end

    def review_fix_auto_commit_config(cfg, source_path)
      fix = cfg.dig("review", "fix")
      return nil if fix.nil?

      unless fix.is_a?(Hash)
        raise ConfigError,
              "review.fix in #{describe_source(source_path)} must be a Hash; got #{fix.inspect} (#{fix.class})"
      end

      auto_commit = fix["auto_commit"]
      return nil if auto_commit.nil?

      unless auto_commit.is_a?(Hash)
        raise ConfigError,
              "review.fix.auto_commit in #{describe_source(source_path)} must be a Hash; " \
              "got #{auto_commit.inspect} (#{auto_commit.class}). To disable the fallback scope check, " \
              "set review.fix.auto_commit.scope_check.enabled to false."
      end

      auto_commit
    end

    def validate_review_fix_auto_commit_scope_config!(scope, source_path)
      return if scope.nil?

      unless scope.is_a?(Hash)
        raise ConfigError,
              "review.fix.auto_commit.scope_check in #{describe_source(source_path)} must be a Hash; " \
              "got #{scope.inspect} (#{scope.class})"
      end

      enabled = scope["enabled"]
      unless enabled.nil? || enabled == true || enabled == false
        raise ConfigError,
              "review.fix.auto_commit.scope_check.enabled in #{describe_source(source_path)} " \
              "must be true or false; got #{enabled.inspect} (#{enabled.class})"
      end

      %w[allowed_paths denied_paths].each do |key|
        label = "review.fix.auto_commit.scope_check.#{key}"
        if scope.key?(key) && scope[key].nil?
          raise ConfigError,
                "#{label} in #{describe_source(source_path)} must be an Array of path globs; got NilClass"
        end

        validate_path_glob_list!(scope[key], label, source_path)
      end
    end

    def validate_path_glob_list!(value, label, source_path)
      return if value.nil?

      unless value.is_a?(Array)
        raise ConfigError,
              "#{label} in #{describe_source(source_path)} must be an Array of path globs; got #{value.class}"
      end

      value.each_with_index do |entry, idx|
        unless entry.is_a?(String) && !entry.strip.empty?
          raise ConfigError,
                "#{label}[#{idx}] in #{describe_source(source_path)} must be a non-empty String"
        end

        normalized = entry.tr("\\", "/")
        if entry.match?(%r{\A[A-Za-z]:[\\/]}) || normalized.start_with?("/") || normalized.include?("\0") ||
           normalized.split("/").any? { |part| part.empty? || part == "." || part == ".." }
          raise ConfigError,
                "#{label}[#{idx}] in #{describe_source(source_path)} must be a relative path glob without traversal or null bytes"
        end
      end
    end

    def validate_reviewers!(cfg, source_path)
      reviewers = cfg.dig("review", "reviewers")
      # Defaults provide []; the only path to nil is a YAML user typing
      # `reviewers:` with no value. Fail loudly instead of silently
      # accepting (downstream code would NoMethodError on .each).
      if reviewers.nil?
        raise ConfigError,
              "review.reviewers in #{describe_source(source_path)} is nil; " \
              "either remove the key (defaults provide []) or supply an Array of reviewer entries"
      end

      unless reviewers.is_a?(Array)
        raise ConfigError,
              "review.reviewers in #{describe_source(source_path)} must be an Array of reviewer entries; got #{reviewers.class}"
      end

      validate_reviewer_entries!(reviewers, "review.reviewers", source_path)
    end

    def validate_review_adhoc!(cfg, source_path)
      adhoc = cfg.dig("review", "adhoc")
      unless adhoc.is_a?(Hash)
        raise ConfigError,
              "review.adhoc in #{describe_source(source_path)} must be a Hash; got #{adhoc.inspect} (#{adhoc.class})"
      end

      reviewers = adhoc["reviewers"]
      unless reviewers.nil? || reviewers.is_a?(Array)
        raise ConfigError,
              "review.adhoc.reviewers in #{describe_source(source_path)} must be an Array of reviewer entries or nil; got #{reviewers.class}"
      end
      validate_reviewer_entries!(reviewers, "review.adhoc.reviewers", source_path) if reviewers

      fix = adhoc["fix"]
      return if fix == true || fix == false

      raise ConfigError,
            "review.adhoc.fix in #{describe_source(source_path)} must be a boolean; got #{fix.inspect} (#{fix.class})"
    end

    LIMIT_FALLBACK_KEYS = %w[enabled min_wait_sec agents].freeze
    REVIEW_LIMIT_FALLBACK_PATH = %w[review limit_fallback].freeze
    IMPLEMENTATION_LIMIT_FALLBACK_PATH = %w[implementation limit_fallback].freeze
    IMPLEMENTATION_KEYS = %w[limit_fallback].freeze

    # `implementation` holds settings shared by the implementation stages
    # (execute, open_pr, artifacts, finalize). It is closed so a misspelled
    # key cannot silently leave an opt-in disabled.
    def validate_implementation!(cfg, source_path)
      validate_closed_mapping!(cfg["implementation"], IMPLEMENTATION_KEYS, "implementation", source_path)
      validate_limit_fallback!(cfg, IMPLEMENTATION_LIMIT_FALLBACK_PATH, source_path)
    end

    # One validator for every `<block>.limit_fallback` (Hive::LimitFallback):
    # closed keys, a boolean `enabled`, a bounded `min_wait_sec`, and an
    # `agents` map whose fallback is always a different registered profile.
    def validate_limit_fallback!(cfg, path, source_path)
      fallback = cfg.dig(*path)
      label = path.join(".")
      unless fallback.is_a?(Hash)
        raise ConfigError,
              "#{label} in #{describe_source(source_path)} must be a Hash; got #{fallback.inspect} (#{fallback.class})"
      end

      validate_closed_mapping!(fallback, LIMIT_FALLBACK_KEYS, label, source_path)
      validate_required_boolean!(fallback["enabled"], "#{label}.enabled", source_path)
      validate_bounded_integer!(fallback["min_wait_sec"], "#{label}.min_wait_sec", 0, MAX_LIMIT_FALLBACK_WAIT_SEC, source_path)
      agents = fallback["agents"]
      unless agents.is_a?(Hash)
        raise ConfigError,
              "#{label}.agents in #{describe_source(source_path)} must be a Hash of " \
              "primary agent => fallback agent; got #{agents.inspect} (#{agents.class})"
      end

      agents.each do |primary, substitute|
        validate_agent_name!(primary, "#{label}.agents key", source_path)
        validate_agent_name!(substitute, "#{label}.agents.#{primary}", source_path)
        if substitute.nil? || substitute.to_s == primary.to_s
          raise ConfigError,
                "#{label}.agents.#{primary} in #{describe_source(source_path)} must name a " \
                "different agent profile; a provider cannot fall back to itself"
        end
      end
    end

    # One year: the longest provider reset hint Hive::AgentLimit parses.
    MAX_LIMIT_FALLBACK_WAIT_SEC = 366 * 24 * 60 * 60

    def validate_reviewer_entries!(reviewers, label, source_path)
      seen_names = {}
      seen_basenames = {}
      reviewers.each_with_index do |entry, idx|
        unless entry.is_a?(Hash)
          raise ConfigError,
                "#{label}[#{idx}] in #{describe_source(source_path)} must be a Hash; got #{entry.class}"
        end

        # Reviewer kind discriminator. Optional; defaults to "agent".
        # "codex_review" selects the native-`codex review` adapter, which
        # captures `codex review` stdout instead of spawning a CE skill —
        # so it needs no `skill` field. "linter" is rejected at dispatch
        # time (Hive::Reviewers.dispatch) with a pointer to review.ci.command;
        # we accept it here so that the more actionable dispatch-time error
        # is the one the user sees.
        kind = entry["kind"]
        unless kind.nil? || REVIEWER_KINDS.include?(kind)
          raise ConfigError,
                "#{label}[#{idx}].kind in #{describe_source(source_path)} must be one of " \
                "#{REVIEWER_KINDS.inspect}; got #{kind.inspect}"
        end

        # Required fields: presence + non-empty. Missing or blank values
        # would otherwise NoMethodError or yield broken filenames mid-spawn
        # (closes ce-code-review AC-6). Mirrors the framing used by the
        # output_basename / agent checks below. `skill` is required only
        # for skill-driven adapters; the codex_review adapter runs codex's
        # built-in review and takes no CE skill, so it is exempt. The
        # codex_review adapter DOES require `agent` (it resolves the codex
        # binary via Hive::AgentProfiles.lookup(spec.fetch("agent")) — see
        # lib/hive/agent_support/codex/reviewer.rb), so require it here to fail at
        # load instead of crashing mid-dispatch with a KeyError. (The generic
        # validate_agent_name! below returns early on nil, so without this
        # entry a codex_review spec missing `agent` would pass load.)
        required = kind == "codex_review" ? %w[name agent prompt_template] : %w[name skill prompt_template]
        required.each do |field|
          value = entry[field]
          missing = value.nil? || (value.is_a?(String) && value.strip.empty?)
          next unless missing

          raise ConfigError,
                "#{label}[#{idx}].#{field} in #{describe_source(source_path)} is missing"
        end

        name = entry["name"]
        if name && (prev = seen_names[name])
          raise ConfigError,
                "#{label} in #{describe_source(source_path)} has duplicate name #{name.inspect} " \
                "at indices [#{prev}, #{idx}]"
        end
        seen_names[name] = idx if name

        # output_basename uniqueness — empty / whitespace-only strings are
        # treated as absent (would yield `reviews/-01.md` which is broken,
        # so reject them explicitly rather than letting the uniqueness
        # check silently allow two empty values to collide on disk).
        basename = entry["output_basename"]
        normalized_basename = basename.is_a?(String) ? basename.strip : basename
        if basename.is_a?(String) && normalized_basename.empty?
          raise ConfigError,
                "#{label}[#{idx}].output_basename in #{describe_source(source_path)} must not be empty " \
                "(would produce reviews/-NN.md filenames)"
        end

        # ce-review round-3 P1 #2 — reject path-traversal characters in
        # output_basename. The basename interpolates directly into
        # `reviews/<basename>-NN.md`; without this check, a value like
        # `../escape` produces `reviews/../escape-NN.md`. The retry-
        # loop cleanup in lib/hive/reviewers/agent.rb calls
        # `File.delete(output_path)` on that resolved path, which could
        # then delete files outside the task's `reviews/` directory.
        # Reject `/`, `\`, ASCII NUL, and the path-segment tokens `.`
        # and `..`. After rejection, the basename is guaranteed to be a
        # single safe filename component.
        if normalized_basename.is_a?(String)
          if normalized_basename =~ %r{[/\\\0]} ||
             normalized_basename == "." ||
             normalized_basename == ".."
            raise ConfigError,
                  "#{label}[#{idx}].output_basename #{basename.inspect} in #{describe_source(source_path)} " \
                  "must be a single filename component without path separators (/, \\, null) " \
                  "and may not be '.' or '..'"
          end
        end

        if normalized_basename && (prev = seen_basenames[normalized_basename])
          raise ConfigError,
                "#{label} in #{describe_source(source_path)} has duplicate output_basename #{basename.inspect} " \
                "at indices [#{prev}, #{idx}] (would cause concurrent file-write collisions)"
        end
        seen_basenames[normalized_basename] = idx if normalized_basename

        # ce-review P2 #6 — reject an output_basename whose per-pass
        # file (`<basename>-NN.md`) would collide with the orchestrator's
        # reserved-prefix namespace (`escalations-`, `ci-blocked`,
        # `browser-`, `fix-guardrail-`, `fix-success-`, `errors-`).
        # Without this check, a reviewer configured with
        # `output_basename: "errors"` silently has its per-pass file
        # classified as orchestrator-owned by `reviewer_file?`, hidden
        # from triage's `discover_reviewer_files`, and overwritten by
        # the U2 errors sink when other reviewers fail in the same pass.
        if normalized_basename
          require "hive/stages/review"
          probe = "#{normalized_basename}-99.md"
          if !Hive::Stages::Review.reviewer_file?(probe)
            reserved = Hive::Stages::Review::ORCHESTRATOR_OWNED_PREFIXES
                       .map { |p| p.chomp("-") }
                       .join(", ")
            raise ConfigError,
                  "#{label}[#{idx}].output_basename #{basename.inspect} in #{describe_source(source_path)} " \
                  "starts with a reserved orchestrator-owned prefix; choose a different name " \
                  "(reserved prefixes: #{reserved})"
          end
        end

        # ce-review P3 #8 — validate optional `max_attempts` at config
        # load time. The adapter falls back to the default on coercion
        # failure (defensive), but a load-time error catches typos
        # before the loop spawns its first reviewer.
        if entry.key?("max_attempts")
          max = entry["max_attempts"]
          unless max.is_a?(Integer) && max.positive?
            raise ConfigError,
                  "#{label}[#{idx}].max_attempts in #{describe_source(source_path)} " \
                  "must be a positive Integer; got #{max.inspect}"
          end
        end

        validate_agent_name!(
          entry["agent"],
          "#{label}[#{idx}].agent",
          source_path
        )
      end
    end

    def validate_review_fix_auto_commit!(cfg, source_path)
      auto_commit = review_fix_auto_commit_config(cfg, source_path)
      return if auto_commit.nil?

      validate_review_fix_auto_commit_scope_config!(auto_commit["scope_check"], source_path)
      validate_review_fix_auto_commit_sign_policy!(auto_commit, source_path)
    end

    def validate_review_fix_auto_commit_sign_policy!(auto_commit, source_path)
      policy = auto_commit["sign_policy"]
      return if policy.nil?

      unless policy.is_a?(String) && AUTO_COMMIT_SIGN_POLICIES.include?(policy)
        raise ConfigError,
              "review.fix.auto_commit.sign_policy in #{describe_source(source_path)} " \
              "must be one of #{AUTO_COMMIT_SIGN_POLICIES.inspect}; got #{policy.inspect} (#{policy.class})"
      end
    end

    def review_fix_auto_commit_sign_policy(cfg)
      policy = cfg.dig("review", "fix", "auto_commit", "sign_policy")
      policy || DEFAULTS.dig("review", "fix", "auto_commit", "sign_policy")
    end

    def validate_role_agent_names!(cfg, source_path)
      ROLE_AGENT_PATHS.each do |path|
        agent = cfg.dig(*path)
        validate_agent_name!(agent, path.join("."), source_path)
      end
    end

    def validate_agent_overrides!(cfg, source_path)
      agents = cfg["agents"]
      return unless agents.is_a?(Hash)

      agents.each do |name, overrides|
        unless Hive::AgentProfiles.registered?(name)
          raise ConfigError,
                "agents.#{name} in #{describe_source(source_path)} is not a " \
                "registered AgentProfile"
        end
        unless overrides.is_a?(Hash)
          raise ConfigError,
                "agents.#{name} in #{describe_source(source_path)} must be a Hash"
        end

        Hive::AgentProfiles.lookup(name, cfg: cfg)
      end
    end


    def validate_claude_permission_mode!(cfg, source_path)
      permission_mode = cfg.dig("claude", "permission_mode")
      return if CLAUDE_PERMISSION_MODES.include?(permission_mode)

      raise ConfigError,
            "claude.permission_mode in #{describe_source(source_path)} must be one of " \
            "#{CLAUDE_PERMISSION_MODES.inspect}; got #{permission_mode.inspect} (#{permission_mode.class})"
    end

    def validate_permissions!(cfg, source_path)
      validate_permission_spec!(cfg["permissions"], "project default", source_path)
      reject_unsupported_review_permissions!(cfg, source_path)

      permission_entries(cfg).each do |label, spec|
        validate_permission_spec!(spec, label, source_path)
      end
    end

    # Collect `permissions:` specs to shape-validate at load, paired with a
    # human label for error messages. This is ONLY a load-time SHAPE check; it
    # does NOT mean every collected block is a resolved scope. `permissions:` is
    # a stage-level control: it is resolved only for pipeline STAGE spawns and
    # for REVIEW REVIEWERS. The project-level default is the default *for those*,
    # not a global permission floor. A `permissions:` key on a non-stage block
    # (daemon, rebase, babysitter, digest, web, patrol, bot, update, …) is NOT a
    # per-stage scope and never gates those internal agents — they stay
    # write-capable by design.
    #
    # The top-level `cfg.each` is a deliberate SUPERSET of the stages
    # Config.permission_spec actually resolves: it scans every top-level Hash,
    # because generic-workflow stage names aren't known at load time, so it
    # CANNOT enumerate exactly the resolved set. Over-collecting is intentional —
    # a malformed `permissions:` under any block fails the *load* instead of
    # surviving to a confusing spawn-time error. A well-formed `permissions:` key
    # on a non-stage block passes the shape check and is then simply ignored at
    # runtime (not resolved into a scope); that is the documented stage/reviewer
    # boundary above, not a bug this scan tries to catch. `review` is the one
    # top-level key the scan explicitly skips (see the `next` below) because
    # its own `permissions` key is NOT a resolved location
    # (reject_unsupported_review_permissions! rejects it) — only its per-role
    # sub-blocks and per-reviewer entries, added explicitly below, are
    # resolved. `patrol.review` is NOT explicitly skipped; it is simply never
    # reached, because this scan is shallow (a top-level `patrol` Hash IS
    # collected and shape-validated, but the scan does not recurse into its
    # `review` child). Its per-reviewer entries are added explicitly below.
    # Patrol tasks dispatch `patrol.review.reviewers` through the same adapters
    # as `review.reviewers`, so those entries are validated too.
    def permission_entries(cfg)
      entries = []
      # One guard shape, several call sites: only collect a `permissions:`
      # value when the block is a Hash that declares the key.
      collect = lambda do |label, block|
        entries << [ label, block["permissions"] ] if block.is_a?(Hash) && block.key?("permissions")
      end

      cfg.each do |key, value|
        next if key.to_s == "review"

        collect.call(key.to_s, value)
      end

      evidence = cfg.dig("artifacts", "evidence")
      if evidence.is_a?(Hash)
        %w[inference producer reviewer].each do |role|
          collect.call("artifacts.evidence.#{role}", evidence[role])
        end
      end

      review = cfg["review"]
      if review.is_a?(Hash)
        %w[ci triage fix browser_test].each { |role| collect.call("review.#{role}", review[role]) }
        Array(review["reviewers"]).each_with_index do |entry, idx|
          collect.call("review.reviewers[#{idx}]", entry)
        end
        adhoc = review["adhoc"]
        if adhoc.is_a?(Hash)
          Array(adhoc["reviewers"]).each_with_index do |entry, idx|
            collect.call("review.adhoc.reviewers[#{idx}]", entry)
          end
        end
      end

      patrol_review = cfg["patrol"].is_a?(Hash) ? cfg["patrol"]["review"] : nil
      if patrol_review.is_a?(Hash)
        Array(patrol_review["reviewers"]).each_with_index do |entry, idx|
          collect.call("patrol.review.reviewers[#{idx}]", entry)
        end
      end

      entries
    end

    # A top-level `review: { permissions: ... }` is never resolved —
    # permission_spec only reads review.{ci,triage,fix,browser_test} and the
    # per-reviewer entries — so honoring it silently would be a fail-OPEN
    # downgrade: the operator believes review is scoped while every review
    # sub-stage still runs the project default (often yolo). Reject it
    # loudly and point at the supported per-role / per-reviewer locations.
    # `patrol.review.permissions` is the exact patrol analog — patrol tasks
    # dispatch `patrol.review.reviewers` through the same adapters, and no
    # resolver reads a `patrol.review.permissions` key — so reject it too,
    # pointing at the patrol per-reviewer location.
    def reject_unsupported_review_permissions!(cfg, source_path)
      reject_unsupported_permissions_at!(
        cfg["review"], "review.permissions", source_path,
        "set permissions per role under review.{ci,triage,fix,browser_test} or per reviewer entry"
      )
      review_adhoc = cfg["review"].is_a?(Hash) ? cfg["review"]["adhoc"] : nil
      reject_unsupported_permissions_at!(
        review_adhoc, "review.adhoc.permissions", source_path,
        "set permissions per reviewer entry under review.adhoc.reviewers"
      )
      patrol_review = cfg["patrol"].is_a?(Hash) ? cfg["patrol"]["review"] : nil
      reject_unsupported_permissions_at!(
        patrol_review, "patrol.review.permissions", source_path,
        "set permissions per reviewer entry under patrol.review.reviewers"
      )
    end

    def reject_unsupported_permissions_at!(block, label, source_path, suggestion)
      return unless block.is_a?(Hash) && block.key?("permissions")

      raise ConfigError,
            "#{label} in #{describe_source(source_path)} is not a supported " \
            "scope location; #{suggestion} instead."
    end

    def validate_permission_spec!(spec, label, source_path)
      Hive::PermissionScope.validate!(spec, stage: label)
    rescue Hive::ConfigError => e
      raise ConfigError, "#{e.message} in #{describe_source(source_path)}"
    end

    # MCP server names keep their case because Claude and Codex key saved
    # OAuth logins by the exact name (for example `openaiDeveloperDocs`).
    MCP_SERVER_NAME = /\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z/
    MCP_ENV_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/
    MCP_HEADER_NAME = /\A[A-Za-z0-9!#$%&'*+.^_`|~-]+\z/
    MCP_URL = %r{\Ahttps?://[^\s]+\z}
    # Literal env keys and header names that look like credentials. Secrets
    # reach a server only by env-var NAME (`env_from`, `bearer_token_env`,
    # `headers_env`), never as a value written into Hive config.
    MCP_SECRET_NAME = /(TOKEN|SECRET|PASSWORD|API_?KEY)/i
    MCP_PROJECT_KEYS = %w[inherit_user use].freeze
    MCP_STAGE_KEYS = %w[use].freeze
    # `import_offered` records that `hive setup`/`hive init` already asked
    # once to run `hive mcp import`.
    MCP_GLOBAL_KEYS = %w[inherit_user servers import_offered].freeze
    MCP_STDIO_KEYS = %w[command args env env_from cwd].freeze
    MCP_HTTP_KEYS = %w[
      url bearer_token_env headers headers_env oauth_resource oauth_client_id oauth_scopes
      oauth_logins
    ].freeze
    MCP_COMMON_KEYS = %w[imported_from enabled].freeze
    # Nested role blocks that resolve their own grant, beyond the shallow
    # top-level scan (the permission_entries precedent).
    MCP_NESTED_GRANT_PATHS = [
      %w[review ci], %w[review triage], %w[review fix], %w[review browser_test], %w[patrol fix]
    ].freeze

    # Shape-check the project `mcp` block and every `<block>.mcp` grant. Like
    # permission_entries, the top-level scan is a deliberate superset: generic
    # workflow stage names are not known here, so any top-level Hash may
    # carry a grant and a malformed one fails the load.
    def validate_mcp!(cfg, source_path)
      project = cfg.fetch("mcp")
      reject_project_mcp_servers!(project, "mcp", source_path)
      validate_closed_mapping!(project, MCP_PROJECT_KEYS, "mcp", source_path)
      unless [ true, false ].include?(project["inherit_user"])
        raise ConfigError,
              "mcp.inherit_user in #{describe_source(source_path)} must be true or false; " \
              "got #{project['inherit_user'].inspect}"
      end
      validate_mcp_use!(project["use"], "mcp.use", source_path)

      mcp_grant_blocks(cfg).each do |label, grant|
        unless grant.is_a?(Hash)
          raise ConfigError,
                "#{label} in #{describe_source(source_path)} must be a Hash like `{ use: [names] }`; " \
                "got #{grant.inspect} (#{grant.class})"
        end
        reject_project_mcp_servers!(grant, label, source_path)
        validate_closed_mapping!(grant, MCP_STAGE_KEYS, label, source_path)
        validate_mcp_use!(grant["use"], "#{label}.use", source_path) unless grant["use"].nil?
      end
    end

    def mcp_grant_blocks(cfg)
      blocks = cfg.filter_map do |key, value|
        next if key == "mcp"

        [ "#{key}.mcp", value["mcp"] ] if value.is_a?(Hash) && value.key?("mcp")
      end
      MCP_NESTED_GRANT_PATHS.each do |path|
        block = path.reduce(cfg) { |memo, key| memo.is_a?(Hash) ? memo[key] : nil }
        blocks << [ "#{path.join('.')}.mcp", block["mcp"] ] if block.is_a?(Hash) && block.key?("mcp")
      end
      blocks
    end

    def reject_project_mcp_servers!(block, label, source_path)
      return unless block.key?("servers")

      raise ConfigError,
            "#{label}.servers in #{describe_source(source_path)} is not supported: MCP servers " \
            "are defined only in the global catalog (#{global_config_path}). Run `hive mcp import` " \
            "to copy personal servers there, then grant them here with `mcp.use`."
    end

    def validate_mcp_use!(value, label, source_path)
      return if value.is_a?(Array) && value.all? { |name| name.is_a?(String) && name.match?(MCP_SERVER_NAME) }

      raise ConfigError,
            "#{label} in #{describe_source(source_path)} must be a list of MCP server names " \
            "matching #{MCP_SERVER_NAME.inspect}; got #{value.inspect}"
    end

    def mcp_grant_names(cfg)
      grants = mcp_grant_blocks(cfg).map { |_label, grant| Array(grant["use"]) }
      (Array(cfg.dig("mcp", "use")) + grants.flatten).uniq
    end

    # A granted name missing from a readable catalog is a load error naming
    # the project file. The catalog is read only when something is granted.
    def validate_mcp_grants_against_catalog!(cfg, source_path)
      names = mcp_grant_names(cfg)
      return if names.empty? || !global_mcp_catalog_readable?

      missing = names - load_global_mcp.fetch("servers").keys
      return if missing.empty?

      raise ConfigError, mcp_missing_servers_message(missing, "MCP grants in #{describe_source(source_path)}")
    end

    def mcp_missing_servers_message(missing, subject)
      "#{subject} name server(s) missing from the global MCP catalog " \
        "#{global_config_path}: #{missing.join(', ')}. Run `hive mcp import` or define them " \
        "under mcp.servers there."
    end

    def validate_global_mcp!(cfg, source_path)
      block = cfg.fetch("mcp")
      validate_closed_mapping!(block, MCP_GLOBAL_KEYS, "mcp", source_path)
      validate_boolean!(block["import_offered"], "mcp.import_offered", source_path)
      unless [ true, false ].include?(block["inherit_user"])
        raise ConfigError,
              "mcp.inherit_user in #{describe_source(source_path)} must be true or false; " \
              "got #{block['inherit_user'].inspect}"
      end
      servers = block["servers"]
      unless servers.is_a?(Hash)
        raise ConfigError,
              "mcp.servers in #{describe_source(source_path)} must be a Hash of name => server; " \
              "got #{servers.inspect} (#{servers.class})"
      end
      servers.each { |name, spec| validate_mcp_server!(name, spec, source_path) }
    end

    def validate_mcp_server!(name, spec, source_path)
      unless name.is_a?(String) && name.match?(MCP_SERVER_NAME)
        raise ConfigError,
              "mcp.servers in #{describe_source(source_path)} has invalid server name #{name.inspect}; " \
              "names must match #{MCP_SERVER_NAME.inspect}"
      end
      label = "mcp.servers.#{name}"
      unless spec.is_a?(Hash)
        raise ConfigError, "#{label} in #{describe_source(source_path)} must be a Hash; got #{spec.inspect}"
      end
      http = spec.key?("url")
      unless http ^ spec.key?("command")
        raise ConfigError,
              "#{label} in #{describe_source(source_path)} must set exactly one of `url` (HTTP) " \
              "or `command` (stdio)"
      end
      allowed = (http ? MCP_HTTP_KEYS : MCP_STDIO_KEYS) + MCP_COMMON_KEYS
      validate_closed_mapping!(spec, allowed, label, source_path)
      http ? validate_mcp_http_server!(spec, label, source_path) : validate_mcp_stdio_server!(spec, label, source_path)
      if spec.key?("imported_from") && !GLOBAL_AGENT_BACKENDS.include?(spec["imported_from"])
        raise ConfigError,
              "#{label}.imported_from in #{describe_source(source_path)} must be one of " \
              "#{GLOBAL_AGENT_BACKENDS.inspect}; got #{spec['imported_from'].inspect}"
      end
      validate_boolean!(spec["enabled"], "#{label}.enabled", source_path)
    end

    def validate_mcp_stdio_server!(spec, label, source_path)
      validate_mcp_string!(spec["command"], "#{label}.command", source_path)
      validate_mcp_string_list!(spec["args"], "#{label}.args", source_path, allow_empty: true) if spec.key?("args")
      validate_mcp_string!(spec["cwd"], "#{label}.cwd", source_path) if spec.key?("cwd")
      validate_mcp_map!(spec["env"], "#{label}.env", source_path, key: MCP_ENV_NAME) if spec.key?("env")
      Hash(spec["env"]).each_key do |key|
        next unless key.match?(MCP_SECRET_NAME)

        raise ConfigError,
              "#{label}.env.#{key} in #{describe_source(source_path)} looks like a secret; " \
              "Hive config holds no secret values. Use `env_from: { #{key}: HOST_VAR }` to pass it " \
              "from the environment."
      end
      return unless spec.key?("env_from")

      validate_mcp_map!(spec["env_from"], "#{label}.env_from", source_path, key: MCP_ENV_NAME, value: MCP_ENV_NAME)
    end

    def validate_mcp_http_server!(spec, label, source_path)
      validate_mcp_string!(spec["url"], "#{label}.url", source_path, pattern: MCP_URL)
      if spec.key?("oauth_resource")
        validate_mcp_string!(spec["oauth_resource"], "#{label}.oauth_resource", source_path, pattern: MCP_URL)
      end
      validate_mcp_string!(spec["oauth_client_id"], "#{label}.oauth_client_id", source_path) if spec.key?("oauth_client_id")
      validate_mcp_string_list!(spec["oauth_scopes"], "#{label}.oauth_scopes", source_path) if spec.key?("oauth_scopes")
      # Agents holding a saved OAuth login for this server (presence only,
      # recorded by `hive mcp import`/`hive mcp login`).
      if spec.key?("oauth_logins")
        logins = spec["oauth_logins"]
        unless logins.is_a?(Array) && logins.all? { |agent| GLOBAL_AGENT_BACKENDS.include?(agent) }
          raise ConfigError,
                "#{label}.oauth_logins in #{describe_source(source_path)} must be a list of agents from " \
                "#{GLOBAL_AGENT_BACKENDS.inspect}; got #{logins.inspect}"
        end
      end
      if spec.key?("bearer_token_env")
        validate_mcp_string!(spec["bearer_token_env"], "#{label}.bearer_token_env", source_path, pattern: MCP_ENV_NAME)
      end
      if spec.key?("headers_env")
        validate_mcp_map!(spec["headers_env"], "#{label}.headers_env", source_path,
                          key: MCP_HEADER_NAME, value: MCP_ENV_NAME)
      end
      return unless spec.key?("headers")

      validate_mcp_map!(spec["headers"], "#{label}.headers", source_path, key: MCP_HEADER_NAME)
      spec["headers"].each_key do |header|
        next unless header.casecmp?("authorization") || mcp_secret_header?(header)

        raise ConfigError,
              "#{label}.headers.#{header} in #{describe_source(source_path)} is a literal credential; " \
              "Hive config holds no secret values. Use `bearer_token_env` or " \
              "`headers_env: { #{header}: HOST_VAR }` instead."
      end
    end

    # Header names hyphenate (`X-Api-Key`), so compare them as env names.
    def mcp_secret_header?(header) = header.tr("-", "_").match?(MCP_SECRET_NAME)

    def validate_mcp_string!(value, label, source_path, pattern: nil)
      return if value.is_a?(String) && !value.strip.empty? && (pattern.nil? || value.match?(pattern))

      expected = pattern ? "a String matching #{pattern.inspect}" : "a non-empty String"
      raise ConfigError, "#{label} in #{describe_source(source_path)} must be #{expected}; got #{value.inspect}"
    end

    def validate_mcp_string_list!(value, label, source_path, allow_empty: false)
      valid = value.is_a?(Array) && (allow_empty || !value.empty?) &&
        value.all? { |item| item.is_a?(String) && !item.empty? }
      return if valid

      raise ConfigError, "#{label} in #{describe_source(source_path)} must be a list of non-empty Strings; " \
                         "got #{value.inspect}"
    end

    def validate_mcp_map!(map, label, source_path, key:, value: nil)
      raise ConfigError, "#{label} in #{describe_source(source_path)} must be a Hash" unless map.is_a?(Hash)

      map.each do |name, item|
        valid_value = item.is_a?(String) && (value.nil? || item.match?(value))
        next if name.is_a?(String) && name.match?(key) && valid_value

        raise ConfigError,
              "#{label} in #{describe_source(source_path)} has an invalid entry " \
              "#{name.inspect} => #{item.inspect}"
      end
    end

    # Sentinel distinguishing "stage declared no permissions key" from a
    # stage that explicitly declared `permissions: nil`. permission_spec and
    # permission_at — its only collaborators — live alongside it here.
    MISSING_PERMISSION = Object.new.freeze

    # Resolve a stage's effective permission spec: the stage's own
    # `permissions:` block when declared, otherwise the project default.
    # Dotted review paths (e.g. "review.triage") are supported.
    def permission_spec(cfg, stage)
      stage_value = permission_at(cfg, stage)
      return stage_value unless stage_value.equal?(MISSING_PERMISSION)

      cfg.fetch("permissions", DEFAULTS.fetch("permissions"))
    end

    def permission_at(cfg, stage)
      # `cfg.dig(*parts)` already handles the single-element case identically
      # to `cfg[parts.first]`, so no length branch is needed.
      block = cfg.dig(*stage.to_s.split("."))
      return MISSING_PERMISSION unless block.is_a?(Hash) && block.key?("permissions")

      block["permissions"]
    end

    def validate_dependency_gate_stage!(cfg, source_path)
      stage = cfg["dependency_gate_stage"]
      return if DEPENDENCY_GATE_STAGES.include?(stage)

      raise ConfigError,
            "dependency_gate_stage in #{describe_source(source_path)} must be one of " \
            "#{DEPENDENCY_GATE_STAGES.inspect}; got #{stage.inspect} (#{stage.class})"
    end

    def validate_brainstorm_runtime!(cfg, source_path)
      runtime = cfg.dig("brainstorm", "runtime")
      return if runtime.nil?
      raise ConfigError, "brainstorm.runtime in #{describe_source(source_path)} is unsupported; remove it " \
                         "(brainstorm.agent selects the brainstorm agent)"
    end

    # Shared check used by both validate_reviewers! and
    # validate_role_agent_names!: ensure `agent_name` resolves via
    # Hive::AgentProfiles.lookup. Nil values pass through (the field is
    # optional). Each error message lists the registered profile names so
    # an agent reading the failure output learns the valid set.
    def validate_agent_name!(agent_name, label, source_path)
      return if agent_name.nil?

      # AgentProfiles.registered?(name) calls `name.to_sym`, which crashes
      # on Integer / Hash / Array / Boolean with NoMethodError. Guard with
      # a String check first so a user typo like `execute: { agent: 42 }`
      # surfaces as a typed ConfigError instead of an opaque NoMethodError.
      unless agent_name.is_a?(String) || agent_name.is_a?(Symbol)
        raise ConfigError,
              "#{label} in #{describe_source(source_path)} must be a String " \
              "(an agent profile name like \"claude\" or \"codex\"); " \
              "got #{agent_name.inspect} (#{agent_name.class})"
      end

      return if Hive::AgentProfiles.registered?(agent_name)

      raise ConfigError,
            "#{label} #{agent_name.inspect} in #{describe_source(source_path)} " \
            "is not a registered AgentProfile (registered: #{Hive::AgentProfiles.registered_names.inspect})"
    end

    # Stable description of where a config came from, for error messages.
    # When the candidate file does not exist (defaults-only path), point
    # the user at the right path with an explicit "(defaults; no file
    # present)" note instead of pointing them at a phantom file.
    def describe_source(path)
      return path if File.exist?(path)

      "#{path} (defaults; no file present)"
    end

    # Numeric daemon knobs that must be positive integers. Lower bounds
    # encode behavioural floors:
    #   poll_interval_sec >= 5         — anything tighter starves CPU on
    #                                    `hive status` subprocesses
    #   fast_poll_sec >= 1             — cheap reap/stat cadence between
    #                                    active status polls
    #   edit_debounce_sec >= 0         — 0 means "no debounce, dispatch
    #                                    on first mtime move"; valid choice
    #   pr_merge_poll_interval_sec >= 60 — `gh pr view` is rate-limited
    #                                      under heavy load
    #   max_concurrent_*  >= 1         — caps below 1 disable dispatch
    #   max_runs_per_day_per_project >= 1
    #   transient_retry_backoff_sec >= 1
    #   shutdown_grace_sec >= 0        — 0 means "no grace, immediate
    #                                    SIGTERM on stop"; valid choice
    #   log_max_bytes >= 1024          — anything smaller breaks Logger
    #   log_max_files >= 1
    DAEMON_NUMERIC_BOUNDS = [
      [ "poll_interval_sec", 5 ],
      [ "fast_poll_sec", 1 ],
      [ "edit_debounce_sec", 0 ],
      [ "pr_merge_poll_interval_sec", 60 ],
      [ "max_concurrent_runs", 1 ],
      [ "max_concurrent_per_project", 1 ],
      [ "max_concurrent_patrol_scans", 1 ],
      [ "max_runs_per_day_per_project", 1 ],
      [ "transient_retry_backoff_sec", 1 ],
      [ "shutdown_grace_sec", 0 ],
      # child_timeout_sec >= 0  — 0 disables the per-child wall-clock cap
      # child_kill_grace_sec >= 0 — 0 means "SIGKILL on the next timeout tick after TERM"
      [ "child_timeout_sec", 0 ],
      [ "child_kill_grace_sec", 0 ],
      [ "log_max_bytes", 1024 ],
      [ "log_max_files", 1 ]
    ].freeze

    ATTEMPT_TIMER_KEYS = %w[
      attempt_heartbeat_sec
      attempt_stale_sec
      attempt_launch_timeout_sec
      attempt_first_heartbeat_timeout_sec
      attempt_bookkeeping_timeout_sec
    ].freeze

    def validate_attempt_timers!(cfg, source_path)
      ATTEMPT_TIMER_KEYS.each do |key|
        value = cfg[key]
        if key == "attempt_bookkeeping_timeout_sec"
          next if value.is_a?(Numeric) && value.real? && value.finite? && value.positive?

          raise ConfigError,
                "#{key} in #{describe_source(source_path)} must be a positive finite number; " \
                "got #{value.inspect} (#{value.class})"
        end
        next if value.is_a?(Integer) && value.positive?

        raise ConfigError,
              "#{key} in #{describe_source(source_path)} must be a positive integer; " \
              "got #{value.inspect} (#{value.class})"
      end

      unless [ true, false ].include?(cfg["attempt_reap_containers"])
        raise ConfigError,
              "attempt_reap_containers in #{describe_source(source_path)} must be true or false; " \
              "got #{cfg["attempt_reap_containers"].inspect} (#{cfg["attempt_reap_containers"].class})"
      end

      return if cfg["attempt_stale_sec"] >= cfg["attempt_heartbeat_sec"]

      raise ConfigError,
            "attempt_stale_sec in #{describe_source(source_path)} must be greater than or equal to " \
            "attempt_heartbeat_sec"
    end

    def validate_daemon!(cfg, source_path)
      daemon = cfg["daemon"]
      return if daemon.nil?

      enabled = daemon["enabled"]
      unless enabled.nil? || enabled == true || enabled == false
        raise ConfigError,
              "daemon.enabled in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{enabled.inspect} (#{enabled.class})"
      end

      autostart = daemon["autostart"]
      unless autostart.nil? || autostart == true || autostart == false
        raise ConfigError,
              "daemon.autostart in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{autostart.inspect} (#{autostart.class})"
      end

      auto_retry = daemon["auto_retry"]
      unless auto_retry.nil? || auto_retry.is_a?(Hash)
        raise ConfigError,
              "daemon.auto_retry in #{describe_source(source_path)} must be a hash; " \
              "got #{auto_retry.inspect} (#{auto_retry.class})"
      end
      # Accepted but inert: automatic retry is unconditional, so this key no
      # longer switches anything. The shape is still validated so a typo in an
      # existing config fails loudly rather than looking meaningful.
      auto_retry_enabled = auto_retry && auto_retry["enabled"]
      unless auto_retry_enabled.nil? || auto_retry_enabled == true || auto_retry_enabled == false
        raise ConfigError,
              "daemon.auto_retry.enabled in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{auto_retry_enabled.inspect} (#{auto_retry_enabled.class})"
      end

      DAEMON_NUMERIC_BOUNDS.each do |key, min|
        value = daemon[key]
        # Validation runs after daemon defaults are merged, so nil here is
        # an explicit YAML null override rather than an omitted optional key.
        unless value.is_a?(Integer) && value >= min
          raise ConfigError,
                "daemon.#{key} in #{describe_source(source_path)} must be an integer " \
                ">= #{min}; got #{value.inspect} (#{value.class})"
        end
      end

      validate_daemon_verb_timeouts!(daemon, source_path)
      validate_daemon_stage_timeouts!(daemon, source_path)
      validate_daemon_memory_limits!(daemon, source_path)
    end

    def validate_daemon_memory_limits!(daemon, source_path)
      { "attempt_memory_max" => false, "attempt_memory_swap_max" => true }.each do |key, allow_zero|
        next unless daemon.key?(key)

        value = daemon[key]
        reason = Hive::Attempts::MemoryLimit.invalid_reason(value, allow_zero: allow_zero)
        next unless reason

        raise ConfigError,
              "daemon.#{key} in #{describe_source(source_path)} #{reason}; " \
              "got #{value.inspect} (#{value.class})"
      end
    end

    def validate_web_config!(cfg, source_path)
      web = cfg["web"]
      return if web.nil?

      bind = web["bind"]
      unless bind.is_a?(String) && !bind.strip.empty?
        raise ConfigError,
              "web.bind in #{describe_source(source_path)} must be a non-empty String"
      end

      port = web["port"]
      unless port.is_a?(Integer) && port.between?(1, 65_535)
        raise ConfigError,
              "web.port in #{describe_source(source_path)} must be an integer between 1 and 65535"
      end

      origin = web["origin"]
      unless origin.is_a?(String) && origin.match?(%r{\Ahttps?://})
        raise ConfigError,
              "web.origin in #{describe_source(source_path)} must be an http(s) URL"
      end

      local_loopback = web["local_loopback"]
      unless local_loopback == true || local_loopback == false
        raise ConfigError,
              "web.local_loopback in #{describe_source(source_path)} must be true or false"
      end

      github = web["github"]
      unless github.is_a?(Hash)
        raise ConfigError,
              "web.github in #{describe_source(source_path)} must be a Hash"
      end

      %w[owner client_id].each do |key|
        value = github[key]
        next if value.nil? || (value.is_a?(String) && !value.strip.empty?)

        raise ConfigError,
              "web.github.#{key} in #{describe_source(source_path)} must be a non-empty String when set"
      end

      owner_id = github["owner_id"]
      unless owner_id.nil? || (owner_id.is_a?(Integer) && owner_id.positive?)
        raise ConfigError,
              "web.github.owner_id in #{describe_source(source_path)} must be a positive integer when set"
      end

      secret_file = web["session_secret_file"]
      return if secret_file.nil? || (secret_file.is_a?(String) && !secret_file.strip.empty?)

      raise ConfigError,
            "web.session_secret_file in #{describe_source(source_path)} must be a non-empty String when set"
    end

    def validate_screenote!(cfg, source_path)
      screenote = cfg["screenote"]
      return if screenote.nil?

      base_url = screenote["base_url"]
      unless base_url.nil? || (base_url.is_a?(String) && (base_url.strip.empty? || base_url.match?(%r{\Ahttps?://})))
        raise ConfigError,
              "screenote.base_url in #{describe_source(source_path)} must be blank or an http(s) URL"
      end

      # Migration guard for the removed REST uploader. A blank/null leftover
      # (a bare `api_token:` or `api_token: null`, as the old
      # config.example.yml shipped) is now inert: the prior guard raised on the
      # mere presence of the key, a catch-22 since the prescribed remedy
      # `hive connect screenote` loads exactly this validation (via
      # Hive::Config.load_global_screenote, called from commands/connect.rb).
      # A NON-BLANK token is NOT softened — it is a genuine leftover, so bare
      # `hive connect screenote` still raises ConfigError here and stays
      # blocked until the operator removes the key (passing --base-url, which
      # skips this global load, is the only other escape). That hard failure on
      # a real leftover token is intended.
      api_token = screenote["api_token"]
      return if api_token.nil? || (api_token.is_a?(String) && api_token.strip.empty?)

      raise ConfigError,
            "Screenote now connects via OAuth — remove `screenote.api_token` from " \
            "#{describe_source(source_path)} and run `hive connect screenote`."
    end

    # R-02: `daemon.child_verb_timeouts` is an optional map of hive verb
    # (String) → timeout seconds (Integer >= 0). 0 disables the cap for
    # that verb. Reject anything else loudly so a typo'd YAML knob fails
    # at load instead of silently never timing out.
    def validate_daemon_verb_timeouts!(daemon, source_path)
      overrides = daemon["child_verb_timeouts"]
      return if overrides.nil?

      unless overrides.is_a?(Hash)
        raise ConfigError,
              "daemon.child_verb_timeouts in #{describe_source(source_path)} must be a Hash " \
              "of verb => seconds; got #{overrides.class}"
      end

      overrides.each do |verb, secs|
        unless secs.is_a?(Integer) && secs >= 0
          raise ConfigError,
                "daemon.child_verb_timeouts[#{verb.inspect}] in #{describe_source(source_path)} " \
                "must be an integer >= 0; got #{secs.inspect} (#{secs.class})"
        end
      end
    end

    DAILY_DIGEST_TIMEOUT_STAGES = %w[
      daily_digest_refresh daily_digest_close daily_digest_delivery
    ].freeze

    def validate_daemon_stage_timeouts!(daemon, source_path)
      overrides = daemon["child_stage_timeouts"]
      unless overrides.is_a?(Hash)
        raise ConfigError,
              "daemon.child_stage_timeouts in #{describe_source(source_path)} must be a Hash " \
              "of stage => seconds; got #{overrides.class}"
      end

      overrides.each do |stage, seconds|
        unless seconds.is_a?(Integer) && seconds >= 0
          raise ConfigError,
                "daemon.child_stage_timeouts[#{stage.inspect}] in #{describe_source(source_path)} " \
                "must be an integer >= 0; got #{seconds.inspect} (#{seconds.class})"
        end
      end
      DAILY_DIGEST_TIMEOUT_STAGES.each do |stage|
        next if overrides[stage].is_a?(Integer) && overrides[stage].positive?

        raise ConfigError,
              "daemon.child_stage_timeouts[#{stage.inspect}] in #{describe_source(source_path)} " \
              "must be a positive integer for daemon-owned digest work"
      end
    end

    def validate_babysitter!(cfg, source_path)
      babysitter = cfg["babysitter"]
      return if babysitter.nil?

      %w[enabled dry_run auto_rebase].each do |key|
        value = babysitter[key]
        next if value.nil? || value == true || value == false

        raise ConfigError,
              "babysitter.#{key} in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{value.inspect} (#{value.class})"
      end

      interval = babysitter["interval"]
      unless interval.nil?
        # Validate via Interval.parse so a zero/negative interval (0, "0m")
        # is rejected at load time. The bare format check accepted them and
        # they only blew up later inside the dispatcher tick, turning a
        # malformed config into a daemon-loop crash instead of a load-time
        # ConfigError.
        begin
          Hive::Babysitter::Interval.parse(interval)
        rescue ConfigError => e
          raise ConfigError, "#{e.message} (in #{describe_source(source_path)})"
        end
      end

      {
        "max_concurrent_prs" => babysitter["max_concurrent_prs"],
        "budget_minutes" => babysitter["budget_minutes"],
        "budget_usd" => babysitter["budget_usd"]
      }.each do |key, value|
        next if value.nil?
        next if value.is_a?(Integer) && value >= 1

        raise ConfigError,
              "babysitter.#{key} in #{describe_source(source_path)} must be an integer >= 1; " \
              "got #{value.inspect} (#{value.class})"
      end

      labels = babysitter["labels_ignore"]
      unless labels.is_a?(Array) && labels.all? { |entry| entry.is_a?(String) }
        raise ConfigError,
              "babysitter.labels_ignore in #{describe_source(source_path)} must be an Array of Strings; " \
              "got #{labels.inspect} (#{labels.class})"
      end

      validate_babysitter_sweep!(babysitter["sweep"], source_path) if babysitter.key?("sweep")
    end

    BABYSITTER_SWEEP_KEYS = %w[
      enabled interval dry_run max_prs_per_sweep max_llm_evals_per_sweep
      llm_eval agent budget_minutes budget_usd post_comments post_ready_cards
      stale_days draft_stale_days max_changed_lines sensitive_paths auto_close
    ].freeze
    BABYSITTER_SWEEP_AUTO_CLOSE_KEYS = %w[
      enabled allowed_verdicts human_cooldown_hours proposal_wait_hours
      never_close_authors require_deterministic_proof
    ].freeze
    BABYSITTER_SWEEP_CLOSEABLE_VERDICTS = %w[SUPERSEDED STALE_WAIT NEEDS_REDESIGN].freeze

    def validate_babysitter_sweep!(sweep, source_path)
      unless sweep.is_a?(Hash)
        raise ConfigError,
              "babysitter.sweep in #{describe_source(source_path)} must be a mapping (Hash); " \
              "got #{sweep.inspect} (#{sweep.class})"
      end

      validate_closed_mapping!(sweep, BABYSITTER_SWEEP_KEYS, "babysitter.sweep", source_path)

      %w[enabled dry_run llm_eval post_comments post_ready_cards].each do |key|
        value = sweep[key]
        next if value == true || value == false

        raise ConfigError,
              "babysitter.sweep.#{key} in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{value.inspect} (#{value.class})"
      end

      begin
        Hive::Babysitter::Interval.parse(sweep["interval"], label: "babysitter.sweep.interval")
      rescue ConfigError => e
        raise ConfigError, "#{e.message} (in #{describe_source(source_path)})"
      end

      %w[max_prs_per_sweep budget_minutes budget_usd stale_days draft_stale_days max_changed_lines].each do |key|
        value = sweep[key]
        next if value.is_a?(Integer) && value >= 1

        raise ConfigError,
              "babysitter.sweep.#{key} in #{describe_source(source_path)} must be an integer >= 1; " \
              "got #{value.inspect} (#{value.class})"
      end

      max_llm = sweep["max_llm_evals_per_sweep"]
      unless max_llm.is_a?(Integer) && max_llm >= 0
        raise ConfigError,
              "babysitter.sweep.max_llm_evals_per_sweep in #{describe_source(source_path)} must be " \
              "an integer >= 0; got #{max_llm.inspect} (#{max_llm.class})"
      end

      validate_agent_name!(sweep["agent"], "babysitter.sweep.agent", source_path)

      sensitive_paths = sweep["sensitive_paths"]
      unless sensitive_paths.is_a?(Array) && sensitive_paths.all? { |entry| entry.is_a?(String) && !entry.strip.empty? }
        raise ConfigError,
              "babysitter.sweep.sensitive_paths in #{describe_source(source_path)} must be an Array " \
              "of non-empty Strings; got #{sensitive_paths.inspect} (#{sensitive_paths.class})"
      end

      validate_babysitter_sweep_auto_close!(sweep["auto_close"], source_path)
    end

    def validate_babysitter_sweep_auto_close!(auto_close, source_path)
      unless auto_close.is_a?(Hash)
        raise ConfigError,
              "babysitter.sweep.auto_close in #{describe_source(source_path)} must be a mapping (Hash); " \
              "got #{auto_close.inspect} (#{auto_close.class})"
      end

      validate_closed_mapping!(auto_close, BABYSITTER_SWEEP_AUTO_CLOSE_KEYS, "babysitter.sweep.auto_close", source_path)

      %w[enabled require_deterministic_proof].each do |key|
        value = auto_close[key]
        next if value == true || value == false

        raise ConfigError,
              "babysitter.sweep.auto_close.#{key} in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{value.inspect} (#{value.class})"
      end

      %w[human_cooldown_hours proposal_wait_hours].each do |key|
        value = auto_close[key]
        next if value.is_a?(Integer) && value >= 1

        raise ConfigError,
              "babysitter.sweep.auto_close.#{key} in #{describe_source(source_path)} must be an integer >= 1; " \
              "got #{value.inspect} (#{value.class})"
      end

      verdicts = auto_close["allowed_verdicts"]
      unless verdicts.is_a?(Array) && verdicts.all? { |entry| entry.is_a?(String) && BABYSITTER_SWEEP_CLOSEABLE_VERDICTS.include?(entry) }
        raise ConfigError,
              "babysitter.sweep.auto_close.allowed_verdicts in #{describe_source(source_path)} must be " \
              "an Array of #{BABYSITTER_SWEEP_CLOSEABLE_VERDICTS.inspect}; got #{verdicts.inspect} (#{verdicts.class})"
      end

      authors = auto_close["never_close_authors"]
      unless authors.is_a?(Array) && authors.all? { |entry| entry.is_a?(String) && !entry.strip.empty? }
        raise ConfigError,
              "babysitter.sweep.auto_close.never_close_authors in #{describe_source(source_path)} must be " \
              "an Array of non-empty Strings; got #{authors.inspect} (#{authors.class})"
      end
    end

    PATROL_TRIGGERS = %w[new_commits timer continuous].freeze
    PATROL_MODES = %w[ultrapatrol high medium low off].freeze
    # Default offered by the `hive init` prompt (what a new project opts into
    # when it accepts the suggestion). `medium` patrols on a 4h timer. `low`
    # would patrol on every new commit, which is costlier on busy repos, so
    # `medium`'s steady cadence is the better default; users can dial up or
    # down explicitly.
    DEFAULT_PATROL_MODE = "medium".freeze
    PATROL_MODE_KNOBS = {
      "ultrapatrol" => {
        "trigger" => "timer",
        "poll_interval_sec" => 1800,
        "scheduled_discovery_launches_per_engine_per_day" => 16,
        "enabled" => true
      },
      "high" => {
        "trigger" => "timer",
        "poll_interval_sec" => 7200,
        "scheduled_discovery_launches_per_engine_per_day" => 8,
        "enabled" => true
      },
      "medium" => {
        "trigger" => "timer",
        "poll_interval_sec" => 14_400,
        "scheduled_discovery_launches_per_engine_per_day" => 4,
        "enabled" => true
      },
      "low" => {
        "trigger" => "new_commits",
        "scheduled_discovery_launches_per_engine_per_day" => 2,
        "enabled" => true
      },
      "off" => {
        "enabled" => false
      }
    }.freeze
    PATROL_CONFIDENCE_LEVELS = %w[low medium high].freeze
    PATROL_NUMERIC_BOUNDS = [
      [ "poll_interval_sec", 60 ],
      [ "min_alpha_to_fix", 0 ],
      [ "max_findings_per_feature", 1 ],
      [ "max_features_per_cycle", 1 ],
      [ "max_fixes_per_feature_per_cycle", 1 ],
      [ "max_fix_attempts_per_cycle", 1 ],
      [ "max_prs_per_cycle", 1 ],
      [ "max_rework_cycles", 0 ],
      [ "scheduled_discovery_launches_per_engine_per_day", 2 ]
    ].freeze

    def validate_patrol!(cfg, source_path)
      patrol = cfg["patrol"]
      return if patrol.nil?

      mode = patrol["mode"]
      unless PATROL_MODES.include?(mode)
        raise ConfigError,
              "patrol.mode in #{describe_source(source_path)} must be one of " \
              "#{PATROL_MODES.inspect}; got #{mode.inspect} (#{mode.class})"
      end

      enabled = patrol["enabled"]
      unless enabled.nil? || enabled == true || enabled == false
        raise ConfigError,
              "patrol.enabled in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{enabled.inspect} (#{enabled.class})"
      end

      draft_prs = patrol["draft_prs"]
      unless draft_prs.nil? || draft_prs == true || draft_prs == false
        raise ConfigError,
              "patrol.draft_prs in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{draft_prs.inspect} (#{draft_prs.class})"
      end

      review_prs = patrol["review_prs"]
      unless review_prs.nil? || review_prs == true || review_prs == false
        raise ConfigError,
              "patrol.review_prs in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{review_prs.inspect} (#{review_prs.class})"
      end

      trigger = patrol["trigger"]
      unless PATROL_TRIGGERS.include?(trigger)
        raise ConfigError,
              "patrol.trigger in #{describe_source(source_path)} must be one of " \
              "#{PATROL_TRIGGERS.inspect}; got #{trigger.inspect} (#{trigger.class})"
      end

      confidence = patrol["min_confidence_to_fix"]
      unless PATROL_CONFIDENCE_LEVELS.include?(confidence)
        raise ConfigError,
              "patrol.min_confidence_to_fix in #{describe_source(source_path)} must be one of " \
              "#{PATROL_CONFIDENCE_LEVELS.inspect}; got #{confidence.inspect} (#{confidence.class})"
      end

      PATROL_NUMERIC_BOUNDS.each do |key, min|
        value = patrol[key]
        next if value.nil?

        unless value.is_a?(Integer) && value >= min
          raise ConfigError,
                "patrol.#{key} in #{describe_source(source_path)} must be an integer " \
                ">= #{min}; got #{value.inspect} (#{value.class})"
        end
      end

      if patrol["min_alpha_to_fix"].to_i > 100
        raise ConfigError,
              "patrol.min_alpha_to_fix in #{describe_source(source_path)} must be <= 100; " \
              "got #{patrol['min_alpha_to_fix'].inspect}"
      end

      validate_agent_name!(patrol["agent"], "patrol.agent", source_path)
      validate_patrol_fix!(patrol, source_path)
      validate_path_glob_list!(patrol["include"], "patrol.include", source_path)
      validate_path_glob_list!(patrol["exclude"], "patrol.exclude", source_path)
      validate_patrol_commands!(patrol, source_path)
      validate_patrol_review!(patrol, source_path)
    end

    def validate_patrol_fix!(patrol, source_path)
      fix = patrol["fix"]
      unless fix.is_a?(Hash)
        raise ConfigError,
              "patrol.fix in #{describe_source(source_path)} must be a Hash; " \
              "got #{fix.inspect} (#{fix.class})"
      end

      validate_agent_name!(fix["agent"], "patrol.fix.agent", source_path)
      model = fix["model"]
      effort = fix["effort"]
      Hive::ImplementationIdentity.normalize_model(model, concrete: true) if model
      Hive::ImplementationIdentity.normalize_effort(effort) if effort
      return unless model

      profile = Hive::AgentProfiles.lookup(fix["agent"] || patrol["agent"] || "claude")
      profile.identity_arguments(model: model, effort: effort)
    rescue Hive::ImplementationIdentity::Error => e
      raise ConfigError,
            "patrol.fix identity in #{describe_source(source_path)} is invalid: #{e.message}"
    end

    def validate_patrol_commands!(patrol, source_path)
      commands = patrol["commands"]
      unless commands.is_a?(Hash)
        raise ConfigError,
              "patrol.commands in #{describe_source(source_path)} must be a Hash; " \
              "got #{commands.inspect} (#{commands.class})"
      end

      %w[docs format lint typecheck test].each do |key|
        value = commands[key]
        next if value.nil?
        next if value.is_a?(String) && !value.strip.empty?

        raise ConfigError,
              "patrol.commands.#{key} in #{describe_source(source_path)} must be null or a non-empty String; " \
              "got #{value.inspect} (#{value.class})"
      end
    end

    def validate_patrol_review!(patrol, source_path)
      review = patrol["review"]

      unless review.is_a?(Hash)
        raise ConfigError,
              "patrol.review in #{describe_source(source_path)} must be a Hash; " \
              "got #{review.inspect} (#{review.class})"
      end

      { "max_context_files" => 0, "max_owned_files" => 1 }.each do |key, min|
        value = review[key]
        next if value.nil?

        unless value.is_a?(Integer) && value >= min
          raise ConfigError,
                "patrol.review.#{key} in #{describe_source(source_path)} must be an integer " \
                ">= #{min}; got #{value.inspect} (#{value.class})"
        end
      end

      reviewers = review["reviewers"]
      if reviewers.nil?
        raise ConfigError,
              "patrol.review.reviewers in #{describe_source(source_path)} is nil; " \
              "either remove the key (defaults provide patrol reviewers) or supply an Array of reviewer entries"
      end

      unless reviewers.is_a?(Array)
        raise ConfigError,
              "patrol.review.reviewers in #{describe_source(source_path)} must be an Array of reviewer entries; got #{reviewers.class}"
      end

      validate_reviewer_entries!(reviewers, "patrol.review.reviewers", source_path)
    end

    REFACTOR_PATROL_CONFIDENCE_LEVELS = %w[low medium high].freeze
    REFACTOR_PATROL_BOOLEAN_KEYS = %w[
      enabled
    ].freeze
    REFACTOR_PATROL_CAP_BOOLEAN_KEYS = %w[
      single_feature_only
      allow_dependency_bumps
      allow_public_api_changes
      allow_cross_feature
    ].freeze
    REFACTOR_PATROL_NUMERIC_BOUNDS = {
      "max_theses_per_feature" => 1,
      "max_theses_per_run" => 1,
      "max_review_seconds_per_run" => 1
    }.freeze
    def validate_refactor_patrol!(cfg, source_path)
      refactor = cfg["refactor_patrol"]
      return if refactor.nil?

      REFACTOR_PATROL_BOOLEAN_KEYS.each do |key|
        validate_required_boolean!(refactor[key], "refactor_patrol.#{key}", source_path)
      end
      validate_refactor_patrol_gate!(refactor, "auto_fix", source_path)
      validate_refactor_patrol_gate!(refactor, "issue_filing", source_path)

      confidence = refactor["min_confidence"]
      unless REFACTOR_PATROL_CONFIDENCE_LEVELS.include?(confidence)
        raise ConfigError,
              "refactor_patrol.min_confidence in #{describe_source(source_path)} must be one of " \
              "#{REFACTOR_PATROL_CONFIDENCE_LEVELS.inspect}; got #{confidence.inspect} (#{confidence.class})"
      end

      REFACTOR_PATROL_NUMERIC_BOUNDS.each do |key, min|
        validate_integer_min!(refactor[key], "refactor_patrol.#{key}", min, source_path)
      end

      validate_refactor_patrol_identity!(refactor, "refactor_patrol", source_path)
      validate_path_glob_list!(refactor["include"], "refactor_patrol.include", source_path)
      validate_path_glob_list!(refactor["exclude"], "refactor_patrol.exclude", source_path)
      validate_refactor_patrol_commands!(refactor, source_path)
      validate_refactor_patrol_caps!(refactor, source_path)
      validate_refactor_patrol_review!(refactor, source_path)
    end

    def validate_refactor_patrol_gate!(refactor, key, source_path)
      gate = refactor[key]
      unless gate.is_a?(Hash)
        raise ConfigError,
              "refactor_patrol.#{key} in #{describe_source(source_path)} must be a Hash; " \
              "got #{gate.inspect} (#{gate.class})"
      end

      validate_required_boolean!(gate["enabled"], "refactor_patrol.#{key}.enabled", source_path)
      validate_refactor_patrol_identity!(gate, "refactor_patrol.auto_fix", source_path) if key == "auto_fix"
    end

    def validate_refactor_patrol_identity!(block, label, source_path)
      validate_agent_name!(block["agent"], "#{label}.agent", source_path) if block.key?("agent")
      if block.key?("model")
        Hive::ImplementationIdentity.normalize_model(block["model"], concrete: true)
      end
      if block.key?("effort")
        Hive::ImplementationIdentity.normalize_effort(block["effort"])
      end
    rescue Hive::ImplementationIdentity::Error => e
      raise ConfigError, "#{label} identity in #{describe_source(source_path)} is invalid: #{e.message}"
    end

    def validate_required_boolean!(value, label, source_path)
      return if value == true || value == false

      raise ConfigError,
            "#{label} in #{describe_source(source_path)} must be a boolean " \
            "(true / false); got #{value.inspect} (#{value.class})"
    end

    def validate_refactor_patrol_commands!(refactor, source_path)
      commands = refactor["commands"]
      unless commands.is_a?(Hash)
        raise ConfigError,
              "refactor_patrol.commands in #{describe_source(source_path)} must be a Hash; " \
              "got #{commands.inspect} (#{commands.class})"
      end

      %w[docs format lint public_contract typecheck test].each do |key|
        value = commands[key]
        next if value.nil?
        next if value.is_a?(String) && !value.strip.empty?

        raise ConfigError,
              "refactor_patrol.commands.#{key} in #{describe_source(source_path)} must be null or a non-empty String; " \
              "got #{value.inspect} (#{value.class})"
      end
    end

    def validate_refactor_patrol_caps!(refactor, source_path)
      caps = refactor["caps"]
      unless caps.is_a?(Hash)
        raise ConfigError,
              "refactor_patrol.caps in #{describe_source(source_path)} must be a Hash; " \
              "got #{caps.inspect} (#{caps.class})"
      end

      REFACTOR_PATROL_CAP_BOOLEAN_KEYS.each do |key|
        validate_boolean!(caps[key], "refactor_patrol.caps.#{key}", source_path)
      end
    end

    def validate_refactor_patrol_review!(refactor, source_path)
      review = refactor["review"]
      unless review.is_a?(Hash)
        raise ConfigError,
              "refactor_patrol.review in #{describe_source(source_path)} must be a Hash; " \
              "got #{review.inspect} (#{review.class})"
      end

      { "max_context_files" => 0, "max_owned_files" => 1 }.each do |key, min|
        validate_integer_min!(review[key], "refactor_patrol.review.#{key}", min, source_path)
      end
    end

    def validate_boolean!(value, label, source_path)
      return if value.nil? || value == true || value == false

      raise ConfigError,
            "#{label} in #{describe_source(source_path)} must be a boolean " \
            "(true / false); got #{value.inspect} (#{value.class})"
    end

    def validate_integer_min!(value, label, min, source_path)
      return if value.nil? || (value.is_a?(Integer) && value >= min)

      raise ConfigError,
            "#{label} in #{describe_source(source_path)} must be an integer " \
            ">= #{min}; got #{value.inspect} (#{value.class})"
    end

    def validate_proposals!(cfg, source_path)
      Hive::Proposals::ConfigValidator.validate!(
        cfg.fetch("proposals"), source_path:
      )
    end

    def validate_removed_digest!(cfg, source_path)
      return unless cfg.key?("digest")

      raise ConfigError,
            "digest configuration is no longer supported in #{describe_source(source_path)}; " \
            "schedule `prdigest prose --deliver` directly or use `prdigest facts` from an agent"
    end

    def validate_answer_digest!(cfg, source_path)
      answer_digest = cfg["answer_digest"]
      return if answer_digest.nil?

      enabled = answer_digest["enabled"]
      unless enabled.nil? || enabled == true || enabled == false
        raise ConfigError,
              "answer_digest.enabled in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{enabled.inspect} (#{enabled.class})"
      end

      hour = answer_digest["hour"]
      return if hour.nil?
      return if hour.is_a?(Integer) && hour.between?(0, 23)

      raise ConfigError,
            "answer_digest.hour in #{describe_source(source_path)} must be an integer between 0 and 23; " \
            "got #{hour.inspect} (#{hour.class})"
    end

    def validate_daily_digest!(cfg, source_path)
      daily = cfg["daily_digest"]
      return if daily.nil?

      unless daily.is_a?(Hash)
        raise ConfigError,
              "daily_digest in #{describe_source(source_path)} must be a Hash; got #{daily.class}"
      end
      validate_boolean!(daily["enabled"], "daily_digest.enabled", source_path)
      %w[materialization_interval_sec freshness_budget_sec].each do |key|
        value = daily[key]
        unless value.is_a?(Integer) && value >= 1
          raise ConfigError,
                "daily_digest.#{key} in #{describe_source(source_path)} must be an integer >= 1; " \
                "got #{value.inspect} (#{value.class})"
        end
      end

      telegram = daily["telegram"]
      unless telegram.is_a?(Hash)
        raise ConfigError,
              "daily_digest.telegram in #{describe_source(source_path)} must be a Hash; " \
              "got #{telegram.inspect} (#{telegram.class})"
      end
      validate_boolean!(telegram["enabled"], "daily_digest.telegram.enabled", source_path)
      hour = telegram["hour"]
      unless hour.is_a?(Integer) && hour.between?(0, 23)
        raise ConfigError,
              "daily_digest.telegram.hour in #{describe_source(source_path)} must be an integer " \
              "between 0 and 23; got #{hour.inspect} (#{hour.class})"
      end

      validate_daily_digest_route!(daily, "daily_digest", source_path)
      fallbacks = daily["fallback_agents"]
      unless fallbacks.nil?
        unless fallbacks.is_a?(Array) && fallbacks.all? { |entry| entry.is_a?(Hash) && entry["agent"] }
          raise ConfigError,
                "daily_digest.fallback_agents in #{describe_source(source_path)} must be an Array " \
                "of objects with an agent"
        end
        fallbacks.each_with_index do |entry, index|
          validate_daily_digest_route!(entry, "daily_digest.fallback_agents[#{index}]", source_path)
        end
      end

      zone = daily["time_zone"]
      validate_daily_digest_zone!(zone, source_path) unless zone.nil?
      coverage = daily["coverage_started_at"]
      unless coverage.nil?
        validate_digest_timestamp!(coverage, "daily_digest.coverage_started_at", source_path)
      end
      membership = daily["initial_membership"]
      unless membership.nil? || (membership.is_a?(Array) && membership.all? { |entry| entry.is_a?(Hash) })
        raise ConfigError,
              "daily_digest.initial_membership in #{describe_source(source_path)} must be an Array of objects"
      end
      interval = daily["first_interval"]
      validate_digest_interval!(interval, source_path) unless interval.nil?
      return unless daily["enabled"]
      # A new installation is valid before the daemon initializes coverage.
      # Partial persisted identities remain invalid. Readers never initialize.
      return if coverage.nil? && membership.nil? && interval.nil?

      if zone.nil?
        raise ConfigError,
              "daily_digest.time_zone is required when daily_digest.enabled is true in " \
              "#{describe_source(source_path)}; run `hive setup`"
      end
      if coverage.nil? || membership.nil? || interval.nil?
        raise ConfigError,
              "daily_digest coverage frontier, initial_membership, and first_interval are required " \
              "before enablement in #{describe_source(source_path)}; run `hive setup`"
      end
    end

    # Any registered agent and any model string it accepts may write the
    # digest; the model itself is validated by the agent CLI at launch.
    def validate_daily_digest_route!(route, label, source_path)
      validate_agent_name!(route["agent"], "#{label}.agent", source_path)
      model = route["model"]
      unless model.nil? || (model.is_a?(String) && !model.strip.empty?)
        raise ConfigError,
              "#{label}.model in #{describe_source(source_path)} must be a non-empty String"
      end
      effort = route["effort"]
      return if effort.nil? || Hive::ModelRouting::EFFORT_VALUES.include?(effort)

      raise ConfigError,
            "#{label}.effort in #{describe_source(source_path)} must be one of " \
            "#{Hive::ModelRouting::EFFORT_VALUES.inspect}"
    end

    def validate_daily_digest_zone!(zone, source_path)
      unless zone.is_a?(String) && !zone.strip.empty?
        raise ConfigError,
              "daily_digest.time_zone in #{describe_source(source_path)} must be a non-empty IANA zone"
      end
      TZInfo::Timezone.get(zone)
    rescue TZInfo::InvalidTimezoneIdentifier
      raise ConfigError,
            "daily_digest.time_zone in #{describe_source(source_path)} is an unknown IANA time zone " \
            "#{zone.inspect}"
    end

    def validate_digest_timestamp!(value, label, source_path)
      Time.iso8601(value.to_s)
    rescue ArgumentError, TypeError
      raise ConfigError,
            "#{label} in #{describe_source(source_path)} must be an ISO-8601 timestamp"
    end

    def validate_digest_interval!(interval, source_path)
      unless interval.is_a?(Hash)
        raise ConfigError,
              "daily_digest.first_interval in #{describe_source(source_path)} must be a Hash"
      end
      required = %w[local_date time_zone starts_at ends_at]
      missing = required.reject { |key| interval.key?(key) }
      raise ArgumentError, "missing #{missing.join(', ')}" unless missing.empty?
      Date.iso8601(interval.fetch("local_date").to_s)
      starts_at = Time.iso8601(interval.fetch("starts_at").to_s)
      ends_at = Time.iso8601(interval.fetch("ends_at").to_s)
      raise ArgumentError, "ends_at must be after starts_at" unless ends_at > starts_at
      validate_daily_digest_zone!(interval.fetch("time_zone"), source_path)
    rescue Date::Error, ArgumentError, TypeError, KeyError => error
      raise ConfigError,
            "daily_digest.first_interval in #{describe_source(source_path)} is invalid: #{error.message}"
    end

    BOT_NUMERIC_BOUNDS = [
      [ "poll_interval_sec", 5, nil ],
      [ "long_poll_timeout_sec", 5, 50 ],
      [ "recovery_reminder_window_sec", 3600, 604_800 ],
      [ "recovery_grace_sec", 0, 3600 ],
      [ "conversation_ttl_sec", 60, nil ],
      [ "idea_attachment_max_bytes", 1, 20 * 1024 * 1024 ],
      [ "idea_attachment_max_count", 1, 10 ],
      [ "idea_draft_ttl_sec", 60, nil ],
      [ "shutdown_grace_sec", 0, nil ],
      [ "log_max_bytes", 1024, nil ],
      [ "log_max_files", 1, nil ]
    ].freeze

    BOT_PATH_KEYS = %w[
      pid_file
      log_file
      alert_state_file
      last_seen_state_file
    ].freeze

    def validate_bot_config!(cfg, source_path)
      bot = cfg["bot"]
      return if bot.nil?

      enabled = bot["enabled"]
      unless enabled.nil? || enabled == true || enabled == false
        raise ConfigError,
              "bot.enabled in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{enabled.inspect} (#{enabled.class})"
      end

      pairing_enabled = bot["pairing_enabled"]
      unless pairing_enabled.nil? || pairing_enabled == true || pairing_enabled == false
        raise ConfigError,
              "bot.pairing_enabled in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{pairing_enabled.inspect} (#{pairing_enabled.class})"
      end

      validate_bot_allowlist!(bot, source_path)
      warn_deprecated_bot_dedupe!(bot, source_path)
      validate_bot_numbers!(bot, source_path)
      validate_bot_paths!(bot, source_path)
      validate_bot_transcription!(bot, source_path)
    end

    def validate_bot_runtime!(bot, source_path)
      telegram_bot_token!
      allowlist = bot["chat_id_allowlist"]
      return if allowlist.is_a?(Array) && !allowlist.empty?
      return if bot["pairing_enabled"]

      raise ConfigError,
            "bot.chat_id_allowlist in #{describe_source(source_path)} must contain at least one chat_id " \
            "before hive bot can start"
    end

    def validate_bot_allowlist!(bot, source_path)
      allowlist = bot["chat_id_allowlist"]
      unless allowlist.is_a?(Array)
        raise ConfigError,
              "bot.chat_id_allowlist in #{describe_source(source_path)} must be an Array of Integers; " \
              "got #{allowlist.inspect} (#{allowlist.class})"
      end

      allowlist.each_with_index do |entry, idx|
        next if entry.is_a?(Integer)

        raise ConfigError,
              "bot.chat_id_allowlist[#{idx}] in #{describe_source(source_path)} must be an Integer; " \
              "got #{entry.inspect} (#{entry.class})"
      end
    end

    def validate_bot_numbers!(bot, source_path)
      BOT_NUMERIC_BOUNDS.each do |key, min, max|
        value = bot[key]
        next if value.nil?

        unless value.is_a?(Integer) && value >= min && (max.nil? || value <= max)
          bound = max ? "between #{min} and #{max}" : ">= #{min}"
          raise ConfigError,
                "bot.#{key} in #{describe_source(source_path)} must be an integer #{bound}; " \
                "got #{value.inspect} (#{value.class})"
        end
      end
    end

    # Single source of truth for deprecated bot keys. Each entry names the
    # config key, its replacement, and the DEFAULTS path used to suppress
    # warnings when the user has not actually set anything (or has set the
    # historical default). Both the load-time `warn` path and the supervisor's
    # structured :deprecated_config event iterate this list.
    DEPRECATED_BOT_KEYS = [
      {
        key: "notification_dedupe_window_sec",
        replacement: "bot.alert_state_file and bot.recovery_reminder_window_sec"
      }
    ].freeze

    def warn_deprecated_bot_dedupe!(bot, source_path)
      # deprecated_bot_keys already returns the fully-qualified key
      # ("bot.<name>"), so the warn line does not add its own prefix.
      deprecated_bot_keys(bot).each do |entry|
        Hive::Warnings.emit(
          "hive: #{entry[:key]} in #{describe_source(source_path)} is deprecated; " \
          "alert lifecycle now uses #{entry[:replacement]}"
        )
      end
    end

    # Returns deprecated bot keys whose value differs from default so callers
    # (e.g. the bot supervisor) can emit structured :deprecated_config events.
    def deprecated_bot_keys(bot)
      return [] unless bot.is_a?(Hash)

      DEPRECATED_BOT_KEYS.each_with_object([]) do |entry, out|
        value = bot[entry[:key]]
        default = DEFAULTS.dig("bot", entry[:key])
        next if value.nil? || value == default

        out << { key: "bot.#{entry[:key]}", replacement: entry[:replacement] }
      end
    end

    def validate_bot_paths!(bot, source_path)
      BOT_PATH_KEYS.each do |key|
        value = bot[key]
        next if value.nil?

        unless value.is_a?(String) && !value.strip.empty?
          raise ConfigError,
                "bot.#{key} in #{describe_source(source_path)} must be a non-empty String path; " \
                "got #{value.inspect} (#{value.class})"
        end
        if unsafe_path_segment?(value)
          raise ConfigError,
                "bot.#{key} in #{describe_source(source_path)} must not contain '..' path segments; " \
                "got #{value.inspect}"
        end
        bot[key] = File.expand_path(value)
      end
    end

    TRANSCRIPTION_NUMERIC_BOUNDS = [
      [ "max_retries", 0, nil, true ],
      [ "retry_backoff_sec", 0, nil, true ],
      [ "timeout_sec", 0, nil, true ],
      [ "open_timeout_sec", 0, nil, true ],
      [ "no_speech_threshold", 0, 1, false ]
    ].freeze

    def validate_bot_transcription!(bot, source_path)
      transcription = bot["transcription"]
      return if transcription.nil?

      unless transcription.is_a?(Hash)
        raise ConfigError,
              "bot.transcription in #{describe_source(source_path)} must be a Hash; " \
              "got #{transcription.inspect} (#{transcription.class})"
      end

      enabled = transcription["enabled"]
      unless enabled.nil? || enabled == true || enabled == false
        raise ConfigError,
              "bot.transcription.enabled in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{enabled.inspect} (#{enabled.class})"
      end

      %w[endpoint model api_key_env].each do |key|
        value = transcription[key]
        next if value.nil?

        unless value.is_a?(String) && !value.strip.empty?
          raise ConfigError,
                "bot.transcription.#{key} in #{describe_source(source_path)} must be a non-empty String; " \
                "got #{value.inspect} (#{value.class})"
        end
      end

      validate_bot_transcription_numbers!(transcription, source_path)
      validate_bot_transcription_languages!(transcription, source_path)
    end

    def validate_bot_transcription_numbers!(transcription, source_path)
      TRANSCRIPTION_NUMERIC_BOUNDS.each do |key, min, max, integer_only|
        value = transcription[key]
        next if value.nil?

        valid_type = integer_only ? value.is_a?(Integer) : value.is_a?(Numeric)
        unless valid_type && value >= min && (max.nil? || value <= max)
          bound = max ? "between #{min} and #{max}" : ">= #{min}"
          type = integer_only ? "integer" : "number"
          raise ConfigError,
                "bot.transcription.#{key} in #{describe_source(source_path)} must be a #{type} #{bound}; " \
                "got #{value.inspect} (#{value.class})"
        end
      end
    end

    def validate_bot_transcription_languages!(transcription, source_path)
      languages = transcription["supported_languages"]
      return if languages.nil?

      unless languages.is_a?(Array)
        raise ConfigError,
              "bot.transcription.supported_languages in #{describe_source(source_path)} " \
              "must be an Array of Strings; got #{languages.inspect} (#{languages.class})"
      end

      languages.each_with_index do |entry, idx|
        next if entry.is_a?(String) && !entry.strip.empty?

        raise ConfigError,
              "bot.transcription.supported_languages[#{idx}] in #{describe_source(source_path)} " \
              "must be a non-empty String; got #{entry.inspect} (#{entry.class})"
      end
    end

    def unsafe_path_segment?(value)
      File.expand_path(value).split(File::SEPARATOR).include?("..") ||
        value.split(/[\\\/]/).include?("..")
    end

    # Validate `rebase:` block from auto-rebase plan
    # (docs/plans/2026-05-14-001-feat-hive-auto-rebase-stale-worktree-plan.md U5).
    # Two keys today: `enabled` (boolean) and `conflict_resolution_timeout_sec`
    # (integer >= 60 — lower bound prevents operationally-useless tiny
    # timeouts that would mark every conflict-resolution as failed).
    def validate_rebase!(cfg, source_path)
      rebase = cfg["rebase"]
      return if rebase.nil?

      enabled = rebase["enabled"]
      unless enabled.nil? || enabled == true || enabled == false
        raise ConfigError,
              "rebase.enabled in #{describe_source(source_path)} must be a boolean " \
              "(true / false); got #{enabled.inspect} (#{enabled.class})"
      end

      timeout = rebase["conflict_resolution_timeout_sec"]
      return if timeout.nil?

      unless timeout.is_a?(Integer) && timeout >= 60
        raise ConfigError,
              "rebase.conflict_resolution_timeout_sec in #{describe_source(source_path)} " \
              "must be an integer >= 60; got #{timeout.inspect} (#{timeout.class})"
      end
    end
  end
end
