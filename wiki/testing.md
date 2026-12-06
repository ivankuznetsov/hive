---
title: Testing
type: reference
source: test/, Rakefile, bin/hive-eval, .rubocop.yml, .github/workflows/{ci,live-agent-skills,release-candidate,release}.yml, packaging/{live_agent_skills,release_candidate}/, config/brakeman.ignore
created: 2026-04-25
updated: 2026-11-29
tags: [test, minitest, fixtures, honeycomb, agent-skills, component-boundaries, plan-review, terminal-outcomes, release-proof, bounded-storage, daily-digest, read-only]
---

**TLDR**: Minitest covers unit/integration behavior; opt-in layers cover outer
e2e, eval, native package/bootstrap, authenticated agent skills, install
verification, and release proof. Offline tests pin the
agent-first status/watch/action contracts, coherent daemon snapshots, canonical
five-platform skill projections, safe consent-gated provisioning, native web
service/readiness contracts, and the exact-artifact proof verifier. The trusted
pre-tag candidate workflow owns release readiness without provider
credentials; the live-agent workflow is an optional diagnostic that directly
exercises native OpenClaw, Claude, Codex, and Pi discovery/use when credentials
are available and can never replace a deterministic blocking row. The
brainstorm-answering slice pairs filesystem-level parser/writer/command tests
with transcript-state integration fixtures, so conversational assertions never
stand in for atomic write/no-write proof.

Runtime simplification guards assert the contract, not historical source lengths:
`runtime_control_plane/deletion_contract_test.rb` checks that retired stores,
schemas, constants and environment inputs stay absent, while retained file
authorities and clean bootstrap remain intact. The upgrade test still exercises
every legacy writer and path override listed in `affected_production.yml`.
Exact per-file line counts and Git-based net-deletion accounting were a one-time
refactor receipt; they are no longer a recurring CI gate. Source-size comparison
belongs in the PR diff, not a fixture updated by every unrelated edit.

The natural-language workflow creator has a hermetic primary acceptance gate
in `test/integration/workflow_creator_e2e_test.rb`. It exercises AE1–AE5 through
the real CLI collaborators: exact editorial approve/reject semantics,
byte-identical collision refusal, no-write minimal-init preview followed by
confirmed execution, explicit old-version and unconfirmed-preview refusals,
durable populated-graph commit evidence, no-task default behavior, and
state-wide idempotent task retry after movement. Focused parser, decision, validation, init, task-meta,
skill projection, schema, package, and release-contract tests own the smaller
contracts, including visit-bound decision IDs, marker-only/concurrently changed
artifact rejection, no-follow human-state entry, read-only managed validation,
minimal-init registration collisions, symlink refusal, timer disablement, and
JSON failures, serialized idempotent creation with index rollback and authored
content fingerprints, concurrent/self-target decision behavior, and the
distinct completed-human action.

`test/smoke/live_hive_workflow_creator_smoke_test.rb` is a separate,
OpenClaw-only protected proof. The exact candidate projection receives the
editorial prompt in a disposable initialized project. Its controlled Hive
surface permits only version, workflow inventory, scaffold, validation, and
the populated-graph commit before task creation.
Attestation verifies the prompt digest, native `/hive` discovery, ordered argv,
the exact nine semantic command labels, and the receipt binding that takes the
`slug` returned by task-creation position 6 and places it into argument 1 of
run position 7. It also verifies created-file digests, the exact normalized
graph, zero tasks after creation-only, then one created-and-run slug plus a no-op
retry with the same idempotency key, operational status, no external actions,
secret scanning, and cleanup. Missing
provider credentials make this live gate explicitly unavailable; they never
turn a skipped test into release evidence.

U1b remains the only primary publisher, U14 owns deterministic execution
custody, and the U15 live runner now composes them into the final passing claim.
The default local test remains credential-free and skipped; only an explicitly
authorized run on the unchanged exact head can produce authenticated evidence.

The registered-process quiescence integration test uses a ten-second timeout
so its 15% finalization reserve allows real SQLite checkpoint and proof I/O on
shared CI runners. Deadline enforcement remains covered by the controlled-clock
tests in `test/unit/daemon/quiescence_test.rb` and
`test/unit/daemon/quiescence_failure_paths_test.rb`.

## Local feedback loop

The checkout inventory in `remote_access_acceptance_test.rb` runs its Git reads
with `GIT_OPTIONAL_LOCKS=0`: `git status` must not refresh `.git/index` after
the inventory hashes it. The creation/approval test forces stale tracked-file
stat data and compares consecutive inventories before connecting, so the
observer's own writes fail deterministically while all checkout bytes remain
part of the remote-isolation assertions.

The copied-launcher fixtures in `status_error_envelope_test.rb` use
`test/support/runtime_bootstrap_hive.rb` to isolate runtime activation,
registration, and inspection cleanup. That fixture stubs remote preflight and
invocation wrapping as well as CLI dispatch, so it reaches the runtime checks
without mixing real connection discovery with its stubbed argv policy.

Use `bin/test --changed --list` to inspect selection, then `bin/test --changed`
for the implementation loop. Selection includes branch changes against the merge
base, staged/unstaged edits, untracked files, and deletions. Changed test files
run directly. Ruby sources combine mirrored tests with exact require consumers,
so a mirrored file cannot hide additional command coverage. If neither exists,
selection uses the nearest owning facade tests; unmapped sources fall back
visibly to the root suite. Shared infrastructure selects the offline root,
component, and Rails suites. Documentation-only changes select no tests. Rails and component tests
run in separate processes with their own loaders; Rails uses its own bundle.
This is focused feedback, not proof of complete transitive dependency coverage.
The full CI gate remains mandatory.

Attempt bookkeeping regression tests live in `test/unit/attempts/` and
`test/unit/runtime_control_plane/`. They cover invalid pending evidence,
completion replay before loss or interruption, safe evidence retirement,
concurrent admission and ambiguous worker registration, and error preservation
when bounded SQL timeout cleanup fails. Supervisor race tests control worker
exit and registration observation explicitly so those paths do not depend on
scheduler timing.

`bundle exec rake test:runtime_database_contention` is a separate CI merge gate.
It runs one daemon publisher/reconciler with four real supervisors through
held-lock release and exhaustion for claim, first heartbeat, worker registration,
heartbeat and terminal publication. It checks invocation counts, typed reasons,
restart receipt replay and per-role checkpoint pragmas, then invokes the fixed
writer-comparison and pinned-reader checkpoint fixtures. CI retains
`tmp/runtime-database-contention-evidence.json`. Short real lock holds use
reduced retry budgets; the default `runtime_database_contention_invariants_test`
independently checks the full 30/600-second envelopes with an injected clock.
The attempt reconciler tests cover persisted ceiling boundaries, identity
rechecks, EPERM/empty fingerprints, worker custody, busy retry and receipt/CAS
precedence. Timing observations remain evidence, without CI performance ratios.

```bash
bin/test --changed --list                    # inspect files, commands, fallback reasons
bin/test --changed --base origin/main        # run selected tests
bin/test test/unit/a_test.rb test/integration/b_test.rb
bin/test --all                              # full local suite, two worker processes
HIVE_TEST_WORKERS=4 bin/test --all           # explicit maximum of four workers
bundle exec rake coverage:changed           # exact coverage on changed lib sources
```

`bin/test --all` invokes `rake test:parallel`, preserving the default root
manifest and the standalone Agent CLI Runtime suite. Workers have separate
processes and short private temporary directories outside Git checkouts, so
Unix sockets and disposable repository discovery behave normally. A per-user
advisory lock serializes these
parallel suite invocations across worktrees; it does not constrain unrelated
Ruby commands or serial coverage runs. Worker logs and Minitest summaries live
under `tmp/test-parallel-*`, alongside PID-bound result receipts. A zero exit
without a receipt fails; filtered workers may be empty only if the aggregate
contains actual tests and assertions. Interrupts terminate owned process groups,
including descendants that ignore SIGTERM. Workers
are bounded to 1–4 (`HIVE_TEST_WORKERS`, default 2). `TESTOPTS` forwards Minitest
options. `rake test` remains the serial compatibility/debugging command.

`coverage:changed` reports only selected `lib/` sources, disables full-catalog
preloading and automatic child reports, and merges subprocess evidence once.
Unloaded selected sources and corrupt resultsets still fail. Reports use unique
`coverage/changed-*.json` names. It does not replace the general changed-test
selector for test-only, component, or Rails work. `HIVE_COVERAGE_BASE` overrides
the comparison base. Global CI coverage retains the complete source catalog and
its exact 100% threshold.

The plain-Ruby fallback clears inherited Bundler activation before
launching the `ruby` selected by `PATH`. That matters when `bin/test` is itself
called from a bundled parent: the fallback must not re-enter the parent's bundle
under a different system Ruby. Set `HIVE_TEST_REQUIRE_BUNDLE=1` for authoritative
coverage or CI checks, where an unlocked fallback must fail closed instead.

### Generated configuration defaults reference

`Hive::Config::DEFAULTS` is the sole owner of the values in the managed block
of `wiki/modules/config.md`. Maintainers refresh it and verify the focused
contract with:

```bash
script/generate-config-defaults-doc
bundle exec ruby -Itest test/unit/config_defaults_doc_test.rb
bundle exec rake coverage
```

The script is the only mutating path. It binary-reads the complete page,
requires one exact ordered pair of standalone LF-terminated markers, calls the
shared full-page renderer, and binary-writes only when bytes changed. A second
invocation reports `already current` without touching file metadata. The unit
test's committed-page guard calls the same renderer and compares the entire
page without invoking regeneration, so stale content and every malformed or
duplicate marker structure fail closed without modifying the checkout.

Known flakes are measured before they are masked. The nightly seed sweep
(`.github/workflows/nightly-flake-sweep.yml`) runs the exact default-suite
manifest under seeds 101, 202, and 303. Analysis accepts only that complete,
unique seed set with identical manifest digests; missing, duplicate, corrupt,
suite-mismatched, incompletely loaded, zero-test, or test-count-mismatched
reports produce no derived candidates or timings. Complete
failing matrices retain their analysis and issue evidence before the workflow
reports failure. The resulting timing and flake artifacts are evidence for a
later reviewed change; required PR CI does not consume them automatically.

Root Minitest suites emit `tmp/ci-failure-evidence.json` on CI failures with
the seed, test identifier, source location, and focused repro command. Every
root-Minitest-owning job in `ci.yml` retains that file: coverage shards,
expensive proof gates, e2e harness library tests, the advisory TUI latency job,
the required systemd-user offline/reconnect job, and the macOS launchd proof.

Publication tests disable automatic Git maintenance in their disposable local
and bare repositories, so detached maintenance cannot race with fixture cleanup.

During implementation, run the smallest relevant test files directly:

```bash
bundle exec ruby -Itest test/unit/example_test.rb
bundle exec ruby -Itest test/integration/example_test.rb
```

`test/unit/running_status_test.rb` pins the compact liveness boundary: empty,
runner-only, child-only, combined, stale/reused, malformed, transition, FIFO,
oversized, scan-truncated, daemon-stopped, producer-owned daemon runtime versus
observer runtime, row/string, schema, and 64 KiB output cases.
`test/unit/pid_file_test.rb` separately pins strict-vs-legacy identity
semantics and out-of-range PID handling.

The focused brainstorm-answering checkpoint is:

```bash
bundle exec ruby -Itest test/unit/commands/answer_test.rb
bundle exec ruby -Itest test/integration/brainstorm_answering_skill_contract_test.rb
bundle exec ruby -Itest test/unit/agent_skills/canonical_skill_test.rb
bundle exec ruby -Itest test/unit/openclaw_skills_test.rb
```

The host-global daily digest checkpoint follows its dependency layers:

```bash
# Calendar, config, schema, and immutable store
bundle exec ruby -Itest test/unit/daily_digest/calendar_test.rb
bundle exec ruby -Itest test/unit/daily_digest/store_test.rb
bundle exec ruby -Itest test/unit/schema_files_test.rb

# Material facts, source isolation, and lifecycle
bundle exec ruby -Itest test/unit/daily_digest/materiality_test.rb
bundle exec ruby -Itest test/unit/daily_digest/project_source_test.rb
bundle exec ruby -Itest test/integration/daily_digest_collection_test.rb
bundle exec ruby -Itest test/integration/daily_digest_lifecycle_test.rb

# Pure CLI, explicit mutations, daemon lanes, and delivery
bundle exec ruby -Itest test/integration/digest_test.rb
bundle exec ruby -Itest test/integration/daily_digest_delivery_test.rb
bundle exec ruby -Itest test/unit/daemon/daily_digest_close_scheduler_test.rb
bundle exec ruby -Itest test/unit/daemon/daily_digest_delivery_scheduler_test.rb

# Canonical agent routing and generated projection parity
bundle exec ruby -Itest test/unit/agent_skills/canonical_skill_test.rb
bundle exec ruby -Itest test/unit/openclaw_skills_test.rb
```

From `web/`, run `bundle exec ruby bin/rails test test/models/daily_digest_test.rb
test/integration/digests_test.rb` and then `bundle exec ruby bin/rails
test test/system/digest_flow_test.rb`. The system test is an allowed
CI-only proof only when no local Playwright browser is installed; the model and
integration tests remain mandatory. Digest tests pin DST/zone-cutover interval
identity, closed-base byte stability, amendment/gap recovery, project filtering,
question/binding omission, terminal/Telegram escaping, read-side-effect spies,
independent daemon capacity, ambiguous delivery, projection-only pruning, and
post-prune replay disposal.

The outcome-oriented acceptance path uses the shipped `bin/hive` entrypoint in
`test/integration/digest_test.rb` for persisted text/JSON identity, historical
project filtering, links, amendments, navigation, distinct reader states,
control sanitization, and a byte-for-byte read-purity snapshot. The lifecycle
integration separately proves explicit refresh/replay/recovery/prune mutation;
the delivery integration proves empty suppression, partial rendering, owner-chat
selection, interruption reconciliation, retry, and amendment deduplication.

The operator-first semantic task checkpoint is:

```bash
bundle exec ruby -Itest test/unit/workflows/descriptor_parser_test.rb
bundle exec ruby -Itest test/unit/model_pricing_test.rb
bundle exec ruby -Itest test/unit/usage_db_test.rb
bundle exec ruby -Itest test/unit/task_workspace/usage_test.rb
bundle exec ruby -Itest test/unit/task_workspace/schema_test.rb
bundle exec ruby -Itest test/unit/task_workspace/builder_test.rb
bundle exec ruby -Itest test/integration/task_command_test.rb
bundle exec ruby -Itest test/unit/agent_skills/canonical_skill_test.rb
```

From `web/`, run the Rails task integration/helper/model tests with
`bundle exec ruby bin/rails test ...` and the focused Playwright file with
`bundle exec ruby bin/rails test:system test/system/task_workspace_test.rb`.
The shared Rails test home explicitly bootstraps a real migrated and activated
SQLite runtime control plane before tests create projects. E2E sandboxes do the
same before invoking `hive init`; tests do not rely on an implicit repository
migration path that production forbids.

Do not run the full suite after every commit. Use the default suite as a broad
local checkpoint, normally once before handoff:

```bash
bundle exec rake test
```

Tests that construct project-local state stores must pass a disposable project
root from `with_tmp_dir`. Isolating `HOME` does not redirect
`<project>/.hive-state`, so using the checkout root can pollute live Patrol
recovery state. The Patrol PR-opener helper rejects the repository root before
creating or reserving an occurrence, in addition to keeping each stateful test
inside its own temporary project.

Pre-release candidate operations are separately scoped. `plan`, `list`,
`inspect`, and `collect` are observational; `run`, `resume`, and `rerun` append
local candidate evidence; only `dispatch` writes to GitHub. A successful local
scope remains `qa_blocked`, while the trusted remote aggregate requires every
deterministic cell and treats provider-backed live proof as advisory. See
[[release-candidate]] for the exact commands, cache materialization argv,
retry identities, and tag handoff. The default local runner has no production
historical executor and reports `compliant_local_upgrade_executor_unavailable`;
focused tests inject its fixed executor seam, while the real upgrade cells are
hosted proof.

The committed live-agent artifact builder loads only the canonical skill leaf,
not the full Hive runtime. A `--disable-gems` regression keeps candidate source
exports buildable before the candidate gem and its runtime dependencies are
installed.

The default suite excludes five expensive outer-proof selections, which CI
runs through the named expensive-gate matrix. A separate required
`systemd-user-gate` provisions a real user session and runs the exhaustive
template parser plus offline/reconnect scenario without skips. Exhaustive
coverage is collected by six deterministic
test-file shards and merged once by the exact coverage gate. The first shard
preloads the complete `lib/` catalog so never-required source files remain
visible as unloaded, while the other five stay lazy to avoid redundant
coverage state in forked subprocesses. Shard membership uses deterministic
longest-runtime-first assignment from `test/support/shard_timings.json`. Unknown
files use the measured median; a missing or invalid timing table falls back to
file bytes. A timing refresh or changed manifest can move files between shards.
A test therefore has to require
every production file it depends on rather than relying on a co-running file to
load it: requiring only a nested file such as
`hive/commands/babysit/service_installer` opens `Hive::Commands::Babysit` as a
bare namespace, and stubbing a class method defined in `babysit.rb` then raises
`NameError` in whichever shard happens to lack a fuller require.
CI feeds coverage, the expensive matrix, the systemd-user result, and the
functional harness into the
already-required `rake test (Ruby 3.4)` check. The aggregator uses
`always()` and fails unless every child succeeded,
preserving one fail-closed merge contract for branches created before and after
this workflow change. The remaining babysitter dry-run tests stay in the normal
suite because they are the fast/core coverage for `DryRunEnv`. Every generated
gate also enables a test-helper guard that requires at least one non-skipped
test with an assertion, preventing an emptied file or stale filter from passing
with zero useful work.
Contributors do not normally need the dedicated tasks locally. When diagnosing
a corresponding CI failure, use:

```bash
bundle exec rake test:packaged_web_bootstrap
bundle exec rake test:tui_reactivity_perf
bundle exec rake test:setup_agents_integration
bundle exec rake test:status_read_only
bundle exec rake test:babysitter_dry_run_security_matrix
XDG_RUNTIME_DIR=/run/user/$(id -u) \
  DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus \
  bundle exec rake test:systemd_user_service
```

The systemd task derives the real home from the account database, runs the bot
and babysitter retry-owner tests, and requires every parser/dynamic assertion.
It does not create a user manager locally: `systemctl --user show-environment`
must already work. The CI job explicitly creates `XDG_RUNTIME_DIR`, enables
linger, starts `user@UID.service`, and disables test-session linger afterward.
The dynamic scenario gives UserService no injected runner, so manager queries
and actions exercise the production bounded process path and rich
`systemctl show` evidence. A temporary `systemctl` shim records argv and then
executes the real binary, allowing unchanged and busy replays to prove zero
manager mutation without replacing production behavior.
Within the declared task, a missing manager, cgroup v2, executable, or runtime
directory is a failure, not a skip.

`test:status_read_only` is a separate required Docker gate for operational
status on real Linux read-only mounts. It is excluded from the default suite
and all six coverage shards; its focused product branches remain covered by
the ordinary unit and integration suites. The gate builds the candidate from
`ruby:3.4-slim` (`test/support/status_read_only.Dockerfile`, whose build
context is filtered by the BuildKit-scoped
`test/support/status_read_only.Dockerfile.dockerignore` since the repository
has no root `.dockerignore`), runs as the state-owning uid with a read-only
container root,
and fails rather than skips when Docker, mount enforcement, or any required
scenario is unavailable. Run it locally with:

```bash
bundle exec rake test:status_read_only
```

The proof runs both `hive runtime status --json` and `hive status
--operational --json`. AE1 covers clean no-sidecar storage and AE4 covers
retained paired WAL/SHM storage, each with valid, absent, and expired cache
variants. The recorded real-mount run returned the nonempty operational task
list and successful runtime status in all six variants, including a
distinguishable scheduler observation committed exclusively in WAL. If a host
kernel cannot recover the read-only WAL index, degraded acceptance requires the
typed storage envelope's cause chain to retain SQLite's exact
`SQLITE_READONLY_RECOVERY` extended result; generic read-only and unrelated
failures fail the gate. Separate WAL-only and SHM-only fixtures returned the exact
`state_storage_read_only` guidance without creating the missing sidecar. Every
scenario proves the state bytes, inventory, modes, and ownership are unchanged.
CI retains the candidate revision, source digest, Docker/image identity, mount
proof, exit outcomes, unchanged-state result, and complete payload/stderr for
any accepted degraded outcome in
`tmp/status-read-only-evidence.json` as the
`operational-status-read-only-evidence` artifact. A paired-sidecar host that
requires WAL-index recovery may instead satisfy AE4 only through the bounded
general-action storage error with no backup advice; this is an asserted outcome,
not a skip, and does not relax AE1 or the unpaired-sidecar checks.

The required TUI reactivity gate enforces row completeness and archive-size
scaling without host-speed thresholds. A separate
`TUI reactivity absolute latency (advisory)` job opts into the absolute budgets
with `HIVE_TUI_PERF_ABSOLUTE=1`. Runner load can exceed those workstation-tuned
budgets, so the measurement step records a warning and retains failure evidence
without making the job red; the machine-independent scaling proof in the
protected `rake test (Ruby 3.4)` aggregate remains authoritative.

