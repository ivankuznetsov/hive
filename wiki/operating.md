---
title: Operating Hive
type: operating
source: README.md, bin/hv, install.sh, skills/hive/, lib/hive/runtime_identity.rb, lib/hive/commands/{setup,setup_agents,daemon,babysit,bot}.rb, examples/systemd/, examples/launchd/, openclaw/skills/hive/SKILL.md, openclaw/README.md
created: 2026-05-07
updated: 2026-11-28
tags: [operating, daemon, bot, systemd, launchd, install, skills, dogfood, receipts]
---

**TLDR**: Day-2 guide for running the hive daemon, experimental PR babysitter, and Telegram bot.
Covers install-time daemon autostart, per-project daemon/babysitter enrollment, bot token/allowlist/pairing setup,
autostart on macOS (launchd) and Linux (systemd), dry-run shakedowns,
log inspection, community support, and how to disable automation mid-flight.

## Durable command-receipt operating envelope

Command receipts live in the host runtime control-plane SQLite database, not
task folders. Project movement, archive, deletion, or registry removal cannot
delete them. The project marker and complete database (including committed WAL
state) must be preserved together. A complete copied/rolled-back pair and
multi-host continuity remain outside this increment's guarantee.

Planning defaults are namespace A=32 executing and N=1,000 non-terminal;
installation A=3,200 and N=140,000. A is a subset of N. At 100 fully occupied
workspaces that is 3,200 executing within 140,000 non-terminal rows. One noisy
namespace stops itself at its limits; installation backstops can stop all
namespaces. The preview marks 70% warning and 85% action bands.

Local SQLite 3 measurement on 2026-09-27 used the real additive schema, FULL
synchronous/WAL settings, and 4 KiB pages. The empty base plus extension
occupied 360 KiB (398 KiB WAL immediately after installation). At 1,000
terminal receipts carrying 2 KiB request and 2 KiB result payloads, occupied
pages were 6,201,344 bytes: about 5.7 KiB incremental per receipt, with WAL at
about 4.0 MiB after automatic checkpointing. A 50-row near-maximum sample with
32 KiB requests and 220 KiB results added about 248.3 KiB per receipt. These
are local allocation measurements, not universal filesystem guarantees.

A second 1,000-row differential run measured the auxiliary tables after a
truncate checkpoint. The receipt-only control occupied 970,752 bytes. One
effect added 180 bytes/receipt, one active pin 225 bytes/receipt, one
maintenance audit row 193 bytes/receipt, and one dispatch-intent context 397
bytes/receipt (rounded page-allocation deltas). Four concurrent writer
processes inserting the same 1,000-row control serialized successfully and
peaked at a 4,140,632-byte WAL against 970,752 occupied main bytes, a 4.27x
transient amplification. A maximum-result finalization qualification then
measured 225,280 bytes of main-file growth plus 263,712 bytes of WAL growth,
488,992 bytes total. Admission therefore uses main occupied pages plus the
current WAL and a rounded-up 512 KiB next-operation allowance. At the default
installation A=3,200, one such allowance per executing command is 1.5625 GiB,
leaving roughly 4.69 GiB below the 6.25 GiB installation threshold for
retained rows, auxiliary evidence, checkpoints, and filesystem variation. The
threshold remains an admission backstop, not reserved disk or a finalization
guarantee. The installation N=140,000 limit is independently derived from that
remaining envelope at a conservative 33 KiB charged per non-terminal row
(roughly 145,000 rows before rounding down); it is not the namespace limit
multiplied by the supported namespace count.

With retention W=30 days and weekly prune interval P=7, retained rows are:

`100 * daily_rate * (W + P) + missed_prune_backlog + pinned_terminals_outside_window + nonterminal_rows + orphan_namespace_rows`

The base terms are 370,000, 3,700,000, and 37,000,000 receipts at 100, 1,000,
and 10,000 operations/workspace/day. At the measured small-row footprint their
occupied-page estimates alone are roughly 2.0 GiB, 19.6 GiB, and 196 GiB;
near-maximum payloads are much larger. Pins, missed prune, and removed-project
namespaces are unbounded until owner maintenance. Prune makes pages reusable
and may relieve byte admission, but does not shrink the file and does not lower
N; only terminalizing one non-terminal receipt lowers N.

Unresolved incident sensitivities of 0.1, 1, and 10 per 1,000 operations are
assumptions, not observed probabilities. At 10,000 operations/day and 10 per
1,000, one namespace gains about 100 unresolved rows/day: N reaches 70% in 7
days, 85% in 8.5 days, and stops at 10 days. Across 100 workspaces that is
10,000/day against the installation cap. Disable new intake if actual arrivals
exceed settlement capacity; replay and maintenance remain available.

Classify unresolved arrivals before choosing a remedy. A crash before an
effect is submitted can be proven non-applying and may become a retry-eligible
failed receipt. A crash mid-effect, a partially completed composite effect,
provider-response uncertainty, a lost acknowledgement after application, or a
failure while persisting the original response all remain unresolved until an
authoritative domain/provider reconciliation accounts for every effect. Never
infer non-application from process death, elapsed time, or a missing response.
Task-activity and GitHub publication observations are copied into the owning
receipt by those domain authorities. Evidence retirement accepts only the exact
original replay envelope already persisted by the command boundary and exact
stored observations; operator-supplied result bytes or labels cannot establish
success. Identical retries may finalize from an exact original boundary result
or resume only the bounded publication, attempt-dispatch, and task-activity
state machines whose durable correlation can be authoritatively re-observed.
An uncorrelated activity record never authorizes resumption. A proven-dead
executing owner with no effect rows is aborted and reacquired automatically;
other unknown effects remain unresolved.

Bot enqueue, foreground durable Attempts dispatch, and Daemon consumption use
one receipt-owned dispatch lifecycle. Before any keyed delivery can rely on
replay protection, that lifecycle acquires the pin carrying the caller's
absolute retry horizon. A restarted daemon reloads the receipt, principal,
request fingerprint, effect identity, ordinal, and horizon from the private
dispatch-context row and reacquires the same pin identity. Missing or changed
context fails closed; it never becomes an unkeyed delivery. All three callers
also request successors from the store's single cycle allocator. Concurrent
handlers and redelivery of a cycle whose successor failed receive the same
binding; a changed frozen request cannot claim that binding. A released or
unresolvable pin rejects and removes the queued dispatch instead of retrying it
forever. Active predecessor pins protect their bound successors from prune even
though the transport source identity and caller intent identity are distinct.

