---
title: 3-plan stage
type: stage
source: lib/hive/stages/plan.rb, lib/hive/plan_dependency_adoption.rb, templates/plan_prompt.md.erb
created: 2026-04-25
updated: 2026-12-24
tags: [stage, plan, llm-wiki, ce-plan, critique, dependencies, verify]
---

**TLDR**: Agent reads `brainstorm.md`, runs Hive's configured wiki-first planning skill to generate a structured `plan.md`, and waits for human review/edits via `<!-- WAITING -->` until ready (`<!-- COMPLETE -->`). A readable built-in coding plan then enters the conditional [[modules/plan_review]] substate before execute: `skip`, `standard`, or `mandatory` policy evidence and a current resolution—not the marker alone—authorize `4-execute`. The default planner is agent-aware: Claude uses `/plan`, Codex uses `/llm-wiki:wiki-plan`, and Pi receives `/skill:wiki-plan` after profile formatting.

## Setup

- **State file**: `plan.md`.
- **Prompt**: `templates/plan_prompt.md.erb`, rendered with `project_name`, `task_folder`, `brainstorm_text`, `user_supplied_tag`, and `skill_invocation`. Brainstorm content is wrapped in a nonce-tagged user-supplied block.
- **Skill resolution**: `Hive::Config.stage_skill(cfg, "plan")` picks a project override when present. If the legacy `plan.skill: /plan` alias is used with Codex or Pi, Hive maps it to llm-wiki's canonical `wiki-plan` skill.
- **Agent invocation**: `cwd = task.folder`, `add_dirs = [task.folder]`, `log_label = "plan"`.
- **Budgets**: `cfg["budget_usd"]["plan"]` (default 100), `cfg["timeout_sec"]["plan"]` (default 3600).

## Agent behaviour (per `templates/plan_prompt.md.erb`)

1. If `plan.md` does not exist, use the configured wiki-first planning skill to generate the plan with required sections:
   - `## Overview`
   - `## Requirements Trace`
   - `## Scope Boundaries`
   - `## Implementation Units` (each with goal / files / approach / test scenarios / verification)
   - `## Risks`

   End with `<!-- WAITING -->`.
2. If `plan.md` exists, integrate inline user feedback. End with `<!-- COMPLETE -->` only if no follow-up questions remain; otherwise `<!-- WAITING -->`.

Agent must not modify any file other than `plan.md`. Must not execute code in the project (execution happens in 4-execute).

### Project verification planning and `verify_opt_out` custody

`templates/plan_prompt.md.erb` directs planners to inspect `.hive/verify/` when
present, name concrete user actions plus observable read-back proof (and a
baseline failure reproduction for bug fixes), and include creating or extending
`.hive/verify/` in the same PR whenever a task either introduces a new uncovered
runnable surface (`web`, `cli`, `api`, `worker`) OR introduces enforced runtime
claims on an affected existing surface where `.hive/verify/` is absent or lacks
that surface (respecting document-only tasks under `verify.mode: auto` and
legacy policy under `verify.mode: disabled` or operator `verify_opt_out`).

Operator-authored `verify_opt_out: "<non-empty reason>"` frontmatter in
`idea.md` or `plan.md` is protected against agent tampering: `Stages::Plan`
protects `idea.md` and restores pre-spawn `plan.md` bytes (or initial absence)
if the planner injects, edits, or removes `verify_opt_out`, while
`PlanReview::PlannerRevision#call` and `PlanReview::Orchestrator#promote_candidate!`
enforce verbatim `verify_opt_out` preservation across plan revisions and
promotion. See [[commands/verify]] and [[modules/protected_files]].

Long plans are checkpointed directly in `plan.md`. Before launching the agent,
Hive atomically seeds an empty or marker-only artifact with the five required
section headings and non-terminal placeholders. Existing plan or feedback bytes
always win. The planner must update and refine that checkpoint as it works.
Intermediate checkpoints deliberately contain neither `<!-- WAITING -->` nor
`<!-- COMPLETE -->`; those markers remain terminal stage authority and are
written only after the plan is ready. If a provider stream fails, replacing
`AGENT_WORKING` with `ERROR` preserves the body so the recovery retry begins
from a structured artifact. This is especially important for Pi routes whose
provider can end a long response after substantial reasoning but before the
first tool call.

If planning identifies known prerequisites, the agent writes them as optional
top-level YAML frontmatter using the same declaration shape as task metadata:

```yaml
---
depends_on: api:base-task-260716-abcd
---
```

or, for fan-in:

```yaml
---
depends_on:
  - api:base-task-260716-abcd
  - web:ui-task-260716-ef01
---
```

`meta.yml` remains authoritative. Plan frontmatter is a drift assertion, not a
second scheduling edge: it may be absent even when metadata has a dependency,
but when present it must exactly match metadata after normalization, including
scalar-versus-list shape. Lists are nonempty and flat; a singleton list remains
list policy (`9-done`, project-default base) rather than scalar policy. A
plan-only, mismatched, malformed, or cyclic declaration becomes an admission
error at status/run/forward-approve. Hive does not inspect plan prose for
ordering, and the planner must not edit `meta.yml`.

