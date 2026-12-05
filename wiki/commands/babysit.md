---
title: hive babysit
type: command
source: lib/hive/cli.rb, lib/hive/commands/babysit.rb, lib/hive/babysitter/git_policy.rb, lib/hive/babysitter/gh_policy.rb, lib/hive/babysitter/passthrough_runner.rb, bin/hive-babysitter-stub-git, bin/hive-babysitter-stub-gh.rb
created: 2026-05-26
updated: 2026-12-05
tags: [command, babysitter, daemon, github, systemd, launchd]
---

**TLDR**: `hive babysit` manages the experimental PR babysitter. It is a separate process from `hive daemon`: it polls open PRs for projects with `babysitter.enabled: true`, skips ignored labels, and asks the configured development agent to repair conflicts or red CI in an isolated PR worktree.

## Usage

```bash
hive babysit start [--detach] [--dry-run]
hive babysit stop
hive babysit restart [--detach] [--dry-run]
hive babysit status
hive babysit reload
hive babysit tail
hive babysit install [--force]
hive babysit sweep PROJECT [--dry-run] [--json]
hive babysit --once PROJECT [--dry-run]
hive babysit --once --all [--dry-run]
```

Service lifecycle subcommands remain human-readable. Every `--once` invocation
emits exactly one `hive-one-shot.v1` document, with or without an explicit
`--json`, including `--all` when no project is enabled.
The one-shot adapter loads at the adapter construction boundary, so direct
command-adapter callers do not depend on an earlier `run_once` call.

The one-shot babysitter adapter is loaded with the command itself, so direct
one-shot construction and the normal command execution path use the same
adapter and persistent-admission predicate.

`install` writes and starts the supervised per-user service through
`Hive::UserService`: `hive-babysitter.service` on Linux systemd-user or
`local.hive-babysitter.plist` on macOS launchd. It runs `hive babysit start --context local`
in the foreground; project-level `babysitter.enabled` remains the mutation
gate. `--force` backs up and replaces a drifted unit. Service definitions keep
custom `HIVE_HOME`/XDG filesystem roots but never persist provider credentials.
`hive setup` installs this service by default, while `hive uninstall` removes
it. When a detached babysitter is already running, install first reuses the
ownership-aware bounded stop path before the service manager starts its
replacement under the same service lock. Uninstall uses the same stop path
before removing any service or data, and aborts without teardown when PID
ownership cannot be read or verified. Shared contention, replay, backup, and
recovery behavior is owned by [[modules/user_service]].
`install --dry-run` is rejected because installing a service is a real host
mutation.

The managed babysitter may start offline. A provider failure ends only the
current project tick; that project retries on its next configured dispatch
interval (600 seconds by default). An active unit therefore does not prove
GitHub or another provider is healthy.

## Lifecycle

`start` writes `$HIVE_HOME/.babysitter.pid` and runs `Hive::Babysitter::Dispatcher`. The PID payload mirrors `hive daemon`: YAML with `pid`, `process_start_time`, and `started_at`, guarded against PID reuse through shared `Hive::PidFile` helpers. PID reservation and cleanup are serialized by a bounded sidecar lock so `start` cannot replace the PID file while `stop` is comparing and unlinking it, and lifecycle commands fail with a diagnostic instead of hanging forever on a wedged lock holder. `stop` sends TERM, waits up to 600 seconds, then escalates to KILL when ownership can still be verified; the long drain protects an agent that was already running when shutdown began. TERM/INT close admission immediately, and that same predicate is rechecked between projects, between selected PRs, after blocking status/context reads, and immediately before agent launch. This lets accepted work drain without starting another project, PR, rebase, or agent during shutdown. If ownership becomes reused/unverified, or if the process remains alive after KILL, `stop` leaves the PID file for operator inspection and exits with an error instead of reporting a clean stop. Successful stop cleanup removes the PID file only when it still matches the payload being stopped, so a concurrent replacement `start` cannot lose its freshly-created PID lock. `restart` stops an existing process when the PID file exists and aborts if that stop path deliberately leaves a potentially live PID behind; otherwise it starts a new process. For `restart --detach`, it resolves the stable user-facing Hive wrapper with `Hive::InvokedBinary.path` and re-execs `hive babysit start --detach --context local` before daemonizing so the live process and PID file are not stranded under a stale `restart --detach` argv. `reload` sends HUP, and `status` reports running/not-running plus uptime.

`reload` is only a config/log-settings refresh; it does not reload Ruby code into an already-running detached process. `status` compares the PID-file `started_at` timestamp with the latest mtime under `bin/hive`, `lib/hive.rb`, and `lib/hive/**/*.rb`. When the process predates the current source checkout, `status` prints a restart recommendation and `reload` warns the operator to run `hive babysit restart --detach` instead.

The log file is `$HIVE_HOME/logs/babysitter.log`, written by `Hive::Babysitter::Logger` as rotated JSON lines using the same global log-size knobs as the daemon.

