---
title: 7-artifacts stage
type: stage
source: lib/hive/stages/artifacts.rb, lib/hive/artifacts/{browser_gateway,capture_toolkit,capture_mailbox,capture_proxy,endpoint_bridge,project_command_sandbox}.rb, lib/hive/artifacts/outcome_evidence/{contract,store,current_v1_schema,rework,proof,identity}.rb, lib/hive/verify/{contract,custody,container_custody,opt_out,path_resolver,runner}.rb
created: 2026-05-22
updated: 2026-12-11
tags: [stage, artifacts, evidence, review, verify]
---

**TLDR**: `7-artifacts` enforces project-owned runtime verification through
`.hive/verify/` (`Hive::Verify::Runner`) under `verify.mode: auto` (default for
runtime claims) and `verify.mode: required` (all coding tasks), failing closed
with versioned controller-emitted `rework` (`hive-outcome-evidence-current.v2.json`)
when a required adapter or surface is missing or an adapter/session check fails.
Unavailable best-effort completion (`COMPLETE evidence_status=unavailable` /
`evidence_best_effort`) is reserved strictly for `verify.mode: disabled` or
valid operator-authored `verify_opt_out` in `idea.md`/`plan.md` (policy is
rechecked before reusing any existing unavailable completion marker). Host and
provider collection limitations (`outcome_evidence_capability_blocked`,
`limits_reached`, `outcome_evidence_recaptures_exhausted`,
`outcome_evidence_review_blocked`) remain distinct non-rework blocks that
preserve `MAX_REWORKS`. A fresh read-only inference agent maps the task, plan,
and exact committed diff into user-meaningful claims; a separate producer
drives the launched runtime and captures proof; and a third fresh read-only
reviewer inspects retained evidence only after cleanup and proof-survival
verification complete. Legacy built-in synthetic screenshots and recordings
remain diagnostic-only.

Codex capture resolves its filesystem runtime root through the shared managed
executable provenance probe, not by scanning PATH for native-looking binaries.
The npm launcher can execute a vendor binary outside PATH; admitting a different
installation prevents its sandbox helper from starting and leaves the producer
unable to capture any evidence. Empty evidence remains invalid, not a successful
capture or an approval request.

## Preconditions

1. The task arrives from `6-review` with `REVIEW_COMPLETE` when using
   `hive artifacts` as a workflow verb.
2. The controller-owned task worktree pointer and optional draft-PR receipt must
   agree on the implementation branch, base, worktree, and saved head.
   Legacy pointers without saved base metadata resolve their comparison base
   from the repository's default branch through the shared Git change-base
   resolver. Missing historical metadata alone is not a blocker; contradictory
   saved identities and non-ancestor saved bases remain errors.
3. The implementation worktree must be clean. Evidence covers only the committed
   `base..HEAD` range; staged, unstaged, untracked, or symlink changes fail closed.
   A compatibility recovery exists only for attempts made by the retired direct
   runtime-directory bind: after the exact `implementation worktree must be clean`
   artifact failure, the daemon may quarantine exclusively untracked regular files
   below `log/`, `storage/`, or `tmp/`. It records a digest journal under the task,
   refuses tracked/staged/other-path/symlink/large residue, and retries normally.
   The files are preserved outside the implementation range rather than deleted or
   auto-committed into the product.
4. The durable attempt must own the current task generation and `7-artifacts`
   stage before the ledger can be opened.

## Controller flow (`Stages::Artifacts.run!`)

1. Resolve the immutable implementation base/head and the exact sorted changed
   paths. The controller re-resolves this identity after every agent role so a
   role cannot change the source behind the evidence. It also materializes the
   exact binary diff once under the immutable generation and supplies
   its path, size, and SHA-256 receipt to both read-only semantic roles; neither
   role needs shell or Git authority.
2. Launch a fresh read-only **inference** context. It reads `task.md`, `plan.md`,
   and the exact diff, inventories every promised outcome and acceptance
   criterion, then returns a bounded set of outcome claims plus justified
   exclusions. Every changed path and promised outcome must trace to at least
   one claim or exclusion. Inference prefers one to three grouped outcomes and
   may return at most five, but grouping cannot omit an outcome and each claim
   must remain narrow enough for one truthful artifact of its selected proof
   kind to demonstrate completely. Each claim chooses exactly one closed proof
   kind: `screenshot`, `video`, `terminal`, or `document`.