`Hive::PlanDependencyAdoption.adopt!` copies the plan's declaration into
`meta.yml` when doing so can only add dependencies: metadata has no
`depends_on`, or the plan's declaration is a strict superset of it. References
are compared by target using admission's project rule
(`Dependencies.reference_identity`), so `app:slug` and a bare `slug` in project
`app` are one edge while `web:slug` is not. A plan that omits, replaces,
re-spells, or reorders an existing metadata dependency is never adopted, so
`plan_dependency_mismatch` still stops for a human; a declaration naming the
task itself is never adopted. A scalar edge that grows into a list moves the
task to list policy (`9-done`, project-default base). Admission still resolves
every adopted target and reports `dependency_cycle` or invalid references.

Adoption runs wherever `plan.md` is written: after the initial planner spawn
for a complete plan, and when plan review promotes a revised candidate into
`plan.md` at clearance (before the resolution is published). The second site
closes the hivedev 2026-10-30 failures where a revision introduced or extended
the dependency after the first adoption point. Both use the task observation
the run captured; a missing task, same-path replacement, or deletion between
metadata read and persistence produces a concise stale-task diagnostic and
leaves dependency admission active. Metadata corruption and write failures use
a distinct diagnostic; unexpected programming failures still propagate.

If a daemon stop or killed agent leaves a zero-byte `plan.md`, or a missing `plan.md` after a `plan-*.log` shows the plan agent started, status classifies the row as `Error` with `PLAN_MISSING_OUTPUT` instead of `Needs your input`. A freshly promoted plan folder with no `plan.md` and no plan-run log still remains `Needs your input` because it is valid and runnable. `PLAN_MISSING_OUTPUT` is a synthetic markerless error, so recovery is a direct rerun: `hive plan ... --from 3-plan`; there is no `ERROR` marker to clear.

If the headless planner returns with either a zero exit or an unavailable
captured exit status without replacing Hive's pre-spawn `AGENT_WORKING` marker,
`Hive::Agent` writes
`ERROR reason=agent_exited_without_terminal_marker` with the observed marker
and provider. The plan action therefore fails instead of emitting a successful
stage envelope that a following `develop` call cannot advance. The shared
recovery coordinator retries this error through the same guarded lifecycle as
other persisted agent failures.

When the plan agent writes a recoverable terminal `ERROR`, the daemon's sole
automatic scheduler submits it after the shared cooldown. `RecoveryCoordinator`
persists the generation-bound v5 request before the sole guarded marker
transition and derives
`hive plan <slug> --project <project> --from 3-plan` as the owning workflow
retry. This covers agent loss, provider limits, timeouts, and every other
persisted reason without a stage-specific healer branch, counter, or
clear-then-requeue window.

## Conditional critique substate

After a regular readable `plan.md` exists, `Stages::Plan` captures the planner
provider/model/family/effort and invokes `PlanReview::Orchestrator`. A strict
low-risk plan writes a no-call `skipped` resolution. Standard and mandatory
plans run a disposable `ce-doc-review` whole-document leg, a separately routed
independent adversarial leg, typed finding decisions, at most one revision by
the captured planner, and one verification critique. Reviewer output cannot
write canonical `plan.md`.

`plan-review/current.json` is the authority projection. Its terminal states are
`skipped`, `cleared`, standard-only `degraded_cleared`, or `blocked`; open
gated/manual findings, missing mandatory coverage, stale plan/policy identity,
or corrupt artifacts keep execution disabled. When the planner writes
`<!-- COMPLETE -->` but required critique has not cleared, the stage runner
atomically rewrites that current marker to `<!-- WAITING -->`; direct
`plan-review-run` recovery performs the same reconciliation for older rows.
After clearance, daemon plan approval owns the guarded `WAITING` to `COMPLETE`
transition immediately before develop dispatch. Use `hive plan-review-run
TARGET` for non-authority progress and the freshness-bound `hive plan-review
TARGET ACTION ...` surface for explicit approvals, declines, answers, waivers, raises,
retries, or downgrades.

An operator can decline an open gated finding with a reason and optional
alternative. Each later revision carries that decision. The verifier compares
the revised candidate against the original plan before promotion. An
incompatible alternative parks the review and identifies the conflicting
requirement. Add `Replace DECISION_ID: replacement text` as inline feedback
in `plan.md`, then run the linked-plan command shown under **Required action**.
The stage stays WAITING until it receives that decision-specific replacement.
See [[modules/plan_review]] for the command and receipt format.

## Marker → commit action mapping (`Stages::Plan.action_for`)

| Marker | Commit action |
|--------|---------------|
| `:waiting` | `draft_updated` |
| `:complete` | `complete` |
| `:error` | `error` |

## Tests

- `test/integration/run_plan_test.rb`.
- `test/integration/plan_review_lifecycle_test.rb` and
  `test/unit/plan_review/` pin policy, critique, revision, verification,
  decisions, lineage, and clearance.
- `test/unit/plan_frontmatter_test.rb` and `test/integration/dependency_admission_test.rb` pin structured dependency parsing and plan/metadata drift.
- `test/unit/stages/plan_test.rb` pins dependency adoption (absence, strict superset, qualified/bare equality, never-replace, stale skips); `test/unit/plan_review/orchestrator_test.rb` pins adoption at candidate promotion with the review still current.

## Backlinks

- [[stages/brainstorm]] · [[stages/execute]] · [[stages/artifacts]]
- [[commands/verify]] · [[modules/protected_files]]
- [[modules/agent]] · [[modules/markers]] · [[modules/plan_review]]
- [[state-model]]
