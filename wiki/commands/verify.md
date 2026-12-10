---
title: hive verify
type: command
source: lib/hive/commands/verify.rb, lib/hive/verify.rb, lib/hive/verify/{contract,custody,container_custody,doctor,opt_out,path_resolver,runner,setup,setup_author,setup_manifest,setup_proof,setup_publication,setup_repository,stub_detector,surface_detector}.rb, schemas/hive-verify-{adapter,launch,adapter-doctor,doctor}.v1.json, templates/verify_init_prompt.md.erb
created: 2026-12-05
updated: 2026-12-09
tags: [command, verify, artifacts, sandbox, custody, diagnostics]
---

**TLDR**: `hive verify` owns project-level runtime verification setup and static
contract diagnostics for the `.hive/verify/` and standalone `.verify/` v1
adapter contracts (`hive-verify-*` and `verify-*` schema families).
`hive verify doctor` validates executable ownership/permissions, read-only
`info --json` output against a starting-checkout baseline snapshot, required
cold-agent docs (`SKILL.md`, `features/README.md`), detected surfaces, and a
capture-capable evidence producer without booting the project runtime.
`hive verify init` runs an authoring agent inside an independent-Git,
pre-launch bubblewrap-confined exact-commit checkout, self-proves the proposed
adapter in a second isolated checkout via real `CaptureToolkit`, and publishes
verified files atomically with durable source and `.hive-state` worktree/index
preimages. Both subcommands are local-only (`Hive::Remote::CommandPolicy`).

## Usage

```bash
hive verify doctor [PROJECT_PATH] [--json]
hive verify init [PROJECT_PATH] [--agent NAME] [--force] [--commit] [--json]
```

`PROJECT_PATH` defaults to `Dir.pwd`.

## Options

- `--json` — emits one JSON document on stdout (`hive-verify-doctor` v1 for `hive verify doctor`; structured setup result or error JSON for `hive verify init`).
- `--agent NAME` — (`hive verify init` only) overrides the authoring agent profile (defaults to `execute.agent` or `codex`). Passing `--agent` to `hive verify doctor` fails with exit code `64`.
- `--force` — (`hive verify init` only) permits setup on a dirty working tree (unrelated tracked/untracked edits stay invisible to the confined authoring checkout and untouched on publication). Passing `--force` to `hive verify doctor` fails with exit code `64`.
- `--commit` — (`hive verify init` only) stages and commits strictly the proved verification manifest pathspecs after green self-proof (requires zero unrelated staged files or unmerged entries in the live source index before authoring begins). Passing `--commit` to `hive verify doctor` fails with exit code `64`.

## Behavior

### Project verification contract (`.hive/verify/` and standalone `.verify/`)

Projects adopt verification by shipping an owner-matched, non-symlink,
non-world-writable regular executable at `verify.path` (auto-discovering
`.hive/verify/run` or standalone `agent-verify` `.verify/run` when `verify.path`
is not explicitly configured) alongside regular non-symlink cold-agent
documentation (`SKILL.md`, `features/README.md`, and `features/<journey>.md`).

#### Path resolution & auto-discovery (`Hive::Verify::PathResolver`)

Every Hive command and stage (`hive init`, `hive doctor`, `hive verify doctor`,
`hive verify init`, `3-plan`, `4-execute`, `6-review`, and `7-artifacts`) uses
the same fail-closed path resolver:

1. If `.hive-state/config.yml` explicitly sets `verify.path`, honor that exact
   configured path without guessing.
2. Otherwise, if `.hive/verify/run` exists and `.verify/run` does not, use
   `.hive/verify/run`.
3. Otherwise, if `.verify/run` exists and `.hive/verify/run` does not,
   auto-discover `.verify/run`.
4. Otherwise, if **both** `.hive/verify/run` and `.verify/run` exist, fail
   closed with an ambiguity diagnostic directing the operator to set
   `verify.path` explicitly in `.hive-state/config.yml`.
5. Otherwise (neither exists), stay cleanly unconfigured (defaulting missing
   path diagnostics to `.hive/verify/run`).

#### Dual v1 schema acceptance (`hive-verify-*` and `verify-*`)

`Hive::Verify::Contract` accepts both v1 schema families (`schema_version: 1`)
with identical fields and constraints, while enforcing single-family consistency
within a session (`info` -> `launch` -> `doctor`):