The packaged-web gate is commit-bound: it archives `HEAD:web` to reproduce the
release artifact. Commit relevant web changes before using that task locally;
otherwise it deliberately tests the previously committed tree.

The standalone Agent CLI Runtime component suite is part of the root `test`
dependency graph and also has an explicit task:

```bash
bundle exec rake test:agent_cli_runtime
bundle exec ruby -Itest -Ilib test/unit/agent_cli_runtime_component_test.rb
bundle exec ruby -Itest -Ilib test/unit/agent_cli_runtime_release_contract_test.rb
```

The first command runs the package's own tests. The two root files pin
Hive/package behavioral parity and the component release workflow contract.
Parity covers non-default compilation, successful local probes, custom named
capabilities, nested/missing usage variants, and observable redaction across
Claude, Codex, Pi, and Grok.

If the default task stops at `AgentCliRuntimeRuntimeTest`, treating it as an
unrelated baseline failure requires the same test, error, and stable backtrace
locus from both the untouched base and the implementation revision, plus proof
that the component is untouched and every affected focused layer is green.
Then run `bundle exec rake test:hive`: this executes the exact
`HIVE_DEFAULT_TEST_FILES` manifest without the component prerequisite. A
different signature, a red or missing direct Hive run, or a relevant component
change invalidates the exception.

### Honeycomb manifest byte contracts

`workflow_package/canonical_yaml_test.rb` covers exact structural roles plus
lexical remainders, reserved-name collisions at arbitrary extension depths,
sequence positions, non-mutation, idempotency, root-only release omission,
YAML 1.1 boolean/null keyword key quoting, binary UTF-8 legacy matching, and
uniform string-key/scalar failures. `registry_manifest_test.rb` pins exact
canonical and legacy bytes, non-ASCII UTF-8 disk/binary reads, YAML 1.1 keyword
key round-trips, both SHA-256 identities, overlap with equal unsigned
inputs, newly admitted hand-authored and mixed extension orders, shape ownership,
and the full/unsigned dump-call error conversions. YAML/encoding errors and
unrelated `ArgumentError`s keep their existing boundaries.

The four `test/fixtures/workflow_package/*honeycomb_manifest*v1.yml` files were
captured before the serializer change. They lock a real builder with non-empty
tools, prompt assets, optional-input slots and external skills, plus selected
`[slot, effort]` and historical `[effort, slot]` recommendations and unordered
extension descendants. `canonical_module_manifest_v1.yml` fences generic dump
bytes and the module release digest. Fixture bytes must not be regenerated to
accommodate serializer changes.

Publisher tests pin literal pre-change release/package digests and adopt a real
retained receipt and bundle with authored inputs still available, exercising
the rebuild comparisons. Publication-store, managed-store, gateway, client,
and submission tests retain exact fixture bytes and identities; newly submitted
hand-authored and canonical extension-order variants keep distinct identities.
The publish CLI binds its reported digests to actual package bytes. Honeycomb
lifecycle tests install both legacy fixtures, read their retained bytes through
catalog-bound task identity, and update to canonical packages. Contextual
`x-hive` rejection remains with the workflow validator after byte admission.
Run these focused suites with `bin/test`, and use `rake coverage:changed` for
exact per-file coverage of the serializer and reader, including the legacy
fallback and rejection paths.

### Bounded attempt-storage gate

`test/unit/attempts/reconciler_test.rb` contains a hard-coded 30,000-entry
permanent-proof fixture and compares it with an empty history. Both cases must
perform exactly one hot scan and zero cold opens/scans; the fixture also traps
`File.open`, `File.binread`, `Dir.glob`, `Dir.children`, and `Dir.each_child`
under proof and cold-log roots. This is a deterministic structural gate, not a
wall-clock or RSS threshold.

The focused rollover aggregate also covers forward-only migration and
checkpoint restart, finalization consumer acknowledgements, raw-log retention,
the fixed-size 30,000-log maintenance page and durable cold-sweep cursor,
cached operational status and its single human warning, request terminal replay
without rerun, task journal/projection, historical implementation identity,
and evidence-bound task closure. These regressions keep point-addressed
historical consumers working after their source attempt leaves the hot set.

## Component boundary contract

`config/component-boundaries.yml` is checked by
`test/unit/component_boundaries_test.rb`. The test validates catalog shape,
repository-local paths, unique ownership, an acyclic component graph, bounded
migration exceptions, selected source-level dependency/construction rules,
exact authorized internal-construction sites, and fresh-process loading for
every `boundary-ready` component. One staged candidate may have an empty
consumer list only when it carries exactly one bounded migration exception;
removal units accept hierarchical plan IDs such as `U1a1c`:

```bash
bundle exec ruby -Itest -Ilib test/unit/component_boundaries_test.rb
bundle exec ruby -Itest test/unit/packaging/workflow_creator_values_test.rb
bundle exec ruby -Itest test/unit/packaging/workflow_creator_text_safety_test.rb
bundle exec ruby -Itest test/unit/packaging/workflow_creator_core_test.rb
bundle exec ruby -Itest test/unit/packaging/workflow_creator_evidence_test.rb
bundle exec ruby -Itest test/unit/packaging/workflow_creator_execution_test.rb
bundle exec ruby -Itest test/unit/packaging/workflow_creator_archive_test.rb
bundle exec ruby -Itest test/unit/packaging/workflow_creator_installation_test.rb
bundle exec ruby -Itest test/unit/packaging/workflow_creator_capture_test.rb
bundle exec ruby -Itest test/unit/packaging/workflow_creator_process_supervisor_test.rb
bundle exec ruby -Itest test/unit/packaging/workflow_creator_gateway_test.rb
bundle exec ruby -Itest test/unit/packaging/live_agent_proof_test.rb
```

Ready components cannot depend on candidates. Forbidden-construction rules
also apply to guarded candidates. Components can name a bounded construction
scan surface; its Ripper fence recognizes both parenthesized and
parenthesis-free `.new` calls and permits a private collaborator only at the
catalog-authorized composition file. The helper can run a named focused
clean-load proof for a candidate such as Attempts without representing the
whole component graph as ready.

The Workflow Creator Execution row fixes the U14 inventory at exactly six
runtime sources and one downward component edge to Workflow Creator Core. Its
contract test makes execution the only constructor of Gateway and
ProcessSupervisor, ProcessSupervisor the only constructor of Capture, and
allows the private receipt publisher in execution only for the three
Vocabulary-fixed support members. It also checks that command labels are
sourced from `WorkflowCreator::Vocabulary`, that the six-source relative
require closure cannot widen to Hive runtime code, and that the readable
pairwise source budgets remain exact: archive + installation at most 410 lines,
capture + supervisor at most 495, and gateway + execution at most 615. These
are pair budgets, not per-file compression targets.

The archive, installation, capture, supervisor, and gateway files exercise
regular-only bounded archives, exact installed closures, capped redacted
streams, Linux-only process custody with caller-loss teardown, and the
sequence-bound nine-command gateway. They establish a deterministic U14
substrate only. No focused test selects a provider/model/credential, performs
an authenticated model loop, lets U14 publish the primary receipt, or upgrades
the result into a live passing claim; those remain U15 responsibilities.

The final-head regressions also cover concatenated gzip members and raw gem
tail bytes, non-adjacent file/descendant archive conflicts, 3,000-byte exact
secrets across scan slices, a continuously writable child that must still time
out and be reaped, commands after permanent gateway poison, gateway paths that
escape the candidate closure, missing outer prompt bytes, duplicate outer
launches, final installed-closure drift, and full-bundle validation before a
session can return `passed`. A missing primary can leave the fixed support
members as a safe partial publication; adding the independently authored
canonical primary and retrying converges without U14 writing that primary.

The live-agent proof suite exercises the strict U1a2 cutover: source admission
requires the exact four canonical vocabulary-named JSON files in an
owner-private directory, attestation retains those exact bytes, and verification
revalidates them after the source directory disappears. Missing, extra,
symlinked, hardlinked, non-private, oversized, noncanonical, cross-bound, or
retained-substituted members fail through the existing proof error boundary.
Semantically valid support members containing credential-shaped bytes also
fail before any proof directory is created. Release-candidate coverage proves
the managed-Web archive executes the exported candidate helper even when it
differs from the checkout-loaded implementation.
The protected live workflow is not yet wired through U14 by authenticated U15
orchestration, so provider-backed Workflow Creator proof remains unavailable;
this focused suite is deterministic custody/semantic proof, not a live pass.

Workflow Creator Values keeps its clean-load and dependency proof outside the
generic component loader. The Values suite directly runs its leaf under
`ruby --disable-gems -I<repository-root>`, verifies JSON remains unloaded and
that capture performs no `File`, `Dir`, or `Process` calls, and uses a
leaf-local `Ripper.lex` token check that catches bare and qualified `require`
and `require_relative` identifiers without treating comments or strings as
code. It also covers exact core type admission, recursive ownership/freezing,
canonical bytes, hostile dispatch, post-load core replacement, copy/Marshal
denial, and declared resource ceilings. The expensive 20,000-case IEEE-754
and randomized canonicalization campaign is opt-in: run
`bundle exec rake test:hostile` (or set `HIVE_HOSTILE_TESTS=1` for the focused
Values file). Normal `rake test` and coverage still run the deterministic
Values and TextSafety contract tests, but skip those two property methods so
the merge gate does not pay the hostile-campaign runtime.

The TextSafety suite passes positive public inputs only through
`Values.capture(...).value`. It covers UTF-8 byte truncation, safe-relative-path
matrices, bounded unique exact-secret scanning, fixed pattern ordering,
overlapping redaction ranges, complete and truncated private-key envelopes,
fixed failures, private captured handles, both load orders, and post-load core
replacement. The Values suite's honest Ripper counter includes methods and
proc/lambda callables and proves the exact individual and composed
line/callable/decision caps; the R43 RuboCop overlay checks every method in both
production files. These tests do not assert generic require-path
canonicalization or origin authentication.

The helper uses Ruby syntax rather than comments or string examples for literal
`require`, `require_relative`, and `Constant.new` checks. It remains an
architecture guard, not a security sandbox; see [[component-boundaries]] for
the enforced contract and its limits.

### Patrol focused verification

Patrol verification now covers the native direct path only:

```bash
bundle exec ruby -Itest test/unit/daemon/patrol_scheduler_test.rb
bundle exec ruby -Itest test/unit/daemon/refactor_patrol_scheduler_test.rb
bundle exec ruby -Itest test/unit/patrol_fix/admission_store_test.rb
bundle exec ruby -Itest test/integration/migrate_patrol_findings_script_test.rb
bundle exec ruby -Itest test/unit/github_publication_test.rb
bundle exec ruby -Itest test/unit/component_boundaries_test.rb
```

These tests pin direct scheduler reservation, native StateStore/JobStore
authority, direct admission, one-time local import, consolidated PR
publication, and the absence of the retired Patrol migration component. There
is no installed-module qualification smoke or cutover report.

## Coverage

```bash
bundle exec rake coverage
```

The coverage task uses Ruby's stdlib `Coverage` API. It starts line and branch coverage in the parent test process and prepends `RUBYOPT=-Itest -rhive_coverage_boot` so Ruby subprocess tests dump their own result files under a per-run `coverage/.resultset/<run-id>/` directory. The final merged report is written to `coverage/coverage.json` and prints the lowest-covered source files plus uncovered line numbers.

Tests that assert a subprocess leaves the repository unchanged must clear
`HIVE_COVERAGE`, `HIVE_COVERAGE_ROOT`, `HIVE_COVERAGE_RUN_ID`, and `RUBYOPT`
for that child. Otherwise the coverage bootstrap itself writes an ignored
resultset file inside the checkout and creates a false repository-mutation
failure even when the exercised command is read-only.

Hosted CI separates collection from enforcement. Six `coverage:collect`
matrix legs run a complete, disjoint partition of the default test-file set and
upload their raw process results plus a `hive-coverage-shard.v1` manifest.
Each manifest binds the artifact to the checked-out revision, workflow run,
Ruby version, shard index/count, exact test-file partition, and complete list
of process-result files. Shard zero also runs the Agent CLI Runtime
component suite and loads every source file, which preserves unloaded-file
detection without repeating that fixed catalog cost in every collector. The
partition uses the same runtime partitioner as the local parallel runner.
The checked-in timing table is a reviewed snapshot of nightly three-seed means;
`script/flake_sweep_report.rb` emits replacement `shard-timings.json` artifacts.
Refresh the table deliberately and revalidate all six partitions; required CI
never downloads a moving timing table. Nightly checkout fetches full history and
tags because historical-baseline tests need both. The downstream `coverage:report`
job retains each artifact in its own `coverage-shard-N` directory, rejects
missing, duplicate, foreign, empty, corrupt, or unlisted inputs, merges only
the manifest-listed results, and applies the same exact 100% gate. The
per-artifact directories are required because independent runners can emit
identical PID/object-ID result basenames. Collector uploads use overwrite
semantics so a failed-job rerun replaces the earlier immutable artifact for
that shard. A collector never lowers
the threshold or publishes a partial report as passing; collection mode only
defers percentage enforcement to the downstream merge.

Catalog-load failures are persisted as `.error.json` markers in collection
mode so they survive the collector/aggregate process boundary. Every collector
must select at least one test file and produce at least one process result.
The named coverage aggregate runs under `always()` and first rejects any
failed, skipped, or cancelled collector before downloading artifacts; the
outer protected `rake test (Ruby 3.4)` aggregate remains the final fail-closed
branch-protection contract.

`bundle exec rake coverage` remains the exhaustive single-process local
coverage-report path, not an after-every-commit agent loop. Hosted CI uses the
equivalent split `coverage:collect` / `coverage:report` path. Both instrument
the default suite; four outer-proof files and the large babysitter
command-classification matrix run in their dedicated CI jobs instead. Coverage
fails when an executable source file
was never loaded, when a subprocess result file cannot be read, or when line
coverage drops below the default 100% threshold.
At a 100% minimum, the gate compares the exact covered and executable line
counts; the displayed two-decimal percentage is informational and cannot hide
one uncovered line that rounds to `100.00%`. Set `HIVE_COVERAGE_MIN_LINE` to a
different numeric percentage only when intentionally loosening or tightening
that gate; lower configured thresholds retain percentage comparison semantics.
Visual-artifact and Screenote code paths are part of that 100% gate, including
error/default branches such as invalid Screenote JSON, default Net::HTTP
transport, manifest upload exceptions, missing media directories, screenote
config type errors, and dry-run digest completion failures.

Runtime contention coverage includes the default monotonic clock and sleep
callbacks, wrapped SQLite busy errors during receipt pruning, and preservation
of unrelated connection errors after disconnect. These paths belong to the
default unit suite because the real-lock integration proof runs outside the
coverage shards.

Coverage-included tests that only need a generic stdout/stderr subprocess should avoid `RbConfig.ruby` children unless they are explicitly testing Ruby coverage propagation. Those nested Ruby processes inherit the coverage `RUBYOPT`, which can make startup latency part of otherwise unrelated timeout assertions; use a tiny executable fixture script for generic capture/timeout seams.

Hosted coverage collectors load sources lazily through their assigned tests.
Forked custody children inherit the parent process coverage catalog, so a full
collector preload makes even sparse `exit!` flushes expensive enough to lose
subprocess results under six-runner contention. The downstream aggregate still
enumerates every `lib/` source, treats absent entries as unloaded, and enforces
the same exact line threshold; lazy collection does not weaken the final gate.

`HiveTestCoverage.dump_process_result!` reads `Coverage.result(stop: false,
clear: false)`. The keyword arguments are load-bearing: `Coverage.result`
ends measurement by default, and the pre-`exit!` sparse flush can run in a
process that keeps executing tests afterwards (a fork parent, or a stubbed
`exit!` that never reaches `Kernel#exit!`). Stopping there dropped every line
that process ran later, and the "coverage measurement is not enabled" rescue
swallowed the final dump — so a shard reported green while thousands of lines
silently went uncovered, with the deficit migrating between shards whenever
the partition reshuffled. Keeping results cumulative lets each process's last
dump overwrite its own pid-keyed file as a superset.

The same measurement-loss class has a second entry point: `configure!`
repoints `@root`, `@lib_dir`, and `@resultset_dir` on the module singleton,
so a test that points them at a `Dir.mktmpdir` and never restores them sends
the shard's own `at_exit` dump into a scratch directory nobody collects. The
shard still exits zero, and the merged gate falls thousands of lines short
in whichever shard owns the leaking test file. Tests that need a temporary
coverage root go through `HiveCoverageConfigSandbox` (`test/support/
coverage_config_sandbox.rb`), which snapshots and restores every state ivar;
`with_coverage_config` wraps one assertion, `configure_coverage_root!` /
`restore_coverage_config!` wrap a whole class via setup/teardown. A lint test
in `test/unit/coverage_test.rb` fails any `_test.rb` that calls `configure!`
without a restore path, because the failure mode is silent.

In CI (`CI=true`), tests that exercise backgrounding commands must force a foreground path (for example `foreground: true`) or stub daemonization. Otherwise the test process can daemonize before Minitest `after_run` writes `coverage/coverage.json`, leaving the parent coverage task with a missing report while child output keeps streaming. Bundler evaluates the gemspec before coverage starts, so the bootstrap reloads the preloaded `lib/hive/version.rb`, `lib/hive/errors.rb`, and `lib/hive.rb` files in dependency order. Reloaded code must therefore be idempotent; for example, self-derived enum constants must exclude `:ALL` to stay reload-safe.

`Rakefile`:
```ruby
HIVE_CI_GATE_TESTS = {
  "test:packaged_web_bootstrap" => "test/integration/web_packaged_bootstrap_test.rb",
  "test:tui_reactivity_perf" => "test/integration/tui_reactivity_perf_test.rb",
  "test:setup_agents_integration" => "test/integration/setup_agents_test.rb",
  "test:status_read_only" => "test/integration/status_read_only_test.rb",
  "test:babysitter_dry_run_security_matrix" =>
    "test/unit/babysitter/dry_run_security_matrix_test.rb"
}.freeze
HIVE_CI_GATE_TEST_OPTIONS = {
  "test:babysitter_dry_run_security_matrix" =>
    "--include=test_stubs_skip_unknown_and_mutating_commands_but_allow_read_only_commands"
}.freeze
HIVE_DEFAULT_TEST_FILES = FileList[
  "test/{unit,integration,babysitter}/**/*_test.rb"
].exclude(*HIVE_CI_GATE_TESTS.values).to_a.freeze

Rake::TestTask.new do |t|
  t.libs << "test"
  t.libs << "lib"
  t.test_files = HIVE_DEFAULT_TEST_FILES
  t.warning = false
end
task default: :test
```

## Test helpers (`test/test_helper.rb`)

- Normal test processes replace `HOME` with a disposable
  `hive-test-user*/home` directory before loading Hive, then remove it after
  the suite. They delete inherited Hive, XDG, Claude/Codex/Pi/Grok, GitHub, and
  Git global-path overrides instead of pinning them to fixed paths. Production
  defaults therefore keep following `HOME` when an individual test swaps it,
  while Git's standard global files remain under that test's disposable home.
  `GIT_CONFIG_GLOBAL` is removed rather than replaced because the babysitter
  correctly rejects that caller-controlled execution channel. This keeps
  subprocesses hermetic even when the caller is a daemon
  exporting real user paths: tests cannot recreate legacy attempt roots,
  rewrite managed agent skills, consume real GitHub configuration, or change
  credential helpers, hooks, and signing settings. The authenticated
  `rake smoke` task explicitly opts out because it exists to exercise real
  operator logins; direct smoke-file runs must set
  `HIVE_TEST_ALLOW_REAL_USER_ENV=1` deliberately. The escape hatch fails
  closed unless every requested test file is under `test/smoke/`; valid smoke
  processes retain the operator `HOME` only for authenticated agent state and
  receive a disposable `HIVE_HOME` plus disposable XDG data/bin roots. Any
  inherited `HIVE_PREFIX` is removed, so both Hive runtime paths and the shell
  installer's managed QMD tree/user-bin links remain isolated. `bin/test`
  passes its consumed leading file list to this guard before loading tests, so
  focused smoke invocations use the same boundary as the Rake smoke task. A
  zero-provider smoke case exercises that path and its normal cleanup hooks.
  The Rake task injects the opt-in only into its test child, so later tasks in
  the same Rake process cannot inherit real-user access. Its regression probe
  explicitly selects the provider-free smoke file despite an inherited `TEST`
  selector and checks the Rake parent's environment after the child exits.
  PATH-based diagnostics
  may still execute operator tools such as QMD by design; their Hive installer
  write targets remain redirected.
- `with_tmp_dir` — creates a `hive-test*` directory and removes it through
  `HiveTestTmpCleanup` in `ensure`. The cleanup is restricted to direct
  children with test-shaped names owned by the current uid, handles read-only
  managed-package trees, removes the exact root's known `-worktrees`,
  `.worktrees`, managed-worktree, strict/agent origin-repository, and
  Patrol-lock siblings, and verifies that every path is actually gone.