The default staffing assumption is one operator able to act within one business
day. It is not a service guarantee or an allocated minutes/day value.
Installations may override operator count and response business days. The
reproducible 100-receipt qualification now measures a complete deterministic
settlement workflow: read the exact persisted provider observation, correlate
it to every effect, construct the evidence, run the read-only preview, and
commit the single-receipt retirement. On Ruby 3.4.10 / SQLite 3.53.2 it measured
4.148 ms p50 and 5.425 ms p95 (`t_lab = 0.00009041` minutes). This is a lower
bound for incidents whose authoritative evidence is already available; human
judgment, restoring provider authority, queue cancellation, and ambiguous
evidence increase the installation's measured `t_actual`.

Conditional capacity is `floor(T/t_actual)`, with headroom for backlog and
orphan triage. The qualification shows the arithmetic without assigning an
operator budget: absent T has no numeric ceiling, T=0 has ceiling 0, and an
illustrative T=30 minutes with the lab-only p95 lower bound gives 331,814/day.
That last number is not a production sustainable-rate claim. Configure and use
the actual shared operator allocation; `operator_count` is not multiplied into
T. The one-business-day response assumption alone never supplies T. Reproduce
the measurements with `bundle exec ruby script/measure_command_receipts.rb`;
the complete F/P and exhaustion receipt is in
`docs/implementation/command-receipt-capacity-qualification.md`.

At an N stop, consider all of: raise the namespace N config with matching
installation/byte headroom; terminal-only prune for reusable pages (not N);
settle one receipt with `hive receipt retire ... --settle-without-result`;
abandon a stranded maintenance batch; or provision storage. Owner-only
`hive receipt prune --namespace-id UUID --json` supplies bounded ids and
generations. An A stop additionally names a live config concurrency increase
and confirmed orphan-owner reclassification when PID/start-time evidence proves
death. See [[commands/receipt]] for the trust, pin, audit, and confirmation
boundaries.

The loopback web boundary trusts access to the local socket after state-home
custody validation; it does not authenticate the calling process with peer
credentials. Any local process that can reach that socket receives the
installation-owner maintenance authority. Receipt maintenance audit rows are
write-only in this increment and ordinary eligible prune deletes them with
their owning receipt, so they are not an independent post-hoc accountability
record.

For a removed project, use the installation-owner preview first:
`hive receipt prune --json`, then select the orphan with
`hive receipt prune --namespace-id UUID --json`. The bounded namespace result
includes nonterminal receipt ids/generations, active pins, unfinished batches,
and utilization needed to choose a single-receipt retirement, pin release, or
batch abandonment. Restore the project identity and database together when
possible; otherwise use only the owner-authorized namespace selector. Terminal
prune makes pages reusable but deliberately retains the compact namespace,
capacity, and enrollment metadata. That residual metadata is roughly one row
in each table (about 1 KiB logical data before SQLite page overhead); no
physical file shrink is promised.

Prune excludes active pins and protected successor bindings before applying its
candidate limit, then refreshes maintenance authority inside every bounded
deletion transaction. A stranded batch can be abandoned after its
administrative receipt has already become terminal or been pruned; the batch
audit remains the recovery record.

## Worktree-first workflow

All new feature, bugfix, or refactor work on `hive` itself starts in
an isolated git worktree — never the main checkout. Two paths:

- **Delegated tasks (recommended for agents):** invoke the `Agent`
  tool with `isolation: "worktree"`. The harness creates a scratch
  worktree, runs the task, and only persists changes when the agent
  produced a diff.
- **Direct work:** `git worktree add ../hive-feature-name <branch>`,
  do the work there, then push/PR from the worktree.

The main checkout (`~/Dev/hive/`) stays clean so parallel reviews,
spot checks, and the LLM-maintained `wiki/` index reflect a stable
HEAD. Don't mutate it for non-trivial changes. The policy is
codified in `CLAUDE.md`'s `## Workflow` section.

## Install

Hive ships the `hive-cli` rubygem plus managed `hive-web-X.Y.Z.tar.gz` bundle
in each GitHub Release. A cosign-signed checksum manifest authenticates both
artifacts. All channels install the same `.gem` and write an
`install-channel` marker so `hive update` delegates back to the same channel.
Runtime gem constraints live in `hive.gemspec` and resolve from rubygems.org:
the direct set is `thor`, `telegram-bot-ruby`, `faraday`,
`faraday-multipart`, `bubbletea`, `erb`, `json_schemer`, `lipgloss`, `rexml`,
`sqlite3`, and `unicode-display_width`. The managed llm-wiki indexer, QMD, is installed
separately through npm into Hive's data prefix when npm is available; Hive
does not auto-install Node.js/npm itself.

### Runtime identity and dogfood replacement

Dogfood replaces the active installation; it is not a second Hive instance.
The normal `hive` command, `hive-daemon` service, and `hive-web` service all
resolve the selected dogfood deployment, so agents and plugins keep using the
ordinary commands. Exactly one daemon unit and one web unit run. Do not add a
parallel registry, service name, or stable-binary bypass merely to inspect
status.

The launcher/service environment identifies the selected runtime with
`HIVE_RUNTIME_CHANNEL=dogfood`, a full 40-character lowercase
`HIVE_RUNTIME_BUILD_SHA`, and a safe `HIVE_RUNTIME_DEPLOYMENT_ID` basename.
`hive version --json`, `hive status --operational --json`,
`hive daemon status --json`, and `hive web status --json` project those values
through the same closed runtime object. Daemon status reads the identity the
live daemon recorded in its PID receipt, web status reads the ready app's
bounded health document, and operational cache hits carry the daemon producer's
identity. Missing or invalid producer evidence reports `unknown` instead of
borrowing the inspecting CLI's identity. Human `hive version` and the strict
`hive --version` probe remain the release semver for package-manager and
compatibility checks. Missing annotations default to `release`; incomplete,
malformed, or invalidly encoded annotations degrade to `unknown`/null without
echoing their input.

| Tier | Platforms | Status |
|------|-----------|--------|
| Tier 1 | macOS arm64, Ubuntu 22.04+ x86_64/aarch64, Arch Linux x86_64/aarch64 | Homebrew, `install.sh`, and AUR (`hive-bin`) are documented install channels |
| Tier 2 | Debian 12+, Fedora 40+, WSL2 | Best effort through `install.sh`; no dedicated tap/AUR row |
| Tier 3 | macOS x86_64 for `install.sh`, Alpine/musl, NixOS, BSD | Unsupported; installer exits with a clear message |