3. Persist the immutable requirement under the task's outcome-evidence
   generation. The generation binds project/task, durable task generation,
   controller recovery epoch, base, head, and changed-path digest.
4. Preflight the configured producer and reviewer. A video requirement needs a
   review pipeline that retains temporal video and exposes controller-derived
   ordered frames to the semantic reviewer. Screenshot/video/terminal
   production needs a workspace-sandboxed producer; a document-only producer may
   use Hive's controller-scoped Claude edit boundary.
5. Resolve one controller-owned capture toolkit before production. Web proof
   receives `hive evidence browser`, a closed gateway to the exact pinned
   native `agent-browser` and managed Chrome;
   terminal proof receives Hive's native PTY command; visual proof also requires
   `ffmpeg`, `ffprobe`, and Tesseract. The browser gets one random `.invalid`
   origin mapped through a controller-owned proxy to one issued loopback app
   port, rather than access to every localhost service. Hive launches and
   verifies the exact browser session before production. A controller-managed
   Hive Web runtime is opened immediately; for any other project, Hive verifies
   the browser on `about:blank`, then the producer starts the changed app on the
   issued port before opening the private origin. The producer receives only a bounded
   filesystem mailbox used by `hive evidence`; the raw browser socket,
   controller-private browser state, and media staging stay outside its sandbox.
   For non-Hive visual proof, a Pi producer also receives `hive evidence server`:
   it selects one executable repository command, while Hive runs that command
   on the exact issued port in a credential-free bubblewrap sandbox, proves HTTP
   readiness, keeps it alive for the attempt, and tears it down by exact process
   identity. The project source is read-only except for existing runtime `log/`,
   `storage/`, and `tmp/` directories. Codex's managed network proxy runs in
   limited mode with no admitted domains and local binding enabled, so a producer
   may start the issued application port but cannot connect directly to arbitrary
   loopback services. The closed filesystem policy admits the controller's exact
   Ruby executable, sibling binstubs, runtime libraries, and active gem paths; an
   env shebang therefore cannot silently fall through to a different system Ruby.
   Producers use already-installed locked dependencies and cannot contact package
   registries. The controller executes admitted browser/terminal operations,
   records exact file receipts, and exclusively publishes basename-only PNG/WebM
   media into the evidence root. Controller-side terminal commands use the same
   credential-free project sandbox, while retaining the requested product command
   rather than Hive's sandbox wrapper. Missing capabilities publish a durable
   blocker before the producer starts; a paced daemon retry rechecks it against
   the same immutable requirement rather than replaying a stale capability verdict.