- `info --json` (15s timeout): prints a `hive-verify-adapter` or
  `verify-adapter` v1 document naming `surfaces` (nonempty unique subset of
  `web`, `cli`, `api`, `worker`) and `capabilities` (must contain `launch`,
  `doctor`, `cleanup`; additive lowercase capability strings such as `reset`,
  `restart`, and `fuzz` are accepted under `schema_version: 1`).
- `launch --data-dir <dir> [--port <port>]` (`verify.launch_timeout_sec`,
  default 120s): boots and seeds isolated state into `--data-dir` without
  mutating the frozen source checkout and prints one `hive-verify-launch` or
  `verify-launch` v1 readiness receipt bound to exact `HEAD` `source_sha` (plus
  `port`, optional loopback `base_url`, optional per-launch `instance_id`,
  optional `env`, optional `writable_paths` strictly inside `--data-dir` and
  disjoint from the reserved `<data_dir>/control/` namespace, and optional
  container `resources`). Hive sets both `HIVE_VERIFY_RUN_ID` and
  `VERIFY_RUN_ID` in the adapter environment, and `Hive::Verify::ContainerCustody`
  verifies and reaps containers labelled with `hive.verify.run_id=<run_id>` or
  `verify.run_id=<run_id>` (failing closed if both labels are present and
  disagree).
- `doctor --data-dir <dir> [--port <port>] --json` (30s timeout): read-only
  health check that emits `hive-verify-adapter-doctor` or
  `verify-adapter-doctor` v1 JSON on both healthy (`ok: true`, exit `0`) and
  unhealthy (`ok: false`, exit `1`) runs, proving exact `HEAD` `source_sha`,
  owned port/instance identity, and seeded preconditions when healthy.
- `cleanup --data-dir <dir>` (30s timeout): stops only `launch`-owned resources
  and removes temp state strictly under `--data-dir` without touching proof
  artifacts outside `--data-dir`.
- Optional `restart --data-dir <dir> [--port <port>]`: when `info.capabilities`
  declares `"restart"`, `Hive::Verify::Runner#restart!` invokes the `restart`
  verb (accepting either an updated launch receipt or empty stdout followed by
  `doctor --json`); otherwise it re-invokes `launch` against the same
  `--data-dir`.

### Same-user host execution boundary

Hive executes `.hive/verify/run` verbs host-side (outside producer sandboxes)
with a credential-free allowlisted environment, private `HOME`/`XDG_*`/`TMPDIR`,
bounded output caps, Linux `PR_SET_CHILD_SUBREAPER` process-tree custody
(`Hive::Verify::Custody`), positive listener-ownership verification before
exposing `127.0.0.1:<allocated_port>` to capture, and container custody
(`Hive::Verify::ContainerCustody`). Like `4-execute`, `review.ci.command`, and
`ProjectCaptureProvider`, adapter execution operates under Hive's documented
same-user OS trust boundary — see [docs/permissions.md](../docs/permissions.md).
Operators requiring hard OS-account isolation should run Hive under a dedicated
OS user or VM.

### `hive verify doctor`

Runs static diagnostics via `Hive::Verify::Doctor`:

1. Loads project configuration via `Hive::Config.load`. When `verify.mode` is
   `disabled`, reports `ok: true` with empty `checks` and skips adapter probes.
2. Validates `verify.path` containment, non-symlink ancestry, regular file type,
   owner match (`stat.uid == Process.uid`), non-world-writable mode, and
   executable bit.
3. Executes bounded read-only `info --json` via `Hive::Verify::Runner#info!`
   and validates the `hive-verify-adapter` v1 schema while asserting zero
   checkout mutations against a pre-probe baseline snapshot (working-tree file
   digests, modes, Git index, and `HEAD`). Uncommitted files from a default
   `hive verify init` pass; any probe that mutates tracked, dirty, or untracked
   files fails closed.
4. Validates regular non-symlink `SKILL.md`, `features/README.md`, and
   `features/*.md` documents beneath the verification directory.
5. Validates that `artifacts.evidence.producer.agent` is capture-capable (for
   example `codex` or `pi`; rejects `claude`).
6. Reports deterministic `detected_surfaces` (`Hive::Verify::SurfaceDetector`).

### `hive verify init`

Runs confined setup, isolated self-proof, and recoverable publication via
`Hive::Verify::Setup`:

1. Requires a Git checkout with a valid `HEAD`, an initialized `.hive-state`
   (`hive/state` branch with `config.yml`), a capture-capable
   `artifacts.evidence.producer.agent`, a strict clean working tree including
   untracked files (unless `--force`), and (when `--commit` is set) zero
   unrelated staged files or unmerged entries in the live source index before
   authoring starts.
2. Computes bounded write authority (`Hive::Verify::SetupManifest`): whole-directory
   publication applies only to dedicated verification directories (`.hive/verify/`
   and `.verify/`). When `verify.path` is not explicitly configured and a
   standalone `.verify/run` already exists, `hive verify init` detects it and
   fails closed with guidance rather than duplicating a second harness into
   `.hive/verify/run` (set `verify.path: .verify/run` explicitly to manage
   `.verify/` with `hive verify init`). Custom root-level or shared-directory
   adapters (such as `run` or `bin/run`) never use a shared-directory
   `features/*.md` glob; they bind strictly to individually identified contract
   documents (`verify.path`, previously recorded paths in
   `.hive-state/verify-manifest.json`, and newly claimed contract docs absent
   from `HEAD`, the live worktree, and the live Git index).
3. Authoring (`Hive::Verify::SetupAuthor`) runs the selected agent inside an
   independent-Git exact-commit checkout (zero shared `.git` common dir) with
   pre-launch Linux bubblewrap confinement exposing only read-only `/source`,
   writable `/output`, and a private credential copy — never live edits, live
   `.git`/index, or `.hive-state`. Provider-specific credential paths, runtime
   mounts, permission flags, and isolation flags are delegated to
   `Hive::AgentSupport`. After authoring, Hive verifies the entire author index
   and `HEAD` remain unchanged.
4. Self-proof (`Hive::Verify::SetupProof`) materializes a second fresh
   independent-Git checkout with only the proposed manifest (`HIVE_VERIFY_SELF_PROOF_MANIFEST`),
   validates `Doctor` + `StubDetector` + a surface-accurate negative empty-dir
   `doctor` probe (`ok: false`), runs host-side `launch -> doctor`, drives one
   feature through real `CaptureToolkit` + the configured producer outside
   `--data-dir`, verifies `cleanup` + zero surviving descendants + port/container
   teardown + proof survival + clean proof checkout.
5. Publication (`Hive::Verify::SetupPublication`) serializes under
   `Hive::Lock.with_commit_lock`, rechecks live `head_ref`/`head_sha`,
   verification manifest, config baseline, newly claimed path absence from both
   live worktree and live Git index, and both live source and `.hive-state` Git
   index snapshots. Before writing, it persists durable worktree + index + blob
   preimages for both repos so any interruption or failure restores original
   staging verbatim (preserving partially staged targets and unrelated `--force`
   edits). Proved files remain uncommitted unless `--commit` is passed;
   `verify:` config (and `.hive-state/verify-manifest.json` for custom paths)
   commits atomically on `hive/state`.

### Rollout and downgrade

Verification enforcement applies on the next `7-artifacts` run under the
project's effective `verify.mode` (`auto` default) with no rollout-cohort
grandfathering. Projects migrating incrementally can set `verify.mode: disabled`
or record operator-authored `verify_opt_out: "<reason>"` in `idea.md` or
`plan.md`.

If downgrading to a pre-upgrade Hive binary:

1. Pre-upgrade binaries enforce `validate_project_top_level_keys!` and reject
   the top-level `verify:` block in `.hive-state/config.yml`; remove `verify:`
   only if reverting to a binary that does not recognize it.
2. Pre-upgrade binaries cannot validate `hive-outcome-evidence-current.v2.json`
   pointers. Preserve v2 outcome-evidence directories untouched and let a
   v2-capable binary finish or resume affected tasks rather than rewriting
   `current.json`.

## Examples

```bash
# Validate the verification contract in the current repository
hive verify doctor

# Machine-readable verification readiness report
hive verify doctor /path/to/project --json

# Interview the repository, scaffold .hive/verify/, self-prove, and leave uncommitted
hive verify init

# Re-run setup with an explicit authoring agent and commit proved files
hive verify init --agent codex --commit
```

## Output and schema