Channels:

```bash
# macOS arm64
brew install ivankuznetsov/hive/hive

# Arch Linux
yay -S hive-bin

# glibc Linux fallback / Ubuntu 22.04+ (pin to the release tag, not main)
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
curl -fsSL https://raw.githubusercontent.com/ivankuznetsov/hive/v0.8.0/install.sh -o "$tmpdir/hive-install.sh"
bash "$tmpdir/hive-install.sh"
```

`install.sh` accepts:

| Flag / env | Purpose |
|------------|---------|
| `--dry-run` | Resolve target + version + URLs and run the runtime preflight without downloading or writing anything. |
| `--prefix=<dir>` (or `HIVE_PREFIX=<dir>`) | Normalize the prefix to an absolute path, stage the versioned payload + prefix marker under `<dir>/hive/…`, and mirror `install-channel`/`install-prefix` under `${XDG_DATA_HOME}/hive`, so `hive update` can re-use the prefix without re-exporting `HIVE_PREFIX`. |
| `--version=<tag>` (or `HIVE_VERSION=<tag>`) | Skip the GitHub API call and install a specific `vX.Y.Z` tag. |
| `GITHUB_TOKEN` (or `GH_TOKEN`) | Optional. Authenticates the latest-release API call and the `github.com/.../releases/download/...` requests so CI runners and heavy users are not throttled as anonymous traffic. Sent only to `https://github.com` / `https://api.github.com`, via a process-substitution header file (never argv or logs), and only when local curl is >= 7.83 (drops custom `Authorization` on cross-host/port/scheme redirects, so the `release-assets.githubusercontent.com` CDN never sees it). Malformed tokens are ignored; a 401/403 retries that request anonymously. Unset → unchanged anonymous behavior. |
| `HIVE_REPO_OWNER` / `HIVE_REPO_NAME` | Override the upstream owner/repo (for forks or mirror staging). Inputs are shape-validated. |
| `HIVE_BIN_OVERRIDE` (read by `hv` wrapper) | Point `hv` at a custom install path when Apache Hive shadows it. |
| `HIVE_INSTALL_QMD=0` | Skip the managed QMD install step. Use only when npm is unavailable or a host policy forbids npm package installs. |
| `HIVE_QMD_NPM_PACKAGE` | Deprecated compatibility input; when set it must equal the release-owned `@tobilu/qmd@2.5.3` package exactly. Other versions, packages, URLs, tags, and ranges fail before npm runs. |
| `HIVE_QMD_NPM_INTEGRITY` | Deprecated compatibility input; when set it must equal the release-owned QMD tarball integrity exactly. Caller-selected digests fail before npm runs. |
| `HIVE_QMD_TIMEOUT_SECONDS` | Positive timeout for each optional npm, QMD, or Node health subprocess; defaults to 600 seconds. A timeout preserves the previous managed QMD and does not fail the core Hive install. |
| `HIVE_QMD_BIN` | Runtime override read by generated wiki scripts and `hive doctor`; points at an executable `qmd` when PATH or the managed install path is not enough. |

On upgrade, the installer recognizes only Hive-managed wrappers and snapshots
the existing `hive`, `hv`, and RubyGems shim launchers before RubyGems writes a
new executable. It stages the replacement shim and wrappers beside their final
paths, verifies their modes, wrapper marker, and shell syntax, then activates
them with same-filesystem renames. Recovery stays armed through activation and
verification, so a gem failure, missing binstub, write/chmod error, or partial
launcher swap restores the previous bytes and executable modes. Unrecognized
files at the install path are not treated as managed wrappers.

For an agent-assisted install, paste the repository-root `install.md` into
Claude Code, Codex, or Pi. It detects the host platform, chooses the channel,
installs or repairs the QMD wiki indexer when npm is available, verifies
`hive --version`, runs `hive setup --json` so the per-user daemon and default
loopback Hive web service are installed and truthfully reported, offers
`hive init`, and treats the
skills package as optional marketplace content.

The managed QMD step downloads the exact package tarball once, checks its local
sha512 digest against Hive's expected value, installs the release-owned lock
with lifecycle scripts disabled, and builds `better-sqlite3` from its
integrity-checked source using the locked `node-gyp` and local Node headers.
This prevents package lifecycle scripts and native prebuild downloaders from
introducing artifacts outside the lock. It then opens an in-memory SQLite
database before activation. A download, install, local-header discovery,
native build, startup, native-health, timeout, or activation failure leaves the
previous managed tree and link intact.
`qmd --version` alone is not treated as native-module health. Link ownership is
resolved with Ruby `File.realpath`, so the update path does not depend on GNU
`readlink -f` being available on macOS.

Fresh installs use XDG locations:

| Purpose | Default |
|---------|---------|
| Config / registry | `~/.config/hive/config.yml` |
| Installed bash payloads and channel marker | `~/.local/share/hive/` |
| Daemon/bot runtime state and logs | `~/.local/state/hive/` |
| Cache | `~/.cache/hive/` |
| User binary symlink | `~/.local/bin/hive` |

`HIVE_HOME` remains a legacy/test override. Project state stays at
`<project>/.hive-state/`; install and uninstall do not move completed pipeline
work.

Apache Hive collision: the Homebrew formula installs an `hv` symlink. The bash
installer always writes a working `${data_home}/gems/bin/hv` wrapper that
delegates to its GEM_HOME-aware `hive` wrapper, and exposes it under the user
bin directory whenever the destination is absent, another `hive` is already
earlier on PATH, or an existing `hv` symlink is already Hive-owned. User-bin
publication leaves an
already-correct managed symlink in place and never force-replaces a
destination. A concurrent destination creator makes publication fail closed
into the fallback path. An unrelated `hive` or `hv` file/symlink is preserved;
an expected ownership collision does not abort the installation. Hive uses the
unoccupied fallback name when possible and otherwise leaves both managed
wrappers available under
`${data_home}/gems/bin`. The in-tree `bin/hv` fallback probes only
`HIVE_BIN_OVERRIDE`,
`${XDG_BIN_HOME:-$HOME/.local/bin}/hive`, `${HOMEBREW_PREFIX:-/opt/homebrew}/bin/hive`,
and `/usr/local/bin/hive`; it intentionally does not fall through to
`/usr/bin/hive` or `/opt/hive/bin/hive`, because those are common Apache Hive
locations. Use `HIVE_BIN_OVERRIDE` for a custom Hive CLI install path. RubyGems
does not advertise `hv` as a gem executable, because RubyGems would wrap the
bash launcher in a Ruby binstub; install channels create the working `hv`
wrapper/symlink themselves. The AUR package also uses an `hv -> hive` symlink;
its `conflicts=('hive' 'apache-hive')` metadata blocks the parallel install
before fallback aliasing is possible.