6. Launch a distinct **producer** context with one writable root under the active
   evidence attempt. Source and controller metadata remain read-only. Every proof
   names one retained original, one bounded reviewer representation, and the
   claims it establishes. The controller—not the LLM—adds exact byte counts,
   SHA-256 digests, rendering, and implementation-head source identity.
   A managed PNG or WebM may fill both representation roles from one
   controller-issued capture path; custody transfer creates distinct immutable
   retained copies rather than requiring the producer to duplicate media. This
   is only a task-producer custody-ingress exception: direct ledger admission,
   project-provider evidence, and non-visual evidence still require distinct
   role paths.
   Screenshot, video, and terminal representations must match a controller
   capture receipt at handoff; producer-written lookalike media fails closed.
   If the capture succeeded but the producer returns an empty final message or
   a malformed descriptor, Hive gives one fresh producer context the bounded
   validation error and prior output (or `null` when there was no output) so it
   can reuse the private capture and correct only the JSON. Output parsing runs
   inside this repair boundary; an empty provider response cannot bypass it and
   consume a whole evidence recapture. The
   capture toolkit retains ownership of Pi's isolated runtime home and mailbox
   across that bounded repair spawn, then removes them at attempt teardown;
   per-spawn cleanup would make the second bubblewrap launch reference a deleted
   runtime home and force an unnecessary full recapture.
   The candidate still crosses the same admission boundary before review; a second
   invalid descriptor ends the attempt.
   Before draining the capture mailbox or retaining files, producer admission
   (`validate_producer_candidate!`) and `OutcomeEvidence::Store`
   (`retain_candidate!`, `record_candidate!`) validate via
   `OutcomeEvidence::Contract.validate_evidence_claims!` that the candidate is
   nonempty, every `evidence[].claims` ID belongs to `requirement.claims` (never
   `requirement.exclusions` or unlisted IDs), and on targeted recapture every
   returned claim ID is in the active `revise` targets. Violations fail fast
   with `CandidateClaimError` naming the invalid IDs, flagging any
   `requirement.exclusions` IDs, and listing the allowed claim or revision
   target IDs so the producer fixes its JSON in the bounded repair turn without
   persisting an unreviewable `candidate.json`. If a pre-fix binary already
   persisted an unfinalized `candidate.json` that passes all custody, digest,
   containment, and canonicality checks but fails `validate_evidence_claims!`,
   `purge_unfinalized_candidates!` cleanly removes that unfinalized directory
   and `pending_candidate` ignores it (without touching finalized attempts or
   weakening tamper detection) so the next retry immediately runs a fresh
   producer instead of deadlocking.
7. Re-admit every retained representation deterministically: safe containment,
   size, hash, declared media type, actual image/video decode, terminal-cast or
   document structure, secret patterns, and provider provenance are checked
   without deciding whether the proof is persuasive.
8. Launch a third fresh read-only **reviewer** context. It must inspect every
   retained representation and return exactly one reasoned verdict for every claim
   and exclusion. For video, Hive keeps the real temporal representation as the
   user-facing proof and derives a six-frame ordered contact sheet directly from
   the admitted video for safe semantic inspection. Uncertainty cannot be accepted.
   Hive records the exact immutable review scope instead of pretending a copied
   hash list is a per-tool access log. Before deriving attempt status or
   calling `store.append_attempt!`, `Stages::Artifacts` canonicalizes the
   reviewer output through `OutcomeEvidence::Contract.review!`: when a claim
   lacks admitted proof of its required `proof_kind` (`covered == 0`) and
   supplies only another kind, a reviewer `"accepted"` verdict is downgraded to
   `"revise"` with controller guidance so the controller durably records the
   `"revise"` attempt and proceeds into targeted recapture rather than crashing
   with `outcome_evidence_invalid`. Once a claim already has admitted proof of
   its required `proof_kind` (`covered > 0`), additional supporting admitted
   entries of another kind (such as `terminal` CLI/API transcripts alongside
   required `video` proof on a multi-surface claim) stay inside the reviewer's
   exact representation scope and remain eligible for acceptance; a wrong-kind
   entry alone (`covered == 0`, such as a `screenshot` without `video` for a
   `video` claim) still fails closed.
9. `accepted` publishes the append-only attempt and atomic `current.json`, then
   writes `COMPLETE`. `revise` requests only replacement proof for failed
   claims, preserves already accepted evidence, and permits a bounded attempt
   to improve any nonempty subset of requested claims. Unaddressed claim
   evidence is retained; Hive reassembles the full package and sends it through
   a fresh review. For any revised claim ID returned in a recapture,
   `merge_candidate_evidence!` replaces all prior evidence entries for that
   claim ID rather than appending, so the producer must return a complete,
   freshly produced evidence set under the current attempt's writable root for
   every revised claim it addresses. `rework` means the reviewed source, configuration, tests, or
   repository documentation must change. Hive publishes a digest-bound rework
   pointer and semantic `ERROR`; the daemon then dispatches the exact
   controller-owned `hive evidence rework` transition back to `4-execute`.
   Reviewer targets and reasons enter the implementation prompt as untrusted
   repair context, while the reviewed package and append-only authorization
   receipts stay protected. The distinct `outcome_evidence_rework` action is
   routed through its exact digest-bound command by daemon, Web, Telegram, and
   operational adapters. An unchanged implementation tree cannot return to
   artifacts, even when the implementer creates an empty commit. `blocked` is
   reserved for an operator-owned credential,
   environment, or decision that repository work cannot solve. Invalid
   exclusions, missing capability, exhausted recaptures, or exhausted
   implementation reworks publish an operator-visible blocked pointer and
   semantic `ERROR` inside the collector. The stage wrapper converts capture
   and evidence-only failures to best-effort completion; implementation rework
   and exhausted implementation reworks remain blocking.