`hive verify doctor --json` emits a single `hive-verify-doctor` v1 document
validated against `schemas/hive-verify-doctor.v1.json` (distinct from the live
adapter's `schemas/hive-verify-adapter-doctor.v1.json`):

- Success / failed-check report: `schema: "hive-verify-doctor"`,
  `schema_version: 1`, `ok` (`true` or `false`), `mode`, `path`,
  `detected_surfaces`, `surfaces`, `capabilities`, and `checks` (`[{name, ok, message}]`).
- Config or usage error envelope: `schema: "hive-verify-doctor"`,
  `schema_version: 1`, `ok: false`, `error_class`, `error_kind` (`"config"` or
  `"usage"`), `exit_code`, and `message`.

Pre-dispatch CLI usage-error JSON is declared via
`Hive::CliUsageContracts.declare("verify")` strictly for the `doctor`
subcommand (`hive verify doctor ... --json`); `hive verify init` returns `nil`
from the pre-dispatch resolver so `verify init` errors are never mislabeled as
`hive-verify-doctor`.

`hive verify init --json` emits an unversioned JSON object
(`{"ok": true, "source_sha": "...", "path": "...", "committed": false, "files": [...]}`)
on success, or `{"ok": false, "message": "...", "exit_code": N}` on `Hive::Error`.

Adapter machine contracts (validated by `Hive::Verify::Contract`):
- `schemas/hive-verify-adapter.v1.json` (`info --json`)
- `schemas/hive-verify-launch.v1.json` (`launch`)
- `schemas/hive-verify-adapter-doctor.v1.json` (`doctor --json`)

## Output exceptions

- Unknown `hive verify` subcommands or passing `--agent`/`--force`/`--commit` to
  `hive verify doctor` fail with usage errors (`Hive::UsageError`, exit `64`).
  In JSON mode for `doctor`, stdout receives the `hive-verify-doctor` v1
  `ErrorPayload` (`error_kind: "usage"`); in prose mode stderr prints
  `hive verify doctor: <message>`.
- Missing project directories, invalid `.hive-state/config.yml`, invalid
  `verify:` settings, dirty working trees without `--force`, mid-proof Git/index
  drift, newly claimed path collisions, or non-capture-capable producers fail
  with `Hive::ConfigError` (exit `78`).
- Static contract failures in `hive verify doctor` (missing/unsafe adapter,
  invalid `info --json` schema, checkout mutation during `info`, missing/symlinked
  verification docs, or non-capture-capable producer) emit the complete
  `hive-verify-doctor` report with `ok: false` and exit `65`.
- `hive verify` is strictly local-only (`Hive::Remote::CommandPolicy::LOCAL_ONLY`);
  invoking it under a remote context fails before dispatch. `verify doctor` is
  classified non-mutating; `verify init` is classified mutating.

## Serialization fallback

`hive verify doctor --json` validates and encodes through
`Hive::Artifacts::OutcomeEvidence::Document.generate` (`JSON.generate`) and
`hive verify init --json` calls `JSON.generate` directly. Serialization
failures (`JSON::GeneratorError`) propagate rather than falling back to plain
text or a partial JSON payload.

## Exit codes

| Code | Meaning |
|---:|---|
| `0` | `hive verify doctor` passed (or `verify.mode: disabled`), or `hive verify init` self-proved and published cleanly. |
| `64` | Usage error (`Hive::UsageError`): unknown subcommand, invalid flags, or `init`-only flags passed to `doctor`. |
| `65` | One or more `hive verify doctor` checks failed (`ok: false`). |
| `70` | Runtime/software error during `hive verify init` authoring or self-proof (`Hive::Error`). |
| `78` | Configuration, precondition, confinement, or publication-safety error (`Hive::ConfigError`). |

## Tests

- `test/unit/verify/{contract,custody,doctor,opt_out,path_resolver,runner,setup_author,setup_manifest,setup_proof,setup_publication,surface_detector}_test.rb`
- `test/unit/commands/{verify_doctor,verify_init}_test.rb`
- `test/unit/cli_usage_contracts_test.rb`, `test/unit/remote/command_policy_test.rb`, `test/unit/schema_files_test.rb`
- `test/integration/hive_verify_vertical_proof_test.rb` (`bundle exec rake test:verify_vertical_proof`)

## Backlinks

- [[cli]] · [[commands/init]] · [[commands/doctor]] · [[commands/evidence]]
- [[stages/plan]] · [[stages/execute]] · [[stages/review]] · [[stages/artifacts]]
- [[modules/config]] · [[modules/protected_files]]