The daemon installer remains idempotent install-time infrastructure, while
`hive setup` is the normal post-install first run. On supported Linux/macOS it
installs/enables/starts the daemon, PR babysitter, and Hive web services, optionally
enrolls the current project, and returns distinct web installed, enabled,
running, manager-available, and ready state. Package hooks cannot reliably
start a per-user service on every host, so Homebrew/AUR caveats direct users to
run setup. `hive setup --no-service` opts out of every web-service mutation;
`hive setup --no-bootstrap` is diagnose-only. Windows runs native Hive inside
WSL with systemd rather than a separate native manager. Hive no longer ships a
container distribution (ADR-055); see the README for migrating a Hivebox
install to native Hive.

Updates and uninstall:

```bash
hive update --dry-run     # prints the would-be brew/yay/paru/bash command for the channel
                          # (the `dev` channel has no executable equivalent; it emits a
                          # `suggested action` line pointing at `git pull && bundle install`)
hive update               # delegates to the installing channel
hive uninstall            # removes registrations/config/cache, preserves work
hive uninstall --purge    # non-interactive; still preserves work
hive uninstall --force-purge-state
                          # destructive: removes accumulated hive state and
                          # registered project .hive-state directories
```

Normal `hive setup` provisions the bundled Hive operating skill before its
other workstation mutations. The same inspector/provisioner is available
separately:

```bash
hive doctor                    # read-only inventory + real resolution evidence
hive setup-agents              # aggregate preview, one TTY consent prompt
hive setup-agents --yes --json # pre-authorized unattended provisioning
```

The packaged manifest includes Hive's canonical operating policy for Claude
(`/hive`), Codex (`$hive`), and Pi (`/skill:hive`), plus native adapters for
upstream Compound Engineering, llm-wiki, and Claude PR Review Toolkit packages. Hive
does not depend on an unpublished companion `hive-skills` package. Setup does
not install/authenticate agent CLIs or replace user-owned conflicts; rerun it
after correcting the scoped remediation printed by doctor.

The canonical skill also routes named remote contexts through its
`references/remote-access.md`: bounded status continuation, task/content reads,
opaque answer handles, independent scopes, approval replay guards and durable
operation lookup. Remote contexts reject local-only verbs and `--operational`;
operators explicitly select `--context local` for the local operational loop.

OpenClaw support is rendered from the same canonical `skills/hive/` source into
`openclaw/skills/hive/`. It is one
skill, not a TypeScript plugin and not a multi-listing bundle: the ClawHub slug
is `hive-cli`, the install reference is `@ivankuznetsov/hive-cli`, the public
listing is `https://clawhub.ai/ivankuznetsov/skills/hive-cli`, and the installed
slash command is `/hive`. Its version is derived from `skills/hive/skill.json`.
ClawHub uses the skill frontmatter `description` as the public page summary and
search text, so listing copy belongs in that field and in the opening `SKILL.md`
body for the single umbrella skill. `/hive setup` guides confirmed Hive install,
strict `hive`/`hv` version verification, and
`hive setup --no-init --yes --json` after approval for web/daemon provisioning
without enrollment. The result reports the effective loopback URL and
distinct native web installed, enabled, running, and ready state alongside the
daemon outcome. Initial enrollment is a separate interactive `hive init .` in
the user's real terminal so subscription-consuming patrol, architecture
discovery, daemon dispatch, and babysitter defaults are reviewed; after setup,
users pass normal CLI verbs as
`/hive status --operational --json`, `/hive watch <project>:<slug>
--json-lines`, `/hive plan <slug>`, `/hive develop <slug>`, and so on.
The current skill also covers `setup-agents`, Honeycomb workflow lifecycle,
dependency/permission runtime guarantees, ordinary versus architecture patrol
and subscription-backed token ceilings, digest/bench, TUI/web status, and
bounded monitoring.
The skill also documents `/hive wiki compile-log --check` as the read-only
aggregate-changelog verification path and tells agents to reserve mutating
`hive wiki compile-log` runs for merge/rebase cleanup or explicit user requests.
Its marker-recovery guidance mirrors [[modules/daemon]]: inspect first with
`hive status --operational --json` and `hive daemon status --json`, wait for known
coordinator cooldown/retry receipts, start a stopped daemon with
`hive daemon start --detach`, run `hive migrate` when an old marker lacks an
identity, and use the guarded `workflow.retry` action instead of composing
marker-clear and stage-run commands.
Host mutations remain reviewable: package-manager confirmation is never
suppressed; direct installed-runtime patches and service-manager override
writes are prohibited; Hive-native diagnosis, dry-run, preview, and repair
commands are preferred. Agent-skill setup uses its structured consent-required
preview before `--yes --json`; verified Honeycomb workflow installs disclose
network/filesystem access and proceed without an approval flag, while update,
remove, and permission escalation retain their explicit boundaries.
Patrol dry-runs still require consent because they launch agents, and exact
token totals remain a human-only TUI view. Daemon auto-advance is allowed only
within previously approved enrollment, and printed `next:` commands remain
optional recovery actions rather than implicit execution requests.
The naked `hive` ClawHub slug is already owned by another publisher, so it is
intentionally not used.

## Community

The public Hive Discord group is `https://discord.gg/rBTM7gqCNX`. Keep the
GitHub README link pointed at that invite unless a newer canonical community
URL is announced.

## Release verification

Release PRs update `Hive::VERSION` and the hand-edited installer URLs,
verifier examples, and current release claim together. These references can name
the upcoming tag before publication. The documentation test checks them offline.