The default is one initial attempt plus at most two targeted recaptures. Project
configuration may reduce recaptures to zero or one, but cannot exceed two.
Implementation rework has a separate fixed bound of two reviewed returns to
`4-execute`; the third request becomes `reworks_exhausted` rather than looping.

## Proof selection

- Use `screenshot` for one stable web/interface state, or a coherent set of
  stable screens establishing one outcome.
- Use `video` for a flow, transition, timing, ordering, or behavior across
  states. A pair of screenshots or storyboard does not replace temporal video.
- Use `terminal` for CLI/TUI behavior. The retained original is an asciinema
  v2-compatible cast and the reviewer representation is bounded plain text.
  `hive evidence terminal NAME -- COMMAND...` produces both through a Ruby PTY
  under Linux subreaper custody, without asciinema, VHS, a shell, or terminal-GIF
  conversion. Success, nonzero exit, timeout, and output overflow all reap the
  complete descendant tree; a detached child invalidates the capture.
  Source checkouts that load `agent-cli-runtime` directly from the monorepo
  component remain supported: the custody worker carries the exact loaded
  feature path even when no RubyGems specification was activated, and
  `CaptureToolkit#hive_runtime_paths` admits `components/agent-cli-runtime/lib`
  whenever `components/agent-cli-runtime/lib/agent_cli_runtime.rb` sits beside
  `bin/hive` so Codex's closed filesystem sandbox does not fall back to a stale
  global `agent-cli-runtime` gem.
- Use `document` for invisible/refactoring outcomes, using safe text, Markdown,
  JSON, or static image material that explains the resulting contract, schema,
  or architecture. Active HTML, SVG, and PDF are not admitted. Static images
  and video up to 30 seconds are OCR-scanned for secret-shaped content before
  review.

This semantic selection is intentionally agent-inferred from task intent and the
exact diff. Controller code validates closed structure, integrity, custody, and
traceability; it does not guess user meaning from filenames.

Web capture has one producer interface: the controller-issued `hive evidence
browser` gateway to the pinned native `agent-browser` CLI. Producers do not
receive the raw daemon socket and do not discover or choose Firefox,
Playwright, Puppeteer, QML, or ImageMagick. Stable interface state uses a
screenshot; navigation, ordering, timing, and state transitions use temporal
video. The gateway accepts only the issued origin, a closed interaction
vocabulary, `fill-env <selector> <ENV_KEY>` for controller-side secret fill from
the active verification adapter's `env`, and basename PNG/WebM output. For
`fill-env`, the controller validates exact arity, selector safety, and env-key
syntax, resolves the value dynamically from live `verify_runner.env` (never from
host `ENV`, and staying fresh after managed `restart`), sends
`[["fill", selector, value]]` over private stdin to `agent-browser batch --bail`
so leading-`-` or flag-shaped secret values are never parsed as CLI flags or
exposed in process `argv`, and scrubs resolved secrets from browser stdout,
stderr, and error messages across the session. It stages media privately and
publishes it no-follow/exclusive into the writable attempt root.
The controller stops an active recording after 25 seconds even if provider
latency delays the producer's next turn, marking the pending recording as
auto-stopped and counting any subsequent producer browser commands (including
`fill-env`, excluding `record stop` and controller-internal
`collect_page_errors!`) until a later `record stop` publishes it. `record stop`
stays non-fatal and appends a `WARNING` citing the missed command count and
basename when subsequent commands were not captured (or a concise auto-stop
`Note` when zero subsequent commands were missed); starting a fresh
`record start` after an unstopped auto-stop cleans up the abandoned private
file and resets recording state cleanly. It also probes every stopped recording before
publication and rejects an over-30-second take immediately, clearing the stopped
session so the producer can capture a shorter replacement in the same attempt.
The five-second controller margin covers command startup and encoder
finalization while keeping the capture tool's acceptance boundary aligned with
final proof admission. Hive closes
the named browser session before it cleans the managed app/proxy and producer
process group. Playwright remains a web-system-test dependency, not an
outcome-evidence capture interface.