`--once PROJECT` runs one bounded project pass under both the main project
guard and babysitter execution guard. It retains each PR outcome and projects
remaining PRs as immediately runnable, waiting on checks or PR changes, or
waiting for an operator. PRs beyond the repair capacity are still observed:
only an actionable repair remains `capacity_deferred`, while green or
externally waiting PRs retain their observed wait. A GitHub error for any PR
makes the project result an observation error rather than successful
readiness. A `BEHIND` PR remains runnable when auto-rebase is enabled even if
its checks are still pending. It does not poll until those facts change.

`--once --all` returns the per-project envelopes plus combined readiness from
successful projects. A verified live-owner refusal remains visible in
`projects` and `owning_projects`, but is not an aggregate failure; it always
forces `safe_to_stop` and `host_stop_allowed` false. Observation failures make
the aggregate `partial_failure`, return exit 75, and null its combined
readiness. Malformed registry rows are retained as synthetic per-project
configuration errors, so an incomplete project inventory cannot claim that the
host is safe to stop. A daemon-owned standalone project refuses with
`daemon_owned` and exit 75; stop the daemon or unenroll that project before
scheduling its babysitter one-shot. The normal long-lived daemon and
babysitter services may still coexist because their service loops retain
separate execution guards.

`--once --dry-run` performs the real read-only observation but starts no repair
and reports no `ran` entries. It does not append babysitter event or status
state. Eligible unadmitted repairs remain
`runnable_now`; green PRs and queued checks retain their external-wait state,
and observed live workers keep `safe_to_stop` false. Project configuration
`babysitter.dry_run: true` enforces the same observation-only behavior for a
one-shot even when the CLI omits `--dry-run`.

## Project Contract

Per-project config lives in `<project>/.hive-state/config.yml`:

```yaml
babysitter:
  enabled: true
  interval: 10m
  agent: claude
  max_concurrent_prs: 2
  labels_ignore: [wip, do-not-merge, draft]
  dry_run: false
  auto_rebase: true
  budget_minutes: 30
  budget_usd: 50
  sweep:
    enabled: false
    interval: 6h
    dry_run: true
    max_prs_per_sweep: 10
    max_llm_evals_per_sweep: 3
    llm_eval: false
    agent: ~
    budget_minutes: 5
    budget_usd: 2
    post_comments: true
    post_ready_cards: false
    stale_days: 14
    draft_stale_days: 21
    max_changed_lines: 5000
    sensitive_paths: [".github/workflows/release*.yml", ".github/actions/**", "packaging/**"]
    auto_close:
      enabled: false
      allowed_verdicts: [SUPERSEDED]
      proposal_wait_hours: 24
      human_cooldown_hours: 72
      never_close_authors: []
      require_deterministic_proof: true

models:
  babysitter:
    model: claude-opus-5
    effort: max
```

`ProjectTick` reloads the project config on every tick, so changing `babysitter.enabled: false` is the kill switch and takes effect within one poll interval. `interval` accepts integer seconds or strings like `10m`, `30s`, `1h`, and `1d`. `agent` optionally selects a registered provider for PR repair and falls back to `execute.agent`; the top-level `models.babysitter` route controls that provider's model and effort. `auto_rebase` (default `true`; `false` disables) controls auto-rebasing green-but-`BEHIND` PRs — see PR Processing below.

## Conservative PR Sweep Mode

`hive babysit sweep PROJECT [--dry-run] [--json]` runs one immediate deterministic sweep pass (`force: true`, bypassing `sweep.interval`) under `ProjectGuard` for the named registered project. When `babysitter.sweep.enabled: true` is configured, `ProjectTick` also runs the same `Hive::Babysitter::SweepPass` automatically after the repair loop whenever `babysitter.sweep.interval` (default `6h`) has elapsed in `.hive-state/babysitter/sweep-state.json`.

Defaults are strictly fail-safe: `enabled: false`, `dry_run: true`, `llm_eval: false`, `post_ready_cards: false`, and `auto_close.enabled: false`. Each evaluated PR receives one deterministic verdict in precedence order (`UNSAFE_DEP` > `SUPERSEDED` > `NEEDS_REDESIGN` > `NEEDS_POLISH` > `STALE_WAIT` > `READY_TO_MERGE`) backed by read-only git checks (`git cherry`, `git merge-tree --write-tree`), workflow trigger/sensitive-path/bot supply-chain checks, and `.hive-state/` task correlation (`StateCorrelator`, including `hive task <slug>` recovery hints for stalled `6-review` tasks and fail-closed `borrowed_pr?` handling). Reports are written atomically to `.hive-state/babysitter/sweep-reports/pr-<n>.md`. When running live (`dry_run: false` without CLI `--dry-run`) and `post_comments: true`, `SweepPass` upserts a single viewer-owned `mode=sweep` visual status card via `CommentCard.render_sweep` + `GhOps.upsert_pr_comment` while respecting `post_ready_cards: false` (never creating a brand-new card for `READY_TO_MERGE`). `PrFixer` also suppresses `auto_rebase` on green-but-`BEHIND` PRs touching `sensitive_paths` or non-PR-triggered workflows (`skipped`/`unsafe_dep`).