The release ceremony exercises the published artifact end-to-end via
[`packaging/verify-release.sh`](../packaging/verify-release.sh). The
script installs a published release into an isolated XDG/HIVE_HOME/HOME
tmp prefix, authenticates the managed web bundle, and runs consent-approved
managed `hive setup --no-init --yes --json` from that exact digest-pinned
archive before walking the remaining command surface (`hive --version`, `hive doctor`,
`hive init`, `hive new`, `hive status --operational --json`, `hive daemon install
[--force] --json`, `hive uninstall`), validates JSON envelopes against
the published schemas, and asserts no state leaks outside the prefix. It also
prepends inert `systemctl`/`launchctl` stubs inside that prefix: a rewritten
`HOME` confines unit files but does not isolate the live per-user service
manager, so verifier lifecycle calls must never reach the operator's actual
Hive services. The tag workflow applies the same harness before publication:
`web-bundle` creates one tracked-file archive and digest, `candidate-gate`
builds and verifies the exact gem and four-platform skill archive without
provider credentials, installs that gem against the web bytes, and
`release-finalize` signs and publishes the same artifacts without rebuilding
them. The credentialed live-agent workflow is optional diagnostic evidence,
not a release prerequisite.

Local usage:

```bash
packaging/verify-release.sh --version=v0.8.0
packaging/verify-release.sh --version=v0.8.0 --report=json | jq .ok
```

For unreleased packaging fixes, validate against the locally built gem rather
than by copying files into an installed gem directory. Build the artifact with
`gem build hive.gemspec`, install it into an isolated `GEM_HOME`/XDG prefix,
run `hive doctor`, then replay the affected `hive run <task-folder>` path from
that install. Claude launcher fixes should prove the target task reaches
`WAITING` or later instead of `claude_launch_failed`, confirming the packaged
files the launch needs are present in the real artifact.

Exit codes:

- `0` — all verifications passed; tmp prefix removed
- `1` — a verification step failed; tmp prefix preserved at the
  path printed in the trailing `[verify] logs preserved at` line
- `2` — bad arguments
- `3` — prerequisite missing (`curl`, `ruby`, `jq`, `git`, `cosign`)

`--report=json` emits a single `hive-verify-release.v1` envelope on
stdout (with human prose redirected to stderr) for programmatic
consumption: `{schema, schema_version, ok, version, prefix, passed,
failed, steps[]}` where each step is `{name, passed, failed}`.

