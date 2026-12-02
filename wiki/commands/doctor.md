---
title: hive doctor
type: command
source: lib/hive/runtime_control_plane/storage_attributes.rb, lib/hive/runtime_control_plane/inspection_snapshot.rb, skills/hive/, lib/hive/commands/doctor.rb, lib/hive/verify/doctor.rb, lib/hive/agent_skills/{inspector,filesystem_inventory}.rb, lib/hive/agent_skills/adapters/openclaw.rb, lib/hive/skill_check.rb
created: 2026-05-07
updated: 2026-12-05
tags: [command, preflight, skills, hive, openclaw, provisioning, verify]
---

**TLDR**: `hive doctor` is the read-only renderer for Hive's managed-skill
inspector. It always checks Hive's own operating skill for supported Claude,
Codex, and Pi agents, adds capabilities derived from project configuration,
and reads OpenClaw's durable ClawHub provenance without changing it. Durable
filesystem evidence is joined with the real runtime resolver and exact
projection digests; Doctor does not launch supported agent CLIs, because even
nominally read-only upstream commands can initialize user state. `--json` is
the versioned `hive-doctor.v2` contract.
Legacy Claude auth/config, QMD, and deprecated-config checks remain separate rows. Doctor reports filesystem attributes for runtime storage and checks SQLite
integrity when a database exists.

## Usage

```bash
hive doctor
hive doctor --json
```

Run from a Hive-initialized project. Doctor reads installed-package registries,
config, cache paths, canonical manifests, and ClawHub origin/lock metadata. It
does not launch Claude, Codex, Pi, or OpenClaw; invoke install/update commands;
write aliases or skills; or call a model. An absent agent binary is an
`unavailable`, non-blocking row. Legacy dependency checks remain bounded and
separate from managed-agent inventory.

## Runtime control-plane diagnosis