The typed Pi `evidence_browser` tool accepts one complete action `argv`, with
the action verb as its first element (for example `open, ISSUED_ORIGIN` or
`snapshot, -i`). It has no parallel `command` field. Keeping one argv matches
the prompt's command examples and prevents the extension from duplicating an
already-present verb into `open open URL` before the exact-origin gateway.

The capture proxy keeps the application-facing `Host` on the exact issued
loopback port, preserving development host allowlists. At that boundary it
maps only the controller-issued browser origin in `Origin` and `Referer`
request headers to the same loopback endpoint, so framework CSRF/origin checks
see metadata consistent with `request.base_url`; foreign values pass through
unchanged for the application to reject. Exact loopback absolute redirects
are translated back to the issued browser origin. Request bodies continue
streaming while response headers are buffered, so uploads do not wait on a
response from an application that is still reading the request. The response
header buffer is capped at 64 KiB; response bodies stream without buffering.

When Hive is not itself the reviewed application, Pi visual producers receive
a second controller-issued capability, `evidence_server`. The producer calls it
once with a repository executable and arguments that bind to the issued port;
it never starts a long-lived process through terminal capture or a detached
shell. Hive validates that exact executable beneath the frozen source root,
starts it with a closed environment and bounded diagnostics, waits for the
issued HTTP endpoint, and owns teardown. Other producer profiles retain their
existing workspace sandbox behavior. The Pi producer interface advertises
`server: evidence_server` for visual capture. Its tool timeout is 100 seconds,
outside the 95-second gateway timeout and 90-second readiness window.

Runtime overlays preserve child symlinks without copying their targets. The
controller must not materialize an operator file through an existing runtime
symlink before the sandbox starts; the sandbox's filesystem mounts determine
which preserved links can be read.

Inside a durable explicitly routed attempt, that admitted provider/model/effort
is authoritative for all three fresh role processes and is what actor receipts
report. Per-role agent/model settings remain an unrouted compatibility fallback;
fresh context identity, read/write scope, and semantic responsibility stay
distinct even when one admitted provider route executes all roles.

Each evidence role starts with an isolated child environment containing only
reviewed runtime, locale, provider-session, and desktop-session keys. Arbitrary
project credentials are not inherited. Before that environment is cleared,
Hive resolves a bare provider command past tool-manager launchers to a concrete
executable; opaque tool-manager session variables are never copied into the
role. OpenCode inference and reviewer roles receive their read-only access
through OpenCode's typed per-run permission input; Hive never forwards the legacy
`allowed_tools` or `disallowed_tools` channels to those launches. Producer
paths are task-relative, must begin with the controller-issued
attempt root, and cross a no-follow, hash-checked custody copy before the
reviewer starts. Raw producer workspace files are removed after admission or
failure. The reviewer reads the original task, plan when present, and exact
frozen diff as well as the validated requirement.

The producer contract names the exact representation shape and media types, but
it does not lower the semantic bar to whatever can be rendered. Generated
slides, terminal-styled composites, narrated summaries, diagrams, and pictures
of test output do not establish actual screenshot, flow, or terminal behavior.
Public CLI/TUI claims must record the shipped entrypoint itself; custom evidence
scripts, simulations, and test runners remain supporting diagnostics rather
than substitutes for the user-visible command. Focused tests may prove an
internal claim only when the claim is bounded to the behavior they exercise.
The independent reviewer must reject those substitutes and request a targeted
recapture of the real product surface or transition.

## Project verification contract and fail-closed enforcement

`Hive::Stages::Artifacts.run!` resolves effective verification policy
(`Hive::Verify::Policy.resolve`) before honoring any existing
`COMPLETE evidence_status=unavailable` marker. Enforcement applies on the next
`7-artifacts` run by current effective policy, inferred claims, adapter
coverage, and operator opt-out (no rollout-cohort grandfathering):