- `tracked_tmp_dir(prefix)` — registers a statement-spanning fixture for the
  current test's teardown hook. Use this instead of assigning `Dir.mktmpdir`
  directly when a helper must return the path.
- `with_tmp_git_repo` — `git init -b master`, configures user/email and disables GPG signing, makes one initial commit, yields the path.
- `with_tmp_global_config(home: nil)` — overrides `ENV["HIVE_HOME"]` to a tmp dir, writes an empty `registered_projects: []` YAML, and defaults `HOME` to the same tmp dir so subprocesses and service-installer tests do not touch the operator's real home. Pass `home:` when a test intentionally installs fake user-level skills or plugins under a separate fake HOME.
- `run!(*cmd)` — shells out and raises on non-zero exit (used in setup helpers; not for testing the CLI itself).

`rake test:clean_tmp` is the crash-recovery broom, not a generic `/tmp`
cleaner. It recognizes only the test-helper families plus the historically
leaked `~/Dev/hive-test*.worktrees` shape and known test-root sibling shapes.
By default it removes entries older than 24 hours whose encoded creator PID is
no longer alive; recent, live, and other-uid entries are reported and left
alone. Set
`HIVE_TEST_TMP_MIN_AGE_SECONDS=0` for an immediate inactive-only sweep. A
removal counts only after the path is absent, and any retained candidate makes
the task fail instead of printing a false success. Production `hive-*` temp
families remain the responsibility of their owning lifecycle and the system
tmp reaper.

Suite-level fake-HOME and generated worktree-base cleanup uses one aggregate
shutdown hook. It attempts every registered root before reporting cleanup
failures. Block helpers also preserve an active assertion or test exception if
cleanup fails, while a cleanup failure still fails an otherwise-green test.

## Fixtures

| Path | Purpose |
|------|---------|
| `test/fixtures/fake-claude` | Shell fixture for built-in provider headless argv. It can log/output/write, make one commit, or create a deterministic multi-commit sequence with progress/release sentinels for durable caller-loss scenarios. E2E points `HIVE_CLAUDE_BIN`, `HIVE_CODEX_BIN`, `HIVE_PI_BIN`, and `HIVE_GROK_BIN` at it. |
| `test/fixtures/plan_review/terminal_outcomes.json` | Deterministic proof snapshot for `skipped`, `cleared`, standard `degraded_cleared`, and mandatory `blocked`, including identities, attempt/coverage/finding counts, route receipts, cross-surface blocker parity, and transition results. |
| `test/fixtures/clean_exit/no_staged_residue_marker.json` | Deterministic `Hive::Stages::CleanExit.failure_marker_attrs` snapshot for representable post-staging residue with no staged paths (`vendor/sub`), pinning `reason`, `failure_kind`, bounded terminal-safe `detail`, display `residue_paths`, count, SHA-256 digest, and inline `residue_paths_b64` identity. |
| `test/fixtures/fake-gh` | Shell script that handles `gh pr create` / `gh auth status` / `gh pr list`, returns a dummy URL. |
| `test/fixtures/brainstorm_skill/` | Deterministic partial/multi-round brainstorm documents, missing-answer headers, renumbered and duplicate-fingerprint questions, original/reordered/degraded status snapshots, and sanitized S01–S12 transcript expectations. The fixtures contain no transport-private chat metadata. |
| `test/fixtures/voice/voice-idea.oga` | Checked-in Ogg/Opus speech sample saying "voice idea" for the Telegram voice-note E2E path. `run_idea_e2e.sh` uses it by default when `TG_IDEA_MODE=voice`; explicit voice mode hard-fails when `HIVE_WHISPER_API_KEY` is unset. Voice mode uses the same fixture for both new audio idea capture and audio brainstorm answers. |

## Unit suite (`test/unit/`)

