---
title: Plan review
type: module
source: lib/hive/plan_review.rb, lib/hive/plan_review/, lib/hive/commands/plan_review.rb, schemas/hive-plan-review.v1.json
created: 2026-08-12
updated: 2026-12-24
tags: [plan, review, policy, findings, coverage, execution, audit]
---

**TLDR**: Every built-in coding task now has a policy-driven critique substate
inside `3-plan`. A readable `plan.md` is classified as `skip`, `standard`, or
`mandatory`; non-skipped plans receive whole-document and independent
adversarial review, typed findings, and a bounded original-planner
revision/verification loop. Only the freshness-bound `plan-review/current.json`
resolution can authorize `3-plan` to `4-execute`. Markers, generic approval,
`--force`, daemon automation, Web forms, and direct execute entry cannot replace
that authority.

A resolved review (`skipped`, `cleared`, `degraded_cleared`) keeps its verdict
when only reviewer routing changes afterwards; see
[Reviewer routing and resolved reviews](#reviewer-routing-and-resolved-reviews).
An unresolved or blocked review still goes stale on a routing change, and any
verdict-relevant policy change still stales a resolved one.

An implementation returned from `7-artifacts` by the native outcome-evidence
rework command additionally retains that already-used clearance across any
later policy drift. The exact rework receipt and current evidence package must
validate first; the reviewed plan digest, task generation, executable
resolution, and empty blocker set remain mandatory. Raw moves and first-time
plan transitions still require the current verdict-relevant policy.

A pending revised candidate does not make the original canonical plan stale.
Until execution is cleared, freshness accepts either the original digest or the
candidate digest (including recovery after promotion interrupted before final
publication). Neither digest grants execution while the review remains pending.
After clearance, only the final reviewed candidate digest is current; reverting
to the original plan or making an unrelated edit invalidates that clearance.
Re-entry resumes incorporated findings through verification before pausing for
unanswered choices, including legacy records already parked awaiting a decision.
A provider retry keeps its existing deadline. Exhausted verification or missing
attestations remain a repair blocker, retaining unanswered findings; degraded
initial coverage cannot clear a pending choice or unverified candidate.

## Applicability and boundary

The first release applies only when all of these are true:

- the workflow is the built-in `coding` workflow;
- the task remains in `3-plan` when critique is initialized; and
- `plan.md` is a regular, readable UTF-8 file inside the task folder.

There is no tenth workflow stage and no descriptor extension. Custom workflows,
architecture/research/content/bench flows, and coding tasks already beyond plan
project `plan_review: null`. New coding tasks carry
`meta.yml: plan_review_required: true`. Execute entry rejects missing required
review evidence. The existing marker/journal contract still permits a task
without that requirement and without a review root to receive a private
`legacy-execute-adoption.json` receipt; malformed metadata does not qualify.
Hive does not automatically add the requirement to historical tasks. An offline
conversion must preserve metadata and rerun required review rather than invent
approval evidence.

Persisting `plan_review_required: true` is a mandatory, identity-fenced update.
Before creating task-local review storage, the orchestrator validates a retained
directory observation and acquires the task lease without creating the task.
That observed lease claim occurs under short project commit custody, closing
the supported-Drop window before the task-local orchestration lock is entered.
It retains that lifecycle custody through the bounded orchestration lock and
every review-store side effect; the orchestration lock never acquires the
project commit lock. Deletion, a same-path copied replacement, or an unapplied
rewrite raises `InvalidRecord`; stale metadata can never satisfy or bypass the
review gate, and review setup cannot recreate a dropped task.

## Deterministic policy

`Hive::PlanReview::PlanSignals` reads declared files, explicit test scenarios,
rollback/reversibility text, file count/locality, protected-path matches, and
bounded risk text. It never executes project code and rejects symlinks,
traversal, invalid UTF-8, oversized input, and malformed evidence.
Declared-file and test evidence may use repeated Markdown headings or repeated
bold labels such as `**Files:**` and `**Test scenarios:**`. Bold labels may be
list-prefixed or carry their first value inline, and test scenarios may use
ordered or unordered Markdown lists. An unquoted YAML date is valid
frontmatter. Oversized YAML frontmatter remains explicit uncertainty rather
than disappearing, and a recognized literal credential pattern always selects
mandatory review even when nearby prose never says "secret" or "credential".

| Level | Rule | Availability behavior |
|---|---|---|
| `skip` | Every affirmative low-risk predicate is present: bounded declared files in one local component, an explicit test path/scenario, explicit rollback, and no mandatory signal. | Writes policy and resolution evidence; invokes no reviewer. |
| `standard` | Default for ordinary, incomplete, or uncertain evidence. | Retries transient failures within the configured bound. Core success plus optional loss becomes `degraded_cleared(partial_coverage)`; bounded core unavailability becomes `degraded_cleared(review_unavailable|terminal_failure)`. |
| `mandatory` | Authentication/secrets/permissions, destructive data/schema work, public compatibility, concurrency/recovery/ownership, deployment/release/supply-chain, or a configured protected path. | Missing, failed, unsupported, timed-out, or non-independent required coverage blocks until an exact operator waiver or mandatory downgrade is recorded. |

Project and coding-workflow minimums plus `hive plan --review-level standard|mandatory`
are raise-only. A lower mandatory level can come only from a current audited
`downgrade-level` decision. The policy fingerprint covers classifier version,
normalized policy settings (including reviewer routing), extracted evidence,
and every level source.

### Reviewer routing and resolved reviews

`Policy.policy_affecting_config` has two parts. The verdict-relevant part is
what a review must establish: `classifier_version`, `minimum_level`,
`coding.minimum_level`, `skip`, `protected_paths`, `coverage`, `adapter`, and
the adapter-contract version. The reviewer-routing part
(`Policy.reviewer_routing`) is who reviews: `reviewers`, `routes` (minus
`planner_revision_fallback`), and the review model routing
(`models.plan_review*`). Each policy artifact records the combined
`configuration_fingerprint` and, since 2026-11-20, the plain
`reviewer_routing` it was computed from.

`Policy.configuration_current?` decides freshness for both the transition
guard and the orchestrator:

- An unresolved or blocked review compares the whole configuration. A
  routing change still restarts it, so a corrected route un-stales an
  `unsupported` capability block instead of replaying it.
- A resolved review is compared with its own recorded routing put back
  (`Policy.with_reviewer_routing`), so only verdict-relevant drift can make it
  stale. The orchestrator applies the same rule to the policy fingerprint
  (`policy_identity_current?`), so a cleared review in `3-plan` is reused
  rather than rekeyed when only routes move.

Legacy policy artifacts (no `reviewer_routing`) are handled by
`Policy.legacy_reviewer_routing`. It rebuilds the routing from the review's own
route receipts, because a reviewer receipt's `requested` is the configured row
it ran (`agent` recorded as `provider`). A role without a receipt keeps today's
row. The rebuild counts only when it reproduces the recorded digest exactly,
so a wrong rebuild leaves the review stale as before. Upgrading Hive alone
never stales a legacy review, because the combined digest is unchanged.

Observed on todero, 2026-11-20. With Muse and Codex out of quota, the operator
moved `plan_review.routes.primary`/`verification` from Muse to Grok (the
adversary had already moved from Codex to Claude). Two tasks whose reviews had
cleared and were already executing were then refused at execute entry with
`plan review policy changed after resolution`. Reverting the reroute would
have staled every review cleared under the temporary routes. Both legacy
records rebuild exactly from their receipts, so after the fix their execute
retry passes the guard.

A consequence is that `hive plan-review TASK restart` (stale reviews only) no
longer applies to a resolved review whose routing alone changed. Re-reviewing
it with the new reviewers needs a plan edit or a verdict-relevant policy
change, such as a raised review level.

## Reviewer and routing contract

`Hive::PlanReview::Adapters::Base` owns a provider-neutral request/result
contract. The shared `DisposableWorktree` creates a detached Git checkout for
both `CeDocReview` and original-planner revisions. `CeDocReview` replaces that
checkout's `plan.md` with the redacted immutable review input and invokes the
configured `ce-doc-review` capability for the primary
whole-document/specialist leg. The adversarial leg uses a separate prompt and
route. Neither reviewer can publish canonical `plan.md`; malformed or free-form
output has no clearance authority.

The committed capability manifest exposes `ce-doc-review` through every
Compound Engineering host Hive can route here, including OpenCode's native
plugin configuration. Capability probing uses the same project profile
as the reviewer launch, so `agents.opencode.plugins` is visible even when the
ambient OpenCode configuration does not contain the plugin. Provider selection
therefore cannot pass configuration and runtime probing only to fail later
because the review skill contract omitted or ignored that supported host.

Primary and adversarial result prompts spell out the machine-only fields that
are easy for a natural-language reviewer to misread: `selected_lenses` uses
snake_case identifiers and `residual_evidence` stays empty until disposition
verification. A malformed reviewer result is retryable within the existing
bounded attempt budget; plan or snapshot mutation remains terminal. The
adapter-contract version participates in the policy fingerprint, so shipping a
corrected prompt/parser contract gives an unchanged plan a fresh review instead
of replaying a verdict Hive never successfully parsed.

The disposable revision workspace starts with a controller-owned, non-terminal
copy of the immutable input plan. Long-form planners edit that checkpoint in
place instead of holding a replacement document until their first full write.
Only a candidate ending in `<!-- COMPLETE -->` is accepted or salvaged, so the
seed can preserve useful progress without authorizing an unchanged revision.

Reviewers run from that disposable checkout with search, shell, and network access so
they can verify a plan against code, wiki context, history, and referenced
contracts instead of checking only the document against itself. Codex and Grok
retain their native workspace-write sandboxes; Claude receives exact file-tool
scope; Pi may run directly because every provider is structurally separated
from the live checkout. The adapter result is copied back only through Hive's
validated output path, and the live plan-review records remain under
ArtifactFirewall detection and restore. One manifest captures the entire
authority history; its default bound is 128 and this explicit consumer widens
it only to the exact inventory, subject to the hard 4096-entry ceiling.
Hive's review-session journal, derived projection, and bounded projection
checkpoint are excluded only from this review-time manifest because the
controller updates all three while the provider is running. Canonical
`plan.md`, task metadata, and every existing plan-review record remain anchored.
Historical checkpoint false positives do not trigger automatic contract repair.
Current custody failures retain their normal diagnostics and guarded recovery
requirements.

The default adversarial request is native Grok Build, model `grok-4.6`, effort
`high`. Every route records requested and actual provider, model, model family,
effort, native launcher, capability result, outcome, attempt, retry time, and
independence result. Route receipts retain the preferred request plus every
probe attempt even when a later fallback is selected. Resolution continues
past present same-family or unknown-family candidates in search of a configured
attested different-family fallback. A fallback satisfies adversarial coverage only when both
families are known and the actual reviewer family differs from the captured
planner family. Same-family or unknown-family output remains evidence but its
adversarial coverage row is forced to `failed`.

Adapter outcomes are closed: `success`, `partial_coverage`, `unsupported`,
`provider_limit`, `timeout`, `retryable_failure`, and `terminal_failure`.
The descriptive `selected_lenses` metadata accepts lowercase names that begin
with a letter and then use letters, digits, hyphens, or underscores, up to 64
characters. The primary, adversarial, and verification prompts publish that
same grammar. Natural specialist names such as `product-lens` therefore remain
valid without weakening the stricter machine-owned coverage-name contract or
discarding otherwise valid findings and coverage. Historical parser, model and
checkpoint repair resets have been removed. Current invalid results retain
their normal diagnostics; offline conversion may choose to
rerun review. A coverage-entry rejection names the entry index and the
offending key or value, and the request-only keys Hive puts on its own coverage
rows (`fingerprint`, `decision_id`) are dropped when a reviewer echoes them.
When the result parser refuses an attempt's output, the raw bytes are kept
beside the attempt as `attempts/<attempt>/rejected-output.md` (redacted, first
64 KiB, with the parse error) and referenced from the projection artifacts as
`<role>_rejected_output_<attempt>`. Three consecutive parser rejections of one
role with the same diagnostic (`Orchestrator::REJECTED_OUTPUT_LIMIT`, equal to
the owner-command `REPEATED_FAILURE_LIMIT`) stop automatic attempts: the review
blocks with an operator-owned `reviewer_output_rejected` blocker whose
diagnostic names the parse error, latest attempt, and rejected-output path.
Automatic series resets do not break the count; an operator `retry` or
`request-review` reset does. `TaskAction` classifies that block as
`plan_review_unsupported` (needs repair, no automatic command). Initial legs require empty `residual_evidence`; only disposition
verification may emit verified fingerprint attestations there.
`unsupported` is stable and consumes no transient retry. A `provider_limit`
outcome also consumes no transient retry (`attempts_in_current_run` skips it):
the orchestrator overwrites its `retry_at` with `clock +
AgentLimit.retry_cooldown_sec` (hourly by default), ignoring any
provider-announced reset, so a quota wall keeps the leg `retry_scheduled` and
re-tries every hour instead of exhausting the series or blocking verification
(operator decision, 2026-11-14; a weekly limit can be days away). Timeouts and
retryable failures preserve retry metadata and use at most one
initial attempt plus `plan_review.attempts.max_transient` retries in one
attempt series for primary, adversarial, verification, and original-planner
revision legs. Exhausting a mandatory primary or adversarial series, or any
transient planner-revision series, persists a recovery reset instead of
terminalizing the provider outage. The daemon opens the next series after a
deterministic five-minute exponential cooldown capped at 24 hours; exact legacy
blocked records produced by the old exhaustion behavior enter the same recovery
path. Standard review degradation and the verification transient bound are
unchanged. The separate cap on successful planner-revision rounds still fences
plans whose defects survive repeated revisions. Provider-route
exceptions are normalized into those durable attempt outcomes rather than
escaping before retry evidence is written. Missing retry hints receive bounded
exponential delay with deterministic jitter rather than a hot retry loop.
An unsupported mandatory route is probed cheaply before another expensive
review. Required legs recover independently: a successful primary receipt is
retained when the adversarial route is unavailable, and only the unsupported
leg is reset. Three unchanged capability observations may run immediately;
after that the projection remains non-terminal as `retry_scheduled` on a
five-minute cooldown. Repeated misses replace one rolling capability receipt
per role; they do not copy the plan, create immutable attempt directories, or
grow the route array. A normal immutable review attempt is materialized only
after the launcher and adapter capability probes report present. Each due
daemon pass probes again, so installing a skill, repairing a binary, or changing
a route heals the same review lineage without an operator request or a new plan
generation. Legacy `blocked` projections
whose latest primary or adversarial route is explicitly `unsupported` classify
as `plan_reviewing` once under the new code and enter the same paced recovery;
configuration-only blocks without an attempted route remain operator-owned. A
changed probe resets the stable-observation series and permits a new reviewer
launch. Historical served-model identity repair is not performed automatically.
A successful adversarial attempt whose independence failed with `reviewer_family_unknown`
can be rerun through `request-review`. This appends a normal recovery reset,
preserves the successful primary leg and historical evidence, and requires the
new attempt to earn independent coverage. It does not waive coverage or retry
same-family reviews.

Claude reviewer identity comes from the main conversation's init, assistant,
or message-start events, ignoring events with `parent_tool_use_id`. Aggregate
`modelUsage` can include subagents and cannot identify the reviewer by key order.
An explicit main-agent identity takes precedence over usage; ambiguous usage
without identity stays unknown instead of borrowing the configured model.

Antigravity reports its selected model in the initial stream event. The
adversarial review requires a matching observed model and family. For example,
a Gemini Neon XHigh review can establish independence from an OpenAI planner.
Antigravity planners also need an observed model. Hive treats an older planner
receipt with a conflicting model and family as unverified.
Each metered review attempt stores its token counts alongside the actual route
in the immutable receipt. Parser-rejected reviews retain the same accounting.
If a runner supplies malformed optional usage, Hive omits it while preserving
the review outcome.

Planner authority capture is provider-scoped too. A Codex-authored plan never
inherits `claude.model` or `claude.effort` when its own plan route is unpinned;
the durable identity records provider-default sentinels instead. Historical
records with an impossible provider/model pair are not rewritten or retried by
a one-time identity repair. Offline conversion can choose to rerun planning and
review under a valid current identity; ordinary provider retries remain active.

## Convergence defaults (2026-11-03)

- **Adversarial lens is level-gated.** `plan_review.adversarial_min_level` (default `mandatory`, or `standard`, or `off` to disable it at every level) decides whether a new review requests adversarial coverage and runs the adversarial leg. Below that level the review needs only whole-document coverage. `Orchestrator#initial_roles` derives the legs from the record's own coverage, so a review created before this change keeps the adversarial leg it requested. Two operator authority actions end that leg (2026-11-23): `waive-coverage adversarial`, and a `downgrade-level` that takes the review below `adversarial_min_level`. Before this, both were recorded but the review kept probing the missing adversarial family and stayed in its capability wait (`retry_scheduled`, "restore reviewer capability"), for example in a container without Grok.
- **Revision rounds per level.** `plan_review.max_revision_rounds` (default `standard: 1`, `mandatory: 3`) replaces the fixed `MAX_VERIFICATION_REVISION_ROUNDS` budget for the record's effective level; operator decisions still earn one extra round.
- **Evidence gates stay out of requirements.** The planner prompt now places CI signoff, exact-commit checks and acceptance re-runs in a `## Definition of Done` section rather than `## Requirements Trace`, because as requirements every fix commit re-triggers them in code review.
- Neither key is part of `Policy.configuration_fingerprint`, so changing them does not invalidate in-flight reviews.

## Findings, revision, and verification

Findings have stable semantic fingerprints, anchored evidence, risk, and one
of four classes:

- `safe_auto`: accepted automatically, but only the original planner may
  incorporate it;
- `gated_auto`: requires an exact operator approval or an exact current scoped
  approval-policy receipt;
- `manual`: requires an answer, then planner incorporation and verification;
- `fyi`: retained as non-blocking evidence.

The primary and adversarial prompts classify by decision authority rather than
severity. That prompt-level taxonomy is authoritative for the final Hive JSON,
even when primary review invokes a skill with a different internal routing
rubric. A correction that follows from already-authorized requirements or repository
conventions is `safe_auto`, including high-risk security and recovery fixes;
`gated_auto` is reserved for a clear correction that exceeds existing authorization across a material
approval boundary. `manual` is reserved for a choice the existing contract and
repository patterns cannot safely determine when the alternatives materially
change product scope, authority or trust, privacy or compliance, risk
acceptance, irreversible external effects, or architectural direction. Merely
needing to choose, decide, specify, or add detail does not make a finding
manual.

Before an open `gated_auto` or `manual` finding can stop the workflow, a
`decision_triage` pass reconciles its claimed approval boundary against the plan
and repository. It runs on the optional `plan_review.routes.decision_triage` row
(agent, model, family, effort, route) when the project configures one, and on the
verification route otherwise, in the existing read-only reviewer workspace with
the typed result envelope. A configured triage row is part of reviewer routing:
changing it rekeys an unresolved review but not a resolved one. Its model-routing
identity stays `plan_review_verification`. Each disposition must
account for its exact source fingerprints; the set must cover every supplied
finding exactly once. Duplicate concerns may share one disposition. A retained
human gate must name the unresolved or exceeded contract clause, the material
change, and at least two alternatives. High severity or merely touching a
security, compatibility, migration, or architecture area is insufficient.

The controller retains original findings as resolved historical entries and
adds the consolidated dispositions as open findings. Attempt results and a
versioned, fingerprint-bound application receipt are immutable artifacts;
triage does not write approvals, answers, waivers, or clearance. Automatic
dispositions still require original-planner incorporation and verification.
Missing or malformed source accounting retries through the adapter contract,
then becomes a recoverable reviewer repair block after the configured bound;
provider outages use the existing bounded attempt series and cooldown. Each
attempt binds the exact source fingerprints it received. A completed result
can be applied after a crash without another provider call when that set still
matches; an intervening operator decision causes a fresh assessment of the
remaining findings and preserves the recorded decision.
Existing `awaiting_decision` records with unassessed findings become runnable
through `TaskAction`; a completed assessment is not repeated on each tick.
New verification findings pass through the same reconciliation boundary,
together with still-unanswered gates so recurring concerns can be consolidated.
Approved or answered findings remain outside that reassessment.

Planner revisions are batched behind operator decisions (2026-11-18). While
any `gated_auto` or `manual` finding is still open, the orchestrator launches no
revision, even when other findings are already accepted. It parks in
`awaiting_decision` with the next open finding as `required_action`. Once the
last decision lands, one revision integrates every accepted finding together:
operator approvals, declines and answers, auto-accepted `safe_auto` fixes, and
policy-approved gates. Previously each decision started its own round. Two
gates open at once could then spend the operator-decision round on the first
approval and block the second with `revision_round_limit`, even though the
operator had answered everything (todero, 2026-11-16).

The resume path and the verification follow-up apply the same rule. A
verifier that reopens a safe residual and also raises a new gate parks the
review rather than revising the residual alone. Incorporated findings whose
candidate still awaits verification are verified before the review parks,
because verification spends no round. That case only arises for records an
older build revised mid-decision. The verifier still receives any open choices
separately. The candidate remains an internal artifact; it cannot authorize
execution or replace the canonical plan while any required decision remains.
The successful revision-round cap also applies to re-entry from
`awaiting_decision`.

Deferral has costs. Safe fixes are no longer incorporated and verified while
the operator is deciding, so the operator decides against a plan without them.
Their verification findings also surface only after the last decision. In
return, no automatic default is written into a candidate before the choice
it might contradict is made, and safe fixes no longer use up rounds separately
from the decisions.

The fingerprint binds classification, risk, source, and exact plan evidence,
but deliberately excludes model-authored title, description, and excerpt
prose. The adapter verifies each `plan.md` line range and its normalized
line-range SHA-256 against the immutable reviewed snapshot before the finding
can affect revision or approval policy.

Accepted findings are batched into a `PlannerRevision` call using the captured
planner provider/model/family/effort. The planner runs in the same shared
detached-worktree boundary as reviewers, including for Codex providers that
refuse a non-Git temporary directory. Each call writes one immutable,
digest-named `candidate-plan-<sha256>.md`. Its ArtifactFirewall custody is
passed into the shared agent launcher, so the protected snapshot surrounds only the untrusted
provider process. Hive's own durable session-start/session-finish writes to
`task-journal.jsonl` occur outside that interval;
they cannot be misclassified as planner tampering, while provider writes to
the same anchors still fail closed and are restored. A launcher that returns
success without invoking the supplied custody is rejected. Hive then runs a
disposition/regression verification leg. A custody-verified, bounded candidate
ending in the exact `COMPLETE` marker remains authoritative completion evidence
when a provider's terminal telemetry is malformed or truncated. Missing,
non-terminal, oversized, invalid, or tampered candidates still fail closed.
Planner-revision attempt receipts carry the result-adjudication contract
version. Every exhausted transient series opens another bounded series after
the shared widening cooldown, so a recovered planner route resumes the same
review lineage without an operator manufacturing a linked plan generation or
raising global attempt capacity. The task-action classifier also exposes the
exact planner-owned transient blocks written by older builds as
`plan_reviewing`, allowing the daemon to migrate them into paced recovery.
Stale-contract records retain their versioned adjudication reset. Invalid
candidate results and other terminal planner outcomes remain blocked and
operator-owned.

Projects may configure the optional operational
`plan_review.routes.planner_revision_fallback` route. Hive still tries the
captured planner first; after a transient revision failure it uses the fallback
for subsequent attempts in the same lineage, including later cooled series.
The fallback is deliberately excluded from the reviewer-policy fingerprint so
recovery preserves all finding decisions. It has no authority to change review
routes or verdicts: each revision receipt names both the original planner
authority and the effective fallback route, while reviewer-route changes still
rekey an unresolved review (a resolved one keeps its verdict; see
[Reviewer routing and resolved reviews](#reviewer-routing-and-resolved-reviews)).

Each accepted finding
requires explicit fingerprint-bound verification evidence; absence from a
generic critique does not verify it. A
remaining or newly discovered actionable finding is reopened in the same
lineage. Existing decisions remain bound to the same fingerprint, new gated
findings consume any exact current approval policy immediately, and the daemon
receives a runnable `revising` state. The next planner pass uses the latest
candidate as its input rather than discarding earlier incorporated work. Hive
permits at most three successful planner-revision rounds; the cap is enforced
again at every orchestration entry, so an external `advance!` call cannot
restart a capped verification loop. A repeatedly unresolved defect then blocks
instead of looping forever. One extra round (`OPERATOR_DECISION_ROUNDS`) is available only
when the accepted findings include an operator decision (an approved or declined
`gated_auto` finding or an answered gated or manual finding). Safe fixes can spend the three
rounds before the operator decides, and without this round every late decision
forced a new linked plan whose fresh review restarted the cycle. The ceiling
stays fixed at four, and safe-only residue still blocks at three. Open gated
or manual findings count toward that round too, because the batched revision
cannot run until they are decided. A review at the base budget therefore waits
for them instead of blocking on its safe residue. One that has already used
the extra round blocks, even with a choice still open. Both the resume path
and the verification follow-up use one fence (`revision_round_limit_block`).

A `revision_round_limit` block's `required_action` names the way forward:
`start a new linked plan: hive run <slug> --project <project> (operator
decisions carry forward)`. The project is the task's project directory name,
which is the name `hive init` registers. The operational reason repeats it,
because the row's only operational action is `workflow.close_with_evidence`.
No routine replan action was added. `workflow.advance` is daemon-admissible,
and an automatic replan would restart the linked-plan loop this round exists
to prevent.

Re-running the plan stage on a plan that is already COMPLETE, and whose review
has cleared and is still current (`TransitionGuard.freshness`), is a no-op
that returns `complete`. It does not respawn the planner. `hive develop` is
the move forward from there. Previously the re-run edited `plan.md`, which
staled the cleared review and opened a fresh review cycle. A verified candidate
is atomically promoted to canonical `plan.md` under the task mutation lock
immediately before its matching terminal resolution is published under that
same lock.

A successful verifier result with no contrary finding but an incomplete set of
fingerprint-bound evidence rows is treated as an incomplete transient attempt,
not immediately cached as a terminal plan verdict. Hive preserves the evidence
already returned, resets only the verification route, and asks the next attempt
only about dispositions still lacking attestations. This recovery is bounded by
`plan_review.attempts.max_transient`; exhaustion still blocks. A verifier that
returns an actual finding never enters this retry path and remains blocking.

## Durable identity and artifacts

Each task owns an owner-private `plan-review/` tree:

```text
plan-review/
  current.json
  level.json                         # present only after a run-level raise
  reviews/<review-id>/
    manifest.json
    policy-<policy-fingerprint>.json
    attempts/<attempt-id>/
      input-plan.md
      result.json
      coverage.json
      route-receipt.json
    decisions/<target>/<decision-id>.json
    candidate-plan-<sha256>.md       # one immutable artifact per revision round
    resolution-v<projection-version>.json
```

Attempt, decision, policy, candidate, and resolution artifacts are immutable,
content-addressed from `current.json`, redacted before publication, and checked
for regular-file type, confinement, byte size, and SHA-256 digest on every
authority-bearing read. Current projection publication is version-CAS under a
task-local lock. A late result is retained but cannot replace a newer pointer.
Deterministic manifest and terminal-resolution publication is crash-recoverable:
a retry reuses an identical orphaned immutable artifact instead of conflicting
on a fresh timestamp before `current.json` can advance.

The logical review ID binds task identity, initial plan generation/digest,
policy fingerprint, and prior lineage identity. Transient retries stay in that
lineage and preserve stable finding decisions. An external plan edit or
material policy change (for a resolved review, a verdict-relevant one) creates a new review whose `prior_review_id` points at
the previous manifest; returning A-to-B-to-A creates a third linked review
instead of colliding with immutable history.

## Terminal resolution and transition authority

| State/outcome | Execution | Meaning |
|---|---:|---|
| `skipped` | yes | Durable low-risk classification; zero reviewer calls. |
| `cleared` | yes | Requested coverage, decisions, revision (if any), and verification cleared. |
| `degraded_cleared` | yes | Standard-only explicit partial/unavailable/terminal-failure exception. |
| `blocked` | no | Mandatory coverage, verification, planner, or evidence requirement remains unmet. |

`TransitionGuard.prepare!` may run/resume critique before a forward mutation.
`TransitionGuard.verify!` re-reads the exact review/version/observation digest,
task generation, canonical plan digest, policy configuration, and run-level
receipt under the task lock immediately before movement. `StageAction`,
`Approve`, daemon plan approval, and execute entry all use this guard. A stale,
missing, corrupt, blocked, or changed observation raises a typed
`PlanReview::TransitionBlocked`; `--force` does not bypass it.
`TransitionBlocked#blocked_reason` carries the guard's reason without the
`; required action:` suffix.

Execute entry records its refusal as the operator-owned
`ERROR reason=plan_review_blocked` (`Hive::PlanReview::ExecuteBlocked`, see
[[stages/execute]]) instead of exiting markerless, so the daemon never replays
it. A backward `hive approve` into `4-execute` from a later coding stage
(for example `--to 4-execute --from 6-review` after an operator edited
`plan.md`) runs the read-only preflight
`TransitionGuard.validate_execute_reentry!`: the same evidence execute entry
checks, without writing a legacy adoption receipt and tolerating policy drift
alone (a validated outcome-evidence rework may keep its clearance across
verdict-relevant policy changes; reviewer-routing changes never stale a
resolved review). A refusal names the remedy as its required action
(back to `3-plan`, then restart or rerun the review, or restore the reviewed
plan); `--force` does not bypass it. The preflight runs before the locks, so
execute entry remains the authority.

The task generation digests task id, slug, workflow, and `meta.yml` with its
`depends_on` key removed (unparseable or non-mapping metadata falls back to raw
bytes). Dependency edits are scheduling metadata that admission gates on its
own, and including them meant adopting a revised plan's dependency at candidate
promotion, or an operator copying it by hand, staled the review it completed
and restarted critique (observed on hivedev f2-follow-up, 2026-10-30).
`Identity.task_generation_current?` also accepts the legacy raw-bytes
generation, so reviews recorded before the change stay current while metadata
is byte-identical.

The benchmark-only configuration grant documented in [[modules/config]] also
disables this transition boundary. With the grant and `enabled: false`, plan to
execute returns without initializing the orchestrator, requiring an
observation, or creating execute-entry adoption evidence. This exception is
unreachable to ordinary project loads because configuration validation rejects
the disabled value without the process-local benchmark grant.
Task-action and stage-action `next_action` projections honor the same disabled
boundary, so a benchmark plan cannot appear blocked on evidence the transition
will not read.

## Automation and operator actions

`hive plan-review-run TARGET` is the non-authority automation entrypoint used by
status and the daemon. It may initialize review, dispatch/retry reviewers,
perform an already-authorized revision, verify, and advance an already-cleared
plan. It has no API for approvals, answers, waivers, or downgrades.

Plan authoring and plan completion are distinct. If the planner writes
`<!-- COMPLETE -->` but the resulting required review projection does not yet
authorize execution, both the stage runner and `plan-review-run` atomically
replace that current marker with `<!-- WAITING -->`. A cleared projection is
left alone; for an already-waiting row, daemon `PlanApproval` owns the guarded
`WAITING` to `COMPLETE` transition immediately before develop dispatch. Thus a
required review that has not completed cannot leave the plan artifact claiming
terminal completion, including on legacy capability-recovery re-entry.

When a review ends `blocked` and a new linked plan runs, the planner receives
every operator approval, answer and decline from that review as a `plan_review_decisions`
data block, so accepted decisions that only reached unpromoted candidate plans are
not lost and are not re-asked. For `revision_round_limit` the blocked
`required_action` names that run: `hive run <slug> --project <project>`.

Plan-review agents, planner revisions, and the planner itself inspect a disposable
detached checkout of the execution base (`origin/<default>` after a fetch, else
the local default branch), never the project checkout's `HEAD`, which may be an
unrelated or stale branch with local edits.

Authority-bearing actions use:

```text
hive plan-review TARGET ACTION \
  --review-id REVIEW_ID \
  --task-generation GENERATION \
  --policy-fingerprint SHA256 \
  --expected-artifact-digest SHA256 \
  [--target-fingerprint FINGERPRINT] [--answer TEXT] \
  [--coverage NAME] [--level LEVEL] [--reason TEXT] [--alternative TEXT]
```

Read the current identities first with the lock-free, read-only
`hive plan-review TARGET show [--json]` (`hive-plan-review-show.v1`). It reads
the task's plan-review projection directly, reports the `TransitionGuard`
freshness verdict decisions must pass, and lists open findings with their
fingerprints; operational status can be a daemon-cached snapshot that lags each
decision, which made chained decisions fail as stale. Each successful action's
JSON also returns the next `observation_digest`, so several decisions can be
chained without re-reading.

`show` also returns `current_task_generation` (the live task's generation,
which differs from `task_generation` when the review is stale), the review's
`blockers`, and `next_action` (`restart` for a stale review eligible for restart, otherwise null). A decline
conflict keeps its linked-plan instruction when inline feedback changes the plan.

Actions are `approve-finding`, `decline-finding`, `answer-finding`, `waive-coverage`,
`downgrade-level`, `raise-level`, `retry`, `request-review`, and `restart`.
`restart` is the only action a stale review accepts (and it is refused on a
current one): it records the operator's decision on the stale review with the
identities `show` printed, then the resumed orchestrator starts a linked review
(`prior_review_id`) for the current generation. A restart always supersedes,
even when only policy configuration drift made the review stale. Other actions
on a stale review fail with a message naming `restart`. Every action is
observation-bound and idempotent: an identical replay is a no-op, a stale
observation exits temporary-failure, and a conflicting target decision is
rejected. Both CLI and Web recheck the canonical plan, task generation, policy
configuration, and run-level receipt inside the mutation lock before writing a
decision. Waivers and downgrades require a human-readable reason. The JSON
result is `hive-plan-review-action.v1`. `request-review` appends recovery resets
for every primary, adversarial, verification, or planner-revision role whose
current effective route is `unsupported` or `terminal_failure`; a later
optional terminal route can therefore no longer hide an earlier failed
required route from the sanctioned recovery action. Its semantic target binds
the current terminal attempt IDs, so a later failed attempt can receive a new
recovery decision while an exact replay remains a no-op.

### Declining a gated recommendation

Use **Decline** beside **Approve** in Hive Web, or read the current observation
with `hive plan-review TARGET show --json` and submit it from the CLI.

```sh
hive plan-review "$task" decline-finding \
  --review-id "$review_id" --task-generation "$task_generation" \
  --policy-fingerprint "$policy_fingerprint" \
  --expected-artifact-digest "$observation_digest" --target-fingerprint "$finding" \
  --reason 'A long-lived read-only connection could block quiesce indefinitely.' \
  --alternative 'Run a TRUNCATE checkpoint and record the sidecar state.' --json
```

Only an open `gated_auto` finding accepts a decline. A reason is required.
Omit `--alternative` to keep the existing approach. Approval accepts the
recommendation. An answer supplies a choice for a manual or gated question.
A waiver excuses named coverage. Historical answers retain their original
meaning and receipts. Approval policies can only approve a gate.

The action response includes the sanitized `decision`, its ID, reason and
`value.alternative` when supplied. The same receipt is available in the
`decisions` array on a fresh `show --json` and on the task page. Repeating
the same choice returns a no-op. Changing its reason or alternative conflicts
with the immutable receipt.

The planner records the reason in the candidate and follows any supplied
alternative. With a reason alone it preserves the existing approach. A trivial
clarification must be recorded in the plan. The finding stays `declined`
through revision and verification and has its own status count. The verifier
compares the candidate against the original plan and the decision. A missing
note or an unauthorized change requires a corrective revision. Every changed
candidate requires fresh attestation. Rewording or moving the same
recommendation leaves the choice closed. New anchored evidence can create a
separate finding.

If an alternative conflicts with an explicit requirement, **Required action**
identifies the decision and the blocker describes the conflict. Add a line
`Replace DECISION_ID: replacement text` to `plan.md`, using the exact decision
ID. Run the displayed `hive run` command to start a linked plan. The linked
review keeps the replacement with its source and the input digest. Until a
replacement is supplied the plan stays WAITING. The original receipt remains
available in the prior review.

### Inventory before a downgrade

Older Hive builds reject stored declines. Before downgrading, run this inventory
with every project state directory as an argument. It checks current projections
and historical immutable decision receipts and prints the affected task IDs and
paths. An unreadable store needs inspection before proceeding.

```sh
ruby -rjson - .hive-state <<'RUBY'
ARGV.each do |state|
  Dir.glob(File.join(state, "**", "plan-review")).sort.each do |store|
    next unless File.directory?(store)
    task = File.dirname(store)
    begin
      pointer = File.join(store, "current.json")
      current = File.file?(pointer) ? JSON.parse(File.read(pointer)) : {}
      affected = Array(current["findings"]).any? { |f| f["lifecycle"] == "declined" } ||
        Array(current["decisions"]).any? { |d| d["action"] == "decline_finding" } ||
        Dir.glob(File.join(store, "reviews/*/decisions/*/*.json")).any? do |path|
          JSON.parse(File.read(path))["action"] == "decline_finding"
        end
      puts "#{current.fetch('task_id', 'unknown')}  #{task}" if affected
    rescue JSON::ParserError, IOError, SystemCallError
      abort "Cannot inspect #{task}"
    end
  end
end
RUBY
```

Reinstall a decline-capable Hive version to recover an affected store. Never
rewrite an immutable decision or its projection to make it readable by an older
build.

The reviewer firewall excludes the controller-owned
`task-projection.checkpoint.json` file. Historical checkpoint diagnostics are
not a special automatic retry trigger; use the current guarded recovery action
when its requirements are satisfied.

Under ADR-008's local same-user trust model, direct CLI invocation is the
operator boundary; Web actions use the authenticated access predicate. An
agent with unrestricted same-user shell access therefore has CLI authority.

Project-local approval policies can consume a gated finding only when policy
ID/version, validity/revocation, action, risk, paths/scope, review ID, and policy
fingerprint match exactly. Consumption leaves a durable policy receipt.
Verification-created findings are policy-matched before the runner returns, so
they cannot be stranded in an operator-owned state. As a crash/upgrade recovery
path, `TaskAction` also classifies a legacy `awaiting_decision` record as
runnable when every blocking finding is gated and currently policy-matched;
manual or unmatched decisions remain operator-owned. Accepted findings next to
an open choice are operator-owned too, because the orchestrator would only
republish the same wait. Without a choice open, accepted or incorporated
findings are runnable. With one open, only an incorporated candidate with
nothing else accepted is runnable, for its verification.

## Shared status and Web projection

`hive-status.v9` and `hive-operational-status.v5` contain one required nullable
`plan_review` field. Applicable rows include review and observation identity,
computed/effective level, state/outcome, degradation reason, attempt/current
attempt, coverage and finding counts, blockers/owner/reason, retry time, one
required action, sanitized route receipts, artifact references, freshness, and
`execution_allowed`. Daemon rows and `Hive::Tui::Snapshot::Row` copy that
object; they do not derive a second policy result.

The strict shared status definitions also admit the diagnostics Hive actually
emits while recovering reviewer capability: blocker fingerprints and
diagnostics, capability-probe fingerprint/count, verification-followup and
incomplete-attestation retry flags. The plan-review progress token treats a
missing projection distinctly, but hashes empty, non-object, invalid-identity,
or oversized `current.json` bytes into one stable unreadable token instead of
raising through attempt generation.

Recovery-reset route construction is shared by orchestration and operator
decisions. Reviewer prompts now have one output contract and require their own
anchored evidence on every provider; the removed host-output and host-anchor
branches had no runtime callers after disposable worktrees gave every reviewer
the hashing and exact-file output capabilities the contract needs.

Hive Web renders the same object on task detail, opens only current
content-addressed safe artifacts, and posts the full observation identity to
the shared `DecisionService`. Stale or conflicting posts refresh the current
review without mutation. Its Run action dispatches the projected
`plan_reviewing` or due `plan_review_retry` command as `plan-review-run`, and a
mandatory failed or unsupported coverage row exposes an exact waiver form even
when that row began as configured optional coverage. While a plan review
applies, the generic force-approve control is hidden.

Operational status classifies a `plan_reviewing`/`plan_review_retry` row whose
review is `retry_scheduled` more than an hour past its `retry_at`
(`OperationalStatus::PLAN_REVIEW_RETRY_OVERDUE_SEC`) as `needs_repair` owned by
`hive`, with reason `plan_review_retry_overdue`, instead of an indefinite
scheduler wait. A row a dependency holds back keeps its scheduler wait and
`dependency_wait` reason.

In a project whose daemon is disabled, a `plan_reviewing`/`plan_review_retry`
row whose review owner is `hive` or `scheduler` (typically a stale review whose
required action is "start a linked plan review from the current plan") is
classified `idle` with owner `none`, like any other ready row in a paused
project, with reason `plan_review_dispatch_disabled` naming the exact
`hive plan-review-run SLUG --project NAME` command. Nothing dispatches
`plan-review-run` there, so a provider/scheduler wait would be false. Review
waits owned by a provider, agent, or operator keep their owner.

## Tests and proof

- `test/unit/plan_review/` covers policy, identity, immutable storage, parser,
  adapter, routing, coverage, decisions, orchestration, and transition safety.
- `test/integration/plan_review_action_test.rb` and
  `test/integration/plan_review_lifecycle_test.rb` cover public decisions,
  denial/clearance, lineage rollover, legacy adoption, and terminal proof.
- `test/fixtures/plan_review/terminal_outcomes.json` is the deterministic
  cross-surface proof snapshot for `skipped`, `cleared`, standard
  `degraded_cleared`, and mandatory `blocked`.
- `test/smoke/plan_review_smoke_test.rb` is the explicitly opt-in authenticated
  native Grok `grok-4.6` request / `grok-4.6-build` served-identity proof. It
  skips with a diagnostic when opt-in, binary, or authentication is unavailable.

## Backlinks

- [[stages/plan]] · [[stages/execute]]
- [[modules/config]] · [[modules/daemon]] · [[modules/model_routing]] · [[modules/task_action]]
- [[commands/status]] · [[commands/daemon]] · [[commands/web]] · [[cli]]
- [[decisions]] · [[testing]] · [[gaps]]

### Conflicting automatic dispositions

Decision reassessment includes unverified, unapproved `safe_auto` findings when
an unanswered gate exists, including already incorporated dispositions. A false
automatic default can therefore be consolidated with the reserved choice instead
of surviving as a contradictory verification target. Verified findings and
operator-approved or answered findings remain outside that reassessment. A blocked
record with a prior completed triage and newly eligible sources is runnable again;
exhausted triage itself is not rearmed. Verification blockers referring to sources
resolved by reassessment are removed, while unrelated missing evidence remains.

Reassessment at the final allowed revision round cannot clear newly reclassified
routine work: accepted residuals at that boundary terminate with
`revision_round_limit` before any obsolete source blocker is removed.

### Repair label

Blocked reviewer capability and execution failures share the label `Plan review needs repair`. The label does not assert that configuration is missing: disposable-worktree creation can fail even when the reviewer capability is present. The structured review blocker and route diagnostic retain the specific cause; the action key, retry policy, and execution gate are unchanged.