- **Policy, auto-discovery, and opt-out:** `verify.mode: auto` (default) enforces
  the resolved verification adapter (`.hive/verify/`, auto-discovered standalone
  `.verify/`, or explicit `verify.path` via `Hive::Verify::PathResolver`) for
  runtime claims (`screenshot`, `video`, `terminal`) while allowing
  `document`-only claims without an adapter; `verify.mode: required` enforces
  the verification adapter for every coding task; `verify.mode: disabled` or a
  valid non-empty operator-authored `verify_opt_out` YAML frontmatter string in
  `idea.md` or `plan.md` (never `task.md`; protected across every stage and
  review spawn per [[modules/protected_files]]) preserves legacy capture and
  best-effort completion. If both `.hive/verify/run` and `.verify/run` exist
  without an explicit `verify.path`, `7-artifacts` fails closed with
  `capability_blocked` naming both paths. `Hive::Verify::Contract` accepts both
  `hive-verify-*` and standalone `verify-*` v1 schemas (enforcing single-family
  consistency across `info`, `launch`, and `doctor`), and reads `SKILL.md` and
  `features/*.md` from the resolved directory. `OutcomeEvidence::Store` binds
  `policy.binding` into the generation digest so changing `verify.mode`,
  switching between `.hive/verify/run` and `.verify/run`, or removing an opt-out
  invalidates stale same-HEAD acceptances without deleting prior generations.
- **Interrupted-runtime and pre-readiness custody:** Before purging orphaned
  retained directories, `Stages::Artifacts` calls
  `Hive::Verify::Runner.reconcile_interrupted_runtimes!`. Every host-side
  adapter launch persists a controller-issued `HIVE_VERIFY_RUN_ID` (also
  exported as `VERIFY_RUN_ID` for standalone adapters) and runtime endpoint
  before `launch`, runs under Linux `PR_SET_CHILD_SUBREAPER` custody
  (`Hive::Verify::Custody`) with positive listener-ownership verification
  before exposing `127.0.0.1:<allocated_port>` to `CaptureProxy` or
  `EndpointBridge`, and reconciles external containers labelled
  `hive.verify.run_id=<run_id>` or `verify.run_id=<run_id>`
  (`Hive::Verify::ContainerCustody`) even when no readiness receipt arrived.
- **Host-side runner, terminal bridge, and managed restart:** Generic
  `Hive::Verify::Runner` replaces the retired Hive-Web-only `ManagedWebServer`
  auto-detection while preserving legacy `artifacts.capture.provider` capture
  and provenance checks (including provider-plus-adapter setups; a legacy
  provider alone does not waive missing-adapter rework under enforced
  `auto`/`required` policy). `hive evidence terminal` runs strictly inside
  bubblewrap `--unshare-all` (never `--share-net`), bridging only the issued
  loopback port through controller-owned `EndpointBridge` and mounting only
  validated `writable_paths` subdirectories inside `--data-dir` disjoint from
  reserved `<data_dir>/control/`. Producers receive `hive evidence restart`
  (and Pi `evidence_restart`; `evidence_server` is omitted/rejected when an
  adapter is active) with aligned `launch_timeout_sec + doctor_timeout_sec + 15`
  deadlines. `CaptureProxy` quiesces new browser traffic and settles active
  requests across managed `restart` so background reconnects (such as
  `status_stream_source.js`) do not cause spurious 502s, while fatal same-origin
  HTTP 5xx or browser `pageerror` still fail session health (offline third-party
  CDN failures remain non-fatal). `CaptureMailbox#drain!` closes admission,
  settles all complete admitted FIFO requests in order, and joins the handler
  thread before reading latched `@restart_error`, retaining proof, or starting
  cleanup.
- **Cleanup-before-review and frozen-source rechecks:** `Stages::Artifacts`
  re-resolves frozen `OutcomeEvidence::Identity` after every host-side verb
  (including failures and cleanup) so worktree mutations preserve
  `outcome_evidence_integrity_invalid` with verb diagnostics rather than issuing
  rework against a stale identity. `CaptureToolkit#close` completes `cleanup`,
  descendant/port/container teardown verification, and retained proof SHA-256
  survival checks BEFORE `candidate.json` is published and BEFORE the
  independent reviewer is invoked.