| File | Covers |
|------|--------|
| `config_test.rb` | `Hive::Config` — defaults, `default_workflow`, deep-merge, register/find, observation-only legacy-registry reads without moving it into XDG storage, malformed YAML rejection, normal and patrol reviewer validation, Screenote base URL validation, and the migration error for obsolete `screenote.api_token`. |
| `workflow_test.rb`, `stage_label_test.rb`, `bot/title_formatter_test.rb`, `workflow_selection_test.rb`, `content_workflow_fixture_test.rb`, `workflows/{coding,content,bench,descriptor_parser,loader,project}_test.rb`, `commands/workflow_new_test.rb` | Shared acronym-aware stage labels, workflow selection, descriptor parsing/loading, project overlay registration including resolved-config reuse, blank/research scaffold authoring, retired Architecture/Writing guidance to Honeycomb, built-in descriptor shape, and test-only fixture support — CLI selector validation, runtime discovery, cache invalidation, deterministic content-agent artifacts, registry leak guards, agent/model/effort and council validation, active terminal stages, archive-retention omission defaults, exact positive-integer/`never` validation, explicit built-in/scaffold `3`, lazy malformed-descriptor isolation, and content-signature reloads without a last-good policy fallback. |
| `task_test.rb` | `Hive::Task` — path regex, descriptor-driven stage/index validation, explicit workflow pin/project default/`coding` fallback, derived paths, metadata completion-clock access, and slug edge cases. |
| `markers_test.rb` | `Hive::Markers` — set/get round-trip, attribute quoting, last-marker semantics, generated recovery identities, and compare-and-swap migration that cannot overwrite a newer marker generation. |
| `atomic_file_test.rb` | `Hive::AtomicFile` — atomic file replacement plus the shared directory-fsync helper's real flush and unsupported-platform (`NotImplementedError` / `EINVAL` / `ENOTSUP` / `EBADF`) behavior. |
| `attempts/*_test.rb`, `daemon/attempt_loss_healer_test.rb` | Durable task attempts — record/schema/CAS edges, competing claim/expiry, artifact-plus-dependency-verdict generation duplicates/successors, inherited-output fallback, authenticated launching handoff acceptance, capacity, detached session lifecycle, final terminal/lost frame drain, PID-reuse-safe adoption and orphan cleanup, marker/git evidence precedence, legacy backfill, mutation-free dirty capture, and restart-persistent unbounded loss healing paced by the shared cooldown. |
| `attempts/context_test.rb`, `commands/{run,stage_action}_test.rb`, `integration/{run_error_envelope,run_stage_action}_test.rb` | Durable command-result interpretation — authenticated task/stage binding for generic `run`/`approve` and stage-specific admitted argv, plus the shared `CommandDispatch` policy for success receipts, lost attempts, non-zero receipts with or without worker JSON, exact exit propagation, and one command-shaped error document when a failed worker emitted none. |
| `work_ledger_test.rb`, `task_journal_test.rb`, `conditions/*_test.rb`, `task_projection*_test.rb`, `task_action_conditions_test.rb` | Policy-light WorkLedger plus Hive-owned generation conditions — clean loading without workflow/condition/attempt policy; structural descriptor topology; exact cursor/hash receipts; locked, fsynced, idempotent complete JSONL append with short-write completion and partial-append rollback; generic replay duplicate/malformed refusal; strict Hive journal durability/attempt integrity; task/workflow stream and stable attempt binding; first-append reader/writer locking; complete routine folds with bounded workspace detail; registry/evidence lifecycle; generation/HEAD reconciliation; deterministic supersession; terminal-publication fencing; gate/migration/shadow modes; execute boundary ordering; canonical TaskAction/status consumption; and sanitized task-1849 replay with durable-attempt metadata and live-observation sentinels. |
| `lock_test.rb`, `runtime_control_plane/process_guard_test.rb`, `task_counter_test.rb`, `patrol/launch_budget_test.rb` | SQLite coordination — stable task identity, CAS/fenced lease acquire/update/release, project-commit custody around observed lease claims, dead/PID-reuse reclaim, move/recreated/custom-root refusal, same-thread reentrancy, commit-lock process contention, atomic multiprocess task ids and Patrol allowance, bounded legacy seed/reservation state, process-wide checkout/fork barrier, all-wrapper disconnect, diagnostics race, and real fork/spawn/self-exec/daemon descriptor proof. |
| `bot/{brainstorm_parser,brainstorm_answer_writer}_test.rb`, `commands/answer_test.rb` | Literal brainstorm answer boundary — physical slot order across rounds, marker-free question fingerprints, normalized fingerprints, missing-header repair, exact ordinal writes when source numbers repeat, unique-unanswered relocation despite answered duplicates, duplicate/missing match refusal, stable generation and corrupt-journal/input-epoch handling, moved-stage/folder refusal without source recreation, identical retry idempotency, different-answer conflict, creation-disabled task locking plus marker-sidecar serialization, invalid-UTF-8 and CRLF writes, reversible structural-line/marker neutralization, 64 KiB UTF-8 stdin and shell-metacharacter literalness, public binding validation, schema-valid closed outcomes/errors, and final-slot completion without direct dispatch. |
| `worktree_test.rb` | `Hive::Worktree` — create attach-vs-new, dependency override stacking (incl. narrow-refspec and origin-ahead-of-local **and** local-ahead-of-origin placeholders), explicit remote-head selection over a same-named tag, stalled-transport deadline/process-group cleanup, empty placeholder re-pointing, fail-closed preservation when the emptiness check errors, local-only prerequisite fallback, real-commit preservation, detached exact analysis materialization plus orphan-registration self-healing, quarantine-and-reattach recovery for a registered exact worktree whose `.git` pointer disappeared, PR-head materialization/retry/failure handling, delete-failure errors, `local_branch_ref_exists?` blank-name guard, remove, exists?, pointer round-trip, prefix validation. |
| `stages/clean_exit_test.rb`, `stages/clean_exit_coverage_gaps_test.rb`, `stages/base_clean_exit_hook_test.rb`, `stages/review/pre_fix_clean_exit_test.rb`, `commands/{run,worktree}_test.rb`, `integration/{run_finalize,run_review}_test.rb` | Authoritative `Hive::Stages::CleanExit` post-staging contract and deterministic marker fixture `test/fixtures/clean_exit/no_staged_residue_marker.json` — stat-cache-preserving clean fast path, stale-index `MM` normalization without an empty commit, ordinary in-scope auto-commit with final strict status check, tracked and untracked-only dirty submodules (with and without `.gitmodules` ignore config), idempotent retry and manual cleanup recovery, mixed residue recording only blocking paths, staged in-scope gitlink mode-160000 rejection under `submodule.<name>.ignore=all`, real conflicted merges plus all seven unmerged codes and five worktree-aware operation sentinels across all caller reasons, porcelain v1 decision table and framing/encoding rejections across all three path reads, real non-UTF-8 filenames in both `Base.with_stage_events` and `hive worktree status --json`, terminal-safe redacted bounded diagnostics including failed-reset stderr, pre-mutation porcelain v2 gitlink discard refusal across both discard entry points and both `submodule.recurse` settings with `--no-recurse-submodules` on tracked restores, finalize-entry and review pre-fix delegation with read-only strict pre-fix follow-up, and preserved default Git visibility on Review's post-fix, approval, and granted-fix evidence gates. |
| `dependencies_test.rb`, `task_meta_test.rb`, `plan_frontmatter_test.rb`, `repository_identity_test.rb`, `dependency_admission_test.rb`, `dependency_snapshot_test.rb` | Fail-closed dependency admission and preserving task metadata — exhaustive scalar/list grammar, singleton-array shape, and duplicate-key rejection; schema-safe tolerant metadata versus shape-preserving strict evidence; corrupt-mutation refusal; immutable UTC `completed_at` first-write behavior and preservation across rewrites; bounded optional exact plan assertion including scalar/list mismatches; indexed same/cross-project and archived-fallback resolution; scalar configured gates versus fixed list `9-done`; complete ordered blockers; declaration/gate/base-mode fingerprint freshness; root-order-independent cycle recomputation with bounded fan-in; workflow/action-aware completed dependency snapshots; full cycle paths; and unexpected-error backstop. |
| `completion_time_test.rb`, `commands/{approve,run}_test.rb`, `integration/migrate_test.rb` | Completion-clock durability — inert versus active terminal stamping, first-completion immutability, metadata/move/index/runner-failure/interrupt rollback, earliest credible membership-workflow Git event before state-file/folder mtime fallbacks, and explicit idempotent migration of archived legacy clocks without runtime discovery. |
| `integration/dependency_admission_test.rb`, `run_approve_test.rb`, `run_stage_action_test.rb`, `new_test.rb` | Supported-boundary coverage — anonymized plan-only ordering and repository-mismatch fixtures, nine-way fan-in with exact remaining blockers, scalar configured gate versus list `9-done`, fresh validation before run/rebase/runner or forward approve mutation, retryable waits, non-retryable admission errors, `--force` refusal, backward recovery, composed JSON propagation, repeated flags, and programmatic singleton-array creation. |
| `dependencies_test.rb`, `task_meta_test.rb`, `plan_frontmatter_test.rb`, `repository_identity_test.rb`, `dependency_admission_test.rb`, `dependency_snapshot_test.rb` | Fail-closed dependency admission and preserving task metadata — exhaustive scalar grammar and duplicate-key rejection; tolerant-vs-strict metadata reads and corrupt-mutation refusal; immutable UTC `completed_at` first-write behavior and preservation across rewrites; bounded optional exact plan assertion; indexed same/cross-project and archived-fallback resolution; workflow/action-aware completed dependency snapshots; full cycle paths; and unexpected-error backstop. |
| `completion_time_test.rb`, `commands/{approve,run}_test.rb`, `integration/{decide,migrate}_test.rb` | Completion-clock durability — inert versus active terminal stamping, first-completion immutability, stale approve/decide completion refusal before success commits or decision records, metadata/move/index/runner-failure/interrupt rollback, earliest credible membership-workflow Git event before state-file/folder mtime fallbacks, and explicit idempotent migration of archived legacy clocks without runtime discovery. |
| `integration/dependency_admission_test.rb`, `run_approve_test.rb`, `run_stage_action_test.rb`, `new_test.rb` | Supported-boundary coverage — anonymized plan-only ordering and repository-mismatch fixtures, fresh validation before run/rebase/runner or forward approve mutation, retryable waits, non-retryable admission errors, `--force` refusal, backward recovery, composed JSON propagation, and all three creation forms. |
| `git_ops_test.rb` | `Hive::GitOps` — default-branch detection, orphan worktree bootstrap, idempotent gitignore, empty-diff commit skip, central hive-state commit locking, and concurrent direct commits against one shared index. |
| `rebase_test.rb` | `Hive::Rebase` — skip/fail-soft guards, conflict handling, exact-OID leased publication after successful history rewrites, real bare-remote proof that later commits remain fast-forward pushable, pre-PR branches staying absent from the remote, concurrent remote movement rejecting the stale lease without overwrite, and no publication after failed preflight, divergence, or rebase. |
| `agent_git_gate_test.rb`, `managed_git_test.rb` | `Hive::AgentGitGate` — clean-loadable immutable read/observation/materialization/publication values; closed operations including strict submodule-aware status and raw changed-path metadata; unknown-argument refusal; hook/fsmonitor/diff/filter/config/environment helper suppression; absolute credential-helper selection; repository-local executable-config refusal; forbidden transports; real bare-remote expected-absence and expected-OID leases; independently observed before/after receipts without target leakage; ref-movement refusal; bounded reads and remote-call deadlines with process-group cleanup; root-confined detached exact materialization/reuse; and ownership-checked force-discard of dirty disposable materializations. |
| `gh_test.rb`, `gh_digest_test.rb` | `Hive::Gh` — PR frontmatter parsing, secret-scan fetch-failure semantics, open/merged PR lookup, `pr_state` success/error parsing, `pr_metadata` parsing/error handling/project `chdir:` scoping, `PushResult`, managed Agent Git Gate observation/publication delegation, owner-private draft body tempfiles, process-group timeout/termination including a TERM-resistant stdout-inheriting helper, shared strict GitHub host/repository validation across normal and architecture-patrol transports, exact created-PR head/base OID identity checks, `mergeStateStatus` request shape for open PR listing, merged-PR digest repo discovery/listing helpers, failing-job log clipping with bounded check-annotation fallback when a job never started, and digest-specific explicit-host REST pagination/detail/raw-diff/file evidence with malformed/cap failure coverage. |
| `draft_pr_receipt_test.rb`, `stages/draft_pr_handoff_test.rb` | Managed draft-PR controller — strict atomic phases and receipt evidence; exact absence-leased publication and one-attempt ambiguous push/create recovery; byte-exact UTF-8 report resume and reparsing; retried root-confined no-fix cleanup and quarantine redaction; PAT/history/binary/oversize quarantine through closed hardened reads; PII-safe projection; remote identity blocks; terminal artifact repair; and no corrective/ready/merge/close/edit/release/publish/deploy operations. |
| `pr_test.rb` | `Hive::Pr` — pull-request-number extraction from `/pull/<number>` URLs, including query/fragment/trailing-slash tolerance, nil for issue/non-number/subpage URLs, `identifier_to_number` acceptance/rejection for `hive review --pr`, and http(s) URL validation including invalid-URI rejection. |
| `agent_limit_test.rb` | `Hive::AgentLimit` — provider-limit classifier for Claude usage-credit menus and common quota/rate-limit API errors; provider reset-estimate parsing for display; marker-age-only periodic retry eligibility; and the shared quota-held display/JSON helpers (`held?`, provider extraction, UTC reset display, label text, and `held` field shape), with runnable false-positive guards for source line numbers and ordinary "missing rate limit" findings. |
| `agent_runtime_test.rb`, `agent_test.rb`, `agent_profile_test.rb`, `agent_profile_modes_test.rb`, `invocation_process_custody_test.rb`, `opencode_agent_lifecycle_test.rb` | `Hive::AgentRuntime` / `Hive::Agent` / `AgentProfile` — immutable provider-neutral request/invocation/evidence/result contracts; exact positional, stdin, and flag-value transport for Claude/Codex/Pi/Grok; fail-closed headless, sandbox, required-directory, model/effort, raw-argument, and named-capability requests; bounded redacted diagnostics; spawn/wait/timeout/SIGINT forwarding; version/capability process-group cleanup; completed-child lock cleanup for headless and native OpenCode runs; OpenCode invocation-token cleanup of a reparented `setsid` descendant without touching another run; bounded procfs and `ps xeww` inventory failure modes (survived TERM/KILL, vanished, oversized environments, unavailable procfs roots, missing PID start identity, unavailable inventory, exited versus unsignalable targets); cleanup-failure precedence over a successful transcript, including the warned reap failure on the unwind path; observable status/usage normalization; safe-mode non-leakage; and provider-limit classification before generic exit-code / expected-output failures. |
| `artifact_firewall_test.rb`, `protected_files_test.rb`, `secret_patterns_test.rb`, `agent_profile_modes_test.rb`, and affected `stages/*` tests | `Hive::ArtifactFirewall` — immutable manifest/snapshot/report contracts; bounded and duplicate-free manifest inputs; no-follow add/change/delete/symlink/directory/mode/parent/unreadable classification; descriptor-bound captured bytes and baseline identity, including open-time type changes and legacy capture verification; non-empty regular required outputs inside realpath-checked writable roots; immutable in-memory captures; bounded injectable redaction and fail-closed internal-error translation; snapshot/report binding; atomic verified restoration with parent-substitution refusal, including exceptional spawn exits; non-recursive and unreconstructable failure; exact execute/open-PR/finalize/review/managed-worktree marker and result adapters, including aliased Git config environment paths; clean loading; and the production `ProtectedFiles` bypass guard. |
| `skill_check_test.rb` | `Hive::SkillCheck` — exact Claude `/hive`, Codex `$hive`, Pi `/skill:hive`, and Grok top-level invocation parsing/discovery; Claude/Codex plugin fallback paths; enabled Grok installed-plugin registry/config resolution; Pi package/settings/git discovery; malformed invocation hints; and deterministic `npm root -g` success/timeout coverage. |
| `agent_skills/{facade,canonical_skill,directory_publisher,inspector,openclaw}_test.rb`, `commands/{doctor,doctor_managed_skills}_test.rb`, `openclaw_skills_test.rb` | Canonical Hive operating skill and diagnosis — clean-loading `Hive::AgentSkills` render/inspect/plan/apply contracts; exact local skill version `0.1.5` and 18-reference inventory; deterministic OpenClaw/Claude/Codex/Pi projections and invocations; durable daily-activity routing through pure `hive digest --json` reads; dogfood active-install/runtime-reporting policy; OpenCode's exact package-bound configured-plugin identity without a persistent install root; Guided-default/explicit-YOLO answer policy and scenario projection; canonical/file digests; Codex interface metadata; generated OpenClaw byte correspondence; non-mutating previews; stale-plan and foreign-content refusal; safe whole-directory atomic publication; ownership/mode/symlink refusal; rollback boundaries; orphan detection; filesystem-only native/ClawHub evidence; zero agent-runner calls; production internal-require guards; and byte-identical disposable homes under Doctor. |
| `operational_status_test.rb`, `operational_action_test.rb`, `commands/{status,act,watch}_test.rb` | Agent operations — seven closed task states including dependency-blocked precedence, partial/unknown completeness, policy-complete scheduler joins/freshness, id-less migration blockers, canonical-request-only queued recovery, max-pass review intervention, candidate-filtered lean recovery projection, compact human bands/overflow, workflow-retention-filtered ordinary sets and aggregate hidden counts, command-free tokenized actions with lock-time freshness checks and real stage/run/approve command paths, bounded semantic JSONL observation, target resolution, source/disappearance budgets, signals, EPIPE, and read-only behavior. |
| `daemon/{operational_snapshot,status_consumer,concurrency_controller,dispatcher,recovery_coordinator,dispatch_request_queue}_test.rb` | Coherent scheduler observation — direct in-process full and bounded task-graph production without a CLI/JSON round trip, exact-task validation, nested projection-warning capture plus warning-before-failure retention, ordinary visible-row consumption and hidden-count aggregation, controller folder/payload mtime identity kept separate from precise manifest/state-file recovery time, same-tick legacy Patrol cutover with fresh-scan and current-payload mismatch guards, owner-private atomic storage, generation-bound runtime-readiness and shutdown acknowledgement, live daemon generation/expiry/phase validation, duplicate project/slug frame rejection naming every stage folder, logged `operational_snapshot_incomplete` events and `last_failure` annotation of the retained record surfaced through expiry, identity/generation/marker/action/dependency/admission revalidation across the tick source window, task-only capacity that excludes patrol/digest workers, stage-plus-age arbitration, FIFO priority inheritance, and shared capacity fences across requests and unrelated direct rows, queue/provider/recovery evidence, one-slot background Patrol discovery that cannot delay repeated authoritative publication carrying a fresh task source, main-thread candidate harvest/dispatch, once-only stall telemetry, truthful non-drained shutdown, synchronous legacy fallback, worker error recovery, runtime-source-scoped recovery backoff and deterministic parks with one-time legacy/new-build rearming, durable terminal-attempt mtime refresh before finalization without swallowing post-terminal edits, attempt-bound terminal recovery overlay, and advisory publication failures that cannot stop dispatch. |
| `wiki_log_test.rb` | `Hive::WikiLog` — fragment sorting, generated-block idempotency, stale detection for compiled `wiki/log.md`, and dropping template prose that is not a real legacy `##` entry. |
| `schema_files_test.rb` | Published JSON schema contracts — current-version schema files exist for every `Hive::Schemas::SCHEMA_VERSIONS` entry, back-compat schema files remain for pinned consumers, producer required-key drift is pinned, `hive-status` task properties stay aligned with `Snapshot::Row` including the optional quota `held` object, `hive-dispatch-request` claimed files remain schema-valid, and every schema filename/version matches its `$id` basename or URN suffix plus `title` version text. |
| `commands/{approve,finding_toggle,run,stage_action,status}_test.rb`, `integration/{run_error_envelope,status_error_envelope,run_findings,markers_command}_test.rb` | Shared runtime error-envelope production — command-specific schemas, closed error-kind mappings, condition-gate recovery fields, approve final-stage extras, findings operations, status/diagnose schema selection, single-document stdout guards, internal-error wrapping, and emit-time JSON failures after the producers converge on `Hive::Schemas::EnvelopeEmitter`. |
| `cli_test.rb` | `Hive::CLI` — command delegation and option threading for the Thor surface, including `hive workflow new`, `hive generate-name` lookup scoping, and internal archive recovery flags. |
| `commands/bench_submit_test.rb` | `Hive::Commands::BenchSubmit` — resolves completed `9-done` tasks from registered projects, derives the source repo from GitHub `origin`, requires `worktree.yml` + `pr.md`, aborts before PR creation on local secret findings, and surfaces missing slugs/checkouts as usage errors. Coverage now includes the default local secret scanner, JSON/text reporting, `run_git`, extractor invocation against a stub `harness/extract.rb`, and submission branch creation with a real local Git push to a bare fixture while `gh` and external GitHub interactions remain stubbed; no real hive-bench validator or GitHub PR is exercised. |
| `workflow_package/*_test.rb`, `commands/workflow_{install,list,remove,update,publish}_test.rb`, `integration/{honeycomb_workflow_lifecycle,workflow_publish_cli,workflow_publish_submission}_test.rb`, `web/workflow_lifecycle_test.rb`, `workflow_lifecycle_schema_test.rb` | Legacy Honeycomb author-package canonicalization/security plus current v2 authoring, publication, and install lifecycle — metadata/README/no-follow component snapshots, canonical immutable v1 package bytes, canonical YAML and release/package fingerprints, checksum-bound pinned lint rules/fixtures/expectations with redacted findings, exact actor permission projection and optional-input redaction, exact/wildcard domain and shell/path-hook enforcement, Codex exact-file `Read(path)` mounts without task/package-root exposure and their unresolvable-target rejection, Pi bubblewrap runtime/auth isolation with read-only tool mapping and agent-network rejection, the fail-closed arms for a missing bubblewrap or auth file and for every `mise which pi` executable-resolution outcome, single-payload recovery from a malformed JSON fence, direct-governance negation hardening, catalog/manifest/source-provenance binding, owner-private receipt/bundle/object integrity with retained-checkout symlink refusal, monotonic concurrent receipt/observation updates, intent-before-effect direct/fork submission recovery, fork-parent and commit-parent authority, digest-matching external-branch adoption, deleted-terminal-branch lifecycle recovery with live-open and surviving-branch identity checks, current-vs-cached PR/catalog lifecycle, schema-v2 dry-run/digest binding and exact error-kind/exit/retry arms, v2 flat-catalog install/configuration snapshots, immutable store transaction/task-pin concurrency, isolated invalid-selection warnings, incomplete-pin cleanup refusal, executable-mode hardening, Hive-web-to-real-CLI preview/apply delegation with package/selection/configuration identity rebinding, Rails `Workflow` row modelling, route-bound workflow-change operations, install access disclosure without consent flags, update/remove consent and ownership, post-commit warning semantics, closed JSON envelopes, deterministic legacy packaging, and injected fork/PR seams. No fixture executes package instructions or uses live GitHub. |
| `runtime_identity_test.rb`, `commands/daemon_test.rb`, `daemon/operational_snapshot_test.rb`, `web/{service_status,web_command}_test.rb`, `web/test/integration/health_test.rb`, `operational_status_test.rb`, `commands/status_test.rb`, `cli_test.rb`, `integration/cli_version_test.rb` | Runtime identity and lifecycle status — release defaults; exact complete dogfood channel/SHA/deployment projection; partial, malformed, and invalid-byte annotation redaction; unchanged bare semver probes; producer-owned daemon PID, operational-cache, and web-health identity with fail-closed legacy/mixed-process behavior; and schema-valid version, daemon, web, compact, and operational status documents. |
| `running_status_test.rb`, `commands/status_test.rb`, `cli_test.rb`, `integration/cli_usage_error_json_test.rb` | Bounded running-task status — empty snapshots, live lock-only runners, orphaned live agent PIDs, PID-reuse and stale-lock rejection, transition/malformed input isolation, metadata fallback, row/string/document caps, schema-valid success/error envelopes, and CLI isolation from full/operational graph producers. |
| `commands/setup/*_test.rb` | `Hive::Commands::Setup` — agent-skills-first ordering, one consent boundary, `--yes`, JSON/non-TTY refusal before diagnostics or agent discovery, diagnose-only `--no-bootstrap`, nested-init preflight suppression, phase-success predicate and JSON/process-exit agreement, strict lifecycle-only service state even when the shared status snapshot contains runtime identity, the shared `phase(name)` StandardError-to-`ok:false` wrapper for QMD bootstrap, web-bundle, daemon-service, enrollment, and optional web-service phases, and hard diagnostic failures. |
| `packaging/live_agent_proof_test.rb`, `packaging/managed_web_archive_test.rb`, `release_contract_test.rb` | Exact-SHA candidate construction — deterministic manifest/archive bytes including commit-timestamp-pinned managed-Web subtree archives, offline byte-for-byte verification of all four canonical projections, exact local skill version `0.1.5` plus 18 canonical/generated references, installed-version binding, and web-bundle digest verification before trusted hosted fan-out. Optional authenticated proof coverage still pins four required evidence rows, command allowlists, native-activation attestation, secret scanning, Check Run binding, and selector rejection of stale or substituted proof. No local metadata bump authorizes publication. |
| `packaging/release_candidate_{baseline_catalog,baseline_cache_materializer,asset_verifier}_test.rb`, `integration/release_candidate_installed_target_test.rb` | Reviewed pre-release baselines — strict v0.6.9/v0.4.1/v0.4.2 catalog identity, exact package and checksum/signature/certificate metadata, checked-in digested runtime-closure manifests, non-floating latest-stable freshness, producer/observer dependency-lock and offline-closure completeness, catalog closure-policy attempt identity plus predecessor cache revalidation, read-only tag-scoped release-asset and explicit cache-materialization fetch argv, regular-file/symlink/substitution safety, signed-checksum binding, role-only gem/skills targets, closed process environment, and engine-specific no-network/no-socket/no-device sandbox argv. The coverage job fetches full Git history so these tests can compare the checked-in closure metadata with the reviewed release-tag locks. The tests otherwise use synthetic cached bytes and command contracts; they do not run a historical package or container. |
| `packaging/release_candidate_{remote_identity,remote_workflow,aggregate,hosted_stage,release_selector}_test.rb`, `release_contract_test.rb` | Trusted hosted candidate proof and exact-byte tag handoff — protected-main/workflow/action-lock/run/attempt/artifact identities, bounded request resolution/collection, closed blocking aggregation, exact ordinary-CI identity, predecessor retry composition, staged-before-install containment, digest-bound tagged-lock downloads that do not mutate shallow Actions checkouts, full-SHA Actions, 30-day artifacts, the checkout-free final `checks: write` publisher, trusted Check/evidence selection, safe archive extraction, original-producer identity across retries, and manifest/version/latest-stable validation before publication. Tests use deterministic API/cache fixtures and do not dispatch GitHub Actions, run historical packages, create a tag, or publish. |
| `packaging/release_candidate_{invariant_snapshot,process_teardown,upgrade_runner,upgrade_survivor_contract}_test.rb`, `integration/release_candidate_{fixed_phase_executor,latest_stable_upgrade,legacy_bench_v041_upgrade}_test.rb` | Pre-release upgrade survivors — bounded coordinator and clean collaborator ownership/loading; fixed role-only producer/observer/candidate phase order; real-executor argv and exact legacy bench descriptor/instruction creation; required v0.4.2 collision observation; semantic status/doctor normalization; named task/config/attempt/receipt/web/service invariants; explicit migration diffs; strict second-run idempotency; bounded closed-environment subprocesses; process/service leak failure; authenticated-cache/sandbox no-start preflight; exact candidate-SHA next action; and cloned-prefix Linux/macOS candidate identity with stale-file rejection. Fixtures cannot satisfy the real producer contract; these tests do not run historical gems or a container. |
| `runtime_control_plane/database_test.rb` | Runtime control-plane SQLite custody — owner-private parent and primary database validation, WAL capability/schema checks, and concurrent SQLite `-wal`/`-shm` sidecars. A sidecar that disappears between presence observation and `lstat` is treated as SQLite lifecycle, while an existing unsafe sidecar still fails closed. |
| `user_service/{user_service,transaction_journal}_test.rb`, `commands/{bot,daemon,web,babysit}/service_installer_test.rb`, `commands/service_installer/base_test.rb`, `commands/uninstall_test.rb`, `runtime_control_plane/{maintenance,cutover}_test.rb` | `Hive::UserService` and thin Hive adapters — tri-state manager inspection, real-home canonical-target ownership, durable directional replay, restoring-process identity proof, stale-holder identity proof, exclusive backups, applied receipts, exact observation revalidation, drift refusal, fail-closed uninstall/purge evidence, cutover lifecycle contention, verified removal, and compatible systemd/launchd outcomes without accepting desired bytes as a terminal partial state. |
| `examples_systemd_user_templates_test.rb` | Every raw `examples/systemd/*.service` glob match — directive-only rejection of system-manager network targets, `WantedBy=default.target`, stable shipped `ExecStart` shape, and rendered-copy `systemd-analyze --user verify` when the required real-user-manager gate is declared. |
| `bot/{supervisor,telegram}_test.rb`, `babysitter/project_tick_test.rb`, `integration/systemd_user_service_offline_test.rb`, `ci_test_partition_test.rb` | Offline/reconnect ownership — bot retries after the one-second failed-poll backoff, babysitter retries on the next configured dispatch (600 seconds by default), and a unique real systemd-user unit retains one `MainPID`/cgroup process through offline cycles, bounded local reconnect, idempotent reapply, contention, and residue-free teardown. Teardown preserves a failed UserService removal as a gate failure and requires conclusive manager, process, unit-file, journal, receipt, and lock cleanup evidence. The integration file belongs to exactly one coverage shard and may skip only outside the declared required gate. |
| `commands/{bot,daemon}_test.rb`, `integration/daemon_command_test.rb`, `integration/bot/bot_lifecycle_test.rb` | Shared service-install result presentation — bot/daemon-specific text prefixes and schemas, every success/outcome mapping, drift exit 64, manager failure exit 70, force/backup guidance, hostile-installer fallback envelopes, and schema-valid subprocess behavior after both commands converge on `ServiceInstaller::ResultPresenter`. |
| `daily_digest/*_test.rb`, `commands/digest*_test.rb`, `integration/{daily_digest_collection,daily_digest_lifecycle,daily_digest_delivery,digest}_test.rb`, `daemon/{digest_scheduler_base,answer_digest_scheduler,daily_digest_close_scheduler,daily_digest_delivery_scheduler}_test.rb`, `local_date_window_test.rb` | Hive-owned daily activity record — IANA/DST/cutover intervals, owner-private atomic open/close/amend/tombstone state, materiality and privacy allowlists, per-source gaps/recovery/frontiers, pure text/JSON/Web reads, explicit refresh/send/prune, post-prune discard audit, independent answer/refresh/close/delivery capacity, preceding-interval scheduling, bounded Telegram rendering, empty suppression, and sent/ambiguous deduplication. The unrelated answer-digest cadence retains its host-local contract. |
| `claude_launcher_test.rb` | `Hive::ClaudeLauncher` — headless delegation to `Stages::Base.spawn_agent` (a leftover `claude.mode: tmux` config still launches headless), MCP-config and `--allowedTools` flag assembly, the `AskUserQuestion` deny with model/effort pins, per-stage model/effort over project pins, non-Claude profile rejection, `spawn_claude!`/`launch!` `**options` validation (model/effort/routing keys accepted, unknown keywords still raise `ArgumentError`), the explicit-routing non-Claude branch straight to `spawn_agent`, `spawn_claude!` error propagation, `spawn_claude_with_failure_marker!` recording `claude_launch_failed`, and pre-launch repair of tmux-era `.claude/settings.json` Stop-hook stubs and `.hive-pre-install` backups in the task folder and cwd (restore, stub removal, project-owned settings untouched, races ignored, unwritable paths warned). |
| `stages/claude_stage_dispatch_test.rb` | Claude stage dispatch — brainstorm, plan, execute, open-PR, and finalize route a Claude profile through `Hive::ClaudeLauncher` (with exact routed arguments where present) while non-Claude profiles stay on `spawn_agent`. |
| `commands/run_test.rb`, `stages/agent_test.rb`, `stages/council_test.rb`, `stages/resolver_test.rb` | Descriptor-backed runner dispatch — `Run#pick_runner` passing `task.workflow`, generic `kind: :agent` prompt rendering, prior-artifact nonce wrapping, per-stage agent/model/effort spawn kwargs, provider-limit error envelopes and agent-written quota markers remaining `limits_reached` for daemon cooldown retry while non-limit envelopes remain `agent_preflight_failed`, council reviewer fan-out/triage/revise/max-round behavior including default wait and opt-in bounded completion, marker-to-action mapping, coding-name bespoke runner precedence, generic non-coding fallback, `StageError` fallback, and lazy require behavior. |
| `task_action_test.rb`, `task_action_generic_test.rb`, `daemon/policy_test.rb` | Status action classification and daemon decision coverage — coding action/command invariants, coding action golden matrix, descriptor-generic marker classification, council-stage ready/waiting/complete actions, terminal agent/council deliverable gates, generic `hive approve ... --from <stage>` and `hive run` command shape, and `ready_to_advance` policy dispatch/block/skip behavior. |
| `diagnostic_evidence_test.rb` | `Hive::DiagnosticEvidence` — read-only `hive status --diagnose` evidence fallback for rows whose status JSON diagnostic is nil, including red-status/log/marker tier ordering, source labels, newest-log-by-mtime selection, global log-dir inference, state-file fallback, redaction/truncation, invalid UTF-8 tolerance, symlink/regular-file safety, never-raise degradation, and deep YAML hardening. |
| `display_name/generator_test.rb` | `Hive::DisplayName::Generator` — timeout handling, process groups, agent output sanitization, best-effort sidecar updates/commits, and Codex stdin prompt delivery. |
| `daemon/pr_merge_watcher_test.rb`, `daemon/dispatcher_test.rb`, `task_closure_test.rb` | Stateless task-bound merge reconciliation: fair process-local polling; held/failing sibling progress; current PR/repository/head and reachable-merge evidence; architecture intake replay; real stage 5–8 archive; restart after receipt persistence before archive; dry-run and recovery fencing. No durable PR polling ledger or cursor. |
| `screenote/{credential_store,oauth_client,loopback_server,pkce,mcp_client,mcp_config}_test.rb`, `commands/{connect,disconnect}_test.rb` | Screenote OAuth/MCP support — mode-0600 credential storage, expiry boundaries, OAuth discovery/DCR/auth-code exchange/revoke with injectable HTTP, loopback callback state validation, PKCE S256 vectors, authenticated MCP `list_projects`, ephemeral MCP config shape/cleanup, connect project selection/client reuse, and disconnect revoke/clear behavior. |
| `stages/artifacts_test.rb`, `stages/execute_test.rb`, `commands/evidence_test.rb`, `artifacts/outcome_evidence/{range_resolver,store,proof,contract,recovery,rework}_test.rb`, `full_flow_stage_action_test.rb`, `test/e2e/scenarios/full_pipeline_happy_path.yml` | `Hive::Stages::Artifacts` and outcome evidence — controller-owned base/head resolution, complete changed-path traceability, three fresh role contexts, scoped producer custody, closed proof kinds/media, independent per-target verdicts, append-only attempts/current publication including revise-then-rework history, bounded targeted recapture, stale-safe operator recovery, two digest-bound implementation reworks with protected future receipt slots, maximal contract-valid feedback, non-receipt sibling tolerance, and semantic-diff refusal of identical HEADs and empty descendant commits; plus legacy capture non-authority and the real CLI pipeline retaining and accepting a two-representation document package before `9-done`. Proof-media tests use process-level `ffprobe`, `ffmpeg`, and `tesseract` stand-ins so optional host binaries cannot abort coverage before the admission branches execute. |
| `screenote_oauth_live_test.rb`, `screenote_capture_live_test.rb` | Opt-in live Screenote tests — real OAuth discovery, rate-limited dynamic registration when enabled, auth-code token exchange when preseeded, and the blocked real `create_screenshot_upload` round-trip through Screenote's non-interactive test-token endpoint once that endpoint ships. |
| `daemon/status_consumer_test.rb` | `Hive::Daemon::StatusConsumer` — in-process internal task-graph mapping with a no-subprocess default-path regression, exact envelope validation, bounded exact-task reads, thread-scoped nested warning propagation from malformed task metadata, workflow descriptors, deprecated config, and managed workflow selections without stderr leakage, canonical task `pr_url`, strict `live_task_lock` and non-negative project hidden-count coercion, aggregate hidden-count parity, legacy project filtering, and local `state_file` mtime re-stat so daemon edit-resume decisions keep subsecond precision. |
| `daemon/stale_agent_healer_test.rb` | `Hive::Daemon::StaleAgentHealer` — stale `AGENT_WORKING` healing, wedged `REVIEW_WORKING` lock cleanup, marker-id/live-owner guards, attempt-loss successor release, delegation of cooled durable errors/CI-stale/resolved review-stale observations, and preservation of newer operator escalation edits. |
| `daemon/{recovery_coordinator,dispatch_request_queue,dispatcher,operational_snapshot}_test.rb`, `recovery_authority_test.rb`, `operational_{action,status}_test.rb`, `commands/act_test.rb` | Universal durable-error recovery — one destructive coordinator for every adapter; retry count derived from durable request history; shared cooldown/safety; strict marker-id, requestor, and canonical task identity validation; active-workflow terminal agent/council retry; restartable admitted/cleared/dispatched/terminal phases; post-clear dispatch-failure pacing; request-lock serialization; one shared queue scan per tick; hourly terminal pruning; terminal replay/retention; no phantom queued state without a canonical request id; max-pass review input enforcement across action, bot, and web; and source guards preventing adapters or attempt-loss processing from owning another marker lifecycle. |
| `hv_test.rb` | `bin/hv` — refuses unsafe Apache Hive fallback paths (`/usr/bin/hive`, `/opt/hive/bin/hive`), verifies `HIVE_BIN_OVERRIDE` can point at a custom Hive CLI install path, pins watchdog cleanup for timeout-present probes whose bad candidates fork stdout-inheriting helpers, and rejects a candidate that prints a bare semver then hangs and traps the watchdog's TERM to exit 0 (watchdog-fired sentinel forces a non-zero status). |
| `gemspec_test.rb`, `install_script_test.rb` | RubyGem/install packaging — direct runtime dependencies include Fiddle for descriptor-relative managed storage, the architecture manifest validator, PKCE Base64, and the exact managed-web Bundler; `hv` stays out of `spec.executables` so RubyGems does not create a broken Ruby binstub for the bash launcher; the bash installer writes its own `hv` wrapper and does not expect a gem-installed `hv` shim. Fault-injected installer executions also pin exact wrapper/shim byte and mode restoration across gem failure, missing output, shim staging, wrapper write, and chmod failures, while the latest-release path proves cosign receives the resolved tag identity even without an explicit version environment variable. Download-policy cases pin bounded curl retries on every request, anonymous behavior with no token, `GITHUB_TOKEN`/`GH_TOKEN` delivered only via a `-H @file` header (never argv/output) with `--proto-redir =https` and no `--location-trusted`, no auth on curl < 7.83 or unparseable versions, malformed-token rejection, and anonymous retry after 401/403. |
| `babysitter/dry_run_env_test.rb` | `Hive::Babysitter::DryRunEnv`, shared `StubEnvironment`, and Git/GitHub stubs — default-deny classification, Git 2.45+ lazy-fetch preflight, hosts-only per-invocation `gh` auth views, prompt suppression, shared startup/dynamic-loader env scrubbing, direct Ruby GH launcher handoff, invalid-byte argv, executable-path scrubbing, working-tree diff/verbose-status/filter guards, `gh api` value-consuming option parsing, private pre-agent skip-log creation, concurrent append serialization, and deterministic direct-stub creation/replacement race rejection. |
| `bot/router_test.rb`, `bot/slash_handlers_test.rb`, `bot/supervisor_test.rb`, `bot/status_watcher_test.rb`, `bot/format_test.rb`, `bot/notification_builders_test.rb`, `bot/notification_dispatcher_test.rb`, `bot/pairing_store_test.rb`, `daemon/pairing_approval_queue_test.rb`, `commands/pairing_test.rb` | Telegram bot slash/menu/status/notification/pairing surface — router classification for supported slash commands including first-contact `/start`, identity-bound typed/voice answer conversations with same-number replacement-round refusal, first-contact pairing-code reply/throttle, `PairingStore` code lifecycle and expiry, approval-notice queue persistence/drain semantics, `hive pairing list`/`approve` config mutation and JSON, `SlashHandlers#start` welcome copy with concrete next steps, the `setMyCommands` quick-actions list (`/idea`, `/status`, `/queue`, `/answer`, `/approve`, `/autofix`, `/details`, `/done`, `/help`), `StatusWatcher` parsing of status rows including id/display name/`pr_url`, HTML escaping and PR-link formatting, `/status` and `/queue` PR-link rows, ready-for-review push enrichment, parse-mode forwarding, fingerprint stability, live `agent_running` stale-marker notification suppression, and recovery confirmation holds while a retry lock is active. |
| `openclaw_skills_test.rb` | OpenClaw skill metadata — only the umbrella `@ivankuznetsov/hive-cli` listing is published; setup stays visible before the CLI is installed and preserves package-manager confirmation; core provisioning uses `setup --no-init` before separate interactive enrollment; setup-agents retain preview/approval boundaries while verified Honeycomb workflow installs are disclosure-only; workflow publication requires a JSON dry-run plus exact name/version/release-digest confirmation and schema-v2 state/freshness handling; patrol dry-runs stay consent-gated; TUI token totals remain a human-only handoff; current workflow/patrol/bench/TUI/web paths stay present; patrol tiers name subscription/token limits and the higher architecture allowance; direct installed-runtime/service overrides stay absent; daemon auto-advance remains bound to prior enrollment consent; normal recovery uses fresh `hive act workflow.retry`; id-less markers point at `hive migrate`; low-level marker clearing stays explicitly exceptional; forbidden remote/release actions remain guarded; and README publishing avoids shortcut listings. |
| `commands/babysit_test.rb` | `Hive::Commands::Babysit` — lifecycle command routing, PID-file ownership handling, stale-runtime status/reload warnings, foreground restart, detached restart re-exec into canonical `start --detach` through the stable invoked wrapper, aborting restart and failing direct stop after a refused stop, clear detached re-exec failure reporting, initial/post-grace ownership-probe clean-exit handling, pre-KILL ownership refusal, bounded PID-lock timeout, guarded stop cleanup that preserves a replacement PID file, and skip-KILL PID-file preservation when ownership becomes unverified. |
| `babysitter/worktree_test.rb` | `Hive::Babysitter::Worktree` — exact PR-head replacement, project-relative state paths, undeletable cleanup residue moved into same-filesystem project quarantine, immediate expired-metadata pruning, and explicit failures when quarantine or prune cannot complete. |
| `test/unit/web/{web_command,app_bundle,environment,service_status}_test.rb`, `test/integration/web_packaged_bootstrap_test.rb`, `web/test/integration/{production_host_authorization,local_loopback_auth,sessions_flow}_test.rb` | Hive web app-dir resolution (canonical input plus warned alias), exact six-variable precedence/warnings, launchd lifecycle/readiness polling including unsupported/disabled fallbacks, readiness-failing install and versioned status-error contracts, release-workflow-and-tag-pinned bundle authentication, authenticated lockfile preservation across Bundler/assets, bounded verifier output/termination cleanup, real packaged-root Bundler/Rails bootstrap without a parent checkout, arbitrary production proxy hosts reaching the controller-level GitHub gate, raw-Host enforcement despite spoofed `X-Forwarded-Host`, bracketed IPv6 loopback access, owner-claim copy on proxied native login, configured Action Cable origin retention, mutation rejection before side effects, `db:prepare` typed failure guidance, final Rails `Kernel.exec` env/argv, and loopback/public-bind policy. |
| `web/test/models/{task,task_mutations,project,daemon}_test.rb`, `web/test/integration/{ideas,tasks,daemon_repairs}_test.rb` | Rails resource ownership — canonical stage-run verb mapping, exact digest-bound outcome-evidence rework dispatch with malformed-command refusal, fresh-row action/stage comparison, unknown-action and queue-grammar refusal before writes, canonical recovery receipt routing and disabled lifecycle UI, Reject's prior-gate derivation, custom-workflow Approve/Drop, binding-bearing brainstorm answer/intervention writes with same-number replacement-round refusal, idea capture through `Project`, path-redacted typed handling of task-capture I/O failures without partial mutation, and global daemon repair. |
| `web/test/models/agent_login_test.rb`, `web/test/integration/agents_test.rb`, `web/test/system/agents_login_flow_test.rb` | Rails agent-login resource ownership — immutable PTY-session snapshots, session/agent URL binding, dedicated create/show/completion routes, login-status rendering without account/project/skill inventory, Turbo frame responses without a recursive source, binary-output safety, paste-back/operator-ward polling policy, and real-browser polling that stops when the CLI session completes. |
| `test/unit/web/{status_feed,task_target_resolver}_test.rb`, `web/test/channels/status_channel_test.rb`, `web/test/models/{project,board,status_broadcaster}_test.rb`, `web/test/integration/{status,tasks}_test.rb`, `web/test/system/{kanban_board,pipeline_flow}_test.rb` | Hive web status/archive views and broadcasting — descriptor-ordered board bands, ordinary producer filtering and linked hidden summaries, separate lossless archive snapshots that do not replace the ordinary feed baseline, project-scoped archive navigation, expired-task detail lookup through explicit archive source and exact project/stage resolution, immutable archive logs without repeated polling, hidden-count-only semantic changes, unknown-stage/degraded-project visibility, Board/Grid preferences and filtering, one shared scan per poll tick, non-scanning cached HTTP renders, same-generation still-valid scheduler receipt continuity through daemon tick start, cold loading-to-first-publication handoff, canonical semantic tokens, confirmed-channel catch-up, broadcast lifecycle/error recovery, mutation survival, and real-browser Board-to-Archive-to-task navigation. |
| `web/agents_auth_test.rb`, `web/agents_auth_login_test.rb`, `web/agents_routes_test.rb` | `Hive::Web::AgentsAuth` — Claude paste-back PTY login URL capture, Codex and Grok `--device-auth` poll-login behavior, `gh auth login --web` URL capture plus auto-Enter prompt handling, binary PTY output scrubbing, rejected-code errors, watchdog/process-group cleanup, concurrent-session cap, Pi token JSON rejection/persistence, and route wiring. |
| `web/config_test.rb`, `web/app_coverage_test.rb` | Hive web config support — global web defaults/validation and route coverage attribution guardrails. |
| patrol scheduler, StateStore, value, feature-batch, reviewer, fingerprint, and command tests | Ordinary Patrol discovery — detached SHA-bound rotation, strict evidence, native finding lifecycle, direct cycle reservation, direct Patrol Fix admission, allowance/backoff behavior including reservation-time registration, enablement, capacity, and concurrent failure-backoff rechecks, and dry-run non-mutation. |
| `patrol/source_reader_test.rb`, `patrol/mapper_test.rb`, `patrol/architecture_mapper_test.rb` | Architecture source inspection — bounded root-confined reads, language-neutral mapping, dependency context, symlink/device rejection, UTF-8 scrubbing, and source-size caps. |
| `managed_directory_test.rb`, `refactor_patrol/{job_store_files,job_query_index,job_store,discovery_transitions,architecture_intake_transitions}_test.rb`, `integration/refactor_patrol_command_test.rb` | Direct v4 JobStore authority — deterministic intake identities, claim/checkpoint/release/retirement, claim-time retry deadlines, observation-fenced diagnostic blocks, bounded query indexing, first-mutation creation, opaque v3 bytes, and no converter, occurrence journal, effect delivery, or compatibility fallback. |
| Patrol Fix admission/materialization/report/receipt/stage tests | Unified repair workflow — strict source snapshots, leased semantic decisions, bounded pending-index record reads, nonblocking tick contention, explicit `hive migrate` index construction and old-daemon cutover, selected-entry crash repair, idempotent finding-publication retry, task binding before acknowledgement, exact worktree generations, clean managed-output recovery after internally retried Pi provider errors and rate limits while resource exhaustion remains terminal, validation in a pristine disposable exact-HEAD checkout that excludes authoritative ignored state, authoritative pre/post custody checks, non-masking checkout/root cleanup failures, independent review, route transitions, and retry-safe task materialization. |
| `github_publication_test.rb`, Open PR, Patrol Fix Publish, and run-open-pr tests | Shared PR publication — one immutable publication state machine, exact branch/head observation, safe absent-effect retry, reconciliation-only unknown outcomes, and no live-account dependency. |
| `integration/migrate_patrol_findings_script_test.rb` | Explicit one-time historical import — active ordinary findings and accepted Architecture Patrol fix/discuss dispositions become admission records without eager workflow tasks while dismissals stay inert; missing target revisions bind to current default-branch state; secret-like evidence is redacted; dry runs do not write; reruns converge; occurrence conflicts fail closed; and unrelated malformed task metadata is never scanned. |
| Refactor Patrol reconciler/classifier/batch/scheduler/command tests | Architecture discovery — immutable merged-PR inputs, frozen post-merge batches, direct JobStore materialization, exact discovery claims/checkpoints, scheduled-slice admission, terminal completion, and no action/fix/issue/PR continuation lane. |
| `stages/review/{ci_fix,triage,browser_test,fix_guardrail,suppression}_test.rb` | Review phase helpers — CI-fix retries, binary-labelled hosted-check output normalization before fix-prompt rendering, hosted provider-limit short-circuit before any code-fix spawn, triage prompt/bias/custom-template/protected-file behavior, triage `review_triage` default fallback values (75 / 1800), browser-test protocol handling, fix-guardrail approval gates, and no-fix suppression fingerprint/strip/seed behavior. |
| `stages/review/run_reviewers_test.rb` | `Hive::Stages::Review.run_reviewers` — reviewer list selection for normal vs patrol-sourced tasks, per-reviewer failures, wall-clock deadlines, and GitHub comment mirroring. |
| `stages/review/phase_failure_helpers_test.rb` | `Hive::Stages::Review` phase-failure helpers — bounded `message=` summary truncation through `review_phase_error_summary`, capped exponential `triage_retry_backoff` delay through stubbed sleep, and the `run_triage_with_retries` wall-clock bail that returns `:wall_clock_exceeded` instead of launching another long triage spawn after the review budget is spent. |
| `commands/status_test.rb`, `archive_filter_test.rb`, `schema_files_test.rb`, `tui/schema_correspondence_test.rb` | Shared archive projection, machine contract, and scan boundary — workflow/action-aware archive membership, exact 72/168-hour strict boundaries, `never`, one refresh clock, all-project workflow/config generation capture before scanning, visible invalid-workflow error rows, ordinary project/operational hidden counts, lossless dedicated archive mode, unchanged task shape, additive schemas, required task-key correspondence, preserved `folder_mtime`, and stage-move race handling. |
| `tui/snapshot_test.rb`, `tui/state_source_test.rb`, `tui/views/{archive_pane,tasks_pane,hyperlink}_test.rb`, `tui/{bubble_model,app}_test.rb` | TUI projection consumption — producer-authoritative ordinary rows/counts, admission/quota/closure and PR rendering, no public-mtime retention calculation, separate lossless archive cache, descriptor/config/visible-and-hidden-pin fingerprints including same-size preserved-mtime changes, exact next-boundary expiry, malformed-workflow error visibility, exact singular/plural summary rendering, and archive-pane completeness. |
| `tui/clipboard_test.rb` | `Hive::Tui::Clipboard` — Wayland/X11/macOS clipboard-command selection, image-byte/file probes, image signature and size guards, test-only fixture clipboard sequencing, timeout sentinels, and `DefaultShim.capture3` stdout/stderr/timeout behavior. Generic subprocess checks use tiny executable fixture scripts rather than nested `RbConfig.ruby` children so coverage-injected `RUBYOPT` does not dominate unrelated timeout assertions. |
| `tui/app_test.rb`, `tui/state_source_test.rb`, `integration/tui_reactivity_perf_test.rb` | `Hive::Tui::App` / `StateSource` — charm-only backend selection, synchronous ordinary-plus-archive startup, snapshot-poller dedup/error dispatch, HUP/WINCH handling, content-fingerprint-gated refresh reuse, hidden-archive metadata invalidation and invalid-count fallback, next-retention-boundary and liveness-fallback reparsing, lossless complete/visible archived dependency-context caching, workflow/policy stat-fault sentinels, publication-after-fingerprint ordering, bounded state-file change latency, and per-project degradation retention. |