### Optional Read-Only LLM Sweep Review (`SweepLlmEvaluator`)

When `babysitter.sweep.llm_eval: true` is explicitly configured (bounded by `max_llm_evals_per_sweep`, default `3`), `SweepPass` invokes `Hive::Babysitter::SweepLlmEvaluator` after deterministic evaluation. The LLM boundary is **always** hermetic and read-only — even when `babysitter.sweep.dry_run: false`:

- Unconditionally runs under `DryRunEnv.with_env` inside an isolated ephemeral sandbox directory (`0700`, `pin_git_config: false`, `isolate_environment: true`) with native `read-only` tool scoping where supported.
- Protected by `Hive::ArtifactFirewall::AgentCustody` anchoring controller files, `sweep-state.json`, `events.jsonl`, `agent-limit-hold.json`, `config.yml`, `sweep-reports/pr-<n>.md`, and `sweep-input.json` (`permitted_writable_roots: []`). Any tampering is restored and rejects the LLM output.
- Wraps all untrusted PR metadata/diff context in a per-spawn `user_supplied_tag` nonce and validates responses against a strict closed JSON schema (`schema_version: 1`, closed 6-verdict enum, no extra/duplicate keys).
- Zero GitHub mutations occur in the LLM path; all GitHub actions stay in trusted Ruby (`GhOps`). LLM output can only raise verdict severity or add advisory evidence — it can never downgrade deterministic blockers (such as `UNSAFE_DEP`) or fabricate `deterministic_proof`.
- Provider, quota, capacity, auth, model-unsupported, timeout, custody, and schema errors stay strictly local (`events.jsonl` `sweep-llm` events and logs, zero PR comments or labels) and fall back cleanly to the deterministic verdict.

### 9-Gate Guarded Two-Phase Auto-Close (`SweepCloseGuard` & `GhOps.close_pr`)

Auto-close is disabled by default (`auto_close.enabled: false`) and re-verifies all 9 mandatory gates live against GitHub and `.hive-state/` immediately before proposing or executing `gh pr close`:

1. **Double opt-in:** `sweep.enabled == true`, `sweep.dry_run == false`, `babysitter.dry_run != true`, `auto_close.enabled == true`, no CLI `--dry-run`, and not `observe_only`.
2. **Verdict allowlist:** verdict must be in `auto_close.allowed_verdicts` (default `["SUPERSEDED"]` only; `UNSAFE_DEP`, `NEEDS_POLISH`, and `READY_TO_MERGE` are never auto-closed).
3. **Deterministic proof:** when `require_deterministic_proof: true` (default), requires a live-verified git (`git_ancestor` / `git_cherry` / `git_merge_tree` matching live `head_sha`) or `9-done` archive proof.
4. **Two-phase proposal wait:** first sweep records a close proposal in `sweep-state.json` and publishes the proposal notice on the status card (fail-closed if card publish fails), then waits `proposal_wait_hours` (default `24h`) with `headRefOid`, `baseRefName`, and verdict unchanged before closing.
5. **Human-activity cooldown:** checks live paginated PR commits, issue comments (excluding the babysitter's own status card), reviews, and inline review comments; any non-bot human activity within `human_cooldown_hours` (default `72h`) or after proposal creation cancels the proposal.
6. **Label & author exemptions:** live checks against `babysitter.labels_ignore`, permanent `keep-open` / `babysitter/keep-open` labels, and `auto_close.never_close_authors`.
7. **`.hive-state/` & `borrowed_pr?` protection:** fresh `StateCorrelator#close_safety_audit` aborts on any active/stalled/finalized pipeline task, `borrowed_pr?`, unreadable ownership/worktree metadata, or symlinked/unreadable `.hive-state/stages`.
8. **Never deletes branch:** `GhOps.close_pr` strictly invokes `gh pr close <number>` and **never** passes `--delete-branch`, preserving 1-click GitHub Reopen revival.
9. **In-place closure card & audit event:** updates the single status card in place to `⚫ Closed (<VERDICT>)` with exact commit/archive proof and emits a `sweep-close` event.

## PR Processing

For each enabled project, the babysitter:

1. Runs `gh pr list --state open` through `Hive::Gh.list_open_prs`.
2. Skips draft PRs before worktree materialization.
3. Skips PRs whose labels intersect `labels_ignore` case-insensitively.
4. Skips PRs already in the in-process in-flight set.
5. Sorts by actionability (`DIRTY`/`BLOCKED`/`UNSTABLE`, then `BEHIND`/`UNKNOWN`, then neutral) with `updatedAt` as the tie-breaker, and truncates to `max_concurrent_prs`.
6. Runs `Hive::Babysitter::PrFixer` on each selected PR.

`PrFixer` first checks `gh pr view --json mergeable,mergeStateStatus,statusCheckRollup`. If the PR is mergeable and checks are successful or queued (green), it normally records a `noop`/`already-green` event and does not spawn an agent; if the PR is not `BEHIND`, checks have completed (`!checks_pending?`), and a viewer-owned babysitter status card or `babysitter/needs-human` label is already present, `PrFixer` removes `babysitter/needs-human` (`label-remove`) and edits the existing status card in place to `🟢 READY_TO_MERGE` (never creating a brand-new card on an already-healthy PR). The exception: a green PR whose `mergeStateStatus` is `BEHIND` cannot merge under strict "branch must be up-to-date" protection. When `auto_rebase` is enabled (default), `PrFixer#handle_green` skips repeat worktree/rebase churn if the current `headRefOid` already has a viewer-owned `rebase_conflict` card; otherwise it materializes the PR worktree, runs `GhOps.rebase_onto_base` (resolve `git remote get-url --push origin`, fetch `<base>` from that source with fallback to `origin`, then `git rebase FETCH_HEAD`), and on a clean rebase force-pushes the rebased HEAD to the PR's **real head branch** (`headRefName`, not the internal `hive-babysitter/pr-<n>` worktree branch) with an explicit `--force-with-lease=<headRefName>:<headRefOid>` so the PR becomes `CLEAN`/mergeable (emits `rebase`/`success`, counted as `fixed`). A rebase that conflicts is aborted cleanly, upserts a single `NEEDS_POLISH` conflict explanation card, and leaves the PR for a human: no force-push, no fix agent, no label (emits `rebase`/`conflict`, counted as `needs_human`); pushing a new head SHA re-triggers evaluation. With `auto_rebase: false` a green-but-`BEHIND` PR just `noop`s. Non-green cross-repository fork PRs apply `babysitter/needs-human` and upsert a single contributor explanation card (`skipped`/`fork_pr`). If an owned PR is not green (including `ACTION_REQUIRED` and `STARTUP_FAILURE` check conclusions, which now also fetch logs/annotations via `Hive::Gh.failing_jobs_from_rollup`), `PrFixer` materializes the worktree, gathers failing-job logs plus diff stats, renders `templates/babysitter_pr_fix_prompt.md.erb`, and spawns `babysitter.agent` (falling back to `execute.agent`) through `Hive::Stages::Base.spawn_agent` with `status_mode: :exit_code_only`.

Materialization replaces the prior `.hive-state/babysitter/worktrees/<pr>/`
checkout before fetching the exact PR head. If a container or interrupted tool
left files that the Hive user cannot delete, the surviving directory is moved
to `.hive-state/babysitter/quarantine/worktrees/` and reported on stderr. Git
administrative state is then pruned immediately with `--expire now`. Failure to
quarantine or prune aborts the pass explicitly; it cannot leave the same opaque
`worktree add` error repeating on every tick.

When every failed job explicitly reports a GitHub Actions account-payment or
spending-limit hold, a mergeable PR records `noop` / `ci_blocked` with reason
`github_actions_billing` and does not launch a repair agent. Later ticks
recheck the diagnostics without consuming agent tokens. A separate code
failure or merge conflict still admits repair. The blocked observation counts
as a scheduling turn so it cannot starve other PRs.

On success, the babysitter is silent on healthy PRs (only editing an existing
viewer-owned status card to `🟢 READY_TO_MERGE` and clearing
`babysitter/needs-human` when a previously flagged PR recovers). On repair
failure, timeout, budget exhaustion, or `model_unsupported`, it applies
`babysitter/needs-human` and upserts one in-place pure-GFM visual status card
(`Hive::Babysitter::CommentCard` + `Hive::Babysitter::GhOps.upsert_pr_comment`)
using paginated viewer-owned lookup (anti-spoofing, upgrading legacy
`<!-- hive-babysitter:give-up:` comments in place), `0600` tempfile writes
(`-F body=@<path>`), `content_hash` no-op skipping (`pr-comment`/`unchanged`),
`Hive::SecretPatterns.redact`, HTML-comment/fence neutralization, and 2 KiB tail
/ 16 KiB body caps. The first label application idempotently provisions the
repository label with `gh label create`, so operators do not need to create it
during repository setup. Hive searches for the exact label instead of scanning
the repository catalogue. A concurrent creation is accepted only after Hive
verifies that the label now exists, without overwriting its metadata. If
provisioning is denied, label application fails closed, records the reason in
the babysitter event, and lets the independent status card preserve the repair
blocker. Inside `<details>`, the classified `**Error:**` line leads before the
redacted agent tail, because the tail is often provider startup noise (for
example MCP connection errors from the operator's own Codex config).

A provider usage limit, rate limit, usage cap, or billing/credit wall (from
`Hive::Babysitter::FailureClassifier`: `error_reason: "limits_reached"`,
typed `provider_error` / `provider_signal` quota or HTTP 402/429 signals,
`limit_text`, or matching failure lines even when the CLI timed out waiting on
the wall) is not a give-up: no label, no PR comment. `PrFixer` records the
provider in `.hive-state/babysitter/agent-limit-hold.json` (`limited_at`,
`outcome: "limits_reached"`, `reason`, `retry_after`, and a redacted bounded
`message`) and emits `agent-fix` with outcome `limits_reached` plus structured
`provider`/`reason`/`message` metadata. Until `AgentLimit.retry_due?` says the
hourly cooldown from `limited_at` has passed, later ticks skip that provider's
spawns with a `skipped`/`limits_reached` event; the next real spawn that does
not hit a hold clears it.

Transient provider, capacity/overloaded, 5xx, network, auth, and local-host
preflight/operational failures (`preflight_failed`, `provider_error`,
`provider_route_failed`, `provider_route_preflight_failed`,
`authentication_failure`, `process_cleanup_failed`, structured
`provider_error`/`provider_signal` envelopes, or unambiguous capacity/5xx/network
diagnostics) are also not give-ups: no label, no PR comment. `PrFixer` returns
`:provider_error`, emits `agent-fix`/`provider_error` with structured metadata,
and writes a short 5-minute `hold_until` backoff in
`.hive-state/babysitter/agent-limit-hold.json` so same-tick PRs and fast-poll
loops skip spawning (`skipped`/`provider_error`) while the next regular poll
recovers automatically once the backoff expires. Both `limits_reached` and
`provider_error` belong to the `:retry` outcome class (not counted as
`needs_human`), so the one-shot projection reports them as `waiting_external`
until the next poll.

A refused babysitter model (`error_reason: "model_unsupported"`, ADR-057) is
not a limit or transient provider error: no hold is recorded. `PrFixer` returns
`:model_unsupported`, emits `agent-fix` and `give-up` events with outcome
`model_unsupported`, applies the give-up label, and posts a comment whose
`Error:` line names the model and the config fix. `ProjectTick` counts it as
`needs_human` (outcome class `:operator`).

## Dry Run

Current Patrol hardening supersedes older wording below: authenticated `gh` reads copy only a
validated `hosts.yml` into a fresh private directory for each invocation, set
`GH_PROMPT_DISABLED=1`, and remove that directory when `gh` exits; invalid handoffs get an empty
directory, and executable `config.yml` settings are never copied. Working-tree `git diff` is
default-denied because clean/process filters can execute repository code. Allowed Git reads
require Git 2.45+ and use `--no-lazy-fetch`; creation or replacement races on the skip log are
rejected and warned rather than retried.

`--dry-run` sets the dispatcher dry-run flag. The agent prompt tells the agent to write `.babysitter-dry-run-plan.md` instead of mutating GitHub, spells out the read-only `git`/`gh` allowlist, and warns that a blocked command returns synthetic success: stderr is the primary signal, while the skip log is best-effort and may be absent when its target is unsafe or unavailable. `Hive::Babysitter::DryRunEnv` prepends a PATH overlay where `git` and `gh` point at generated wrapper launchers. One `StubEnvironment` definition supplies the Ruby/Bundler/Gem and dynamic-loader variables scrubbed by the parent, launchers, and stubs. The generated `gh` launcher invokes `bin/hive-babysitter-stub-gh.rb` directly; there is no separately packaged shell wrapper. The launchers pin absolute realpaths for the parent-resolved real binaries and the worktree-root skip-log path, so command-local `HIVE_BABYSITTER_REAL_GIT` / `HIVE_BABYSITTER_REAL_GH` or `HIVE_BABYSITTER_DRY_RUN_LOG` overrides cannot redirect allowlisted passthrough or skipped-command audit records. Pure `GitPolicy` and `GhPolicy` modules classify argv (and Git's guarded environment) without process or filesystem effects. Both thin stubs feed that decision into `PassthroughRunner`, which owns skip reporting, absolute real-binary validation, environment-preparation hooks, handoff failure mapping, and optional cleanup. The runner exits 127 when the real-binary handoff is unset or non-absolute, so a relative `bin/git` or `bin/gh` value cannot be re-resolved inside the PR worktree. Before an allowlisted `gh` passthrough, its preparation hook deletes command-local config/home/host env plus the private config handoff env, pins `PATH=/usr/bin:/bin`, then points both `HOME` and `GH_CONFIG_DIR` at a fresh empty temp dir so the real `gh` has a writable state location without reading caller/user config or resolving child `git` helpers from caller-controlled directories. The policies are default-deny: they strip safe leading global path/repo options, reject unsafe global options, pass through only known read-only commands, screen exec/write-capable options in the regions where the real CLI honors them, and skip anything mutating or unknown while attempting to append the skipped invocation to `.babysitter-dry-run-skipped.log`. For `gh`, only bare `OWNER/REPO` selectors (`-R`, `--repo`, `--repo=...`) are stripped before allowlist classification; host-qualified repo selectors, URL/scp-style selectors, `--hostname` selectors anywhere in argv, and host-carrying `repo view` / PR URL positionals are logged/skipped.

Skip logging itself is guarded: `DryRunEnv` first creates the worktree-root audit log as an owned private regular file before any agent command can become a concurrent first writer; an existing target is never modified during setup and remains subject to the stubs' checks. Both stubs preflight an existing `HIVE_BABYSITTER_DRY_RUN_LOG` target (or the default `.babysitter-dry-run-skipped.log`) with `File.lstat`, reject non-regular/non-owned targets before opening, then open with `File::NOFOLLOW` and `File::NONBLOCK`, verify that the opened descriptor has the preflighted device/inode, and re-check it before writing. A direct stub invocation with a genuinely missing log still creates it as mode `0600` with `File::EXCL`; creation or replacement races remain rejected and warned. FIFOs, symlinks, devices, hard links, ownership mismatches, and pathname swaps warn instead of blocking or writing. The skipped command still exits successfully after that warning so dry-run behavior remains default-deny even when the audit sink is unsafe or unavailable. Logged and stderr-rendered argv is scanned byte-by-byte: ASCII control bytes are escaped as `\xHH`, invalid/non-UTF-8 bytes do not crash `log_skip`, and high bytes pass through unchanged, so a skipped argument containing a newline cannot forge extra log lines. Escaped argv is capped at 4 KiB with a truncation marker. An exclusive lock serializes each append and its 64 KiB size check; when the next complete record would exceed the cap, the existing audit history is preserved and the usual best-effort write warning is emitted. Lock acquisition uses a short monotonic deadline so a stalled writer cannot hang a denied command.

For external-diff options, only exact `--ext-diff` is denied. The rejected prefixes
`--ext`, `--ext-`, `--ext-d`, `--ext-di`, and `--ext-dif` remain outside that
guard: allowlisted `log`/`show` reads reach Git and retain its ordinary error.

For `cat-file`, the six exact bare tokens `--filters`, `--fi`, `--fil`,
`--filt`, `--filte`, and `--filter` are denied independently of Git version,
including either ordering with `--path=README.md`. This fixed fail-closed set
intentionally over-blocks some errors and reads: interception returns synthetic
success (exit 0 and empty stdout), reports the skip on stderr, and attempts the
normal audit append without handing off to real Git. The original unscoped
exact `--filters` guard is retained. Bare `--filter <spec>` is denied even for a
legitimate object-filter read; glued `--filter=<spec>` and shorter `--f` remain
outside the new matcher.

`test/fixtures/babysitter/git_option_spellings.v1.json` separates these fixed
Hive decisions from reproduced Git outcomes. On Git 2.45.4 all six bare tokens
execute the configured smudge helper. On Git 2.55.0 and 2.56.0, `--fi`, `--fil`,
`--filt`, and `--filte` are ambiguous, while bare `--filter HEAD:README.md`
fails with an invalid filter spec. Both separate and glued batch object-filter
forms succeed on those newer versions. Git 2.45.4 parses both forms as
`--filters`: the separate form conflicts with `--batch-all-objects`, while the
glued form fails because `--filters` takes no value. The allowed glued form
is inert on 2.45.4 because Git rejects its value before executing a helper;
that safety depends on Git keeping `--filters` valueless. Only exact
`cat-file --filters` serves as the raw smudge positive control. The fixture
records exit statuses, diagnostics, output presence, and helper markers per
version; it never determines production policy membership.

The current `git` stub read-only allowlist is exact read forms for `branch` (bare, `--show-current`, `--contains`, `--contains <rev>`, or `--contains=<rev>`), `cat-file`, `describe`, `grep`, `log`, `ls-files`, `ls-tree`, `merge-base`, `remote` only for listing, `remote show -n <remote>`, `remote get-url` forms, `rev-list`, `rev-parse`, `show`, `status`, and `config` when paired with `--get`, `--get-all`, or `--list`. Even for allowlisted commands, the stub skips executable-affecting options first. Global config overrides are rejected wholesale: **any** leading `-c` / `--config-env` (glued or separate) is treated as unsafe, because git keeps adding exec-capable keys (`diff.external`, `diff.<driver>.textconv`/`command`, `filter.<driver>.clean`/`smudge`/`process`, `gpg.<format>.program`, pagers, hooks, aliases, protocol/include helpers, ...) and rejecting the whole config-override category is more robust than enumerating each dangerous key. The stub also skips leading global pager/exec-path switches (`--paginate`/`--exec-path`, scoped to the global-option region so a read-only subcommand `-p` like `git log -p` still passes), and the command options `--help`, `--man`, `--web`, `--html`, `--info`, `--ext-diff`, `--textconv` (full spelling plus Git's unambiguous long-option prefixes), `--remerge-diff` / `--diff-merges=remerge` / `--diff-merges=r` on `log` or `show` (replays merge machinery and honors repo-local merge drivers), the grep-only `--open-files-in-pager` (full spelling plus Git's unambiguous long-option prefixes down to `--op`, and the `-O` short form, glued, separate, or clustered - on `diff`/`log`/`show`, `-O` is the read-only `--output-ordering` and stays allowed), and the file-writing `--output` / `-o`. The help/manual dispatch options are skipped because `git <command> --help` routes through `git help` and can execute repo/user configured manual, web, or info viewers. The grep short-cluster scanner stops when value-taking options such as `-e`, `-f`, `-m`, `-A`, `-B`, or `-C` consume the rest of the token, so read-only patterns like `git grep -eTODO` are not skipped merely because their operand contains uppercase `O`. The file-write guard is scoped past `grep`, so `git grep -o` / `--only-matching` stays allowed, and past `git ls-files -o` / `--others` (a read), while the long-form `--output` write still skips; option scanning stops at the `--` pathspec separator so `git log -- -o` reads a file literally named `-o`. `git log` / `git show` `--show-signature` and `log` / `show` / `rev-list` `--format` or `--pretty` values containing `%G` are skipped because signature verification runs configured GPG helpers. Because the same exec-capable config can arrive through git's environment, the stub also mirrors the `-c` rejection onto the env path, fail-closed: it skips when any of `GIT_EXTERNAL_DIFF`, `GIT_SSH_COMMAND`, `GIT_SSH`, `GIT_PROXY_COMMAND`, `GIT_CONFIG_PARAMETERS`, `GIT_CONFIG_GLOBAL`, or `GIT_CONFIG_SYSTEM` is set, or when `GIT_CONFIG_COUNT` is set to anything that does not cleanly parse to `0` (a positive count carries attacker-controlled `GIT_CONFIG_KEY_n`/`GIT_CONFIG_VALUE_n`; a non-numeric value is rejected by default-deny). This is a denylist of git's known exec-capable env seams rather than an exhaustive bar. Before an allowed `git` read execs the real binary, the stub neutralizes `HOME` and `XDG_CONFIG_HOME`, disables system/global git config, points `GIT_CONFIG_GLOBAL`/`GIT_CONFIG_SYSTEM` at `/dev/null`, sets `GIT_OPTIONAL_LOCKS=0`, clears trace/config/SSH/pager and dynamic-loader (`LD_*` / `DYLD_*`) env seams, prepends `-c core.fsmonitor=false`, `-c core.askPass=`, `-c log.showSignature=false`, and `-c log.diffMerges=separate`, and injects `--no-ext-diff --no-textconv` for `log` and `show`; local `.git/config` cannot re-enable external diff, textconv, fsmonitor, log-triggered signature verification, or config-resolved remerge diffs during dry-run passthrough. `GIT_PAGER` / `core.pager` is left unguarded for the skip decision because non-TTY dry-run stdout does not auto-spawn a pager, though the pager env is scrubbed before passthrough. The current `gh` stub read-only allowlist is `api` with no mutating method and no payload flags, `api --method GET ...` / `api -XGET ...`, non-token host-default `auth status`, `pr checks/diff/list/status/view`, `run list/view/watch`, `repo view`, and `workflow list/view`. Host selectors are excluded even when followed by an otherwise allowlisted read, because they can redirect authenticated traffic to an agent-chosen host.

Pager note (2026-06-19): allowlisted `git` passthrough now also deletes `PAGER` with `GIT_PAGER` and forces `--no-pager` on the real git invocation, so a repo-local `core.pager` cannot execute even when stdout is a TTY. Pager env/config remains non-fatal for the skip decision; it is neutralized only after the command has passed the read-only gate.

Current source/test coverage also includes `GIT_EXEC_PATH`, `GIT_ASKPASS`, and `SSH_ASKPASS` in the fail-closed git env guard; they are part of the dry-run boundary, not optional hardening. The dry-run overlay and both stubs now scrub dynamic-loader env (`LD_PRELOAD`, `LD_LIBRARY_PATH`, `LD_AUDIT`, `LD_DEBUG_OUTPUT`, `DYLD_INSERT_LIBRARIES`, `DYLD_LIBRARY_PATH`, `DYLD_FRAMEWORK_PATH`, `DYLD_FALLBACK_LIBRARY_PATH`) before the Ruby stub handoff and before real `git` / `gh` passthrough.

For `gh api`, payload-bearing forms are treated as writes unless the command explicitly sets GET. Dry-run skips implicit-POST calls such as `gh api repos/owner/repo/issues/123/comments -f body=hi`, `-F body=@comment.md`, `--raw-field body=hi`, `--field body=hi`, and `--input payload.json`, while still passing explicit GET reads such as `gh api --method GET repos/owner/repo/issues -f state=open`. Explicit GET file/input payloads and cache writes (`-F q=@secret`, glued `-Fq=@secret` / `-F=q=@secret`, `--field=q=@secret`, `--input=payload.json`, `--cache`, and `--cache=<ttl>`) still skip. Browser-launch flags (`--web` and short `-w` parsed as an option flag on read-only PR/repo/run/workflow commands) also skip. The short-option scanner is command-aware and honors value-taking options, so `w` inside values like `gh pr diff 42 -eworkflow.yml`, `gh pr list -lwip`, `gh pr view 42 -qweb`, or `gh pr list --search -wip` passes through instead of being mistaken for a browser launch. For `gh auth status`, `--show-token`, `--show-token=...`, bare `-t`, clustered boolean shorthand forms containing `t` before a value-taking `h` (for example `-at`, `-ta`, and `-ath`), and every host selector (`-h github.com`, `-hgithub.com`, `-ah github.com`, `--hostname`, and `--hostname=...`) skip, while host-default non-token reads such as plain `gh auth status` and `-a` pass through. Before any allowed `gh` read execs the real binary, pager/browser/editor/TTY env is scrubbed, command-local `GH_CONFIG_DIR` / `XDG_CONFIG_HOME` / `HOME` is neutralized, `GH_HOST` / `GH_REPO` / enterprise-token env is deleted, and both `HOME` and `GH_CONFIG_DIR` are pointed at the run-scoped hosts-only auth view. If the trusted handoff is absent or invalid, the stub falls back to a fresh empty writable temp directory rather than caller-controlled config.

The API classifier consumes every known value-taking option before deriving the method and payload state. In particular, a separate `-XGET` value belonging to `--header`/`-H`, `--jq`/`-q`, `--preview`/`-p`, or `--template`/`-t` is data rather than an explicit method, so a following scalar field remains an implicit POST and is skipped.

The dry-run guard is best-effort: an agent that invokes absolute binary paths can bypass the PATH overlay. Use throwaway repos for destructive validation until a stronger sandbox exists. If `HIVE_BABYSITTER_REAL_GIT` is unset or points at an invalid binary, the stub exits 127 with a one-line diagnostic instead of guessing a system path.

Existing skip logs must already be private: both the pre-open and post-open
checks reject any file with group or world permission bits. The blocked command
still returns synthetic success and emits the stderr marker plus an audit-write
warning, but the permissive file is left untouched and receives no new argv.

## Output, errors, serialization, and exit codes

Service lifecycle subcommands remain human-readable. Every `--once` operation
emits exactly one `hive-one-shot.v1` JSON document, including usage,
configuration, ownership, observation, and adapter-construction failures.
Successful lifecycle and one-shot operations exit `0`; failed one-shot reports
use their typed exit code, ordinary lifecycle failures exit `1`, invalid
command shapes exit `64`, and software failures exit `70`.

## Tests

- `test/unit/commands/babysit_test.rb` covers CLI flag validation, lifecycle helpers, foreground `restart`, detached restart re-exec into `start --detach`, stale-runtime status recommendations, stale-runtime reload warnings, refused-stop failures, PID-file cleanup races, and bounded PID-lock behavior.
- `test/unit/babysitter/dry_run_env_test.rb` includes a PTY-backed `git log` regression with `PAGER`, `GIT_PAGER`, and repo-local `core.pager` pointed at a marker-writing helper; the marker must not be created because dry-run passthrough forces `--no-pager`. It also configures a repo-local `man.viewer` helper and asserts `git status --help` is skipped before that helper can run.
- `test/unit/babysitter/passthrough_policy_test.rb` directly exercises both pure classifiers and the shared runner's skip, validation, preparation, handoff, and error-mapping contract.
- `test/unit/babysitter/*_test.rb` covers interval parsing, dispatcher ticks, PR filtering, context building, PR fixing, GitHub ops, worktree materialization including undeletable-residue quarantine and prune failures, shared stub environment scrubbing, dry-run PATH wrappers, and deliberately invalid/non-UTF-8 skipped argv, plus the default-deny command/env/log boundaries described above.
- `test/babysitter/run.rb` runs the acceptance smoke suite for early-green, ignored-label, dry-run, and give-up paths.

## Backlinks

- [[cli]]
- [[modules/babysitter]] · [[modules/config]] · [[modules/agent_profile]]
- [[operating]]

### Repair agent executable lookup in the managed service

If Codex works in a terminal but the babysitter reports `codex (ENOENT)`,
upgrade Hive and run `hive babysit install --force` from that terminal.
The shared installer now retains discovered agent/interpreter directories and
explicit binary overrides in the generated service environment; it backs up
an existing changed unit before replacing it. See
[[modules/user_service]] for discovery, override, and upgrade boundaries.