- **Versioned v2 pointers and controller rework:** `OutcomeEvidence::Store`
  writes `schemas/hive-outcome-evidence-current.v2.json` (`schema_version: 2`,
  closed `additionalProperties: false`, required `rework_source: "reviewer" | "controller" | null`,
  v2 recovery digest) while retaining `CurrentV1Schema` and the original v1
  recovery digest to read historical pointers. Pre-inference adapter inspection
  classifies `:absent`, `:valid`, `:adapter_defect`, or `:capability_blocked`:
  `:capability_blocked` publishes `blocked` (`reason: "capability_blocked"`)
  without touching `MAX_REWORKS`; missing adapters, uncovered surfaces, and
  adapter/session defects emit controller rework (`rework_source: "controller"`)
  preserving the complete existing attempt history (empty `[]` when zero
  attempts ran, or all prior `revise` attempts on recapture) and routing back
  to `4-execute` via `hive evidence rework` up to `MAX_REWORKS = 2`.
- **Downgrade / rollback limits:** Pre-upgrade binaries cannot validate
  `hive-outcome-evidence-current.v2.json` pointers or top-level `verify:`
  config keys. Keep tasks carrying v2 pointers with a v2-capable binary through
  completion (or parked intact for that binary to resume) instead of rewriting
  `current.json`.

## Ledger and recovery

The append-only requirement and attempts live under
`<task>/outcome-evidence/generations/<generation>/`; the same generation also
contains its append-only `implementation.diff`. Only
`<task>/outcome-evidence/current.json` is replaceable. Hive web validates the
pointer and immutable document digests when listing a package without rerunning
OCR/ffmpeg across every retained representation. A representation request then
revalidates that selected file's exact size and digest before streaming it.
Write admission and publication remain responsible for complete media decoding,
OCR, retained-proof validation, and independent review.

Blocked packages retain their audit history even when best-effort collection
lets the workflow continue. Legacy tasks already parked on a semantic blocker
can still expose a guarded recovery command containing the blocked generation
and recovery digest:

```sh
hive evidence recover PROJECT:SLUG \
  --generation <sha256> \
  --recovery-digest <sha256>
```

That command does not rewrite history. It performs a stale-safe compare-and-set,
advances a separate controller recovery epoch once, and leaves the existing
generation intact for audit. Refresh operational status and invoke its guarded
`workflow.retry` action to start a new evidence generation. See
[[commands/evidence]].

Implementation rework is not an operator acknowledgement and does not use the
recovery epoch. The current pointer binds the exact reviewed generation and
recovery digest; `TaskAction` projects those values into `hive evidence rework`,
and the daemon's ordinary ready-action path runs that controller-only command.
The transition appends one of two task-level authorization receipts, rearms the
coding workflow from `7-artifacts` to `4-execute`, and leaves the rejected
evidence generation immutable for audit.

## Capture diagnostics

Current v2 `media/capture-manifest.json` remains readable for Hive web
diagnostics; v1 captures are rejected. The artifacts stage uses only the
outcome-evidence collector. Its old marker-driven capture agent, Screenote
prompt integration, and compatibility capture reader have been removed. Project-provider manifests may participate as a proof source only
when they explicitly declare `evidence_role: claim_evidence` and pass the new
proof contract. Built-in synthetic capture media (manifest evidence type `hivebox`) is always diagnostic-only and
cannot be admitted as accepted outcome evidence.

The Hive web task page leads with the verified outcome claims, proof kind,
representations, verdict rationale, traceability, attempts, agent/model/effort,
and reviewer capability. Legacy media follows in a visibly labelled
`Legacy diagnostic` section.

## Marker -> next action

- A valid accepted pointer is projected as `COMPLETE` and surfaces
  `ready_to_finalize`.