`babysitter/dry_run_env_test.rb` also pins the private-permission boundary for
both dry-run stubs: pre-existing `0644` and `0666` audit logs are left unchanged,
the blocked invocation is not appended, and stderr reports both the permission
refusal and normal skip marker. `babysitter/passthrough_policy_test.rb` pins the
side-effect-free `GitPolicy` / `GhPolicy` classification tables and the shared
runner's skip, absolute-binary, environment-hook, handoff, and failure mapping.

`test/fixtures/babysitter/git_option_spellings.v1.json` pins exact argv and
separates version-independent Hive policy from reproduced Git 2.45.4, 2.55.0,
and 2.56.0 outcomes (exit status, first diagnostic, stdout presence, and helper
marker). Pure policy tests cover the six bare `cat-file` tokens `--filters`,
`--fi`, `--fil`, `--filt`, `--filte`, and `--filter`, both `--path` orderings,
repeatability with mutable/frozen inputs, and the exact `--ext-diff` boundary.
Only exact `--ext-diff` is denied in that family; rejected prefixes pass policy
on allowlisted `log`/`show` reads and are rejected by real Git.

Ordinary, non-skipped `babysitter/dry_run_env_test.rb` cases require exact
`cat-file --filters` to execute the configured smudge helper before proving
that the direct stub and generated overlay stop every denied spelling. They
assert synthetic success, empty stdout, skip auditing, no real-binary handoff,
and no helper marker, including deliberate over-blocks of ambiguous errors and
legitimate separate-word object-filter reads. Glued `--filter=blob:none` retains
its per-version Git outcome and output checks. Unrecorded versions or missing
cases fail with a characterization diagnostic; this is an evidence boundary
in tests, never a production Git-version gate. Repeated overlay invocations
produce one complete audit record each. A separate real-Git comparison checks
that `rev-list --filter blob:none` reaches Git through both the direct stub and
generated overlay, preserves raw stdout, stderr and exit status (including
Git's own rejection of the separate-word form), and writes no skip record.
Both babysitter test files load the spelling fixture through the shared
`test/support/babysitter_git_options.rb`; its probe argv is also shared by the
recording binaries. The repository helper accepts a Git runner and init options
so compatibility setup can keep its selected binary and isolated environment.

Each launcher first records a successful ordinary `cat-file` read to control
the real-binary log, and clears its skip log before the denied-token loop.
Allowed fixture cases also require no skip audit file. Pure classification
checks independently pin the command boundary after leading global options;
hardening checks preserve the global selectors and glued `cat-file` object
filter while inserting the diff guards after `log`/`show`.

The named `test:babysitter_dry_run_security_matrix` gate selects the existing
matrix method itself, which consumes the same fixture with recording binaries.
`test/babysitter/acceptance/dry_run_test.rb` checks the normal babysitter flow:
all three mutations and four reads run through its overlay, `cat-file --fi`
is skipped, and `log --ext` reaches the recording binary. These paths prove
policy and stopped effects separately from raw Git compatibility evidence.

Implementation ownership has focused unit coverage in `implementation_identity/{resolver,store,reconstructor}_test.rb`, `task_journal_test.rb`, `task_projection_test.rb`, `attempts/generation_test.rb`, `protected_files_test.rb`, agent/profile argv tests, the three implementation-owning stage launch tests, status/schema correspondence, and the TUI detail view. These tests pin the shared identity event builder across capture and legacy reconstruction, durable-before-spawn ordering, journal/projection tamper detection, fail-closed downstream generation reads, project/task/generation-bound legacy reconstruction, persisted-provider failure attribution, generation idempotency/conflicts, raw partial overrides, legacy precedence, exact Claude/Codex argv, provider-default pi/grok behavior, and honest unsupported effort.

`stringify_keys_test.rb` pins the shared recursive key transform's deep-copy
contract. Task-journal, condition evidence/policy/reconciler, attempt
record/store/generation, task-projection, and Screenote credential suites
exercise every migrated consumer. The follow-up attempt/projection slice runs
72 tests and 287 assertions.

## Integration suite (`test/integration/`)

| File | Covers |
|------|--------|
| `init_test.rb`, `llm_wiki_scheduler_test.rb` | `hive init` plus Linux LLM-wiki scheduling — stale `main_wiki_path` removal and rediscovery, primary-owned shared-runtime reconciliation that rejects stale linked-worktree copies, activation-relative timers with randomized starts, one repository timer across linked worktrees, the canonical cross-package global lock, executable shared-runner guard, a four-hour outer timeout covering three bounded agent/index batches, cgroup memory limits, headless user-bus environment recovery, marked and exact E2E debris cleanup, service-only partial cleanup, ambiguous-unit and disabled-schedule preservation, timer-only cleanup, non-fatal init activation, and durable stop/reload retry state. |
| `init_doctor_preflight_test.rb`, `commands/init_agent_skills_test.rb` | Optional post-init agent-skill diagnosis and consented repair — healthy/missing/config-error/inspector-error reporting, non-TTY and JSON non-mutation, interactive consent provenance, setup failure containment, and EPIPE handling. Generic direct Minitest construction defaults this optional preflight off so disposable-project fixtures do not repeat native/filesystem discovery; these focused tests opt in explicitly, and a clean Ruby subprocess proves the production default remains enabled when Minitest is absent. |
| `llm_wiki_post_commit_refresh_test.rb` | Transactional wiki refresh plus the scheduled compatibility wrapper — shared-runner preference, bounded-systemd commit dispatch with headless bus recovery and durable marker retention on signal failure, compiled-log-only no-op filtering, machine-wide fallback admission, project-local fallback, configured-provider-only production dispatch with a disposable test-copy seam, exact `--project <root> --drain` delegation, committed/template/generated copy parity, source-ref transaction chunking for large queues, reconstruction of interrupted queue writes, fast-forward publication to `llm-wiki/refresh`, freshly fetched remote-default reconciliation, crash-safe receipt revalidation after remote deletion, mixed retained/new and no-diff publication without duplicate agent runs, durable merge-conflict blocking, and dirty primary-checkout preservation. Each fixture uses a private `XDG_RUNTIME_DIR`, so a real operator refresh cannot consume its stub-agent work; explicit lock tests override that directory to retain machine-wide serialization coverage. |
| `bench_workflow_install_test.rb` / `workflows/bench_test.rb` | Fresh `hive init --workflow bench` installs and commits the packaged runtime under `.hive-state/bench-runtime`, creates a bench-pinned task without copying a project descriptor, and resolves the built-in stage/state contract. Legacy-upgrade coverage pins one-commit archive/runtime/config rebinding, same-process descriptor cache reset, tracked instruction archives, safe retry after a rejected commit, Ctrl-C cleanup at archive and both runtime-move boundaries, preservation after a post-commit interrupt, symlink-root and raced-target refusal, descriptor/child-name/parent-directory replacement rejection at classification, quarantine, and post-staging boundaries, dirty-config isolation, staged-index preflight, and previous-runtime retention when rollback deletion fails. The descriptor test pins Codex as the shell-control agent, campaign-sized one-hour/seven-day stage timeouts, provider-only pending generation as cooldown-aware `limits_reached` rather than manual `WAITING`, GPT-5.6 stage-profile selection to the combined `hive-bench-runner:sol` image, the opt-in same-judge Codex/OpenRouter route with secret-free argv, explicit provider provenance, child-local executable-directory PATH resolution for pinned npm runtimes, a private Codex home for OpenRouter, and an empty ephemeral/config-free/rules-free workspace for both OpenRouter and ChatGPT while ChatGPT retains its subscription auth home. It also executes the packaged Ox Alpha `max` route contract with plan review disabled, proves that sealed root-controller commands restore the target to the host UID/GID on exit, proves that redacted OpenCode logs recover token buckets from Hive's cell-local usage database, verifies that candidate Git history contains only the depth-one historical base and not a descendant gold object, and pins the provider-only network/proxy arguments plus their generation-identity receipt. The judge-stage invariant rejects a null round-two final while the incomplete cell remains eligible for retry. |
| `workflows/bench_test.rb` (judge adapter) | Pins stderr quota classification, Claude CLI's exact standalone stdout reset and usage-credits banners and structured 429 failed-result envelope, plus rejection of model-authored quota prose. |
| `workflows/bench_agent_shims_test.rb` | Executes the full packaged stage caller with root-only path adaptation: first/reused Codex, Pi, and Grok reachability; regular, executable-symlink, and dangling legacy entries; setup and unlink failures; execute/review resume; plan-continuation and publication-agent replanting; bin/ancestor symlink rejection; stdout diagnostics; later Grok failure and partial cleanup; repeated gh preservation before review setup; unrelated-state and symlink-target preservation. An executable helper test proves the shared sealed no-op. Real unlink denial runs under an unprivileged effective UID, including privilege drop when the runner is root, followed by permission repair and retry. No permission row skips silently. |
| `agent_skill_adapters_test.rb`, `setup_agents_test.rb` | Process-level fake Claude/Codex/Pi contracts — bundled Hive projection plus native package argv/JSON, fresh convergence and second-run no-op, unattended refusal with a per-invocation tripwire proving zero native discovery calls and byte-for-byte home stability, unavailable skips, independent offline failure, cache/resolution/provenance verification, filtered prerequisite retention/fail-closed blocking, timed-out descendant process-group cleanup, and conflict byte preservation. |
| `new_test.rb` | `hive new` — slug derivation, reserved rejection, `--workflow` task overrides, non-coding project-default pinning, coding override in non-coding projects, unknown-workflow fail-fast, marker handling for non-coding inert versus agent entries, captured commit, and per-project commit-lock serialization around the `hive/state` write. |
| `brainstorm_answering_skill_contract_test.rb` | Guided/YOLO answer orchestration over the real literal command — read-only status inventory and preview, deterministic task traversal despite reordered refreshes, degraded project isolation and stale aggregate counts, Guided approval/replacement/pause/resume/idempotency/stale behavior, YOLO zero-write and mixed-write scans with one-at-a-time escalation, same-number cross-round targeting, relocation/ambiguity/move/generation/conflict gates, final-slot no-dispatch plus normal daemon completion eligibility, sanitized 2026-07-25 regression data, and byte-identical policy/scenario payloads across OpenClaw, Claude, Codex, and Pi. |
| `run_brainstorm_test.rb` | `hive run` of `2-brainstorm/`. |
| `run_plan_test.rb` | `hive run` of `3-plan/`. |
| `stages/execute_test.rb`, `run_execute_test.rb` | `Hive::Stages::Execute` and `hive run` of `4-execute/` — init pass, iteration pass, stale handling, worktree-missing recovery, execute-agent quota wall classification from `error_message` and raw `limit_text`, and the non-limit `implementer_failed` marker invariant. |
| `run_open_pr_test.rb` | `hive run` of `5-open-pr/` — push, draft PR creation, idempotent existing-PR path. |
| `run_review_test.rb`, `adhoc_review_test.rb` | `hive run` of `6-review/` and ad-hoc review — pre-flight states, reviewer/triage/fix/browser branching, no-fix suppression convergence and negative cases, manual wait and stale/error recovery, pass-head receipt recovery across CI-fix restarts (legacy fresh-pass, widened-pass resume, same-head browser resume), auto-commit/guardrail boundaries, provider-limit marker behavior for reviewers, CI-fix and triage/fix limit vs non-limit failures, classified residual triage/fix failure reasons, bounded transient triage retry recovery including wall-clock handoff to `REVIEW_STALE`, fix-agent failures (including after a commit, or on timeout) recording `REVIEW_ERROR` with the agent's diagnostic and no `claude_completion_fallback` event, ad-hoc PR create/reuse/error paths, ad-hoc fix-disabled/fix-opt-in branching, and `message=` surfacing on terminal phase-agent (triage and fix) errors. |
| `run_finalize_test.rb` | `hive run` of `8-finalize/` — clean/pushed verification, already-merged PR short-circuit (`merged=true`, no `gh pr ready`, no `summary.md`), PR-ready wrap-up, and summary rendering. |
| `run_done_test.rb` | `hive run` of `9-done/` — cleanup instructions, complete marker. |
| `run_stage_action_test.rb` | Workflow verbs — archive idempotency plus internal merged-error archive recovery, including rejection when the current `ERROR reason=` does not match the recovery reason or when the PR still reports `OPEN`. |
| `status_test.rb` | `hive status` — bounded liveness default, explicit operational and hidden internal-graph modes, empty registry, multi-stage internal rendering, stale-lock decoration, and stage-move race behavior through the command surface. |
| `archive_visibility_retention_test.rb` | Fixed-clock cross-surface archive-retention acceptance — one real mixed project with legacy omission, explicit `3`, `7`, and `never`; exact-boundary rows; identity/count parity across status, operational/daemon, TUI, and web; lossless archive parity; unchanged task shapes; and a same-size preserved-mtime `7 -> 3` descriptor edit observed on the next web refresh. |
| `content_workflow_daemon_e2e_test.rb`, `content_workflow_stage_test.rb`, `content_workflow_e2e_test.rb`, `generic_workflow_daemon_e2e_test.rb` | Content and generic workflow proof layers — daemon E2Es use the production in-process `StatusConsumer` rather than a CLI/JSON mapper shim; the test-only fixture e2e advances `1-inbox -> 4-done`; the built-in `:content` tests pin per-stage slash-skill prompt rendering plus marker→runner-result mapping and drive real init/new/status/daemon/policy/approve/run to `6-done/article.md` with non-empty carried artifacts. |
| `honeycomb_workflow_lifecycle_test.rb` | A local immutable v2 git registry fixture drives canonical `catalog.json` plus `packages/NAME/VERSION/manifest.yml` through install, no-write dry-run, update, catalog-commit task pinning, list selected/retained dimensions, remove, and offline execution of the retained task. It also proves later agent-profile drift leaves immutable task reads visible while exact-slot runtime preparation still fails closed. A second fixture-backed path runs preview→apply install/update/remove through the real Hive Web adapter and command constructors. Recommendation coverage pins package-effort selection, compatible-prior retention, interactive agent/model/effort editing, and identical preview/apply configuration receipts. Unit lifecycle/store coverage also pins strict browser-preview source/digest identities, first-install still-unselected checks, cleanup-error cause preservation, post-commit warning envelopes, and removal rechecks inside the mutation lock. |
| `user_workflow_e2e_test.rb` | Project-authored workflow acceptance — `hive workflow new` scaffolds a descriptor, `hive new --workflow` creates a pinned task, generic run/approve drives it from `1-inbox -> 2-work -> 3-done`, and a same-process coding capture still uses the default coding path. |
| `daemon_auto_retry_test.rb`, `daemon_stale_agent_healing_test.rb` | Status-to-recovery integration — real status rows feed the sole automatic scheduler, pinning stale `AGENT_WORKING` rewrites, closed coordinator events, `daemon.agent_marker_grace_sec` threading, ordinary `ERROR` / `REVIEW_ERROR` reasons sharing one cooldown, exact `terminal_outcome_blocked` / `terminal_outcome_invalid` errors remaining operator-owned, current-work safety deferral, global/project kill switches, and fresh failure generations retrying without an exhaustion counter. |
| `unit/attempts/detached_launcher_test.rb`, `unit/commands/attempt_supervise_test.rb` | Durable-attempt handoff — POSIX session detachment, capability/ready descriptor transfer through the private command, timer and result propagation, trusted load-path failure without ambient fallback, launch timeout and preflight failures, and Linux systemd-user sibling-scope placement that keeps accepted wrappers outside the daemon service's OOM cgroup. |
| `full_flow_test.rb` | End-to-end: idea → brainstorm → plan → execute → open-pr → review → finalize → done. |
| `cli_test.rb`, `cli_version_test.rb`, `cli_usage_error_json_test.rb`, `new_wrapper_argv_test.rb`, `bin_hive_refactor_patrol_usage_error_test.rb` | CLI/help/wrapper contract — init help derives the advertised schema version from `SCHEMA_VERSIONS`; top-level `--version`; option-bearing help; JSON boolean and malformed-assignment rejection; invalid-byte argv rejection; `hive new` text protection; representative pre-dispatch errors; and current v4 Refactor Patrol error envelopes. |
| `patrol_command_test.rb`, `unit/patrol/{finding_registry,fixer,reviewer,validator,launch_budget}_test.rb`, `unit/usage_db_test.rb` | `hive patrol` — JSON envelope, dry-run behavior, language-neutral mapping, exact-remote SHA pinning, durable finding lifecycle and semantic dedup, validation admission, clean-baseline and stale-target checks, ranked selection, immutable audit records, schema validation, mode-derived shared daily launches across ordinary/architecture work, project-lifetime locking, UTC-boundary backoff, token telemetry, and Patrol attribution. |
| `refactor_patrol_command_test.rb`, `refactor_patrol/job_query_test.rb`, `refactor_patrol/job_query_index_test.rb`, `refactor_patrol/job_store_test.rb` | `hive refactor-patrol` — current v4 route envelopes, PR-scoped/manual manifest consumption, daemon-attached discovery-token recovery, exact analysis-SHA worktrees shared by mapper/reviewer, checkout isolation, partial resume and terminal replay, exhaustive zero/error envelopes, action projection, exact-registration ownership, bounded read-only v2 job queries, immutable sequence/high-water cursors, index crash/rebuild fencing, and non-mutating dry-run proof. |
| `wiki_command_test.rb` | `hive wiki` — compile-log writes the generated aggregate, `--check` distinguishes stale vs up-to-date output, invalid subcommands/missing wiki dirs raise usage errors, CLI dispatch reaches the command, and help lists the wiki surface. |
| `tui_smoke_test.rb`, `tui_smoke_charm_test.rb` | PTY-driven `bin/hive tui` smokes — boot, first useful paint with a seeded project, clean `q` exit, horizontal and vertical resize handling, and the startup regression gate (a generous 5s bound that catches a revert to the starved-poll loading grid without flaking; the 10s read_until is the hard gate). |
| `skip_worktree_test.rb` | Verifies hive-state commits on master don't leak into feature worktrees. |
| `bot/pairing_flow_test.rb` | Telegram pairing flow acceptance — empty-allowlist bootstrap with pairing enabled, unauthorized `/start` reply/throttle, owner approval writing global config and approval notice, reaper-delivered approved DM, reload authorization, and unknown/expired code rejection without allowlist mutation. |

Pre-dispatch JSON integration coverage also exercises variant-aware status,
web, pairing, bot, and digest error envelopes, including option-value collisions,
invalid encodings, and `--` terminators that keep later flag-looking positionals
from changing the selected schema. Focused command tests also pin the shared
envelope scaffold's legacy serialization-failure policies, the closed markers
error key set, text-mode durable failure exits, and recursive copy isolation.

`test/integration/implementation_identity_routing_test.rb` drives a real temporary attempt store, task journal, projection, generation change, and status preview without external model calls. It covers Codex routing/status correspondence, restart/config-drift stability, a fenced new owner, and unpinned pi/grok provider defaults. `run_execute_test.rb`, `run_open_pr_test.rb`, and `run_review_test.rb` retain the stage-level fake-launcher coverage.

`test/integration/mixed_agent_model_routing_test.rb` invokes checked-in fake
Codex and Claude binaries for the mixed-provider acceptance configuration,
asserting Codex global ordering and cross-provider non-leakage.
`test/integration/model_routing_surface_test.rb` enumerates the authoritative
registry through the profile/Agent argv seam and pins recognized-stage
fallback plus byte-stable unscoped legacy argv.

## E2E suite (`test/e2e/`)

The e2e layer is documented in [[e2e]]. It remains separate from the default
`rake test` task and can be run directly with:

```bash
bundle exec rake e2e:lib_test
bin/hive-e2e list
bin/hive-e2e run
bin/hive-e2e run --filter incident-regression --json
bin/hive-e2e coverage --match "provider retry" --json
bin/hive-e2e run --coverage workflow.full_pipeline
bin/hive-e2e run --profile release
```

The current scenarios copy `test/e2e/sample-project/` into a per-run sandbox, set `HIVE_HOME` to a run-local directory, and call the real `bin/hive` as a subprocess. A `seed_state` step writes the same zero-history journal state as a canonical task creator, so direct filesystem fixtures exercise current routine-read behavior without a projection sidecar. `SandboxEnv` routes every built-in provider binary (Claude, Codex, Pi, and Grok) to `test/fixtures/fake-claude`, places the checked-in default-deny `gh` shim first on `PATH`, pins the direct `HIVE_GH_BIN` seam, and exposes only Bundler's resolved gem require paths through a protected `RUBYLIB` for every CLI, background, tmux, and replay process. Harness-owned home, dependency, agent, Hive, and GitHub paths cannot be replaced by scenario overrides. No scenario can fall through to a host `gh` or make a real GitHub request. Scenarios that exercise `4-execute` with the default Codex profile must ask the fixture to create a real worktree commit, or execute will correctly stop at `EXECUTE_WAITING reason=no_worktree_changes`. TUI scenarios use private tmux sockets (`hive-e2e-<run-id>`) so they never touch the operator's daily tmux server; teardown captures the final pane, terminates unfinished detached workflow process groups from the run-scoped PID lifecycle log, and then stops tmux before GitHub verification and filesystem evidence capture.

The semantic layer joins `test/e2e/coverage.yml` to each scenario's
`coverage.primary` / `coverage.supporting` metadata. Catalog, parser, runner,
and binary tests pin all-scenario classification, closed maturity/profile
vocabulary, root-confined references, duplicate/unknown mapping rejection,
lexical discovery, JSON/prose parity, required release-gap preflight, unique
primary execution, and the separate versioned `selection.json` companion.
Discovery conforms to `schemas/hive-e2e-coverage.v1.json`; semantic selection
conforms to `schemas/hive-e2e-selection.v1.json` beside the ordinary
`report.json`. Existing list/report v1 payloads and ordinary pattern/tag
execution stay unchanged.

Incident scenarios add stable incident and sibling metadata. Sibling-gated YAML
remains visible in `report.json#scenario_metadata` with `pending: true`, while
its steps and ordinary result row remain absent. CI runs
`bundle exec rake e2e:lib_test` and `bundle exec rake e2e` in a dedicated
pull-request job, uploads the configured `HIVE_E2E_RUNS_DIR` on success or
failure, and feeds the functional job result into the protected
`rake test (Ruby 3.4)` aggregate. That job treats missing enabled results,
duplicate metadata/results, and invalid durations as functional failures. A
separate advisory job downloads the retained report and runs only
the timing mode of `test/e2e/check_incident_budget.rb`, flagging enabled
incidents at or above sixteen seconds (including sandbox bootstrap) or a group
total at or above thirty-six seconds without blocking the merge. Only the timing
step uses `continue-on-error`; the job records the result in its summary and
finishes successfully after an overrun so exact-head CI polling does not treat
the advisory as a functional failure. The #9771
dependency-gate and repository-routing incidents are enabled; four
sibling-gated fixtures remain pending. The incident index and activation rules
live in `test/e2e/scenarios/README.md`.

Command-receipt qualification is split by the authority it can actually prove.
`test/integration/command_receipt_capacity_qualification_test.rb` uses real
SQLite for the physical page ceiling, recovery and measurement entrypoint;
maintenance tests use real transactions and byte snapshots for retention,
read-only preview, pins and batches, with injected ENOSPC explicitly labelled
as an injected fault. Dispatch lifecycle tests use real reopen, competing
process and SIGKILL boundaries, while publication reconciliation uses
deterministic provider observations rather than live GitHub. The current
evidence maps and reproducible commands live in
`docs/implementation/command-receipt-{capacity-qualification,dispatch-reconciliation}.md`
and `docs/implementation/keyed-command-results-proof.md`. The lab settlement
timer is a mechanical lower bound and never stands in for human investigation
throughput.

`durable_attempt_1849_replay.yml` is the ownership acceptance replay. It starts
a foreground develop attachment, makes three provider commits, kills the
temporary caller group, asserts the execute lease remains in the public hot
scan without a daemon, records its ID, releases the provider, and validates the
same successful terminal receipt through `Store#fetch` whether it remains hot
or has moved to permanent proof. Focused attempt unit suites cover claim/expiry races, PID reuse,
framed logs, restart adoption, legacy backfill, dirty capture, and unbounded
successor healing paced by the shared cooldown.

`test/e2e/lib/hive_e2e_binary_test.rb` pins the harness binary contract:
scenario inventory JSON, cleanup JSON, the single-document stdout invariant for
successful `list --json` / `clean --json` calls, unknown-command JSON errors,
missing argument errors, top-level version output, command-local help after
command options (`run --filter tui --help`), leading JSON option normalization
for commands and top-level help/version flags, leading `--json --help run` /
`--json -h run` preserving human command help,
malformed JSON assignment rejection, last-JSON-boolean-wins usage-error mode,
replay path safety, missing, non-executable, symlinked runs-root, and symlinked
replay artifact validation, cleanup retention validation, and the single-dispatch invariant for
successful JSON commands.
The cleanup cases also pin the namespaced
`HIVE_E2E_RUNS_RETAIN_DAYS` / `HIVE_E2E_RUNS_RETAIN_FAILED_DAYS`
defaults and prove the old generic environment names no longer affect deletion.

The install-smoke workflow's `verify-release.sh (end-to-end behavior)` job
runs `packaging/verify-release.sh --version=v0.1.0` against the published
release after the pinned-release existence gate. The script itself requires
`jq` for envelope assertions; CI first uses runner-provided `jq` when present
and only falls back to apt provisioning when missing. If that fallback's
`apt-get update` is blocked by transient `packages.microsoft.com` repository
errors, the workflow disables those Microsoft source files and retries so an
unrelated third-party apt outage does not hide the verifier's actual behavior.
`test/unit/packaging/verify_release_test.rb` also extracts and runs
`release_fetch` against a recording fake curl (token only for exact
`https://github.com/` URLs on curl >= 7.83, never in argv, anonymous retry on
401). It also pins the install workflows and `release.yml`'s `release-finalize` job
to the local authenticated `.github/actions/install-cosign` action (with
checkout before install, install before `Sign checksums`, no
`sigstore/cosign-installer` in any `.github/workflows/*.yml`, and a step-scoped
`GITHUB_TOKEN` on the install download steps), and pins that action's `gh
release download`, its 5-attempt retry, the v2.5.2 SHA-256 digests, and
verify-before-`$GITHUB_PATH` ordering. It pins the safety boundary that
inert per-prefix `systemctl`/`launchctl` stubs enter `PATH` before any installed
Hive command can contact the host's live user service manager. It also pins the
published-release path through `packaging/verify-managed-web-setup.sh`: after
cosign identity and checksum validation, the installed binary must run managed
`hive setup --no-init --yes --json` from the authenticated archive. The release
verifier supplies sandbox-local Ruby/Bundler launchers so the exact candidate
gem wrapper can keep its private `GEM_HOME`/`GEM_PATH` without hiding Bundler
from managed web dependency installation or asset compilation. The release
contract tests require the pre-tag candidate workflow to build and exercise
that archive once, then require the tag workflow to select, download, rehash,
and publish the same manifest-bound bytes without a fallback build. The
packaged-bootstrap integration test
uses a real `git archive HEAD:web`, checks its members against the tracked web
tree, and verifies setup preserves every tracked file's bytes and executable
bit after extraction and asset preparation.

The macOS `launchd service install` CI job keeps its scope on real service
installation mechanics while preserving the web command's readiness contract.
It runs `hive web install --no-bootstrap --json`, requires the versioned
envelope to report a written macOS plist plus an available manager and an
installed/enabled service, and separately verifies the plist and live
`launchctl` registration. Because that job intentionally has no web bundle, it
accepts a nonzero command only when the same envelope reports `inactive` or
`active_not_ready`; a genuinely ready service must still exit zero.

The browser layer lives in the Rails app: `web/test/integration/*` (device-flow auth via the http DI seam, ownerless first-login claim and later non-owner refusal, Board/Grid route and preference rendering, linked archive-retention summaries, lossless project-scoped Archive rendering and expired-task lookup, plain `/health` versus daemon-backed `/health?deep=1`, ideas with bounded uploads, Puma pre-Rack body rejection, task Q&A/actions including Advanced Drop, stale-stage 422, red-task Retry recovery queueing, task artifact ordering/markdown rendering/log layout, bounded oversized task diff rendering, media route streaming/refusal plus captured/skipped/failed Demo gallery rendering, repos questionnaire, Repos SSH-origin normalization, non-directory clone-target refusal, Agents-page binary PTY rendering plus operator-ward login polling, favicon/icon serving, Telegram setup/pairing, and workflow lifecycle preview/receipt/consent flows) and `web/test/system/*` (Capybara + Playwright: Board/Grid switching and saved preference, kanban cards and mobile containment, real Board-to-Archive-to-expired-task navigation, login gate, composer image attach both paths, eight-image/10 MB client bounds, hard-capped batch inspection, batched multipart transport, constant-memory non-decoding attachment chips, staged-File cleanup across true versus Turbo-permanent disconnects, successful response cleanup before permanent-node rendering, failed-submit retention, Turbo Stream live update, status-grid scroll and composer draft preservation across a live broadcast, Q&A round replacement plus typed-answer survival across morph refreshes, both approve outcomes, non-overlapping busy-frame polling, log-tail follow/pause/resume, node-preserving log-frame morph reloads, artifact open-state preservation across broadcast-triggered morphs with live content refresh, real workflow scaffolding, exact-permission managed install review, visible Demo media, and failed-capture banners). Focused model coverage also drives Board workflow grouping, Repository clone, and Task diff subprocesses through nonzero and timed-out outcomes, pinning unknown-stage visibility, negative-PID process-group termination, reaping, operator errors, partial-target removal, and tempfile cleanup. Integration assertions keep Status, Workflows, and Telegram navigation active when the response is rendered by a namespaced resource controller. CI runs the Rails integration/lint, Playwright system, and Playwright golden-path suites as three independent `web-tests` matrix actions on Ubuntu 24.04. The unchanged `Hive web (Rails tests + system)` job is now a fail-closed aggregate over that matrix. Only the browser cells install Playwright; only the golden-path cell installs the root bundle into `vendor/root-bundle`, passes that path as `GOLDEN_E2E_BUNDLE_PATH`, and explicitly runs `web/test/e2e/golden_path_e2e.rb`. The golden-path E2E pins `BUNDLE_GEMFILE`, points `BUNDLE_PATH` at the supplied root bundle, deletes inherited web-bundle deployment/config keys, and preflights the daemon spawn environment with `bundle exec ruby -Ilib bin/hive --version` before starting the foreground daemon, so a broken Bundler/Ruby env fails with the real stderr/stdout instead of a later browser timeout.
The pipeline-flow browser test also pins history restoration: when Turbo moves
the permanent composer after Back or Forward, its project selector is aligned
with the restored `?project=` URL after the render completes.

The golden path's final browser assertion follows the durable `5-open-pr`
stage badge rather than the transient "Ready to open PR" action label, which
an enrolled daemon may replace immediately when it dispatches that stage.

`web/test/test_helper.rb#create_task!` wraps real `Hive::Commands::New`
task creation. Generated task slugs use a 16-bit random suffix, so the helper
retries rare `SlugCollisionError` cases and identifies the created folder by
comparing inbox children before/after the command instead of relying on mtime
ordering. Playwright examples share a process but not project state:
`ApplicationSystemTestCase` stops the subscriber-owned feed, deregisters every
throwaway project through the ordinary Hive registry API so its SQL identity is
retired, clears only the sandbox's canonical `repos/` tree, and resets workflow
descriptor caches before each example. This keeps later refresh assertions
independent of test order and prevents a synthetic fleet accumulated by prior
examples from dominating browser timing. Tests that mutate the filesystem and
expect a Cable refresh first wait for the browser's confirmed subscription.
Browser tests never retain a `.task-row` Capybara element across daemon-driven
Turbo morphs, because reconciliation can detach the row while
Playwright is preparing a click. The system test visits the route from the task
folder it just created; the golden-path E2E resolves the slug from one
current-DOM query and visits that stable route directly. The project-rail test
uses the same discipline for the broadcaster-replaced rail and composer:
button lookup/click and ordered-value reads each happen in one current-DOM
JavaScript turn, so Turbo cannot detach a saved node between lookup and action.
`web/test/system/status_stream_source_test.rb` is the focused status-source
lifecycle suite. It retains the real browser/server pre-confirmation cases:
`DOM teardown waits for Cable confirmation before server unsubscribe` observes
server registration before release and a final zero subscriber count, while
`a detached source has bounded cleanup when confirmation never arrives` proves
transport-before-unsubscribe timeout cleanup. The suite also covers teardown
during current-transport reconnect, one dedicated consumer per application
attempt without changing Turbo's shared consumer, direct first-error identity,
failure-complete and idempotent cleanup, exact-once normal socket close, guarded
`OPEN`/`CONNECTING` fallbacks, DOM warning/recovery, supersession error order,
pending-release failures, failed setup and terminal-disconnect retry, stale
consumer/callback/timer and queued `open`/`reopen` fencing, same-attempt
transport reconnect, persistent synchronous retry failure, immediate
detach/reattach during pending consumer setup, real client-side setup and
partial-registration recovery through `StatusChannel#catch_up`, fresh-attempt
`retry_wait`, and one/two/zero transport bounds across source connection,
supersession, repeated unconfirmed detach/attach, multiple sources, and detach.
It keeps server startup rejection, deferred adapter failure, and detach-before-
retry coverage alongside those owner/attempt cases.

`kanban_board_test.rb` retains version/catch-up and navigation integration:
cancelled-confirmation refresh admission, changing-token one-request
reconciliation, same-URL permanent handoff, cross-URL/history clearing, real
disconnect recovery, and task-page catch-up. Channel and Rails integration
suites continue to own subscriber lease pairing, deferred registration,
rejection recovery, and rendered wiring. Explicit barriers bound waits and
assert exact shared scan counts and first-poller lease rollback rather than
relying on scheduler timing.
Before submitting the
brainstorm answer, it waits for the daemon to classify the
`needs_input` row and for the current `brainstorm.md` mtime second to pass, so
the answer write is strictly newer than the daemon's edit-resume baseline even
on coarse CI filesystems. The production path also depends on
the daemon's internal task projection preserving subsecond task mtimes; otherwise a newer answer
written in the same second as the baseline can be reported as older or equal.

The Hivebox image smoke, its stubbed-Docker unit tests, the release image
jobs, and the Windows PowerShell installer harness were removed with the
Hivebox distribution (ADR-055). `test/unit/packaging/verify_release_test.rb`
now asserts that `release.yml` builds no container image, and
`test/unit/native_web_positioning_test.rb` asserts that no workflow or
maintained entry point routes to the removed Docker packaging.

The live Telegram bot E2E wrapper lives at `test/e2e/tg/run_idea_e2e.sh` and is also opt-in because it uses a real Bot API test token plus a Telethon user session. In default text mode it drives `/idea <nonce>` through the project picker. With `TG_IDEA_MODE=voice`, the wrapper requires the voice fixture and `HIVE_WHISPER_API_KEY`, starts the bot from the current checkout, drives a new voice idea through transcript confirmation/project selection, seeds a temporary `2-brainstorm/<slug>/brainstorm.md` in the scratch project, then sends `/answer <slug>` and answers Q1 with the same voice note. Cleanup resets the scratch state repo to the captured baseline and removes temporary inbox/brainstorm folders.

`test/e2e/lib/hive_e2e_binary_test.rb` is the focused contract suite for the executable itself. It pins `list --json`, `clean --json`, leading JSON option normalization including `--json=true`, duplicate JSON boolean handling where a final false flag chooses prose, malformed `--json=1` / `--json=yes` rejection, error-envelope shapes, help/version handling, leading `--json --help run` / `--json -h run` command-help rendering, replay path validation, missing/non-executable/symlinked runs-root and replay artifact errors (`missing_repro` / `unusable_repro`, exit `78`), and the usage exit-code contract: unknown commands and missing required arguments exit `64` in both human and `--json` modes. Human usage errors are expected to print a `hive-e2e:`-prefixed prose message on stderr.

## Plan-review lifecycle and authenticated route smoke

The focused offline contract is:

```bash
bundle exec ruby -Itest -Ilib test/integration/plan_review_lifecycle_test.rb
bundle exec ruby -Itest -Ilib test/integration/plan_review_action_test.rb
bundle exec ruby -Itest -Ilib test/unit/plan_review/policy_test.rb
bundle exec ruby -Itest -Ilib test/unit/plan_review/orchestrator_test.rb
```

The lifecycle fixture proves transition denial before authority, exactly one
move after current degraded clearance, an external-plan-edit linked rollover,
and an explicit legacy execute adoption receipt. The complete
`test/unit/plan_review/` set covers classifier categories, immutable/CAS state,
stable finding fingerprints, exact-scoped decisions, adapter parsing and
canonical-plan isolation, the Pi host-computed anchor rewrite including its
deferral of unparsable reviewer output to the shared result parser,
model-family independence, bounded retries, one
revision/verification, coverage semantics, and stale transition rejection.
Status integration plus Rails model/integration/system tests pin the same
projection and actions through CLI, operational status, daemon/TUI, and Web.

`test/smoke/plan_review_smoke_test.rb` is excluded from the default suite. Run
it only with explicit paid-provider consent:

```bash
HIVE_LIVE_PLAN_REVIEW=1 rake smoke
```

It resolves the production adversarial route, invokes native Grok Build with
`grok-4.6`, accepts the served `grok-4.6-build` identity, requires schema-valid
completed adversarial coverage and a different-family independence receipt, and
verifies that ambient credential values are absent from retained results. Missing
opt-in, binary, authentication, or capability skips with a diagnostic and is
not evidence.

## Live agent skill resolution smoke

`test/smoke/live_agent_skill_resolution_smoke_test.rb` is excluded from the
offline suite. It requires `HIVE_LIVE_AGENT_SKILLS=1`, a real authenticated
agent binary, and optionally `HIVE_LIVE_AGENT=claude|codex|pi`. Each job copies
only that provider's credential artifact into a disposable config home,
installs `ce-brainstorm` through `hive setup-agents --yes`, reruns the shared
doctor inspector, invokes the provider headlessly, and requires structured
native skill/plugin activation metadata rather than model prose. Production
manifest mappings are separately pinned offline.

This older three-provider smoke proves package installation/resolution only. It
does not prove the canonical Hive operating policy or satisfy the release
gate.

## Exact-artifact Hive operating-skill verification

The release-readiness owner is the trusted aggregate produced before a tag by
`release-candidate.yml`. It requires no provider keys: one exact-SHA candidate
contains the gem, committed source, four-platform skill archive, and managed
web archive; blocking package/web/native/upgrade gates verify those bytes and
the aggregate binds them to its evidence digest. A later explicit tag makes
`release.yml` revalidate that Check/evidence/run/artifact chain and consume the
same gem/skill/web bytes without rebuilding them.
Focused managed-web unit coverage additionally distinguishes ordinary healthy
same-version bootstrap (no work) from explicit `hive web install --force`
(staged dependency/asset reprovision plus rollback-safe activation), pins that
an activation failure restores the previous bundle, and proves the command
forwards force intent into `Hive::Web::AppBundle.ensure!`. It also proves a
refresh restarts an unchanged running service exactly once, does not duplicate
the restart already performed by a unit upgrade, and advertises the mutation
scope in `hive help web`.

`test/smoke/live_hive_operating_skill_smoke_test.rb` is the four-platform
OpenClaw/Claude/Codex/Pi harness. It is disabled by default and skips with a
diagnostic unless `HIVE_LIVE_AGENT_SKILLS=1`, an exact candidate artifact
bundle, the selected native CLI, and its provider credential are present. With
`HIVE_RELEASE_GATE=1`, missing prerequisites are failures rather than skips.
This is an optional authenticated diagnostic and is not a release prerequisite.

The protected `live-agent-skills.yml` workflow can additionally:

1. validate a full SHA reachable from protected `main` and the workflow
   revision loaded from `refs/heads/main`;
2. build one gem, one source archive, and one deterministic four-platform skill
   archive from that candidate;
3. install each native CLI and exact candidate gem in a matrix job, exposing
   the private gem through a self-contained `GEM_HOME`/`GEM_PATH` wrapper that
   clears inherited Ruby/Bundler startup injection while keeping its protected
   environment credential scoped only to the proof step;
4. place the exact platform projection into a disposable 0700 home and require
   structured native discovery/activation: OpenClaw resolves the exact
   `skills info` path, Codex's model-visible prompt inventory names the exact
   `$hive` projection, Pi's RPC inventory exposes the exact `/skill:hive`
   command, and Claude's typed `system/init` event lists `hive` in both its
   loaded skills and `/hive` slash-command inventory (a generic file read is
   insufficient);
5. allow the agent to run only audited `hive status --operational --json` and
   one bounded `hive watch ... --json-lines`; the argv-auditing shim delegates
   both commands to the exact installed candidate binary against a real
   disposable Hive task, then rotates its marker so candidate code must produce
   the initial/transition/final records rather than receiving synthetic JSON;
6. scan unredacted stdout/stderr and retained evidence for credentials, retain
   no model prose, prove private-home cleanup, and upload run-attempt-specific
   seven-day structural evidence;
7. validate all four evidence rows, assemble the candidate/provenance-bound
   private proof, and create a `live-agent-skills` Check Run on the exact SHA.

The separate Workflow Creator cell is a thin adapter over
`WorkflowCreatorLiveSetup` and `WorkflowCreatorLiveRunner`. Offline focused
tests cover exact OpenAI/OpenRouter selection, opposite-provider and tool-child
credential stripping, transport refusal, immutable candidate/OpenClaw closure
admission, native `skills info` path/content proof, SQLite-backed OpenClaw
approval-policy readback, external control-root and separate-Git-dir tamper
refusal, exact operational task binding, authored editorial graph and task
observation, deterministic first-stage execution, typed bootstrap/failure
publication, and runtime tamper detection. The setup fixture copies the host
Ruby into its current-user-owned input closure and seals all generated inputs
under umask `0077`, so strict ownership and writable-input rejection are
independent of toolcache ownership and a runner's ambient umask.
The smoke test contributes only live availability gates and final bundle
assertions. Its authenticated model calls run only through a fresh,
first-attempt owner dispatch and exact-head
authorization; workflow reruns are refused before any credential-bearing job.
The hostile suites and live lane are not normal pull-request CI.

The repository-owned selector and attestation verifier remain covered by
executable fixtures for optional diagnostic runs. They validate workflow/run
identity, all four matrix jobs, one unexpired artifact, and its downloaded
archive digest, but `release.yml` does not query or require that Check Run.

`bundle exec rake smoke` also contains older live Claude workflows and may
incur provider cost. Normal `rake test` remains local and network-free.
`bundle exec rake coverage` uses the same network-free machinery but is
normally owned by hosted CI. Forked custody processes that terminate through
`exit!` explicitly flush sparse, hit-only coverage results before exiting;
the parent retains the complete source inventory used by the 100% line gate.

## Eval suite (`test/eval/`)

The Telegram bot eval harness is opt-in and separate from the default suite:

```bash
bundle exec rake test:eval
bin/hive-eval --scenario s1_status --no-judge --report /tmp/hive-eval.json
```

`test/eval/support/` provides an in-process fake Telegram transport, a programmable status watcher, child-supervisor and dispatch-request captures, a scenario DSL, typed-reason contract assertions, scripted/Codex personas, and a Codex prose judge. Scenario files live under `test/eval/scenarios/` and drive the real `Hive::Bot::Supervisor#process_update` / `#status_tick` entrypoints without changing production bot behavior. Queue-routable bot verbs are captured through the fake `DispatchRequestWriter`, and `Harness#dispatched_commands` lets scenarios assert command intent across both queued and child-spawned dispatch paths.

`bin/hive-eval` is a checkout-local OptionParser wrapper over `rake test:eval`. It accepts only `--scenario NAME`, `--report PATH`, and `--no-judge`; relative report and scenario-root paths resolve against the repository root, independent of the caller's cwd. Invalid options, missing option values, stray positional arguments, missing scenarios, and unsafe scenario names exit `64` before eval runs. Parser-error cleanup may clear only the default `tmp/hive-eval-report.json`; caller-provided report paths are preserved on usage and validation exits. After positional and scenario validation pass, the runner removes the selected report path immediately before invoking `rake test:eval` so valid runs cannot read stale JSON from a previous run. A rejected inherited `RAKEOPT` (dry-run spellings or unparseable values) also clears the default report before its exit `1`, so the pre-run guards cannot strand stale JSON for downstream readers; caller-provided report paths remain untouched until full validation. Unexpected positional-argument errors label the count as `argument` or `arguments`; `--scenario` resolves a basename under the scenario root after stripping an optional `_test` suffix. Slash and backslash path separators get a distinct usage error, and separator-free names still must match `[A-Za-z0-9_-]+` before being joined under `test/eval/scenarios/` or `HIVE_EVAL_SCENARIO_ROOT`. All-scenario runs clear inherited `TEST` and set `HIVE_EVAL_SCENARIOS_ONLY=1` so ambient test selection cannot execute support or unit files. The wrapper also owns `HIVE_EVAL_NO_JUDGE`: it passes `1` only when `--no-judge` is present and otherwise clears any inherited value so caller environment cannot silently disable judges. A missing/unspawnable Bundler command exits `127` with a direct diagnostic. Tests may point `HIVE_EVAL_SCENARIO_ROOT` at a temporary scenario directory for throwaway fixtures.

Successful eval runs write a `hive-eval-report` JSON document with per-scenario assertions/messages/log events, and scenario failures make the wrapper exit non-zero. `ReportStore.write!` neutralizes any symlink or hard link at the report path before writing (unlink, then open with `O_CREAT|O_EXCL|O_NOFOLLOW`) so the report always lands on a fresh regular file and a `--report` path pointing at a link never clobbers the link's target. `--no-judge` is the explicit structural-only mode; otherwise Codex judge/persona calls are real subprocess calls. Scenario `s3_noise` is now a passing daemon-enabled noise regression: ready-to-action rows should not become proactive Telegram alerts when the daemon owns dispatch, and the scenario still asserts no duplicate messages plus the proactive allowlist (`agent_blocked_question`, `fatal_error`). Reporter failure-path coverage no longer relies on a production scenario staying red; `test/eval/support/reporter_test.rb` creates a tmpdir-scoped intentional-failure scenario through `HIVE_EVAL_SCENARIO_ROOT`.

Successful `bin/hive-eval` exits require a per-invocation private report whose
scenario entries match the reporter contract and all report `status: pass`.
Rake dry-run spellings in inherited `RAKEOPT` are rejected before execution,
then `RAKEOPT` is cleared for the child. Only the validated private report is
atomically published to the requested path, preventing concurrent runs from
validating each other's output. Group/world-writable report parents require the
sticky bit, and cleanup warnings cannot replace the intended result status.

## Lint

`bundle exec rubocop` is the lint command. Config in `.rubocop.yml`:

- `TargetRubyVersion: 3.4`
- `Style/StringLiterals: double_quotes`
- `Style/FrozenStringLiteralComment: disabled`
- `Layout/LineLength: max 120`
- `Metrics/MethodLength: max 30`, `Metrics/AbcSize: max 35`, `Metrics/ClassLength: max 200`

Excludes `vendor/**/*`, `tmp/**/*`, `test/fixtures/**/*` (the shell-script fixtures are not Ruby), and `templates/builtins/bench/runtime/**/*`. The benchmark runtime is a synchronized snapshot from hive-bench, where its Ruby files are linted with that repository's canonical RuboCop configuration; Hive must not restyle the packaged copy independently.

Per the user's CLAUDE.md rule: never pass non-Ruby files to rubocop.

## Static Analysis

CI has dedicated `rubocop`, `brakeman`, and `bundler-audit` jobs in
`.github/workflows/ci.yml`. The Brakeman job runs:

```bash
bundle exec brakeman --gemfile web/Gemfile --force --no-pager --quiet --format github --ignore-config config/brakeman.ignore
```

The root scan deliberately reaches both Hive's Ruby libraries and the nested
Rails web application, so it does not use `--path web`. The explicit nested
Gemfile lets Brakeman identify the real Rails version even when its root-app
heuristic stops inferring Rails because the repository contains a top-level
`script/` directory without the legacy `script/rails` launcher. Without
`--gemfile web/Gemfile`, Brakeman 8.0.5 falls back to the non-Erubi template
parser and fails on frozen ERB output instead of completing the security scan.

`config/brakeman.ignore` is the root ignore file for scanner false positives.
Each entry carries a rationale for the trust boundary Brakeman cannot see,
such as argv-form subprocess calls, integer coercion before shell use, or
registry-laundered filesystem paths. Release-candidate artifact construction
and baseline materialization use discrete-argv `Open3.capture3` calls; their
candidate OIDs are validated and their remaining refs and paths are internal
or loaded from the reviewed, digest-pinned catalog, so the associated command
injection findings are recorded as scoped false positives. The old
task-log-path ignore from commit
`83f0a800` is no longer needed: `Tasks::LogsController#show` loads a `Task`
only after registered-project resolution, and moving the bounded path read to
`Task#latest_log` lets Brakeman see no controller file sink. `Task#diff` now
owns the similarly bounded process/tempfile read used by the diff resource,
while focused model coverage pins title/original-idea, canonical
`TaskAction::READY_COMMANDS` verb projection, workflow-specific dispatch, and
the failed/timed-out subprocess cleanup paths. Focused integration
coverage rejects unknown projects and valid-shaped unknown task slugs on the
log route. See [[commands/web]] for the task log-tail surface.

Brakeman still scans the packaged benchmark runtime even though RuboCop defers
its style ownership to hive-bench. Its profile probe, Codex judge, and sqlite
extractor findings are explicitly ignored because all three call
`Open3.capture3` with discrete argv elements; no interpolated value is passed
through a shell. The install-smoke ShellCheck job also scans the packaged shell
scripts. Both hive-bench and Hive's runtime snapshot participate in shell
linting; behavioral changes follow each repository's ownership and require
independent validation. This shared lint surface does not require replacing a
divergent snapshot or porting Hive's legacy-entry cleanup to canonical.

The Hive web task media route also carries a Brakeman file-access ignore. The
route constrains `:filename` to a single PNG/JPEG/GIF component, then
`Task#media_path` requires `File.basename` equality, repeats the extension
check, resolves the real task folder and media directory, refuses a
symlinked `media/` root, and streams only files whose realpath remains below
that media root. `web/test/integration/tasks_test.rb` covers inline streaming,
traversal/extension/missing-file refusal, and symlinked media-root refusal.

Commit `c4e2cab5` adds the current `hive bench submit` Brakeman ignore for
`gh pr create`: `Open3.capture3` is argv-form, and the resolved `9-done` slug
is interpolated only into PR title/body text. The paired source change splits
the extractor's `ruby -I` flag and harness path into separate argv elements.
See [[commands/bench-submit]] for the command surface.

## Persisted benchmark agent shims

Current Hive verification at
[`5eecd4e72b02b3a00a3214110be70ec9d9c28285`](https://github.com/ivankuznetsov/hive/commit/5eecd4e72b02b3a00a3214110be70ec9d9c28285)
on 2026-11-03 uses the actual packaged `hive_stages.sh` and execute-resume
helper in deterministic subprocess fixtures. Only the fixed filesystem roots
(`/work`, `/opt/hb`, `/home/asterio`, `/opt/compound-engineering`, and
`/hive_resume_execute.sh`) are mechanically rebased; a zero-residual guard
checks all copied scripts before subprocesses and before privilege-fixture
chown/chmod. No cleanup, PATH, branch, or exit logic is replaced. Stub Hive
stage actions create valid plan/worktree/capture artifacts and call recording
agent executables under a 20-second caller timeout. Fixtures use `/tmp`
explicitly and canonicalize the resulting temporary root before adaptation,
so a symlinked temporary directory satisfies the caller's canonical-path
precondition. An inherited `TMPDIR` containing a fixed root cannot reintroduce
it during adaptation; the zero-residual guard remains in place. A full-caller
regression also runs beneath a symlinked temporary parent. Pi uses the copied
packaged launcher, preserving its extension and caller arguments.

Run the focused acceptance files with:

```bash
bin/test test/unit/workflows/bench_test.rb test/unit/workflows/bench_agent_shims_test.rb test/integration/bench_workflow_install_test.rb
bash -n templates/builtins/bench/runtime/harness/lib/hive_stages.sh
shellcheck templates/builtins/bench/runtime/harness/lib/hive_stages.sh
```

The final focused run passed 73 tests and 4,004 assertions with no failures,
errors, or skips, including the existing Pi launcher argv and installation
integration tests. A post-commit run of the completed shim file at the linked
revision passed all 21 tests and 3,481 assertions (seed 63509). Regular and
dangling unlink-denial rows ran under an unprivileged effective UID: an
independent absolute-rm probe proved permission
denial, the caller exited 4 without agent calls, and a retry in the same work
directory succeeded after permission repair. Root runners use `setpriv` to
drop to UID/GID 65534; unavailable privilege-drop support fails the test.
Executable denial rows verify direct removal-status handling. A supplementary
source assertion checks for absence probes only after removal, independently
of path-variable spelling; representative regressions cover braced variables,
a hoisted path, and `[`, `[[`, and `test` forms. Validation before removal
remains allowed. Shell syntax and
ShellCheck 0.11.0 passed on the final committed script using the unchanged
install-smoke lint invocation. Locked Ruby style checking passed for the test.
The initial plain-Ruby combined run lacked dependencies for eight neighboring
tests; installing the locked bundle in an ignored worktree-local directory
resolved them. No dependency manifest or lockfile changed.

The review fixes plant PATH-resolved wrappers during plan, develop, and an
agent-backed open-pr action. Cleanup precedes plan continuation and review
after publication as well as develop and review-block entry. Validation and
removal failures emit driver-visible stdout diagnostics and stop with exit 4
before the next agent launches. Tests reject both bin and ancestor symlinks,
preserve external targets, and prove that a Grok failure reports its own path
after successful Codex/Pi removals. A Bash DEBUG observer verifies gh bytes
after repeated cleanup before its legitimate review-setup rewrite. Its
`BASH_ENV` hook installs the observer only in the intended caller and guards
optional controller-bin and expected-gh variables. Direct subprocess tests
exercise inherited child shells and missing variables under `bash -u`. The shared
helper is also executed repeatedly in sealed mode with a symlinked bin to
prove that neither validation nor removal occurs. Each reuse iteration
replants all managed names before invocation.

Historical initial validation at `2b76f330c7` passed 63 tests and 2,729
assertions, with ShellCheck 0.11.0. That test revision predates pre-develop
cleanup. Historical first-review validation at `694e1bc80c` passed 64 tests,
3,066 assertions, no failures, errors, or skips, with inherited `TMPDIR`
containing `/work`. Ruby style and shell syntax checks passed. ShellCheck
was unavailable in that environment. These earlier results describe their
respective snapshots; current acceptance evidence is the linked revision above.

The completed file remains in `HIVE_DEFAULT_TEST_FILES` and exactly one coverage
shard. Its 27.1951-second method-runtime sample in
`test/support/shard_timings.json` was remeasured at the linked final revision
using the repository collector (single focused seed 63509, 21 passing tests,
3,481 assertions, no skips). This replaces the pre-expansion 14.2161-second
sample; it is a scheduling weight, not a latency guarantee. Reproduce it with:

```bash
HIVE_SWEEP_TEST_FILES=test/unit/workflows/bench_agent_shims_test.rb \
  bundle exec ruby script/flake_sweep.rb --seed 63509 --report tmp/bench-shim-timings.json
```

`bin/test --changed --list` reports a shared
runtime change and falls back to offline suites; this leaf fix uses the
explicit focused files above. Runtime installation and snapshot layout are
unchanged, and the installation integration tests passed. No full
suite, coverage run, provider call, or container demonstration is claimed.

Ownership across the divergent scripts is explicit. Canonical revision
`243ef7bb7e2cb3f6ecbe2d5fe3f3ab9c83cff326` was inspected during planning on
2026-11-01; it was not fixed or tested by this Hive execution.

| Behavior / fix | Canonical evidence and ownership | Hive evidence and ownership |
| --- | --- | --- |
| Pi self-resolution on first/reused directories | Unresolved canonical defect; separate follow-up and future full-caller repeatability proof in [[gaps]] | Existing explicit launcher preserved; caller matrix reaches the real-agent sentinel |
| Pi extension and caller argv | Separate repair must preserve both; no passing canonical result claimed | Existing packaged launcher argv test plus caller Pi sentinel assertions |
| Legacy-entry cleanup | No canonical port in this task | Packaged runtime change; first/reuse/preflight/resume/review caller matrix |
| Removal/setup status and unrelated-file preservation | No claim of canonical cleanup parity | Exit 4, distinct diagnostics, actual permission denial, repair/retry, and filesystem assertions |

See [[modules/workflows]] for driver pins and the three-name allowlist's
historical derivation. [[gaps]] separates the canonical defect from accepted
Hive stale-`claude`, stale-`gh`, and unrelated-command limitations. Historical
checks are not current acceptance evidence.

## Hive web Golden-Path E2E

`web/test/e2e/golden_path_e2e.rb` (deliberately not `*_test.rb` — the
default suites skip it; run `cd web && bin/rails test
test/e2e/golden_path_e2e.rb`, ~35s): a real browser drives the full
mother-test path — claim-by-first-login through the REAL device-flow logic
against a stubbed GitHub HTTP seam, an idea composed in the UI, a REAL
`hive daemon` subprocess advancing brainstorm→plan→execute with the
stage-aware fake claude (`web/test/e2e/support/claude`, keyed on cwd
because a daemon launches every stage with the same binary), the Q&A
answered in the browser, ending at the network-free boundary "Ready to
open PR" with a real commit in a real worktree. Failure artifacts (daemon
event log, daemon stdout, daemon PID liveness, HIVE_HOME log inventory,
task files, agent logs) are printed or copied under `/tmp/golden-e2e-debug`.
The final browser wait targets that durable PR-gate result rather than the
transient `execute` badge: a fast daemon may complete execute between two
Turbo renders, while the real worktree commit proves the stage ran.
The fake plan declares its production/test files, a test scenario, and an
explicit rollback, so the real plan-review classifier admits its local
skip-review path. The provider-free golden test therefore cannot accidentally
launch an installed Codex or Grok reviewer.
The first task-page navigation deliberately re-resolves the grid link through
brief row-lookup misses or Playwright "not attached to the DOM" click errors
because Turbo can replace the row while the daemon advances the task from
`1-inbox` to `2-brainstorm`.
The daemon is preflighted with the exact spawn env via `bin/hive --version`
before `Process.spawn`, so CI boot failures surface synchronously. In CI that
env uses `GOLDEN_E2E_BUNDLE_PATH` to force the daemon onto the root bundle
instead of the Rails app's `web/vendor` bundle. After the idea submit, the
test resolves the task slug from a single current-DOM query and visits the task
page directly, avoiding a saved `.task-row` element that Turbo may detach while
the daemon broadcasts grid replacements. Before submitting the brainstorm
answer, it waits for the daemon's `needs_input` classification and for the
current `brainstorm.md` mtime second to pass, avoiding equality with the
daemon's edit-resume baseline on coarse CI filesystems. The ordering gate
accepts either the legacy `child_exited` event or durable ownership's
`attempt_terminal` event before the classification, so both launch paths prove
the same answer window. `status_test.rb` pins
the matching production contract: JSON task `mtime` and `folder_mtime` keep
subsecond precision for the daemon's mtime-to-mtime comparison. The Telegram
leg lives in `test/e2e/tg` (real Bot API, secret-gated) and now asserts the
/start welcome ahead of the idea flow.

Open-PR and finalize pointer-entry tests exercise the shared
`Hive::Stages::Base.worktree_pointer_or_exit` policy. They pin status 1 and the
existing warnings for both a missing `worktree.yml` and a pointer whose
directory has disappeared.

## Web reliability and capture

Focused U5 coverage lives in
`test/unit/web/{status_feed,task_diff,task_target_resolver}_test.rb` and Rails
status/task/model tests. It pins single-flight/latest-good semantics, zero fleet
scans for task-local routes, bounded typed diff failures, and degraded mutation
gates. U6 coverage lives in
`test/unit/web/{source_bundle,browser_bundle,capture_runtime,task_capture}_test.rb`,
`test/unit/artifacts/capture_policy_test.rb`,
`test/unit/commands/web_test.rb`, artifacts-stage tests, and schema validation.
Those tests pin fail-closed classification when the owned worktree evidence is
missing or unreadable, refusal of non-empty unclaimed runtime roots, and
owner-receipt revalidation before cleanup, pinned npm/Chromium cache ownership,
publish-after-teardown task capture, and a production-Rails subprocess proving
the private capture server returns its isolated stylesheet through Propshaft
instead of recording an unstyled page.
The packaged bootstrap and real clean-worktree Playwright capture remain outer
proofs: the former archives committed `HEAD:web`, while the latter needs the
pinned browser binaries and retains task-local media plus its exact-SHA
manifest.

## Task workspace verification

The execute-stage suite includes a real bare-remote lifecycle fixture: it lands
two prerequisite commits on the origin default while the local default remains
stale, then proves list-dependent initialization fetches that updated default,
contains both commits, and leaves the developer's local branch untouched.
The creation integration suite also crosses the real `bin/hive` process
boundary for repeated dependency flags: it validates the JSON envelope and
stderr notice, reads the persisted array, proves byte-stable idempotent replay,
and rejects a malformed later flag without publishing a task. Status integration
keeps JSON, text, and TUI blocker order/stage/gate labels aligned while moving
the prerequisites independently through `9-done`.

The read-only task workspace is verified in layers. Root unit coverage under
`test/unit/task_workspace/` pins strict v1 audit compatibility, closed semantic
v2 schema, workflow-aware primary/applicability projection, descriptor-safe
bounded reads, exact failed/retry session aggregation, usage completeness,
local API-equivalent pricing, correlated-log selection, field provenance,
typed resources, timeline ordering/cursors/noise grouping, dependency bounds,
artifact handling, publication/cache isolation, and the shared builder.
Context provenance, activity reconciliation, direct task-journal folds,
attempt dispatch, UsageDb migration, dependency admission, worktree/Git, and
status/TUI correspondence tests cover their capture and compatibility seams.
`test/integration/task_command_test.rb` proves native v2 output uses the shared
builder, validates against the schema, and contains no absolute project path.

Rails model/integration tests assert authenticated v1/v2/HTML parity, exact
target resolution, workflow-aware primary and evidence applicability, usage
summary/detail wording, raw lifecycle omission, receipt-correlated log loading,
every archived mutation route's read-only boundary, per-panel degradation, signed
timeline pagination, canonical action routes, publication refresh auth/CSRF,
zero remote reads from ordinary page/JSON/broadcast paths, and enabled
binding-backed Q&A on legacy tasks whose execution projection has no checkpoint.
The Playwright
`task_workspace_test.rb` plus existing pipeline and kanban suites exercise
1280x800, 3840x1400, 375x812, and real Chromium 400% device-scale emulation at
an effective 320-CSS-pixel viewport;
keyboard traversal, 24-pixel targets, primary-result hierarchy, collision-safe
heading anchors, outline threshold, contained code/tables,
focus/exact-selection/disclosure/scroll preservation, lazy correlated logs,
morph-owned publication facts, and non-repeating material announcements. The
same real browser route renders list fan-in as scheduling edges and distinguishes
one landed prerequisite's clear edge from a second prerequisite's blocking edge.
Pipeline coverage keeps a typed answer enabled and
intact across a pushed morph while the task workspace remains partial, rejects
an intervention draft when its opaque binding changes between rounds, and unit
coverage separately proves non-answer actions still fail closed.

Web system-test setup stops the shared broadcaster and clears the default
`web-status.json`, archive cache, and pending archive subscriptions before
recreating fixture repositories. Reusing the same registered project path must
not restore a previous example's tasks. `saved_status_test.rb` verifies this
reset boundary while explicit restart scenarios seed their own snapshot stores
after setup and retain persisted-state coverage.

During implementation, run the smallest named files first. Before handoff run
`bundle exec rake test` from the repository root, then the Web application's
complete Rails and system suites plus its lint/security checks. Tests inject
GitHub transports and clocks and use disposable Hive/project roots; they must
not contact a live provider, GitHub account, task store, or usage database.
The packaged-Web bootstrap archives committed `HEAD:web`, so it is reserved
for changes to that packaging boundary rather than ordinary view changes. See
[[modules/task_workspace]].

## Review grant refusal coverage

Review grant CI regressions in `test/unit/review_budget_test.rb` reject
malformed completion escalation proofs and proofs naming a different pass.
`test/unit/stages/review/grant_recovery_test.rb` verifies that a changed HEAD
or dirty worktree blocks pending guardrail recovery before CI, and that
standalone escalation reads find later answers with an unused grant slot.

## Launch-path fixtures

`test/unit/launch_path_fixture_test.rb` pins the public Build and Content
walkthrough fixtures under `docs/fixtures/launch-paths/`. It requires both
paths to preserve their input and stage artifacts, marks every file as a
deterministic replay fixture, rejects provider-completion or measured-time
claims, and checks the published state words against the native web/status
source strings. The fixture suite is structural evidence only; clean live
provider replays and timing remain separate verification gates.

## Proposal tracking verification

Proposal coverage proceeds from independently validated immutable files through
the production task-bound transaction and outward consumers. Focused unit tests
under `test/unit/proposals/` own schemas, redaction/classification, per-file
quarantine, replay, quotas, historical evaluator admission, lifecycle CAS,
lineage, context budgets, and deterministic compilation. Proposal command
coverage also preloads the sibling digest command before exercising quarantined
source-index diagnostics, pinning top-level digest resolution and the
disappearing-index fallback. The unbound source-command test feeds the exact
controller-built worker argv (`hive proposal submit|evaluate TASK ...`) through
`Attempts::Context` task-binding validation and proves a failed worker's exit
status, JSON-less failure, and lost attempt surface through the shared
`CommandDispatch` attach-result policy. Producer tests prove a direct service
retry restores a crash-left malformed receipt before its lookup. CLI, attempt,
activity, GitOps, schema, and llm-wiki tests own the surrounding boundaries.

`test/integration/proposal_tracking_test.rb` drives the curated lifecycle using
the real `Attempts::Entrypoint` and `Attempts::Dispatcher` admission composition,
a committed inbox, ingestor, lifecycle authority, live query, typed context
selector, and pinned compiler. It accepts a review-prompt candidate, rejects a
planning-prompt candidate while retaining positive and negative evaluations,
exercises authority-only `no_evaluation`, links a distinct successor, records
rollback without executing it, and isolates a malformed neighbor. A static
dependency fence over the complete proposal source boundary prevents proposal
code from reaching active skill provisioners, workflow mutation commands, or
workflow-package stores. The lifecycle test also compares every pinned compiler
row with the live normalized projection by identity and digest, and proves
read-only discovery neither imports a pre-feature task journal nor initializes
`proposals/v1`; the first new typed source event does. Source commands run as
the admitted attempt's authenticated worker, and a later command on the same
task outside that worker dispatches a fresh attempt for its own typed subject
instead of reusing the finished one.

```bash
bin/test --changed --list
bin/test --changed
bin/test --all   # broad checkpoint when warranted
```

Wiki-refresh integration separately proves pinned-source, provider-free
proposal-only compilation and one-commit publication. It also covers Unicode
byte comparison, unrelated state-HEAD advancement, and proposal-compiler
quarantine without opening the ordinary refresh circuit. The generated pair is
never used as canonical test input, and no live provider, activation,
publication, deployment, or compensating revert is part of the gate.

## Backlinks

- [[architecture]]
- [[modules/agent]]
- [[modules/task_workspace]]
- [[modules/proposals]] · [[commands/proposal]]
- [[e2e]]
- [[gaps]]

The command-owner guard checks each named cell in shared command-contract tables.
Regression probes delete one cell at a time and reject command-specific contract
prose even when it appears inside the navigation index section.

Active-row reuse regressions in `commands/status_test.rb`,
`dependency_snapshot_test.rb`, and `tui/state_source_test.rb` cover one action
classification per candidate, prepared-folder admission, project-local fallback,
captured invalid-row membership, and matching TUI admission context. Status
tests also preserve retention-boundary and internal archive-index contracts.

## Direct v1 benchmark credential proofs

`test/unit/bench_harness/isolation_exec_test.rb` and `isolation_shell_test.rb`
are default-suite tests of the packaged `IsolationExec`/`hb_isolated` boundary.
They use all three decoy keys and fake auth files, never real logins/provider
commands. Run them with `bin/test` alongside `pipeline_test.rb`.
`test/integration/bench_workflow_install_test.rb` proves fresh runtime bytes and
refresh/revert of an actual pre-declaration runtime fixture, preserving
unrelated state and writing `tmp/bench-credential-refresh-evidence.json`.

`test:bench_isolation_proof` is registered in `HIVE_CI_GATE_TESTS`: its expensive
`isolation_proof_test.rb` is excluded from defaults and all six coverage shards.
Run `bundle exec rake test:bench_isolation_proof`, optionally with
`HB_TEST_BASH_32=/absolute/path/to/bash-3.2`. The named `bench-isolation-proof`
CI job has `ubuntu-24.04`/`macos-15` lanes; macOS requires `/bin/bash` 3.2 and
records `bash --version`. Linux without an override records its local 3.2 skip.
The real Docker decoy matrix checks the three API routes, both OAuth variants
and gate with digest-pinned stock Alpine 3.22.2, using multi-argument
`sh -c` probes. The real Docker matrix requests one CPU so it can run on
hosted runners with fewer CPUs than the eight-CPU fake-Docker fixture.
Daemon unavailability is distinct from image setup failure,
which fails the proof. The owning `harness/CREDENTIAL_ISOLATION.md` documents
the exact image digest and protocol. Canonical hive-bench keeps corresponding
tests under `test/` and owns runtime Ruby style. Only the two isolation files
are synchronized; unrelated pre-existing snapshot divergence stays unchanged.

This contract covers direct `run_all.rb`/`pipeline_run.rb` v1 runs. Packaged v2
`generate.md` → `hive_run.rb` → `HiveDriver`, including `env_args`/`auth_mounts`
and `hive_stages.sh` in-container `auth.json`, is byte-for-byte unaffected.