In CI, the `verify-release` job in
[`.github/workflows/install-smoke.yml`](../.github/workflows/install-smoke.yml)
runs this script against the pinned `HIVE_VERSION` whenever the
matching GitHub Release exists. The script feature-detects
post-pin subcommands (e.g., `daemon install` shipped in PR #113) and
gracefully skips assertions the released binary doesn't support — so
the script keeps providing value during the gap between when a feature
lands on main and when the next release tag is cut.

Every `install.sh` / `verify-release.sh` GitHub download uses a bounded curl
retry (`--retry 4 --retry-delay 5 --retry-max-time 60`; curl treats HTTP
408/429/5xx and timeouts as transient even without `--fail`) and the optional
`GITHUB_TOKEN` auth above. The `full-smoke`, `verify-release`, and
`install-verify.yml` bash-channel steps pass `${{ github.token }}` step-scoped.
These jobs — along with `release.yml`'s `release-finalize` signing job — install
cosign with the local composite action
[`.github/actions/install-cosign`](../.github/actions/install-cosign/action.yml)
instead of `sigstore/cosign-installer`. That action has no token input, and its
anonymous bootstrap downloads kept failing with 504 during GitHub's 2026-11-09
anonymous-traffic incident, even with v4.1.3's built-in retry. The local action
runs `gh release download v2.5.2 --repo sigstore/cosign` with the job token,
which goes through the authenticated API asset endpoint. It retries 5 times
with 5/10/20/40s backoff and checks the binary against a pinned SHA-256 for
linux amd64/arm64, taken from upstream `cosign_checksums.txt`. These are the
same digests cosign-installer v3 hardcoded for its v2.5.2 bootstrap. The binary
is then added to `$GITHUB_PATH`.

## Prerequisites

Once per workstation:

- **`claude` CLI ≥ 2.1.118** on `PATH`. The daemon spawns the same
  `hive run` children as the interactive CLI; agent invocation is
  unchanged. Verify: `claude --version`.
- **`gh` authenticated.** The daemon's PR-merge watcher (ADR-024)
  verifies task-bound PRs and reachable merge facts before auto-closing
  eligible coding tasks in stages 5–8. Verify: `gh auth status`.
- **`/proc` mounted OR `ps` available.** The daemon refuses to start
  if it can't read its own `process_start_time` (PID-reuse defense).
  Verify: `ls /proc/$$ >/dev/null && echo OK` or `command -v ps`.
- **Telegram bot token** if using `hive bot`. Create the bot with
  BotFather, export `HIVE_TELEGRAM_BOT_TOKEN`, and add your numeric
  `chat_id` to `bot.chat_id_allowlist` in `~/.config/hive/config.yml`.

## Enrolling existing projects

Projects initialised before ADR-024 don't have a `daemon:` block in
`<project>/.hive-state/config.yml`. By design they fall back to
`daemon.enabled: false` (see ADR-023's no-silent-legacy-flip pattern,
ADR-024 §"Decision"), so the daemon will not touch them until you opt
in. Two ways:

```bash
# Single project (matches the registered project name)
hive daemon enable writero

# Every registered project at once
hive daemon enable --all

# Inverse
hive daemon disable writero
hive daemon disable --all
```

The command edits the project's `.hive-state/config.yml` atomically
(tempfile + rename), preserving every other key. Pre-existing daemon
tunables (`poll_interval_sec`, `max_concurrent_runs`, …) survive — the
toggle only flips `enabled`.

For new projects, `hive init` asks at the TTY prompt and defaults to Y
— no separate project-enable step. This prompt is project enrollment only; the
daemon service should already be installed and enabled globally.

## Experimental PR babysitter

The babysitter is a separate daemon from `hive daemon`. It does not
advance task folders; it walks open GitHub PRs for projects with
`babysitter.enabled: true` and asks the configured development agent to
repair conflicts or red CI in `.hive-state/babysitter/worktrees/<pr>/`.

Fresh `hive init` prompts for `babysitter.enabled` and defaults to Y.
Existing projects can opt in by adding or editing this block in
`<project>/.hive-state/config.yml`:

```yaml
babysitter:
  enabled: true
  interval: 10m
  agent: claude
  max_concurrent_prs: 2
  labels_ignore: [wip, do-not-merge, draft]
  dry_run: false
  budget_minutes: 30
  budget_usd: 50

models:
  babysitter:
    model: claude-opus-5
    effort: max
```

Run a read-only shakedown before live use:

```bash
hive babysit --once PROJECT --dry-run
hive babysit start --dry-run --detach
hive babysit tail
```

Inspect `<project>/.hive-state/babysitter/events.jsonl`,
`<project>/.hive-state/babysitter/status.md`, and any
`.babysitter-dry-run-plan.md` files under the PR worktrees. When the
results look right, stop the dry-run process and start live mode:

```bash
hive babysit restart --detach
```

For persistent supervision, normal `hive setup` installs and starts the
platform-native per-user service. Existing installations can repair it
directly with `hive babysit install --force`. The service is global but remains
idle for projects without `babysitter.enabled: true`.

`hive babysit reload` refreshes config/log settings only; the detached
Ruby process keeps the source code it loaded at start. After pulling a
new checkout or upgrading Hive, run `hive babysit status` and restart if
it reports that the process predates the current source checkout.

Kill switch: set `babysitter.enabled: false`; the dispatcher reloads
project config each tick.

## First run: the mandatory `--dry-run` shakedown

The daemon's worst-case in-flight cost ceiling is
`max_concurrent_runs × per-task budget cap` from ADR-023, which works
out to ~$4425 at default caps. Before letting it spawn real children,
run it in dry-run for ~24 hours:

```bash
hive daemon start --dry-run --detach
hive daemon status                  # verify running
hive daemon tail                    # ctrl-C to leave; daemon keeps running
```

Inspect `~/.local/state/hive/logs/daemon.log` (one JSON document per line):

```bash
# What WOULD have been dispatched, by project
jq -r 'select(.event=="dispatched") | "\(.project)/\(.slug): \(.command)"' \
   ~/.local/state/hive/logs/daemon.log | sort -u

# Things skipped — the `reason` field tells you why
jq -r 'select(.event=="skipped") | "\(.project)/\(.slug): action=\(.action) reason=\(.reason // "—")"' \
   ~/.local/state/hive/logs/daemon.log | sort -u

# Anything blocked by caps (means at least one cap is too tight, or
# expected throttling under load)
jq -r 'select(.event=="blocked") | "\(.project)/\(.slug): \(.reason)"' \
   ~/.local/state/hive/logs/daemon.log | sort -u
```

Once the would-be dispatches look right, swap to live mode:

```bash
hive daemon stop
hive daemon start --detach
```

## Autostart

`hive setup` writes and enables the platform daemon, babysitter, and Hive web units by
default (see ADR-024). On Linux they land under
`~/.config/systemd/user/`; on macOS under `~/Library/LaunchAgents/`.
`hive init` also idempotently ensures
the service after project setup, but the init prompt only controls whether that
project is enrolled for dispatch. The recipes below are the manual fallback for
environments where setup could not write or enable a unit (read-only
home, restricted user, custom layout) or for migrating an existing install onto
a newer template. [[modules/user_service]] is the authority for shared
contention, replay, backup, manager-availability, and recovery behavior.

### Linux (systemd-user)

A sample unit ships at `examples/systemd/hive-daemon.service`. Install
manually only if `hive daemon install` could not write it for you:

```bash
mkdir -p ~/.config/systemd/user
cp examples/systemd/hive-daemon.service ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now hive-daemon
journalctl --user -u hive-daemon -f
```

If you log out and want the daemon to keep running:

```bash
sudo loginctl enable-linger $USER
```

All shipped systemd-user templates target `default.target` and deliberately
omit `network.target` and `network-online.target`: those are system-manager
targets, not a user-manager or remote-health contract. Bot and babysitter keep
transient connectivity failures inside their application retry loops; web and
daemon remain locally available while individual remote operations report
their own failures. An active unit proves only local process readiness.

The daemon unit declares `Type=simple` and runs `hive daemon start` in the
foreground — systemd is the supervisor. `Restart=on-failure` brings
the daemon back after a crash; the daemon's own SIGTERM handler does
the graceful drain (`daemon.shutdown_grace_sec`, default 600 s). The shipped
unit is wanted by `default.target` but does not order itself after that same
target; adding `After=default.target` would create an ordering cycle when the
target pulls the service in. It uses `KillMode=process`, so a service stop or restart signals only the
daemon process. Durable attempt wrapper/worker processes survive daemon
replacement and remain lease-owned until the new daemon adopts or reconciles
them. Existing installs whose unit still says `KillMode=mixed` should run
`hive daemon install --force` once after upgrading; the installer backs up the
old unit before loading this lifecycle policy.

The shipped unit hardcodes `TimeoutStopSec=900` (15 min — drain budget
plus headroom). If you raise `daemon.shutdown_grace_sec` above 900,
**also** raise `TimeoutStopSec=` in your installed unit to match
(`shutdown_grace_sec + 300` is a reasonable cushion). Otherwise
systemd can force-stop the old daemon before its graceful accounting finishes.
Durable attempts are still preserved by `KillMode=process` and reconciled by
the replacement daemon.

If `hive` lives behind a version manager (rbenv / asdf / mise), edit
the `ExecStart=` line to use the shim's absolute path — systemd-user
doesn't load your shell's rc files.

When testing a freshly built local gem, make sure the daemon's installed
`ExecStart=` path resolves to that patched install. A stale service unit can
keep running an older `/usr/bin/hive` or prior `~/.local/bin/hive` even while
the shell points at the new binary; `hive daemon install --force` rewrites the
unit to the current resolved path.

### macOS (launchd)

`hive daemon install` writes the resolved plist at
`~/Library/LaunchAgents/local.hive-daemon.plist` with your real `hive`
binary path already substituted. Homebrew installs use the stable
`${HOMEBREW_PREFIX}/bin/hive` symlink so `brew upgrade hive` keeps the daemon
path current. The recipe below is the manual
fallback (uses the placeholder filename `hive-daemon.plist` so it can
sit alongside the auto-generated `local.hive-daemon.plist`); edit the
absolute paths first (replace `/Users/YOU/...` with your real paths —
`which hive` shows the binary), then:

```bash
mkdir -p ~/Library/LaunchAgents
cp examples/launchd/hive-daemon.plist ~/Library/LaunchAgents/
launchctl load ~/Library/LaunchAgents/hive-daemon.plist
```

Stop / restart:

```bash
launchctl unload ~/Library/LaunchAgents/hive-daemon.plist
launchctl load   ~/Library/LaunchAgents/hive-daemon.plist
```

launchd captures stdout/stderr to the paths declared in the plist
(`~/Library/Logs/hive-daemon.{out,err}.log` by default). The daemon's
own structured log (`~/.local/state/hive/logs/daemon.log`) is independent and
preferred for parsing — the launchd capture is mostly empty.

`KeepAlive` with `SuccessfulExit: false` means launchd respawns on
crash but not after a clean `hive daemon stop`. `ThrottleInterval: 30`
is the floor between respawn attempts.

The plist's `ProgramArguments` wraps the invocation in a tiny
`/bin/sh -c '[ -x "$0" ] || exit 0; exec "$0" "$@"'` precheck —
launchd has no native equivalent of systemd's `StartLimitBurst`, so
without this wrapper a wrong binary path would respawn every 30 s
forever (filling `hive-daemon.err.log` with `command not found`). The
wrapper turns "binary missing or not executable" into a clean exit 0,
which `KeepAlive { SuccessfulExit: false }` then respects (no respawn).
A real daemon crash still exits non-zero through `exec` and respawns
normally. If you customise `ProgramArguments`, keep the precheck.

## Bot setup

The bot is global and uses the registry in `~/.config/hive/config.yml`.
Minimum config:

```yaml
bot:
  enabled: true
  chat_id_allowlist: [123456789]
```

First-contact pairing can replace the initial manual allowlist edit. Enable
pairing with an empty allowlist, start the bot, have the Telegram user DM
`/start`, then approve the printed code:

```yaml
bot:
  enabled: true
  pairing_enabled: true
  chat_id_allowlist: []
```

```bash
hive pairing list
hive pairing approve telegram ABCDEFGH
```

Approval writes the chat id to `bot.chat_id_allowlist`, signals the running bot
to reload when a live bot PID is found (a stale or dead PID file yields
`reloaded: false` and no SIGHUP), and queues a short approved DM to the new
chat. Pairing codes expire after 24 hours. See [[commands/pairing]].

Runtime token:

```bash
export HIVE_TELEGRAM_BOT_TOKEN=123456:token-from-botfather
hive bot start --dry-run
hive bot status
```

`hive bot start` backgrounds by default so the shell prompt returns immediately. `--dry-run` is useful for first shakedown: inbound command parsing and status notifications run, but state-changing child commands are not spawned. Use `hive bot start --foreground --dry-run` when you want to watch the process under a terminal or process supervisor. The bot log is `~/.local/state/hive/logs/bot.log`:

```bash
jq -r '.event' ~/.local/state/hive/logs/bot.log | sort | uniq -c
```

With pairing disabled, unauthorized chat IDs are logged once and receive no
reply. Missing token exits 78 (`CONFIG`); an empty allowlist also exits 78
unless `bot.pairing_enabled: true`.

### Bot autostart

Linux sample unit:

```bash
mkdir -p ~/.config/systemd/user
cp examples/systemd/hive-bot.service ~/.config/systemd/user/
$EDITOR ~/.config/systemd/user/hive-bot.service   # confirm ExecStart=
systemctl --user daemon-reload
systemctl --user enable --now hive-bot
journalctl --user -u hive-bot -f
```

macOS sample plist:

```bash
mkdir -p ~/Library/LaunchAgents
cp examples/launchd/hive-bot.plist ~/Library/LaunchAgents/
$EDITOR ~/Library/LaunchAgents/hive-bot.plist     # confirm absolute paths
launchctl load ~/Library/LaunchAgents/hive-bot.plist
```

The sample files run `hive bot start --foreground` and let the
host supervisor restart on failure. Plain `hive bot start` backgrounds
for manual use. `hive bot stop` remains the manual
drain path when you are not using systemd/launchd.

## Day-2 operations

| Need                                          | Command                                               |
|-----------------------------------------------|-------------------------------------------------------|
| Status + uptime                               | `hive daemon status` (`--json` for envelope)          |
| Follow the structured log                     | `hive daemon tail`                                    |
| Reload caps without restart                   | edit `~/.config/hive/config.yml` → `hive daemon reload` |
| Disable a project mid-flight                  | `hive daemon disable PROJECT` → `hive daemon reload`* |
| Enable a project mid-flight                   | `hive daemon enable PROJECT` → `hive daemon reload`*  |
| Take over a stuck task manually               | `hive tui`, focus the row, press `s`                  |
| Drain + stop                                  | `hive daemon stop` (graceful TERM, ≤ `shutdown_grace_sec`) |
| Force-stop after a hang                       | `hive daemon stop` then check PID; the stop CLI escalates to KILL |
| Bot status / uptime                           | `hive bot status` (`--json` for envelope)          |
| Follow bot log                                | `hive bot tail`                                    |
| Reload bot allowlist / polling config         | edit `~/.config/hive/config.yml` → `hive bot reload` |
| List pending Telegram pairing requests        | `hive pairing list` (`--json` for envelope)       |
| Approve a Telegram pairing request            | `hive pairing approve telegram CODE`              |
| Drain + stop bot                              | `hive bot stop`                                    |

\* `hive daemon reload` clears the per-tick enable cache, but the
cache is also cleared at the start of every tick (PR-40 follow-up
#2), so within one `poll_interval_sec` the toggle takes effect on
its own. Reload is just for instant pickup.

### Increment-1 idle backup procedure

Quiescence currently has one positive backup case: an already-idle runtime
registry. No registered launch surface is yet certified unable to create
unregistered descendants, and an agent attempt root is always disqualifying
without delegated Linux custody. Do not use ordinary `hive daemon stop`, daemon
absence, or an advisory capability result as backup authorization.

First create an idle window using existing controls:

1. Stop new direct CLI submissions and other external submitters.
2. Disable enrolled daemon dispatch (`hive daemon disable --all`) and stop the
   daemon, bot, babysitter, and web services you run using their existing
   `stop` commands. These are ingress controls, not a successful quiesce.
3. Let existing attempts finish. Check `hive daemon status --json` until
   `quiescence_capability.eligible` is true, while remembering that this result
   is advisory and can race a new launch.
4. Run `hive daemon quiesce --json`. It must return `paused: true`, a generation
   `G`, `checkpoint.complete: true`, and a proof for `G`.
5. Immediately before copying, run `hive daemon status --json` again. It must
   still report lifecycle `paused`, generation `G`, valid proof, and clear
   liveness. Keep the installation paused until the copy finishes.
6. Copy only `runtime-control-plane.sqlite3` and its bound
   `runtime-quiescence-proof.json` from `Hive::Paths.state_home` (normally
   `~/.local/state/hive`). This increment does not certify the runtime payload
   root, workflow publication, daily-digest state, or any project's
   `.hive-state` directory.
7. Run `hive daemon resume --json`. Admission reopens only after reconciliation;
   managed-service restart outcomes are reported separately.

If either status check says `quiescing`, discard the in-progress copy, retry
quiesce, and start the copy again. A pre-drain `ownership_unverifiable` response
with `admission_open: true` changed nothing, so work can still arrive while you
are trying to make the installation idle. A refusal with admission closed has
`resume_required: true`; either retry the same generation or resume explicitly.

For a whole state-root replacement, the [btrfs NOCOW migration](commands/runtime.md#btrfs-nocow-migration)
adds a post-quiescence manifest and validation of separately stopped writers
to this database backup procedure.

This limitation applies on macOS as well as Linux without usable delegated
custody. Darwin has no promised arbitrary-descendant success mode; only the
same exact idle-registry predicate can pause there. Increment 1 also has no
single command that creates its own idle window, so coordinating the existing
ingress controls remains an operator step.

**Bot shutdown latency**: `hive bot stop` sends `SIGTERM` and waits up to
`shutdown_grace_sec` (default 60) for in-flight children before
escalating to `SIGKILL`. The supervisor's signal-reaction wakeup is
clamped to half-second slices; expect up to ~0.5s of slop between
`SIGTERM` arriving and the worker threads observing `@shutdown`. This
is an intentional latency/safety trade — the half-second granularity
keeps the polling threads from busy-spinning while still letting
`hive bot stop` return inside its grace window for any well-behaved
child.

## Tuning concurrency

Defaults in `Config::DEFAULTS["daemon"]`:

| Knob                            | Default | Notes                                                       |
|---------------------------------|---------|-------------------------------------------------------------|
| `max_concurrent_runs`           | 3       | Global cap. Raise carefully — multiplies cost ceiling.      |
| `max_concurrent_per_project`    | 3       | Per-project burst cap. Lower it below the global cap to force cross-project sharing. A project's own `.hive-state/config.yml` `daemon.max_concurrent_per_project` lowers that project's cap further (never raises it). |
| `max_runs_per_day_per_project`  | 50      | Circuit-breaker. Raise if a project legitimately needs it.  |
| `poll_interval_sec`             | 30      | Tick cadence. ≥ 5 enforced.                                 |
| `edit_debounce_sec`             | 30      | Mid-save grace for `needs_input` rows. 0 disables.          |
| `pr_merge_poll_interval_sec`    | 300     | `gh pr view` cadence per task. ≥ 60 enforced (rate limits). |
| `transient_retry_backoff_sec`   | 60      | First retry hold for durable task-attempt `TEMPFAIL`; ancillary transient retries also use it as their backoff base. |
| `shutdown_grace_sec`            | 600     | TERM→KILL window for `hive daemon stop`.                    |
| `log_max_bytes`                 | 10 MB   | Rotation threshold.                                         |
| `log_max_files`                 | 5       | 5 × 10 MB = 50 MB log budget.                               |

To override, edit `~/.config/hive/config.yml`:

```yaml
registered_projects:
  # ... existing entries ...

daemon:
  max_concurrent_runs: 3
  max_concurrent_per_project: 2
  poll_interval_sec: 60
```

`hive daemon reload` (or restart) picks up the new values.

## Cost-runaway response

If `daemon.log` shows unexpected dispatch volume:

```bash
hive daemon stop                          # immediate halt
hive daemon disable --all                 # belt-and-suspenders
# investigate (jq filters above)
hive daemon start --dry-run --detach      # re-shakedown
```

The per-task `.lock` (ADR-007) is the last-resort safety net; the
daemon's caps are upstream of it and are what actually prevent fan-out.

## Troubleshooting

**`hive daemon start` exits with "cannot read process start time".**
This is C5's refuse-to-start guard. Either `/proc` is hidden (some
container hardenings set `hidepid=2`) or `ps` is missing (distroless
images). Mount `/proc`, install `procps`, or run the daemon in an
environment where one of the two is reachable.

**`hive daemon status` says "not running" but I just started it.**
Check `~/.local/state/hive/.daemon.pid`. If it's missing, the daemon failed
during startup — check `journalctl --user -u hive-daemon` (Linux) or
the launchd `~/Library/Logs/hive-daemon.err.log` (macOS) for the
crash reason.

**The daemon ran my project but didn't auto-archive after I merged.**
Task-bound reconciliation polls every `pr_merge_poll_interval_sec`
(default 5 min). Inspect
`<project>/.hive-state/daemon/pr-merge-reconciliation.json`: the candidate
retains its remote, hold, retry, architecture-intake, archive, and bounded
error state across daemon restarts. GitHub failures never exhaust or drop the
candidate. Re-authenticate with `gh auth login` when needed, repair the
reported repository/generation/worktree/admission blocker, and let the next
eligible tick resume. Corrupt or identity-drifted ledgers are preserved under
`<project>/.hive-state/daemon/quarantine/pr-merge-reconciliation/`; do not
delete that evidence to force archive.

**A task is stuck but you want to finish it yourself.**
Open `hive tui`, focus the row, and press `s`. Hive marks the task
`MANUAL_STEERING` so `hive run` and the daemon skip it, opens the
configured development agent in the feature worktree with the slug's
stage folders preloaded, then archives the stage folder under
`.hive-state/stages/archived-manual/` when the agent exits.

**A project I disabled is still being dispatched.**
The per-tick cache invalidation lands within one `poll_interval_sec`
without operator action; if it's been longer than that, the YAML
edit didn't land where the daemon reads from. Check
`<project>/.hive-state/config.yml` actually shows
`daemon: { enabled: false }` — `hive daemon disable PROJECT` is the
safest path.

## Backlinks

- [[commands/daemon]] · [[modules/daemon]]
- [[commands/bot]] · [[modules/bot]]
- [[decisions]] (ADR-024, ADR-026) · [[active-areas]]
- [[architecture]] · [[cli]]