- A capture/evidence failure completes with
  `reason=evidence_best_effort evidence_status=unavailable` ONLY when the task
  is non-enforced (`verify.mode: disabled` or valid operator-authored
  `verify_opt_out` in `idea.md`/`plan.md`), preserving the original
  `warning_reason` and diagnostic attributes. Under enforced
  `verify.mode: auto|required`, collection failures never downgrade to
  unavailable completion: host/provider blocks retain their typed reasons
  (`outcome_evidence_capability_blocked`, `limits_reached`,
  `outcome_evidence_recaptures_exhausted`, `outcome_evidence_review_blocked`)
  without burning `MAX_REWORKS`, while missing/invalid adapters and runtime
  session defects emit controller `rework` (`rework_source: "controller"`).
- An implementation-rework pointer is a semantic `ERROR` that surfaces the
  exact digest-bound `hive evidence rework` command. The daemon dispatches it
  automatically without provider-route admission, returning the task to
  `4-execute`; it is not handled by the same-stage stale-error healer.
- Source identity/custody failures retain
  `ERROR reason=outcome_evidence_integrity_invalid`; exhausted implementation
  reworks retain their semantic blocker. Neither becomes unavailable evidence.
- Once a reviewer has issued an implementation rework for the task (a
  `outcome-evidence/reworks/rework-*.json` receipt exists), a malformed package
  (`outcome_evidence_invalid`) keeps its `ERROR` and is retried rather than
  completing as unavailable evidence. Infrastructure limits (quota, a blocked
  capture capability, exhausted recaptures) still fall back to best effort. Otherwise a malformed package, such as a proof-kind
  mismatch, let a reworked task skip the gate that had caught real gaps.
  `hive evidence recover` remains the operator escape.
- Typed provider failures retain the provider, status code, message, and retry
  time in the warning. They no longer park a reviewed task merely because an
  optional capture role exhausted its provider allowance.
- Capability, review, and recapture-exhaustion blockers are durable `ERROR`
  rows with the exact `hive evidence recover` command. Paced automated recovery
  re-probes capability blockers in the same generation. It does not clear an
  independent review block or exhausted recapture decision.
- Integrity, role-launch, source-drift, or malformed-output failures use
  `ERROR reason=outcome_evidence_invalid` and retain their bounded diagnostic;
  they remain ordinary recoverable stage errors.
- The daemon bridges residue from the old direct-bind artifact runtime only for
  the exact clean-worktree diagnostic and only through the bounded, recoverable
  quarantine described above. Current capture commands use private runtime
  overlays, so successful teardown leaves no source residue to recover.
- A role process that returns a typed provider failure keeps that envelope at
  the controller boundary. Quota and credit failures publish
  `ERROR reason=limits_reached provider=<profile> retry_after=<iso8601>` and
  return `commit=limits_reached`, so daemon recovery observes the normal
  provider cooldown instead of immediately replaying an expensive inference,
  producer, or reviewer prompt. Other typed provider failures retain
  `reason=provider_error`, the provider, status code when supplied, and a
  bounded message rather than being mislabeled as invalid evidence.
- Opt-in `implementation.limit_fallback` (see [[modules/config]]): when the
  inference or reviewer role hits a classified limit and its profile is
  mapped, `run_role!` re-runs that role once, in a fresh context, on the
  fallback profile (log label suffix `-fallback-<agent>`). The substitution is
  journaled as `implementation_identity_substituted` and the evidence actor
  names the agent that actually ran. `artifacts.model` / `effort` and the
  `models:` routes apply to the substitute only when `artifacts.agent` names
  the fallback; otherwise it runs the profile's default model. The producer
  never substitutes: its capture toolkit, permission arguments, and runtime
  policy are prepared for the producer profile before launch, so its limit
  is annotated `fallback_outcome=unsupported`. A deferred, unrecorded, or
  failed substitute keeps the primary's `limits_reached` marker annotated
  with `primary_agent=`, `fallback_agent=`, and `fallback_outcome=`.

## Backlinks

- [[stages/review]] · [[stages/finalize]]
- [[state-model]] · [[commands/verify]] · [[commands/evidence]] · [[commands/web]]
- [[modules/config]] · [[modules/protected_files]] · [[modules/workflows]]