The `runtime/sqlite-storage` row inspects the effective state directory, even
before the database exists. It inspects the database and each present WAL,
SHM and rollback journal separately. JSON includes the aggregate `outcome`
and per-path evidence in `paths`. A missing C flag on btrfs or an inconclusive
probe adds one warning in human and JSON output. It increments
`summary.warnings` and alone leaves the exit code successful. For outcomes,
tool access and the migration procedure, see [runtime storage](runtime.md#runtime-storage-attributes).

The independent `runtime/sqlite` row checks database custody, application ID,
schema, integrity and installation identity. On writable storage doctor checks
a private temporary copy outside the state root, including an existing WAL/SHM
pair. Doctor waits up to half a second for the writer fence, checks source identities
and removes the copy after inspection. A busy fence, changing source, rollback journal or unpaired
sidecar can prevent a consistent inspection. Retry once storage is stable.
Temporary storage failures report an unavailable inspection. An inaccessible
source reports the state root that needs attention. Confirmed read-only mounts use the existing read-only SQLite policy. A storage
warning remains visible alongside a database failure.

The CLI loads the project through the shared `Hive::Config.load` boundary
before constructing the doctor inspector. Unsupported project root keys
therefore stop the command with exit 78 before any QMD, agent, or skill
probe runs and before a success table/JSON report is emitted. The error names
the config path and every unsupported key. During the reviewers migration
window, a valid root-level `reviewers` value is promoted to
`review.reviewers` with a `hive migrate` warning; an invalid promoted value or
a conflict with an already-authored `review.reviewers` still exits 78 before
probes. This is the same configuration boundary other project commands
receive, not a doctor-only check.

## Managed target and health model

`Hive::AgentSkills::TargetResolver` starts with the bundled `hive` capability
for every supported agent, independent of which agents happen to own a stage.
It then derives rows from the effective config,
including `brainstorm`, `plan`, `review.reviewers`, optional browser testing,
ad-hoc reviewers, and enabled patrol reviewers. Manifest-known built-ins are
managed. Native reviewers and custom skills remain visible but never become
setup operations. When a registered agent has no Hive skill resolver (for
example Grok), an unmanaged custom reviewer remains visible as informational
`unavailable` evidence instead of aborting the whole report; Hive leaves that
skill's installation and resolution to the agent's own tooling.

`Hive::AgentSkills::Inspector` uses
`AgentProfiles.lookup(name, cfg: config)`, so project binary overrides match
real stage execution. It honors `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, and
`PI_CODING_AGENT_DIR`, then applies `Hive::SkillCheck`'s project-before-home
resolution rules. A native inventory claim is insufficient when the runtime
resolver cannot load the declared probe.

The Doctor command owns the ordered summary keys and reaches the inspector
through the supported `Hive::AgentSkills.hive_inspector` facade. Direct Ruby
callers may therefore inject a compatible inspector and request the v2 JSON
summary without relying on a previous command or test to have loaded an
internal skillpack class.

In `native`, `inventory_source: "filesystem"`, `commands: []`, and a null
`cli_version` make that evidence boundary explicit. Setup uses live native
inventory only after consent; Doctor intentionally reports durable installed
state without asking an upstream CLI to bootstrap or refresh it.

Health precedence is:

1. `conflicting` — a user-owned alias/source or higher-priority shadow wins;
2. `incompatible` — unsupported package/source or malformed durable inventory;
3. `unavailable` — agent binary absent (visible, non-blocking);
4. `stale` — an older repairable version line;
5. `missing` — package or runtime probe unresolved;
6. `healthy` — compatible native identity and expected runtime path both match.

Every unresolved managed row carries a scoped remediation such as
`hive setup-agents --agent claude --skill ce-brainstorm`. Conflict messages
name the winning path/owner and state that Hive will not replace it.
OpenCode's exact pinned configured-plugin identity is represented as
`configured:<package>` when the plugin has not materialized a stable on-disk
install root yet. Doctor accepts that identity only when it byte-matches the
native inventory's expected package id; arbitrary configured identities still
fail the expected-source check.

For the bundled capability, `expected` carries distribution `bundled`, skill
version, platform invocation (`/hive` for Claude, `$hive` for Codex,
`/skill:hive` for Pi), canonical digest, Hive version, destination, and exact
file digests. The inspector verifies `.hive-skill.json`, all files, safe path
ownership, and native runtime resolution. A missing projection is `missing`,
an intact older Hive-owned projection is `stale`, and modified/foreign content
or unsafe path ancestry is `conflicting`.

## OpenClaw evidence

With no `--agent`/`--skill` filter, doctor also runs the read-only OpenClaw
adapter. It resolves the configured workspace from `openclaw.json`, verifies
the local `hive-cli` ClawHub origin and workspace lock against `SKILL.md`, and
checks canonical projection provenance while allowing ClawHub-owned metadata
files. It never launches `openclaw` or writes the OpenClaw skill directory.

- Missing: `openclaw skills install @ivankuznetsov/hive-cli`
- Stale: `openclaw skills update @ivankuznetsov/hive-cli`
- Conflicting/incompatible: inspect `openclaw skills info hive --json`; Hive
  will not replace foreign content.

## QMD environment boundary

Doctor checks QMD only when the project contains a `.llm-wiki` directory.
For Ruby callers supplying `environment:`, that environment determines both
QMD discovery and the `--version` subprocess. The CLI omits this argument and
keeps the default `environment: ENV`, preserving normal `hive doctor` behavior.

Discovery selects the first eligible candidate in this order:

1. Nonempty `HIVE_QMD_BIN`, if executable, normalized with `File.absolute_path`
   so bare names execute directly instead of searching the parent process's
   `PATH` and `~` is never expanded. This override does not require a regular
   file; a directory can be selected and then produce a launch warning.
2. `qmd` on the supplied `PATH`, using `Hive::InvokedBinary.which`. Missing or
   empty `PATH` searches no directories.
3. `<data-home>/hive/qmd/bin/qmd`.
4. `<HOME>/.local/share/hive/qmd/bin/qmd`.
5. `<prefix>/hive/qmd/bin/qmd`, where the prefix is the stripped first line of
   regular readable file `<data-home>/hive/install-prefix`. A blank first line
   or non-regular sidecar entry contributes no candidate, even if later lines
   are nonempty.

Data home is nonempty supplied `XDG_DATA_HOME`, otherwise nonempty supplied
`HOME` plus `.local/share`. Missing or empty `HOME` omits the separate home
fallback, while a supplied XDG root still supports its managed binary and
sidecar. If both roots are missing or empty, there are no managed candidates
or sidecar lookup. Doctor does not expand `~`, consult the account database,
or turn missing roots into relative paths. Managed and sidecar candidates
must be executable regular files; absent, empty, or non-executable overrides
fall through to the remaining candidates.

The version probe receives only the supplied environment, without inheriting
omitted host variables or changing global `ENV`. Callers must include variables
the selected executable needs, such as `PATH` for Node or interpreter lookup.
The probe retains its 15-second timeout. Missing QMD, nonzero exit, launch
failure, and timeout remain optional warning rows and do not change the exit
code. Human output and the `hive-doctor.v2` JSON contract remain unchanged.

Other Doctor checks retain their own environment boundaries. Auth, managed-skill
inspection, and web checks retain their existing injected-environment contracts.
Default MCP discovery still uses `Dir.home` and global `ENV` to inspect personal
agent configuration and run its listing commands; direct callers can disable
that comparison with `mcp_discover: nil`. Runtime-control-plane checks still
resolve state through global `HIVE_HOME`, `XDG_STATE_HOME`, and `HOME`, with
`HIVE_HOME` taking precedence. Injecting an environment does not isolate those
host-driven checks.

## Project verification and deprecation checks

Before executing a project's `.hive/verify/run info --json` probe,
`Hive::Commands::Doctor` resolves trusted project identity
(`registered_verification_root`): it checks that the target (root checkout,
nested subdirectory, or linked Git worktree confirmed via `git worktree list`)
belongs to a canonical registered project in `Hive::Config.project_for_path`
with a verified `.hive-state/config.yml`. Unregistered clones or paths outside
registered projects omit the `verify/contract` probe and never execute an
untrusted `.hive/verify/run`.

For registered initialized projects, `check_verify_contract` delegates to
`Hive::Verify::Doctor` using the same starting-checkout baseline mutation check
(working-tree file digests, modes, Git index, and `HEAD`, so default
uncommitted `hive verify init` output passes while any mutating `info` probe
fails closed) and emits existing `hive-doctor.v2` `LegacyCheck` row shapes:

- `verify.mode: disabled` → `kind: "dependency"`, `status: "not_applicable"` (exit `0`).
- `verify.mode: auto` with absent adapter (`unconfigured?`) → non-failing `kind: "warning"`, `status: "warning"` pointing to `hive verify init` (exit `0`).
- Valid adapter, docs, and capture-capable producer → `kind: "dependency"`, `status: "present"` (exit `0`).
- Invalid adapter/docs/producer or `verify.mode: required` with absent adapter → failing `kind: "dependency"`, `status: "missing"` (exit `65`).

`check_deprecated_browser_test` emits a non-failing `review/browser_test`
warning row whenever `review.browser_test.enabled: true`, directing operators
to migrate browser journeys to `.hive/verify/features/`. The healthy
`runtime/sqlite` row emits `kind: "dependency"` and `status: "present"` to
match `schemas/hive-doctor.v2.json`.

## Legacy rows and exit codes

Doctor retains these legacy rows: a `claude/auth` warning when the shell
exports `ANTHROPIC_API_KEY` or `CLAUDE_API_KEY` (Hive unsets them before
launching Claude, so Claude bills the subscription, not the API key); a
`claude/config` warning when `.hive-state/config.yml` still sets the retired
`claude.mode` key (`Hive::Config.obsolete_claude_mode_key?`; the value is
ignored and the row tells the operator to delete the line); managed QMD
availability/native ABI failures; an unparseable `config.yml` warning; a
`plan_review/independence` warning when `plan_review.routes.adversarial` is in
the same model family as the plan stage agent (`PlannerIdentity.family`), which
would fail every plan review with `same_model_family`; and
`web/environment` alias warnings; and the MCP rows below. Warning rows never
change the exit code.

MCP rows (`Hive::Mcp::DoctorCheck`, stage `mcp`; see [[modules/mcp]]):

| Label | Kind | When |
|---|---|---|
| `mcp/catalog` | warning | the global config is unreadable, so granted servers are skipped at launch |
| `mcp/inherit` | warning | `mcp.inherit_user` is true (isolation off); other MCP rows are skipped |
| `mcp/isolation` | warning | a role runs an agent Hive cannot isolate (Grok, custom profiles) |
| `mcp/grants` | warning | a role whose agent cannot receive granted servers (Pi, Grok) has a non-empty grant |
| `mcp/login` | warning | an OAuth server is granted to an agent with no saved login; names `hive mcp login` |
| `mcp/env` | warning | a granted server references an env var unset in doctor's environment (name only) |
| `mcp/codex-config` | present | `config.toml` settings Hive carries over on every Codex launch |
| `mcp/personal` | warning | personal servers not in the catalog; names `hive mcp import` |
| `mcp/drift` | warning | a catalog entry changed or disappeared at its source |

The last two compare personal configs through `Hive::Mcp::Discovery`, which runs
`codex mcp list --json` and `opencode debug config`; in-process tests skip that
comparison (`mcp_discover: nil`).
These appear under `checks`, not
`managed_skills`.

| Code | Meaning |
|---:|---|
| 0 | Every available managed target is healthy; unavailable-only rows are non-blocking. |
| 65 | An available target is missing, stale, incompatible, or conflicting, or a required legacy dependency failed. |
| 78 | Effective config or manifest input is invalid. |

## JSON envelope (`hive-doctor.v2`)

```json
{
  "schema": "hive-doctor.v2",
  "schema_version": 2,
  "managed_skills": [
    {
      "kind": "managed_skill",
      "agent": "claude",
      "capability": "ce-brainstorm",
      "health": "missing",
      "expected": {"package": "compound-engineering@compound-engineering-plugin"},
      "native": {"available": true, "package": null},
      "resolution": {"path": null},
      "remediation": "hive setup-agents --agent claude --skill ce-brainstorm"
    }
  ],
  "checks": [],
  "summary": {"managed": {"missing": 1}, "legacy_failures": 0, "warnings": 0}
}
```

`schemas/hive-doctor.v1.json` remains packaged for pinned consumers, but the
command emits v2. The v2 split prevents managed skill evidence from changing
the meaning of old stage/reviewer check rows.

Both the v2 success document and the compact configuration-error document call
`JSON.generate` directly. A serialization failure is not converted into a
text response or fallback JSON document; it propagates as a failed invocation.

## Init integration

After project creation, `hive init` runs this inspector. Interactive init with
actionable available rows offers to delegate to [[commands/setup-agents]]. A
decline, non-TTY run, or JSON run only prints remediation. Unavailable-only
rows do not prompt, and optional setup failure never rolls back the initialized
project.

## Tests

- `test/unit/agent_skills/inspector_test.rb` covers health precedence,
  source/version evidence, shadowing, configured homes/binaries, native setup
  refresh, and filesystem-only Claude/Codex/Pi inventory with zero runner calls.
- `test/unit/agent_skills/openclaw_test.rb` covers filesystem-only ClawHub
  provenance from workspace and managed roots, legacy projection evidence,
  drift, missing binaries/skills, and an always-empty command audit.
- `test/unit/commands/doctor_test.rb` covers human/v2 JSON rendering, legacy
  dependency rows, QMD discovery precedence and missing roots, isolated real
  version probes, default ENV behavior, exact warning diagnostics, auth key
  redaction and control-plane error reporting. QMD and
  auth full-call fixtures run in Ruby children with scratch HOME/HIVE_HOME,
  injected inspectors, and MCP discovery disabled; they preserve coverage
  instrumentation and assert that global ENV remains unchanged.
  `doctor_storage_attributes_test.rb` checks advisory exits, sidecar evidence,
  committed WAL reads and cold-database inspection without source writes.
  `doctor_managed_skills_test.rb` covers managed remediation,
  non-blocking unavailable agents, OpenClaw ownership, and byte-identical homes
  even when every available agent runner would mutate if called.
  `doctor_web_alias_test.rb` also runs independently and covers injected
  inspectors with human and JSON warning output.
- `test/unit/skill_check_test.rb` covers exact Claude `/hive`, Codex `$hive`,
  and Pi `/skill:hive` resolution, escaping, Pi jails, and the write-free
  global npm-root probe.
- `test/integration/init_doctor_preflight_test.rb` covers init delegation and non-mutating flows.
- `test/integration/doctor_config_validation_test.rb` covers shared root-key failures, exit 78, reviewer migration guidance, and the fail-before-probes boundary.

## Backlinks

- [[cli]] · [[commands/init]] · [[commands/verify]] · [[commands/setup-agents]]
- [[modules/agent_profile]] · [[testing]]
