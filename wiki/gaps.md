---
title: Gaps
type: gaps
source: wiki/* vs lib/, templates/, test/, bin/
created: 2026-04-25
updated: 2026-12-24
tags: [gap, todo, release-proof, agent-skills, plan-review, opencode, runtime-database, json]
---

## Shell selection for managed Bash commands (2026-12-24)

The managed command hook assumes Bash syntax. `RuntimePolicy` omits the
inherited `SHELL` from its sanitized environment, so Claude Code may select
zsh on hosts where it is installed, including macOS. Some words the hook
classifies as literal have expansion semantics in zsh. Shell selection on
those hosts and whether Hive should explicitly require Bash remain open.

## Doctor v2 SQLite row vocabulary (2026-11-28)

The existing `runtime/sqlite` integrity row emits kind `runtime_control_plane`
and healthy status `ok`. Both fall outside the checked-in v2 `LegacyCheck`
enums. This can invalidate a full doctor envelope with an initialized DB.
The `runtime/sqlite-storage` row uses the existing dependency/warning vocabulary
and has direct schema coverage. Aligning the integrity row with its consumers
remains open.

## Bench judge supervision on native macOS (2026-11-28)

Native macOS validation is **pending owner-run**. Run both bench unit files
and the bench workflow install integration test on a stock host. Check both
fake CLIs on a PATH without GNU `timeout`, a hung judge with partial JSON,
blocked stdin and inherited output, TERM-resistant descendants, refusal to
signal unverified identities, and two simultaneous bench runs with an
unrelated sentinel. The existing launchd job exercises service management.
Linux coverage for judge supervision is in `test/unit/workflows/bench_judge_process_test.rb`.

## E2E binary fixture concurrency (2026-11-26)

Binary tests temporarily edit the shared coverage catalog and scenario tree.
Attempt-unique unexpected-failure scenario names avoid name collisions, but do
not make the shared catalog updates safe for parallel execution. Keep these
fixtures serial unless catalog isolation or coordination is added. The
`:missing_scenario` fixture also leaves a dangling symlink in the real scenario
tree for the duration of its block. Concurrent catalog readers (`list`, `run`,
and `coverage`) can fail during that window, even if they never write the
catalog; avoid running them alongside these tests.

## E2E errors after report emission (2026-11-26)

`bin/hive-e2e run --json` emits its report before the final summary lookup and
exit decision. A later `StandardError` still appends a `run_failed` error
envelope, so stdout then contains two JSON documents. This pre-existing
ordering remains unchanged by the run-failure diagnostic fix; there is no
suppression guard. The filesystem regressions in
`test/e2e/lib/hive_e2e_binary_test.rb` prove a single schema-valid error
document only for failures before report emission. No dedicated post-emission
regression exists. See [[e2e]] for the scoped class prefix and stderr-only
`HIVE_E2E_DEBUG=1` contract.

## Supersession by a successor task: residual scope (2026-11-22)

`hive archive TASK --reason superseded --successor project:slug --attestation
"..."` now closes without `--evidence` (see [[commands/stage_action]]). Open
edges:

- **Older readers reject the new receipt shape.** A superseded receipt with
  `evidence: []` and a path-only `task_repository` fails validation in a Hive
  built before this change, which quarantines it. Do not downgrade after
  creating one.
- **The successor is checked only at preview and confirmation.** If it is
  cancelled or superseded later, nothing revisits the archived task; its
  receipt keeps naming that successor, and its dependents keep the admission
  error telling them to depend on it.
- **Dependents are not re-pointed automatically.** Admission names the
  successor; the operator moves each dependent with `hive stack --on`.
- **Not yet validated against live state.** Covered by unit, CLI, bot, and
  Web tests only.

## Operator-remediated review gate retries: residual scope (2026-11-20)

The retry fingerprint for operator-owned review gate blocks now includes the
task branch HEAD and the published head, and auto-rebase skips published
review branches (see [[modules/daemon]], [[modules/rebase]],
[[stages/review]]). These limits remain:

- **A remote-only remediation counts only once it is reconciled.** The
  fingerprint reads the local HEAD and `github-publication.json`. A conflict
  resolved in GitHub's web editor changes neither until the operator runs
  `hive publication-reconcile`, so a retry before that still counts as
  identical. No `git ls-remote` runs on the assessment path.
- **The healer still auto-retries `base_conflict`.** Only an operator merge
  can clear it, yet the shared ladder re-queries GitHub until the
  deterministic park (five times in 35 minutes for todero #100). Each retry is
  now cheap (no conflict agent), but making the block operator-owned would be
  a separate policy change.
- **Post-review stages still auto-rebase published branches.** 7-artifacts
  and 8-finalize keep the leased rebase-and-push policy that finalize's
  stale-rebase resync relies on. Whether they should adopt review's
  merge-only contract is open.
- **Deploy rearm ignores task ownership.** `rearm_changed_runtime` rearms any
  parked `deterministic_failure` request once per new runtime digest. That
  includes a task-owned `review_ci_stale` park, whose new-request series
  (`TASK_OWNED_FAILURE_MARKERS`) is meant to survive deploys. Whether the
  rearmed probe then reopens a full identical-failure series was not checked.
  Not changed here.
- **Conflict-agent identity is by design.** The rebase conflict agent resolves
  `execute.agent` from the project config at run time (or the durable
  attempt's explicit route), never from the task's captured implementation
  identity. The todero #100 Muse runs (2026-11-19 16:23Z and 17:05Z) predate
  the Grok stand-in written to the config on 2026-11-20 16:08Z.

## CLI JSON single-document contracts: residual scope (2026-11-19)

`hive new --json` and closure `hive archive --json` now print one document on
every path the command owns (see [[commands/new]] and
[[commands/stage_action]]). These limits remain:

- **Launcher failures before dispatch use other schemas.** A runtime
  activation failure prints `hive-runtime-maintenance`, and `new` routed to a
  remote context reports `hive-remote`, not `hive-new`. Agents must still
  dispatch on `schema`.
- **A closure failure does not say whether anything was written.** The
  `hive-task-closure-result` error arm has no `applied` field. Nearly every
  failure happens before the receipt is written. If the transition fails after
  `closure.json` is persisted, the document reports `ok: false` while the
  receipt exists. A retry of the same command resumes that receipt.
- **A JSON preview of a blocked closure still exits 0.** `ok: false`,
  `applied: false`, and a null `next` describe it. Only `--yes` turns a blocked
  preview into a non-zero exit.
- **The archive Thor-level usage contract is still `hive-stage-action`.** An
  invalid `--reason` enum on a closure invocation is rejected before dispatch
  and rides the stage-action envelope, not `hive-task-closure-result`.

## Plan review decision batching: residual scope (2026-11-18)

Planner revisions now wait until no gated or manual finding is open (see
[[modules/plan_review]]). These limits remain:

- **The capped row reads as agent-owned.** A `revision_round_limit` blocker
  keeps owner `planner`, which operational status maps to `agent`. The remedy
  (`hive run <slug> --project <project>`) is started by the operator. The owner
  was left alone because existing records and tests carry it.
- **Other "new linked plan" blocks still omit the command.** Verification
  blockers ("resolve verification blockers with a new linked plan", from both
  `Orchestrator` and `Clearance`) were not reworded.
- **`--project` is the directory name.** `replan_action` uses
  `Task#project_name`, the basename of the project root. That is the name
  `hive init` registers, but a project registered under another name would
  get a wrong `--project`.
- **The planner's open-choices input is now always empty for new reviews.**
  `PlannerRevision` still receives `pending_findings`, but a revision only runs
  once none is open. Only records an older build revised mid-decision populate
  it. The prompt section remains for them.
updated: 2026-11-19
tags: [gap, todo, release-proof, agent-skills, plan-review, opencode, runtime-database]
---

## Stacked PR base retarget adoption: residual scope (2026-11-19)

[[publication-recovery]] adopts a GitHub retarget of a stacked task PR. Limits:

- **The request must already name the new base.** Open-PR keeps requesting the
  stacked base until Hive sees the prerequisite as delivered (`9-done` or a
  journal merge observation) or its remote branch disappears. If GitHub
  retargets first, the request still
  names the old base while the PR names the new one. That window fails as
  `revision_identity_conflict`, not `identity_drift`, and is not adopted. It
  clears once the prerequisite's merge is observed. Until then each retry fails
  the same way and can park as `deterministic_failure`. Not reproduced live.
- **Squash merges wait for a rebase.** A squash-merged prerequisite leaves the
  recorded `base_oid` off the new base, so the creation-base check refuses
  adoption until `Rebase.reconcile_stacked_base!` moves it. No live squash-merge
  case has been run through this path.
- **Chains are inferred from one hop.** Evidence is the old base's own PR (merged
  into the new base, or merged elsewhere and its branch deleted). Hive does not
  walk a longer stack or verify the GitHub retarget event itself. It only sees
  the PR's current base.
- **Only an open PR is adopted.** A retargeted PR that was merged or closed
  before open-pr reran still drifts. That path was not part of the todero case.
- **No downgrade.** A record with `base_retargets` is `state_corrupt` to an older
  controller, as earlier optional fields were.
- **Live recovery of todero #100 is unverified** until a build with this change
  is deployed and the parked open-pr retries.

## Agent git rerere pins: residual scope (2026-11-16)

`Hive::GitConfigPins` turns rerere off for git that agents run and for
`GitOps#rebase_onto` / `#rebase_continue`. Its limits:

- **Explicit overrides still win.** `git -c rerere.enabled=true`,
  `git merge --rerere-autoupdate`, or an agent that rewrites
  `GIT_CONFIG_COUNT` in its own shell all get past the pins. The pins guard
  against inherited operator config, not against a deliberate agent choice.
- **The operator's `rr-cache` is untouched.** Stale recorded resolutions stay
  in the project repositories and still replay in the operator's own manual
  merges, as several local merges did on 2026-11-16. Hive does not clear or
  expire them. The operator can drop one with `git rerere forget <path>`
  while the conflict is in progress, or delete `.git/rr-cache`.
- **Attended sessions are not pinned.** The TUI steer session ("open in
  agent") launches the agent CLI in the operator's terminal outside
  `Hive::Agent`, so it uses the operator's own config on purpose.
- **A malformed inherited count leaves the agent unpinned.** If the operator
  exports a `GIT_CONFIG_COUNT` that git rejects, Hive leaves it as is. Git
  then refuses every command, so nothing can merge. Hive does not warn about
  it.
- **The babysitter dry-run relies on the PATH stub, not on pins.** That is
  safe only while the stub passes through reads alone, with global and system
  config disabled. If a merge-capable command is ever allowlisted, the stub
  must pin rerere in its passthrough environment, after the `GitPolicy`
  check.
- **Other unpinned Hive git.** `GhOps.rebase_onto_base` (babysitter
  auto-rebase) still inherits rerere. It aborts on any conflict, and a
  rerere-staged resolution still halts the rebase, so nothing staged is kept.
  No other Hive-owned merge, rebase, cherry-pick, or pull was found outside
  `Hive::AgentGitGate`.
- **Coverage is synthetic.** Regression tests replay a recorded resolution in
  temporary repositories. Nobody has re-run the todero PR #57 merge under the
  new environment.
## Status `--project` is still ignored outside operational and diagnose (2026-11-16)

`hive status --operational --project NAME` now scopes the view and rejects an
unknown name. Two local surfaces still accept `--project` and silently ignore
it:

- plain `hive status --project NAME`, the bounded running view;
- `hive archive --project NAME` listing, which routes through
  `Status.new(project:, archive: true)`.

Both return every registered project. Neither was changed with the
operational fix. A scoped operational read also still scans every project when
the daemon cache is unavailable. That keeps cross-project dependency text
exact, but it costs the same as a fleet read.

## Patrol Fix secret rework limits (2026-11-14)

The pre-publication gate scans only the fix's commit range. The PR title and
body are built later from finding and review evidence, so a secret there still
parks at Publish. `workflow.secret_rework` releases such a block by
republishing (the commit range is clean), but if the secret is deterministic
finding or review text, Publish blocks again; closure is the real exit. Each
republish is one operator-confirmed generation with no count cap. The gate
also cannot see upstream drift between Validate and Publish (a changed
`default_branch` or operator `betterleaks.ignore`), so Publish can still block
a range the gate passed. The action refuses when the worktree HEAD moved after
the block. A stale validate-stage gate (its range now clean) is still released
as a rework that carries the gate-time findings, not as a fresh validation; the
fix agent must still produce a new HEAD. Status cannot show in advance whether
the release will rework or republish, because it never runs the scan.
Republish and rework both rotate custody without renaming the `g1` worktree, so
Publish's post-receipt cleanup check (it expects a
`<slug>-patrol-fix-g<generation>` path) records `cleanup_failed` and leaves the
worktree in place. This predates the republish route.

Automatic secret reworks share `patrol.max_rework_cycles` with review, so a
task that spends its budget on secret reworks reaches review without a
`rework` route. Operator releases do not consult the budget, are not limited in
count, and record only the fixed `operator:secret-rework` identity in the
reopen receipt, not the human operator's name. The gate's feedback asks the
agent to rewrite every commit since Base; an agent that only adds a follow-up
commit fails the gate again and spends budget. On 2026-11-14, one dogfood todero
block reworked. Three stale ones (Betterleaks 1.8.1 blocks that no longer
reproduce on the same HEAD) were refused before the republish route existed.
They have not yet been re-released with it. The operating skill's
workflow-actions reference still documents only routine `hive act` actions.

## Operational payload file: residual write volume and labels (2026-11-14)

The daemon's `hive-status` payload body moved out of the `daemon_runtime` row
into a content-addressed file, so the write lock now covers ~220 KB per tick
instead of ~5.3 MB. Only the lock-hold and idle-tick behaviour are tested
(unit tests plus a tmpfs measurement: hold p50 ~59 ms → ~1.3 ms with fsync
cost excluded). The live improvement on the swapping dogfood host has not been
measured after deployment.

- A material change anywhere in the fleet still rewrites the whole ~5 MB file
  (outside the lock, without fsync). On the 2026-11-14 dogfood host consecutive
  ticks usually differed (event counts, markers, attempt ids), so idle-tick
  dedup alone saves little there; per-task content addressing would bound the
  rewrite to changed tasks but adds many files and partial-read states.
- `plan_review` is ~78 % of the payload (~4 MB). It was not dropped because
  `hive status --operational` exposes `plan_review` per row; shrinking needs a
  consumer audit.
- The file is not fsynced. After a crash it may be torn; readers then fail
  closed to a fresh scan, and a restarted daemon has a new identity anyway.
- The 220 KB scheduler snapshot is still rewritten every tick.
- Operation labels are guarded only for the files listed in
  `RuntimeTransactionLabelsTest`; a new runtime writer elsewhere still
  defaults to `runtime.write`. Which daemon path produced the 2026-11-14
  unlabelled holds (43 over 1 s in 6 h, one of 15 s) is still unknown until
  the labelled build runs.
- The read-only status Docker gate (`test:status_read_only`) was not run
  locally; it is expected to read the payload file from the read-only state
  mount like the database.

## Plan-review-blocked execute entry: remedy not replayed live (2026-11-11)

ADR-058 makes a plan-review refusal at execute entry a typed, operator-owned
`ERROR reason=plan_review_blocked` and preflights backward `hive approve` into
`4-execute`. Covered by unit tests and one integration test (real skipped
review, edited plan, refused approve, raw move, `hive develop`, back to
`3-plan`, `plan-review restart`). Open items:

- Not replayed against a live daemon. The hivedev task that exposed it
  (f4-run-the-hosting-proof, 2026-11-10) was repaired by hand first.
- The named remedy moves the task back to `3-plan`. That rewind strips
  `plan.md`'s `COMPLETE` marker, so with the daemon enabled the plan row is
  `ready_to_run` and the daemon may dispatch the planner (which revises
  `plan.md` and opens its own linked review) before the operator's
  `hive plan-review TASK restart` / `plan-review-run`. Whether that re-plan
  keeps operator edits made in later stages is unverified.
- The refused dispatch still exits 4 (`plan_review_blocked`) instead of the
  exit 3 a marker-writing stage normally returns, and writes no Hive state
  commit. Returning normally would let the stage-exit clean-exit invariant
  commit worktree residue on a run whose agent never started.
- The approve preflight runs before the commit/task locks and tolerates policy
  drift alone, so it is advisory; execute entry stays the authority.

## OpenCode 2.x: private server landed, CLI contract still 1.x (2026-11-10)

Hive and agent-cli-runtime now pass `--standalone` to every OpenCode command
that could attach to or start the shared per-user background service (see
[[modules/agent_cli_runtime]], [[modules/agent_profile]], [[modules/mcp]]).
Verified live against 2.2.7 on 2026-11-10: with another XDG identity's
`opencode serve --service` holding 127.0.0.1:49374, plain `auth list` failed
with "port ... already in use by another process", while `auth list`,
`debug config`, `models` and `session export` with `--standalone` exited 0
and left no server behind. A `run --standalone` with an unavailable model
still created its session, which a separate `session export --sanitize
--standalone` exported from the same data home. `--help` and `--version` start no server. Open items:

- The rest of Hive's OpenCode contract is still 1.x. OpenCode 2.2.7 `run` no
  longer advertises `--dir`, `--variant` (the variant is `provider/model#variant`)
  or `--pure`; `export` moved to `session export` (`opencode export --help`
  prints root help); `models` takes no provider argument or `--verbose`; and
  `debug config` lists configuration sources as a JSON array, with MCP servers
  under `opencode mcp list`. So the component route probe fails on 2.x at
  `REQUIRED_RUN_FLAGS`, Hive's post-run `export` cannot succeed, and the MCP
  adapter's enumeration reports malformed JSON (`isolation=partial`). The
  private-server change is necessary for 2.x but not sufficient.
- Hive gates the flag on `run --help` (and `debug config --help` for MCP),
  assuming the other subcommands share the global flag. True for 2.2.5 and
  2.2.7; a version where they diverge would fail the export or inventory.
- Every native OpenCode launch now spawns one extra `run --help` (about 0.1 s
  on 2.2.7); the MCP probe adds one `debug config --help`. Neither is cached.
- A help that exits nonzero omits the flag (fail-open, today's behaviour);
  only a help timeout fails the launch. A runtime policy `command_prefix` is
  not applied to the help probe; no OpenCode policy sets one today.
- Interactive `opencode auth login` from the web auth flow intentionally keeps
  the operator's normal service and is unchanged.
- `hive-daemon.service` uses `KillMode=process`, so any server a daemon-side
  OpenCode command already started (for example the 2.2.5 `serve --service`
  from 2026-11-06) survives daemon restarts until stopped by hand.
- The component change ships in agent-cli-runtime's next release; its
  CHANGELOG entry lands with that version bump (the gemspec test pins
  `## Unreleased` empty above 0.2.4). Installed Hive does not depend on it:
  Hive keeps its own help check so it still runs against published 0.2.4.

## Answered max-pass REVIEW_STALE retry: open edges (2026-11-10)

Operational status now offers `workflow.retry` for a max-pass `REVIEW_STALE`
once the operator fills at least one `### A<n>.` answer
(`Hive::Recovery.review_stale_recovery_state == :operator_answered`). Open
questions left by that change:

- Answering a `reason=final_fix_unverified` park before a review grant makes
  `ReviewBudget#validate_exhaustion!` count the answers as accepted findings,
  so the grant reports `contradictory_evidence` (`review_grant_unavailable`).
  The answered shape's only routine path is then `workflow.retry`, which
  re-runs the verify pass with the answers as triage context and cannot apply
  fixes. Whether grants should accept answers recorded before the grant is
  undecided.
- A retried verify pass deletes and rewrites `reviews/escalations-NN.md`; the
  operator's answers reach triage as prompt context, but the working copy then
  holds only the new triage output.
- Legacy checkbox escalation files (`- [x]` lines without `### Q<n>.` blocks)
  are not recognized as operator input; those rows still need TUI `r`.
- The shared predicate applies to every pass-bearing `REVIEW_STALE` with an
  escalations file, including `reason=wall_clock`, not only the max-pass shape.
  Such wall-clock rows share the operator gating (pre-existing behavior).
- TUI `r` still force-retries an unanswered max-pass row as an explicit
  operator gesture, while CLI, agent and bot surfaces require an answer.

## Proposal subject binding has no runtime database version fence (2026-11-08)

Merging main dropped the branch's no-op SQLite version-fence migration for the
v5 attempt subject `proposal` member, because main supports only the current
runtime format (base schema v2). A main-era binary that reads a proposal-bound
attempt row fails closed with an invalid attempt record rather than a clean
newer-schema refusal. Whether a dedicated fence (schema v3 plus a
QuiescenceUpgrade source) is wanted is undecided.

## Proposal tracking deferred review findings (2026-11-09)

The final review of the proposal ledger left these Medium findings open as
follow-up work rather than widening the change:

- `Proposals.with_state_lock` places its lock file in the shared
  `Dir.tmpdir` under a name derived from the project root. Hive assumes a
  same-user host, but on a multi-user host another user could pre-create that
  path and make every proposal command fail with an untyped `EACCES`.
- `Attempts::ConfiguredDispatcher` reconciles proposals (taking the
  `hive/state` commit lock and running `git status` over `proposals/v1`) on
  every dispatch once a project has any proposal history, before it knows
  whether any receipt is pending. Projects without `proposals/v1` pay nothing.
- Proposal-bound prompt decoration re-materializes the committed ledger from a
  pinned commit on each call, and its broad rescue reports every failure as
  `unavailable`, which is indistinguishable from an empty selection.
- `GitOps#hive_commit` now commits its scoped paths with `git commit --only`,
  which takes working-tree bytes for those paths rather than the staged
  snapshot. Stale index entries outside the scope are no longer swept into a
  task commit, and callers' tests pass, but a concurrent writer to a scoped path
  that does not hold the commit lock (task-journal appends use their own lock)
  can now land bytes between `git add` and the commit.
- The sibling skill-evolution workflow plan still describes its own
  `wiki/skill-evolution/skill-impact/` record instead of consuming this ledger;
  it needs re-planning against `hive proposal` before execution.

## Original final-fix incident artifacts (2026-11-02)

The original stalled review's artifacts were not supplied for the per-task
fix-pass grant change. Eligibility is exercised with representative
pre-feature tasks, including missing scheduler observations; the completeness
of the original incident's retained HEAD, pass and task-history evidence is
unknown. The command reports specific missing or contradictory evidence
instead of adopting an incomplete review. Native provider execution is
covered by deterministic adapter/launch tests; no live-provider run was part
of the local acceptance evidence. Guardrail restart regressions simulate
process loss after sealing a granted fix, after writing its trip report, and
before writing the post-guardrail sentinel; physical power-loss durability
was not exercised. Provider failure after a guarded commit followed by a
successful no-op retry is covered with deterministic failure injection,
including a restart before the retry's guardrail scan; no live-provider
failure was induced.
## Direct benchmark isolation delivery (2026-11-02)

The canonical hive-bench baseline is `432e730ea7812246496726fcc9153e98be58eb30`;
Hive's execution baseline is `966211001e76d53da50879a582668b5b2e381607`.
The two isolation files agreed before this fix and agree byte-for-byte after it.
Outside that boundary, the baselines already differ in 37 harness files,
including `hive_driver.rb`, `hive_stages.sh`, campaign/judge code and Slate
comments. Those differences are retained; this is not a wholesale runtime sync.
The original canonical checkout contains unrelated uncommitted changes and is
untouched. The credential changes from the original local branch, including
the CPU proof follow-up, are now published as canonical commit
[`c1e5696944f590ea58985e174b8aff3409191f24`](https://github.com/ivankuznetsov/hive-bench/commit/c1e5696944f590ea58985e174b8aff3409191f24)
in [hive-bench PR #16](https://github.com/ivankuznetsov/hive-bench/pull/16), on
`fix/profile-credential-isolation-delivery`. The branch starts at upstream
`243ef7bb7e2cb3f6ecbe2d5fe3f3ab9c83cff326`, excluding unrelated unpublished
benchmark-results commits from the original clone. Both delivered isolation
files still match Hive's packaged copies byte-for-byte. Publication is complete;
the canonical PR remains open, with its own hosted proof pending in
[CI run 41463576434](https://github.com/ivankuznetsov/hive-bench/actions/runs/41463576434).

Actual GNU Bash 3.2.57 and 5.3.20 passed locally, together with real Docker
credential probes. Both hosted `bench credential isolation` lanes passed on
`ubuntu-24.04` and `macos-15` in
[CI run 41454797098](https://github.com/ivankuznetsov/hive/actions/runs/41454797098)
at `715cbeeeb72ce15e51278a155e40a4c43f6b51d8`. Only wiki documents changed
between that tested commit and the reviewed HEAD. The macOS lane requires
`/bin/bash` 3.2 and fails absent/wrong interpreters.
`minimax-3` and `qwen-2.6-coder` remain
unqualified in `PI_MODELS`; direct default unfiltered v1 passes park them in
`failed` and exit 2 until their routes are verified and configured.

The first hosted Ubuntu credential proof failed before probe execution because
the shared fixture requested eight CPUs on a four-CPU daemon. The real Docker
matrix now requests one CPU; the successful hosted run above confirms that
correction.
Canonical follow-up `8d562e148902dfbfc9b32c4b333ce3d8593f31e3` applies the same
override in `tmp/bench-credential-canonical`. Both local proof gates passed
under a four-CPU rejection shim with actual Bash 3.2.57/5.3.20 and real Docker,
with zero skips (canonical 3 tests/40 assertions; Hive 3/55). That simulation
is separate from the hosted evidence above. The correction is included in the
published canonical commit and PR linked above; canonical hosted proof and
merge remain pending.

## Authenticated release downloads (2026-11-09)

- Not verified: whether an authenticated `github.com/.../releases/download/...`
  request is exempt from GitHub's anonymous-traffic throttling. The 302 is
  served by `github.com` (where the token is sent); the asset itself is served
  by `release-assets.githubusercontent.com`, which never receives the token, so
  auth may only help the first hop. The bounded curl retry is the part that
  covers the CDN hop.
- The install CI and `release.yml` (`release-finalize`) cosign downloads are now
  authenticated (`gh release download` through the API asset endpoint with the
  job token, 5 attempts, pinned SHA-256), via `.github/actions/install-cosign`.
  Still open:
  - The checksum digests are trusted from the upstream release's unsigned
    `cosign_checksums.txt`. They are cross-checked only against the identical
    digests that cosign-installer v3 hardcoded. They are not verified with
    sigstore's signature.
  - The action supports Linux X64/ARM64 only. macOS jobs don't use it.
  - Moving to a newer cosign means updating the version and both digests by
    hand.
  - Even an authenticated API asset download redirects to the release-asset
    CDN, so a CDN-side outage longer than the ~75s of backoff still fails.
- Resolved on 2026-11-27: `release.yml`'s `release-finalize` job now uses
  `./.github/actions/install-cosign` with `${{ github.token }}` instead of
  `sigstore/cosign-installer` v3.10.1 (note: removing that third-party `uses:`
  entry updates `release-candidate`'s `action_lock_sha256`, so new release
  candidates must be dispatched from a post-change `main` SHA).
- The token is attached only when `curl --version` reports >= 7.83. Distro
  curls that backport the redirect fixes without bumping the version stay
  anonymous. Curl builds that report a version they do not have are trusted.

## Attempt memory cap (2026-11-08)

- `memory_limit_exceeded` is recorded in the attempt log and in synthesized
  patrol-fix diagnostics only. The terminal receipt (`receipt_version` 2,
  exact key set) has no failure-reason field, so `hive attempt` views and
  recovery still see a generic `failed` with exit 137. A typed receipt field
  needs a receipt version bump.
- There is no separate `review.ci.memory_max`. Review CI runs as a descendant
  of the review attempt and is already bounded by the attempt scope cap. A
  CI-specific `systemd-run --scope` would create a sibling scope under
  `app.slice` that escapes the attempt cap, so a CI-specific limit should
  instead use a nested cgroup inside the delegated attempt scope. Not
  implemented.
- No memory-based admission: Hive does not delay launches while
  `MemAvailable` is below the cap.
- The `OOMPolicy=continue` gate relies on `systemd-run --version` >= 253. On
  older managers, scopes take no unit action on OOM, which matches the
  intended behavior. This has been verified only on systemd 262.
- `oom_kill` is a cumulative counter for the scope, so concurrent descendant
  kills just before the worker's own `SIGKILL` are attributed to it.

## Attempt scope leftover reaping (2026-11-09)

- What was reaped is recorded in the attempt log only. The terminal receipt
  has an exact key set (`receipt_version` 2), so a structured
  `scope_leftovers` field would need a receipt version bump.
- Killing podman's `conmon` skips podman's own exit cleanup, so the
  container can stay in podman's state as `Exited` or `Stopping` until the
  next `podman` command repairs it. Under the systemd cgroup manager the
  container runs in `libpod-<id>.scope` and conmon in
  `libpod-conmon-<id>.scope` (seen live on Podman 6.1.4), so this reaper
  never touches them. Tagged containers are now removed by
  `ContainerReaper` before this reaper runs; see the next section.
- Pid reuse between the membership read and the signal is narrowed by a
  `/proc/<pid>/cgroup` re-check, not closed. Closing it needs pidfds or
  cgroup v2 `cgroup.kill` on a sub-cgroup that excludes the supervisor.
- Attempts started by an older supervisor, or ones whose supervisor is
  killed with SIGKILL, still leave their leftovers behind. No sweeper
  reaps orphaned `hive-attempt-*` scopes whose attempt record is terminal,
  and no status surface lists them.
- The hivedev window that failed on 2026-11-09 08:20-08:31 recorded Hive
  status `running=3`/`live=3`, and the user journal shows other attempt
  scopes really active at the time. So that drain timeout may have been
  counting live attempts, not only the leftover scope.

## Attempt container reaping (2026-11-14)

- Only containers created through the Podman CLI in the attempt's
  environment are tagged. Real Docker (`dockerd`), `docker compose` or other
  clients talking to `podman system service` over its API socket, and
  `podman --remote` / `podman machine` (macOS) create containers in a process
  that never sees `CONTAINERS_CONF_OVERRIDE`, so they stay untagged. The
  `podman-docker` shim should work because it execs `podman`; not verified.
- An agent that exports its own `CONTAINERS_CONF_OVERRIDE` in a tool shell,
  or that runs Podman against another storage root (`--root`,
  `CONTAINERS_STORAGE_CONF`, `--connection`), escapes tagging or the
  supervisor's `podman ps`. An operator-level override disables tagging for
  every attempt (logged `untagged`).
- Bounded managed-workflow actors (`WorkflowPackage::RuntimePolicy` non-yolo
  scopes) have a closed environment that does not carry the override. They
  are not expected to run Podman, but nothing enforces that.
- Pods are not handled. `podman rm --force` of a pod's infra container
  fails, which leaves the result `incomplete`; the pod itself is never
  removed.
- Containers go before ScopeReaper so conmon is alive during `podman rm`.
  A setsid'ed leftover still in the scope could create a new tagged
  container after the listing; nothing re-lists after ScopeReaper.
- The crash-recovery reap is recorded only in the daemon log
  (`attempt_containers_reaped`), not on the lost attempt record or in its
  attempt log. A supervisor killed while no daemon or one-shot run processes
  lost outcomes leaves its containers until one does.
- Containers leaked before this change carry no annotation and must be
  removed by hand.
- During quiescence the reap gets at least 1 s even when the quiescence
  grace is shorter; a slow Podman then logs `failed` and leaves the
  containers.
- The per-attempt `containers.conf` stays under `open/<attempt_id>/containers/`
  and is not sealed or pruned with the attempt's payloads.

## Review base-conflict gate and rewind archive (2026-11-08)

- Finalize's merge-time handling of `BEHIND` (guarded update-branch) is still
  open.
- The required-checks gate reads only classic branch protection
  (`branches/<base>/protection/required_status_checks`); required checks
  configured through repository rulesets are not counted, and a 403 on the
  protection endpoint is treated as "nothing required". Not live-smoked
  against a PR with a never-created required check.
- Review does not offer an automatic merge-from-base step; the operator (or an
  agent following `reviews/ci-blocked.md`) performs the merge commit.
- Not live-smoked against a real CONFLICTING PR; covered by unit doubles of the
  `gh pr view` rollup only. No e2e scenario runs hosted checks (they are
  disabled in e2e) or a backward approve into 6-review.

## Manual-retry admission identity fence (2026-11-08)

Focused regression coverage exercises foreign existing-live admission through
both the manual and daemon marker-recovery consumers, including successful
retry after the foreign attempt fails. It also covers identity rejection for
accepted and terminal-replay manual admission results. An installed CLI race
with a concurrent operator command has not been live-smoked.

## Remote API deployment evidence (2026-11-07)

The 2026-11-08 manual-retry review fix checkpoint ran `bin/test --all` (16,374
tests across the root and agent-runtime component workers). It reproduced the
existing `/proc/<pid>/environ` `Errno::ESRCH` failures in process custody and
OpenCode tests, plus the process-registry `root_gone_led_group_empty` expectation
mismatch described below. Those source/test files are unchanged from the
feature base. The run also exposed two Patrol Fix status regressions from
applying manual marker recovery evidence to controller workflows; the fix
excludes controllers, with focused status/descriptor regressions rerun locally.
The broad checkpoint is not green and was not repeated after that correction.

CI run `42416154313` could not execute the Rails-backed root integration tests
`remote_operations_test.rb` and `remote_access_acceptance_test.rb` because its
coverage shards installed only the root bundle. Commit `a67eb1f2d9` adds the
web bundle installation to those shards. The dependency setup is repaired on
this branch; a later green CI run is still required to establish acceptance
evidence. Local fixture success does not establish coverage-shard success.

CI run `42429818653` executed the Rails-backed fixtures but failed the remote
acceptance checkout snapshot because its own `git status` refreshed the local
index. The inventory now disables optional Git writes and the acceptance test
forces stale stat data to reproduce that observer effect. A green CI rerun is
still required to verify the corrected coverage shard and aggregate gates.

The token and authentication checks use isolated local installations. Live NAS,
TLS proxy/tunnel and discontinued Hivebox deployment captures are unavailable;
these checks do not establish external-network deployment behavior. The remote
access implementation does not provision a proxy, configure its rate limit, or
change web bind policy.

The broad local execution checkpoint is not green on this host. The existing
`InvocationProcessCustody` can raise `Errno::ESRCH` while reading a disappearing
same-user `/proc/<pid>/environ`; that source is byte-identical to the feature's
starting commit, and standalone cleanup plus unchanged OpenCode tests reproduce
the error. A separate wiki read-only snapshot assertion observed concurrent
worker logs/edits and passed in isolation (2 tests, 52 assertions). The parallel
runner reused one worker's failed log for a later component job, so its complete
earlier failure list was not retained. Focused remote checks pass; a green broad
checkpoint and exhaustive CI coverage remain separate verification obligations. The review
fix pass also reproduced the unchanged process-registry test's evidence mismatch
(`root_gone` versus an additional `root_gone_led_group_empty`) in isolation.
Broad execution overlapped edits and reported stale skill-manifest/reference
expectations; focused post-update projection checks pass. These results do not
establish a green full-suite checkpoint.

## Remote token incident-response limits (2026-11-07)

Existing local verbs can list/revoke tokens, inspect pending daemon requests,
stop web/daemon, or request an installation-wide verified quiescence. No
supported local CLI verb enumerates and selectively cancels all accepted work
for one token. Receipt `principal`/`principal_source`, retained dispatch contexts
and attempt request IDs provide forensic correlation, but require local ledger
investigation. Revocation and web shutdown do not cancel accepted work; queued
requests may run after a daemon resume. See [[remote-access]] for the verified
verbs, their limits, and the per-token revocation cost.

## Owner-command failure limit scope (2026-11-06)

- The repeated-failure limit applies only to `plan-review-run`
  (`CommandProgress::FAILURE_LADDER_COMMANDS`). Other same-stage commands keep
  their existing paths (advance replay + markerless stall, RecoveryCoordinator
  ladder); whether any other owner command needs the same opt-in is unverified.
- The failure signature is exit status plus generation. Durable receipts carry
  no stderr text, so two different errors with the same exit code count as
  identical; the operator blocker names the attempt id for log inspection
  instead of quoting the error.
- The limit is checked after capacity admission, so while capacity is
  saturated a held row reports `attempt_capacity` rather than
  `attempt_failure_limit`.

## Settled-PR review fence (2026-11-06)

- The fence reads only the task journal's latest `pr_observed` /
  `merge_observed` record for the current `pr.md` URL. A merge that the
  watcher has not yet polled (default 5 min) is not seen, and a merge observed
  after `Review.run!` passes pre-flight does not stop the in-flight pass loop
  or a running CI-fix attempt.
- The `hive run` auto-rebase pre-step runs before the review pre-flight, so a
  direct operator `hive run` of a merged task can still rebase (and spawn a
  conflict agent) before the review guard returns. The daemon path is fenced
  earlier, at dispatch.
- A merged PR whose watcher state is `delivered_elsewhere`/`ambiguous` still
  needs an operator `hive archive --reason already_delivered`; Hive does not
  archive it automatically.

## Task-journal custody provenance (2026-11-06)

- Artifact custody now admits growth of `task-journal.jsonl` that preserves
  the captured bytes and adds only complete, previously unseen
  `hive-task-journal-event` records. That is shape verification, not
  provenance: a same-user agent can still append a well-formed forged record
  during its window. A controller-held receipt (e.g. per-append HMAC or a
  runtime-DB append ledger outside the task folder) would close this; not
  designed yet.
- `ce_doc_review`'s plan-review manifest still excludes the journal entirely
  (`ORCHESTRATOR_JOURNALS`), and the daemon hold observer still defers while a
  task lock is live. Both predate the append-only custody and could now be
  simplified; left unchanged pending live validation.

## Canonical hive-bench Pi self-resolution follow-up (2026-11-03)

The planning inspection of canonical hive-bench `main` at
`243ef7bb7e2cb3f6ecbe2d5fe3f3ab9c83cff326` (2026-11-01) found an unresolved
Pi self-resolution defect in `harness/lib/hive_stages.sh:132`: after placing
the reused `/work/.hb/bin` first on PATH, `PI_REAL="$(command -v pi)"` can
discover the existing wrapper that the script then overwrites. Hive's packaged
script has no such discovery; its explicit `HIVE_PI_BIN` launcher owns the
transport extension. Hive's persisted-entry cleanup is independently
deliverable and does not resolve this canonical defect.

The separate repair belongs to hive-bench. It must avoid discovering its own
wrapper, preserve extension injection and caller argv, and fail when the real
Pi executable is unavailable. Future proof should run the full caller twice
against one temporary work directory, with the managed bin first on inherited
PATH, a legacy Pi wrapper, and a sentinel real Pi elsewhere. Require bounded
termination, exactly one sentinel call per run, preserved extension/caller
arguments, and missing-real-Pi failure. Inspect `harness/lib/hive_stages.sh`
and `test/hive_stages_test.rb`; a launcher-based repair may also need
`harness/lib/{pi_bench_launcher.sh,hive_driver.rb}` and
`test/pi_bench_launcher_test.rb`. Select the runner from canonical `AGENTS.md`
and `Rakefile`; extracted shell blocks alone are insufficient proof.

No canonical task identifier, fix, tested commit, or passing external result is
known from this execution. None is a completion condition for Hive's cleanup.
The inspected revision is evidence from planning, not a new external test run.

## Accepted Hive persisted-bin limitations (2026-11-03)

Hive's non-sealed controller cleanup deliberately retains the three-name
legacy-wrapper set (`codex`, `pi`, `grok`) enumerated in historical commit
`b1fd4b1862`. See [[modules/workflows]] for the driver executable-selection
table and [[testing]] for current full-caller cleanup evidence. Three residual
exposures remain outside this repair's scope and do not gate its completion:

- **Stale Claude wrapper:** the driver does not pin `HIVE_CLAUDE_BIN`, so a
  stale `claude` in reused `/work/.hb/bin` can still shadow the PATH-resolved
  executable. The allowlist describes known older wrappers, rather than every
  PATH-resolved agent. OpenCode is excluded with its launcher explicitly
  pinned by `HIVE_OPENCODE_BIN`.
- **Stale gh window:** an existing `/work/.hb/bin/gh` remains first on PATH
  through plan and execute. The existing `HB_REVIEW` block later rewrites and
  chmods it; `HB_REVIEW=0` never rewrites it. Cleanup leaves `gh` untouched.
  Tests observe its preservation immediately after cleanup, before review
  setup can replace it; they do not bless stale plan/execute behavior.
- **Other stale commands:** the non-sealed caller prepends `/work/.hb/bin`
  to PATH for all commands. Unrelated entries such as `hive`, `git`, or `ruby`
  can therefore shadow their intended executables. The initial Hive version
  check uses an absolute runtime path and does not detect a stale PATH-resolved
  `hive`. These names remain outside the three-name cleanup allowlist.

These accepted Hive scope limitations are separate from the unresolved
canonical Pi self-resolution follow-up above. Hive's cleanup does not claim
cross-repository behavioral parity.

## Historical Honeycomb manifest inventory (2026-11-03)

The lossless YAML change proves compatibility with pre-change fixtures and the
preserved legacy-v1 algorithm; it does not inventory a live registry corpus.
A future version that requires single-form byte admission needs an explicit
migration contract and an inventory of retained manifest identities first.
See [[modules/workflow_package]] and [[testing]].

## Task observation boundary (2026-10-02)

Update-only metadata writers, completion clocks, managed-workflow rollback,
approve/decide rollback, and their live callers now retain and revalidate a
process-local directory observation. Focused tests force deletion and copied
same-path replacement before custody, after metadata read, and before
persistence. Supported `hive drop` participates in the project-commit-lock then
task-lease order, so observed run and plan-review claims now serialize with it
without retaining the project lock for their long-running work. Cross-device
cleanup retains the copied directory handle and preserves a destination whose
identity changes before validation. This does not claim protection
against an arbitrary same-user filesystem process that ignores Hive locks and
mutates paths between individual filesystem syscalls; the observation is
transient custody evidence, not a persistent generation authority or an OS
filesystem transaction.

## Refused-model classification (2026-10-16)

ADR-057 treats Codex's `model is not supported when using Codex with a ChatGPT
account` as operator-owned configuration (`model_unsupported`). PR #1473 had
claimed ChatGPT plans also return this text when a model's plan allowance is
exhausted and the model works again later. Neither claim is verified against
Codex source or documentation. If the allowance case is real, those tasks now
wait for an operator retry instead of retrying hourly. Only this Codex sentence
is matched; other providers' "unknown model" errors still take their
generic error path (`provider_error`/`exit_code`) and the normal backoff.

## Review recovery publication proof (2026-11-01)

Focused tests cover incomplete-fix withholding through entry CI, approval on an
unchanged HEAD, per-gate proof after a hosted repair, and publisher reuse after
conflicting or unobservable publication. These paths have not been exercised
against a live hosted PR in this fix pass.

## Review verify-pass follow-ups (2026-10-15)

The final fix pass now gets a verify-only pass (see [[stages/review]]). Open
items:

- **Closed 2026-10-15: on-disk pass guard vs. CI-repair chains.**
  `Review.max_review_pass` used to raise `ConfigError` once a top-level
  `reviews/*-NN.md` exceeded `max_passes + 1`, so a retry of a pass that a CI
  repair during the verify pass had admitted (`max_passes + 2`) landed
  `REVIEW_ERROR reason=config_error`. The ceiling is now
  `Review.admitted_pass_ceiling`: `max_passes + 1`, extended by one for each
  consecutive `kind=ci_repaired` sentinel from the verify pass upward. A pass
  with no admitting receipt still fails loudly. New final verification no longer
  creates these repair chains; legacy admitted pass numbers remain supported.
- **No finalize-side backstop.** 8-finalize does not check that the review's
  `REVIEW_COMPLETE` HEAD matches the branch it finalizes; the fix relies on the
  review loop alone.
- **Operator edits on a `final_fix_unverified` STALE are not consumed.** The TUI
  may open an escalation artifact, but final-stale recovery does not consume
  checkbox edits as fixes. Commit fixes locally and resolve escalations before
  explicit operator/coordinator verification retry, which produces new evidence
  without repair agents. Operator ownership also applies to findings-only stales
  with no escalations file. Explicitly raising `review.max_passes` authorizes a
  changed repair budget; Hive never raises it automatically.

## Hive-owned MCP follow-ups (2026-10-15)

Hive now renders MCP for every agent it launches (plan
2026-10-15-001; [[modules/mcp]]). Open items:

- **Pi floor lives only on the Hive side.** `agents.pi.min_version` defaults to
  `1.0.4` (the first Pi with `--no-mcp`), but the `agent-cli-runtime`
  component's `PI` profile still says `0.70.2`. Raising it needs its own
  package change and release (`docs/RELEASING.md`, "Releasing
  agent-cli-runtime"); until then cfg-less profile lookups keep the old floor.
- **Closed 2026-10-15: live-skills workflow Pi package.** The
  live-agent-skills workflow installed the deprecated
  `@mariozechner/pi-coding-agent` (latest 0.73.1, below the new floor); it now
  installs `@earendil-works/pi-coding-agent`, which the npm registry names as
  its replacement. (The Hivebox image that pinned `@mariozechner/pi@0.70.2` was
  removed by ADR-055.)
- **Bench harness Pi profiles** (`templates/builtins/bench/runtime/harness/`)
  launch Pi outside Hive and still declare `0.70.2`; they pass no `--no-mcp`.
- **Closed 2026-10-16: native Codex reviewer isolation.** The `codex_review`
  reviewer ran top-level `codex review`, which has no `--ignore-user-config`,
  so it kept personal MCP servers. It now runs `codex exec review` with the
  standard Codex MCP launch ([[modules/reviewers]]). Still open: the parser's
  fixtures are one real codex-cli 0.162.1 findings run; the clean-verdict and
  usage-limit fixtures are derived from it, not captured, and no live patrol
  pass has run on the new argv yet.

## Claude headless-only follow-ups (2026-10-14)

The Claude tmux launch mode was removed (ADR-053 in [[decisions]]). Open items
found while updating docs:

- **Review token cost of independent Claude reviewers is unmeasured.** Claude
  reviewers no longer share one session per pass, so prompt-cache reuse within a
  pass is lost. The plan expects review token use to rise slightly; no
  before/after measurement exists in-tree.
- **Headless soak for brainstorm, execute, and review-fix.** These stages ran
  mostly under tmux (the old default), so they have little production soak on
  the headless path. Watch the first real tasks after the change.
- **Existing tasks still on a pre-upgrade tmux Claude.** Recovery relies on the
  operator letting Claude stages finish before upgrading, then killing leftover
  Hive Claude tmux sessions; the new code cannot see such a session. The step is
  recorded in the `## 0.8.0` section of `CHANGELOG.md`, staged ahead of the
  version bump; release prep keeps that section when it bumps to 0.8.0.

## Command-receipt external evidence gaps (2026-09-28)

Resolved for Tier A on 2026-09-28: the compatibility candidate was rebuilt
from a clean archive of baseline `f3de2561` with the current patch
(`82562752…`, whose 31-object inventory matches `CommandSchema::OBJECT_NAMES`
including the installation-wide capacity aggregate). The rebuilt candidate is
`ddc5ecca37a4fa67329ad022c546d03bee71bf6526f2180838ed32dc765971db`, and the
isolated rollback/re-upgrade drill was repeated against a fresh database. The
candidate read and wrote the extended base schema, the current runtime replayed
its terminal receipt without re-executing, and an altered extension failed
closed. The earlier `4ac48a4a…` candidate is superseded. Details are in
`docs/implementation/command-receipt-compatibility-proof.md`. Publication
remains a separate Tier B authorization boundary: no published coordinates
exist, and the candidate is not a distribution.

The producer checkout still has no concrete hivedev C4 request/response
mapping, so local verification covers only the bounded Hive adapters. The
bounded-search record in `docs/command-receipts-c4-comparison.md` is attached
to the hivedev C4 consumer task `c4-implement-durable-command-operations-260923-9817`
(`.hive-state/stages/1-inbox/c4-implement-durable-command-operations-260923-9817/idea.md`)
by hivedev state commit `f54b9b998b4d9b83799283ef175d54e0cee5b2b2`. That
commit is on the local `hive/state` branch and has not been pushed to the
hivedev remote. The Hive follow-up tasks `hive:43362`, `hive:43363`, and
`hive:43364` link the record from their bodies (hive state commit `3cbb2e5e62`).

The project-filter history behavior has a passing real Playwright system test
and an ordered storyboard in
`docs/implementation/browser-history-project-proof.md`, but this execution
context exposes no admitted video-capture channel. The absence of a recording
does not imply a browser failure and is not represented as accepted video
evidence.

## Incident timing calibration (2026-10-14)

The 36-second aggregate advisory cap covers observed hosted totals of 30.577,
30.643, 32.543, and 32.146 seconds while preserving the 16-second
per-scenario ceiling. These runs do not establish a long-run percentile or
separate budgets for each runner class. Revisit the cap after representative
hosted timing history exists; timing remains advisory and does not replace
functional E2E coverage.

A 2026-11-03 hosted run totaled 39.886 seconds (15.904, 14.690, and
9.292 seconds), exceeding the aggregate advisory while all functional checks
passed. This sample does not distinguish runner variance from a performance
regression. The limits remain unchanged; step-level advisory handling now keeps
the overrun visible without a failed job conclusion triggering exact-head CI
repair loops.

## Operator cancellation awaits live validation (2026-09-09)

`archive --reason cancelled` is covered locally for cancellation without GitHub
evidence, live-owner refusal, preserved worktrees, missing prerequisites,
dependency rejection, and Web preview. Deploy a compatible runtime before
creating cancellation receipts in live state; older readers reject the new
reason. Task 43085 is the intended first live validation, not yet archived.

## Automatic outcome capture remains unreliable (2026-09-06)

Execution safeguards (2026-09-14) also tell planning, implementation, and review
agents not to turn collection limitations into implementation blockers. These
instructions guide semantic judgments; they do not prove that every provider
will distinguish missing evidence from a real defect. Capture-tool improvements
remain deferred. Concrete prerequisite inspection is likewise planner guidance,
not an inferred dependency graph or a guarantee that an older execution checkout
matches every semantic assumption in a plan. External history rewrites still
require manual baseline reconciliation when the new entry check rejects them.
Task-scoped planners may lack source access: they record unverified prerequisites
for inspection by the executor in its real checkout, without expanding planner
permissions or treating unavailable inspection as proof of a missing dependency.

Dogfood producers can still fail to obtain controller screenshot receipts or
start the target application. The artifact stage now treats these as best-effort
warnings, not task-completion blockers, without labelling missing or rejected
proof accepted. Rebuilding capture and the Screenote integration is deferred;
this change makes workflow progress independent of that larger project, not
the evidence pipeline reliable. Real implementation rework and source-integrity
failures retain their blocking behavior.

## Betterleaks distribution and recovery verification

Betterleaks 1.8.1 binaries are checksum-pinned for Linux/macOS x64/arm64.
The rewritten curl redirect/auth transport has not been exercised against the
production GitHub release endpoint before merge. Controlled transport fixtures
and a bounded real subprocess timeout check cover local behavior; a separate
anonymous redirect/header capture supplied fixture structure only and does not
close this gap. Review-fix tests also cover permanent curl invocation failures,
safe diagnostic forwarding, and post-transfer hashing across the deadline;
these remain controlled local checks. Warm-cache outage independence requires
all four readable, verified pinned archives; new-pin or inaccessible/incomplete
caches can fail.
Real scanner regression tests run on Linux x64; execution on the other three
targets and packaged installation remain release/CI verification obligations.
Publication range and size fixes have candidate-code checks, but live task
advancement must be verified after an authorized dogfood deployment. Scanning
Git objects does not fetch LFS payloads or decrypt encrypted artifacts.
Ordinary publication hashes stream, but outcome-evidence materialization and
Patrol snapshots still buffer a complete diff. Betterleaks staged-blob checks
start a process per current blob (and matching prior blobs only when needed);
large multi-file commits need throughput measurement before adding batching.

## Test performance measurement limits

The checked-in shard timings come from three completed nightly seeds on
`cce8c398b`, run `33848365560`; that sweep reported missing-history failures and
one provider-exit race, so the snapshot is a scheduling estimate, not a clean
performance acceptance result. Both issues are addressed by the test-flow
change; a future hosted run must establish the new CI wall clock. Timing-guided
selection is not used to skip tests. The local task-capture profile took 16.7s
versus a nightly 178s mean, so no timeout reductions were made from that mismatch.
Focused source-to-test mapping cannot establish every transitive consumer;
shared infrastructure falls back broadly and the full coverage gate remains.

## Ten-table runtime deployment proof

The ten-table runtime and SQL-authoritative attempt records have local regression
coverage, but have not been cut over or exercised in dogfood. The unreleased
bootstrap schema is deliberately rewritten in place; an existing database is
rejected by the schema fingerprint rather than silently upgraded. Deployment
needs a separately implemented and verified cutover that preserves token usage,
task Markdown, and journal history while rebuilding disposable runtime state.
The current `hive migrate --all` does not convert an existing active SQLite
installation to this schema. Neither that command nor a code-only daemon restart
is an upgrade procedure for this change.

The broad local test command on 2026-09-04 stopped at the separate Agent CLI
Runtime OpenCode offline smoke because its default route was absent from the
installed model inventory. Hive's separate main run completed 13,921 tests with
one missing-identity usage fixture error and no assertion failures. The fixture
was corrected to use a registered task ID in the dispatcher's string form;
its 12-test integration file then passed. The final runtime-focused run passed
450 tests. The full main suite was not repeated after that fixture-only fix;
no coverage-gate or live-provider result is claimed.

## Task-journal growth and compaction

`task-journal.jsonl` is append-only and routine reads must validate and fold its
complete history. The bounded process-local Reader cache avoids repeating that
work while a journal and marker are unchanged, but the first read after each
append remains O(history), and no compaction or retention protocol bounds
long-lived journals. Routine cache entries now release raw records and replay
working objects after retaining the projected data and record count. In
particular, high-volume `activity_recorded` timeline events share the authority
stream even when most do not affect the current condition projection. Moving
timeline-only activity to a sibling stream or introducing a compaction protocol
requires a separate design that preserves JSONL as the sole persistent history
authority.

## Web projection reuse and memory measurement limits (2026-09-23)

Web still invokes the active status producer on its five-second polling cycle;
the shared source has a three-second liveness fallback. Extending that fallback
without a complete input stamp would miss in-place journal/review/artifact
changes, referenced terminal dependencies, process exits, and time-dependent
actions. Runtime SQLite/WAL timestamps also change for unrelated observations,
so they do not identify meaningful task changes. Safe reuse needs observations
captured with the projection, or a before/after validation of those inputs.

The existing daemon SQLite status cache is a completed full-tick observation,
not a live display feed. Local observation on 2026-09-23 found a median full
tick duration of 22 seconds and a 50-second interval between starts; one frame
was already 18.59 seconds old when published. A five-second cache-age limit
would not reuse that frame. Incremental ticks check only known state files,
omit raw partial display payloads, and inject dependency-validation holds;
they cannot simply replace the complete Web frame. Useful shared display
reuse needs complete source invalidation, distinct full/row observation times,
and separation from scheduler authority before removing Web's fallback scans.

Exact task admission now limits project policy reads as well as task metadata
and journals to the selected roots and reachable prerequisites. The complete
enrollment index remains available for ambiguity and repository checks.

Routine-cache memory measurements isolate retained Ruby objects after GC;
they do not establish long-running Puma RSS or swap savings. The startup and
request-blocking regressions have deterministic tests. Sustained local Web
memory, snapshot age, and task response times still need measurement after
deployment of this change.

## Main-wiki QMD freshness

LLM-wiki bootstrap now resolves the live `hive-wiki` collection from QMD's
local `index.yml` before legacy filesystem conventions, so stale deleted
`main_wiki_path` values can migrate to the collection's current directory.
This validates directory presence, not index freshness: QMD indexing remains
owned by the bounded refresh runner, and an old collection index can still
return stale search results until its next successful update.

## Unified Patrol Fix live execution

The current simplification keeps historical Architecture Patrol issue-action and
policy fields readable for replay compatibility. The retired issue effect is
still parked fail-closed; removing that persisted vocabulary is separate from
the completed Patrol Fix migration-subsystem deletion.

The Inbox/Fix/Validate/Review/Publish path has focused local proof for exact worktree and
receipt custody, failed-validation continuation, independent decision parsing,
generation-safe rework/reopen, parked outcomes, and exactly-once coding
successors. Local bare remotes and injected GitHub inventories also prove
expected-absence publication, lost-response reconciliation, exact hosted-PR
adoption, strict publication receipts, cleanup diagnostics, and the PR-gated
Done move. The workflow has not yet run a real configured provider or GitHub
publication against a disposable project. End-to-end dogfood belongs to the
plan's final lifecycle verification; no current evidence claims live PR
production.

The one-time importer has focused proof for active-finding selection,
deterministic idempotency, dry-run behavior, and normal `TaskCapture` output.
There is intentionally no migration preflight, cutover state, rollback, or
runtime reconciliation path.
U11 closes the four admission-runtime blockers without adding another
coordinator: the daemon inventories only exact Patrol Fix task manifests,
fails visibly on owned corruption while ignoring unrelated task bytes, binds
the complete owned inventory count/digest/head, and supplies one deterministic
top-64 context capped at 192 KiB. Exact source/alias/lineage overlap ranks
before path and lexical relevance; every selected row carries bounded evidence,
affected code, remediation, manifest digest, and a digest of those exact bytes.
Each reserved decision attempt receives exactly one provider launch through
the existing `ChildSupervisor`, with no candidate-page fan-out. An occurrence
may retry later under bounded provider backoff. A durable AdmissionStore
reservation fences late, expired, restarted, or never-launched children, and
the parent alone retains materialization and source-acknowledgement authority.

The remaining gap is live delivery evidence, not local runtime behavior. The
new fake-provider lifecycle proves both source engines, a cross-source duplicate,
rework, a separately parked escalation successor, one local publication, and
restart replay. The frozen historical corpus exercises the four production LLM
prompt/parser seams and the dogfood report schema can retain one exact source to
PR trace, but no configured real provider, enabled-project discovery round,
hosted GitHub PR, hosted CI, or natural finding was executed in this change.
Keep release/dogfood incomplete until the opt-in historical corpus has actual
provider/model receipts and one naturally discovered finding reaches `done`
with an exact PR and zero duplicate replay.

An August 26 dogfood run exercised the real Pi/Ox Alpha Fix launch and durable
markerless recovery, but exposed that pre-fix first-generation worktrees had
treated Inbox's local checkout `HEAD` as their creation base. On a divergent
operator checkout this carried unrelated local commits into the resulting PR.
New first generations now fail closed onto exact `origin/<default>` OIDs; the
remaining live-delivery proof must come from a task admitted after that cutover
and reach one focused hosted PR.

## Patrol dispatch incident demand baseline (2026-08-26)

The sanitized 600-charge incident replay pins the Patrol/coding, outcome,
generation-stage repeat, stage, and failure-class aggregates without retaining
task identities, provider output, secret material, credentials, or host paths.
It also characterizes the former undifferentiated daily pool: once Patrol had
used all 600 charges, later-stage Patrol progress, first-attempt Patrol work,
and non-Patrol work were all starved even though later-stage ordering remained
stable. Source and focused tests now pace three matching receipt-bound typed
Patrol failures with one durable probe across restart while leaving task
capacity as the shared safety boundary. The remaining gap is installed-daemon load
and UTC-rollover proof over a live representative backlog; the sanitized replay
is deterministic local evidence, not that operational soak.

The preceding seven complete UTC days cannot be reconstructed into a
defensible non-Patrol demand series from the retained Attempts v4 records.
Historical `1-inbox` attempts do not all carry an unambiguous durable workflow
identity, so classifying them as Patrol or coding would invent evidence. No
task-capacity partition is inferred from that missing history: Patrol discovery
already has separate scan concurrency and per-engine daily allowances, while
Attempts capacity remains a shared safety boundary.

**TLDR**: The wiki has broad domain coverage for the current `lib/`, command, stage, TUI, daemon, bot, native Hive web, testing/static-analysis, template/prompt, and release surfaces, but the source-file map below is representative rather than an automatically verified one-file-per-source audit. Remaining gaps are mainly live behavioral verification and a few deeper reference pages.

## OpenCode live validation (updated 2026-08-21)

Strict benchmark campaigns can now require normal execute completion before
judging. Retrying such a campaign intentionally permits the failed cell's
preserved candidate patch to be replaced; the run tree retains attempt logs,
but Hive does not yet provide a campaign-level archive view of every replaced
patch.

OpenCode `1.18.16+` now has deterministic fixtures, a guarded installed-CLI
offline smoke, fake-CLI Hive execute and native Compound Engineering plan
integration, installed-candidate lifecycle proof, and independently
reconstructed mirror projection proof. The component release workflow makes
the real installed-CLI offline smoke mandatory instead of accepting a skip.
The authenticated atomic-edit smoke is intentionally gated
on an explicit backend/model, selected config, credential environment key, and
operator opt-in. Until that gate is supplied, real model transport and live
provider permission behavior remain unverified; an offline inventory check is
not equivalent to a model request.

The Ox Alpha benchmark now supplies authenticated live OpenRouter transport and
has exercised OpenCode `1.18.18` with the Compound Engineering plugin under
parallel load. Repeated exports ending near the same JSON position were traced
to OpenCode issuing one unawaited large stdout write: a controlled reproduction
wrote only 245,760 of 983,152 bytes through a pipe, while regular-file stdout
produced complete parseable JSON. Hive now sends sanitized export stdout to an
unlinked private regular file, enforces the parser's four-MiB bound while
reading it, and still fails closed on malformed evidence. Exports retain a
60-second process deadline, and an inspection failure remains the surfaced task
diagnostic instead of degrading to a generic missing-evidence message. The
strict six-task OpenCode campaign subsequently completed generation, dual
three-sample judging, deliberation, validation, and publication. Its original
token gap is an extraction issue rather than missing provider evidence: Hive
records OpenCode usage in `.hb/hive-home/runtime-control-plane.sqlite3` while redacting raw stream
events. The packaged harness now reads those normalized rows when stream tokens
are absent. The first OpenRouter-backed Sol
deliberation also exposed that the pinned npm Codex entrypoint could see a mise
Node shim but not its active runtime under Hive's narrow agent PATH; the
harness now prepends that pinned entrypoint's own directory for the child only.
The next retry reached OpenRouter but inherited the operator's Codex profile,
project instructions, and tool integrations, turning a one-shot scoring prompt
into a large agent session before OpenRouter rejected the in-flight credit
reservation. OpenRouter-backed Codex judges now run from a private temporary
home and empty working directory with user config, rules, and session
persistence disabled. A real Ox Alpha probe returned the requested score
directly through this boundary. The ChatGPT route now uses the same empty
workspace and ephemeral/config/rules flags while retaining the operator Codex
home only for subscription authentication; a real Sol-ultra probe returned its
score directly there. The separate Pi `all-ox-alpha@max` route is source- and
probe-pinned; its full six-cell campaign remains live evidence until completion.

An August 26 contamination audit found that earlier local campaigns cloned the
current Hive repository and then reset it to the historical base. That removed
the remote but retained newer objects/refs; one Ox Alpha Pi review command did
run `git log --all`, although its captured output did not include that task's
gold commit. No Pi tool call fetched GitHub or named its own reference PR/hash.
The old OpenCode streams omitted tool payloads, so the same negative audit is
not possible for that row. These rows therefore retain a structural
contamination-risk caveat even without confirmed gold retrieval. New candidate
repositories fetch only the exact base at depth one, and strict campaigns bind
provider-only proxy egress into generation identity. Training-time memorization
of a public solution remains outside container control; post-run patch
similarity and private/newer corpus tasks are still needed for that risk.

The first post-audit replacement attempt still exposed a second local answer
surface: the active dogfood Hive checkout was bind-mounted read-only and the
runner's normal gem tree contained the installed `hive-cli` source. Candidate
uid 1000 could read both even though logs show no Pi command opening the active
checkout. Sealed campaigns now use a commit-labelled, root-only Hive control
bundle, remove `hive-cli` from the candidate bundle, and drop Pi/OpenCode to an
uncapable uid 1000 process. A real container proof established that boundary;
the remaining gap is a fresh six-cell Pi/OpenCode generation and judgment run
created after the sealed dogfood deployment.

The same audit found a separate OpenCode fairness defect in the completed high
campaign: its benchmark config granted only `Read`, `Write`, and `Edit`, while
Pi retained shell access inside the disposable generation container. OpenCode
could change files but could not run tests, inspect repository state through
normal shell diagnostics, or verify its work; all six review attempts ended
without an accepted review patch. The packaged runtime now adds the explicitly
qualified `Bash(*)` permission. The container, exact-base checkout,
provider-only proxy, and sealed controller bundle remain the isolation
boundary. The old OpenCode score is superseded pending a sealed six-cell rerun
with that parity grant.

Invocation-token custody now cleans ordinary inherited descendants even after
`setsid` and reparenting, which is the leak observed during live Webmail
dogfood. It is lifecycle cleanup, not hostile-process containment: a command
that deliberately erases the custody environment or delegates a service to an
external manager without forwarding it can evade the inventory. The same
limit applies when a descendant becomes non-dumpable: an unreadable process
environment cannot prove ownership. Unreadable same-user rows are skipped
because unrelated service managers can legitimately have that property. A dedicated
cgroup/namespace owner that preserves OpenCode's required repository writes,
network, and cross-platform support remains a deeper isolation follow-up.

## Parallel Hive web CI exact-head evidence (2026-08-14)

The serial Hive web job took 441 seconds in exact-head run `31818138021`, led
by the 184-second Playwright system-test step and the 149-second Rails
integration step. CI now schedules integration/lint, system, and golden-path
cells independently behind the existing aggregate check name. Exact-head run
`31819264376` passed all three cells and the aggregate. From the first web-cell
start through aggregate completion the path took 246 seconds, down from the
441-second serial job; the system, integration/lint, and golden-path cells took
220, 115, and 111 seconds. This closes the hosted-concurrency uncertainty.

## Sharded CI coverage exact-head evidence (2026-08-14)

The four-way coverage collector and downstream exact merge are locally pinned
at the harness level: all four disjoint file partitions ran, and their 1,546
raw process results merged to 84,609/84,609 covered executable lines with no
unloaded files or result errors. Three collectors were green. The fourth
completed in 560 seconds but one 0.5-second subprocess-start assertion lost a
race while another repository-wide test process saturated the host; that test
passed immediately in an isolated coverage reproduction. The source-byte
heuristic is intentionally only an initial partition, and local green shard
wall times ranged from 187 to 486 seconds. Exact-head GitHub Actions run
`31818138021` then proved artifact upload/download, the exact
100% merge, and the unchanged protected aggregate. The workflow completed in
484 seconds versus the 1,592-second four-run `main` median; hosted shard jobs
took 300, 284, 430, and 388 seconds, and the merge gate took 44 seconds. This
closes the missing hosted-proof gap, while confirming that source bytes are
only an approximate runtime weight: the 146-second fastest-to-slowest spread
identified the third partition as the long pole. A second hosted run measured
that same collector at 440 seconds while the others took 244--294 seconds. CI
therefore split that measured hot partition into two source-byte-balanced
halves. Five-way exact-head run `31821818842` passed at 469 seconds overall;
the two halves took 219 and 280 collector seconds. The unchanged fourth
original partition then became the 370-second long pole, consistent with its
368- and 294-second samples in the prior runs. Six-way exact-head run
`31823734367` passed all 23 jobs at 394 seconds overall. The new pair took 154
collector seconds each (172- and 176-second jobs), reducing the prior
long-pole step by 58.4% while exact 100% coverage and the protected aggregate
remained green. This closes the final hosted-timing gap for the six-way design.

Post-review accounting found that flattened artifact download consumed four
fewer process results than the collectors produced in both sampled six-way
runs. The branch now preserves one directory per artifact and requires a
revision/run/Ruby/shard/test-file/result-list manifest before merging. Focused
tests prove same-basename preservation and rejection of missing, duplicate,
foreign, empty, corrupt, error-marked, and unlisted inputs. Rebased exact-head
run `31861365214` consumed all 1,727 process results across six shards, retained
100% line coverage, and passed all 23 gates. This closes the artifact-transport
and source-catalog ownership proof gap.

## CI velocity measurement gaps (2026-08-22)

PR #1167 now keeps required CI on the hosted-proven six-way byte partition and
adds a complete-set nightly seed-sweep producer. Focused tests prove the sweep
starts, admits exactly seeds 101/202/303 with one shared suite manifest, a
completed suite load, and one positive test count, rejects partial or
incompatible inputs before deriving artifacts, and preserves a
complete failing analysis before its final red verdict. The scheduled workflow
does not exist on the default branch yet, so there is no hosted three-seed
artifact to justify runtime-based repartitioning or an evidence-backed retry
entry. Those consumers remain deliberately absent until a later reviewed PR
can cite the real artifact. The new absolute TUI latency job is likewise
source- and local-run-pinned but has no stable hosted baseline yet; its signal
is advisory while the deterministic scale gate remains required.

## Task workspace forward evidence and live-provider gaps (2026-08-12)

- Tasks admitted before the task-workspace capture seams normally have no
  historical repository/wiki/context receipt, exact child-session identity,
  provider-reported actual model, or attempt-attributed usage. The workspace
  deliberately reports those fields as missing, partial, unavailable, or
  unattributed; no timestamp, prompt, argv, log, artifact prose, or current
  checkout is a trustworthy backfill source.
- `observed_at_launch` proves what the controller captured, while
  `agent_asserted_used` proves only that a validated attempt-bound receipt was
  promoted. Even matching digests do not prove the model consumed every
  selected reference. Providers that do not emit structured actual-model or
  usage data remain unavailable until a durable observation lands.
- Publication behavior is deterministic against injected bounded transports.
  No live credentialed GitHub refresh or live-provider task is required for
  repository verification, and no such run should be cited as implemented
  proof. Authentication, rate limits, deleted branches, and cache staleness
  remain honest advisory states in production.
- The dependency workspace view projects the connected subset of the reused
  bounded status snapshot. If that snapshot lacks other projects or exhausts a
  cap, the component remains partial rather than starting a new fleet scan.
  This is an operator explanation of the existing scalar-or-list `depends_on`
  model, not a separate durable DAG or publication authority.

See [[modules/task_workspace]].

## Operator-first task view Screenote evidence (2026-08-16)

Local Chromium checks cover the architecture, Hive/OpenCode, and
TopGreenDeals task surfaces at desktop and mobile sizes. They prove that the
primary result and usage summary remain visible, exact correlated logs appear
only for the task that needs diagnosis, raw attempts/provenance/timeline and
raw lifecycle noise stay out of the normal view, and the pages do not overflow
horizontally.

Publishing those six captures to Screenote remains unverified on this host:
`~/.config/hive/screenote.json` is absent and no Screenote connector is
available to the agent. Retain this gap until a configured Screenote client
reruns and uploads the six captures, then returns durable review URLs. This
publication gap does not weaken the local browser acceptance evidence.

## Provider-routing trusted captures (updated 2026-08-11)

The U1 provider-routing policy includes a sanitized provenance inventory for
Claude, Codex, Pi, and Grok under `test/fixtures/provider_errors/`. A reviewed
Claude subscription capture now proves that rejected `five_hour` and
`seven_day` rate-limit events can be bound to the admitted account and safely
classified as provider-account `account_quota`. Real Codex and Grok failures
contain only message text, and no Pi subscription session is configured on the
evidence host, so those adapters and every exact-model class remain task-local.
Do not promote prose, HTTP-like text, synthetic fixtures, final messages,
prompt-derived output, or tool output into shared circuit evidence. Expand the
allowlist only after a reviewed, sanitized real subscription capture proves a
stable class and scope.

## Current release gap

- Managed babysitter installation is source- and focused-test-pinned for
  systemd and launchd, including detached-process takeover and safe uninstall
  delegation. A live systemd user-service dogfood is the immediate post-merge
  proof target. Native launchd lifecycle proof remains pending on macOS.

- Release-candidate protected-main dogfood run `31014105054` at exact
  candidate/workflow SHA `f113b6a238c0922e60ceafb091a9b215ce7c451e`
  retained exact terminal evidence, but only seven of fourteen required gates
  passed. The expected `candidate_not_newer` result is joined by harness
  findings: catalog tests lacked historical tags in a shallow checkout,
  managed-Web verification used split arguments unsupported by its equals-only
  verifier, Linux upgrade installation consumed producer-host closure roots
  inside the `/cache` container namespace, and the macOS upgrade lane exited
  without a typed diagnostic. Ordinary CI, artifact/package checks, all
  native installs, baseline freshness, and release E2E passed. Named retry run
  `31015265841` selected only `Candidate version newer`, reused the original
  candidate artifact, and composed every unselected effective row from the
  source run, closing the hosted retry-path gap while correctly remaining
  `qa_blocked`. The U8 coordinator extraction is
  deliberately move-only: current local attempts checkpoint captured INT/TERM,
  not an uncatchable hard crash between a gate result and evidence publication.
  Adding a durable in-progress journal remains a separately admitted behavior
  change rather than hidden refactor scope.
  The local gate repair now covers the three confirmed harness defects and adds
  same-profile macOS shell/Ruby probes plus phase checkpoints without widening
  the sandbox policy. The exact macOS denial remains unknown until a fresh
  hosted run reports the first failing checkpoint; no local test can promote
  this candidate to trusted release evidence.

- Project-owned artifact providers currently require Linux
  `PR_SET_CHILD_SUBREAPER` plus `/proc` ancestry so detached descendants remain
  in exact custody through output drain and teardown. Provider capture fails
  closed on macOS/BSD rather than weakening that guarantee. A portable custody
  primitive and a live conventional-project browser provider remain follow-up
  work; the built-in web recorder is unaffected.

- Native package-layout integration now proves that an installed gem plus
  authenticated, real `git archive` managed bundle resolves `hive-cli` from
  the package root and reaches the setup service seam without a parent
  checkout. The tag workflow also runs the installed proven gem through setup
  against the exact archive bytes later signed and published. There is still
  no checked-in artifact from a newly published Homebrew/AUR/install.sh release
  proving a real service manager reaches ready state on both Linux and macOS,
  nor a live measurement establishing whether the current mutating cold-boot
  readiness window is sufficient on constrained hosts.
- The separately maintained `hive-site` source must mirror the native-first
  setup, foreground, opt-out, Windows/WSL, alias, and package contracts before
  website publication. This repository intentionally has no build-time import
  from that site, so its companion PR and rendered Jekyll/Pagefind verification
  remain external delivery evidence rather than Hive-source evidence.

- Cross-project dependency admission is covered with local-path remotes and
  anonymized multi-project integration fixtures, including stored/live remote
  mismatch. It has not yet been dogfooded end-to-end against two separately
  hosted repositories through daemon dispatch and merge/archive. The current
  implementation intentionally performs no network identity lookup; it trusts
  only normalized enrolled/live `origin` strings and fails closed on missing
  or ambiguous evidence.
- Durable task attempts are race/unit/integration-pinned and the local Linux
  1849 subprocess replay proves caller-loss survival without a daemon. There
  is not yet a checked-in macOS/BSD detachment run or a paid-provider,
  multi-hour daemon-restart artifact; unsupported platforms reject before
  acceptance rather than weakening ownership guarantees.
- Durable attempt capabilities prevent ordinary worker-environment inheritance,
  a dedicated attempt-context store override, public context construction,
  cross-task argv reuse, and PID/session/group substitution. The process-level
  `HIVE_HOME`, `XDG_STATE_HOME`, and `HOME` inputs still select Hive's global
  state root and are part of the trusted launch configuration. These guards do
  not provide privilege separation from hostile same-UID Ruby code with
  arbitrary environment, store, or process-internal access. Closing that
  stronger boundary requires a broker under a separate OS identity (or
  equivalent protected signing/storage authority), not another in-process
  Ruby guard.

- `Hive::ArtifactFirewall` now proves before/after custody for declared anchors,
  rejects non-regular or outside-root required outputs, and verifies
  reconstructable restoration. Baseline identity comes from the same
  descriptor as captured bytes, and restoration refuses a changed protected
  parent. It still runs under the controller's OS user: it cannot prevent
  concurrent same-UID writes, observe undeclared paths, or provide
  process/mount/network isolation or an atomic multi-file rollback. Stronger
  hostile-agent containment remains an OS-level (separate user or VM) or separate-identity
  concern, not a future widening of the in-process report contract.
  Patrol Fix validation now keeps Hive-launched commands in a disposable exact
  checkout and detects authoritative-checkout drift afterward, but a separate
  same-UID process can still race that check; preventing such writes remains
  part of this stronger containment gap.

- Hive now resolves and verifies the current `honeycomb-catalog/v2` and
  `packages/NAME/VERSION/manifest.yml` contract, but the manifest's coarse
  permission disclosure is not generally convertible to Hive's exact managed
  runtime policy. Only low-risk task-local read-only is admitted losslessly.
  The current Bench and Docs Sync seeds therefore resolve/verify but fail
  admission before any install/update write. Close this by adding exact v2
  runtime-policy data or an equally precise Hive enforcement path, then run a
  live install/run smoke. Do not advertise either seed install as working yet.
- The v2-only `hive workflow publish` path is covered by hermetic package,
  receipt, retry, lifecycle, schema, and local CLI tests, but this implementation
  deliberately performs no live external publication. A separately authorized
  smoke must still prove the configured GitHub permission mode and deployed
  registry CI against a disposable package; that evidence must not merge,
  approve, or list the package automatically.
- The built-in `bench` descriptor, packaged stage instructions, self-contained
  runtime snapshot, and `hive init . --workflow bench` path ship in Hive 0.7.0.
  The live Opus/Fable campaign is now a task in the one registered `hive-bench`
  project and has completed two paid, independently dual-judged cells. Its
  installed pre-fix generate instruction then reproduced an id-less quota
  marker after the earlier one-off migration, parking recovery even after the
  cooldown. Source and focused tests now route that marker through
  `Hive::Markers.set`; an installed-daemon retry still needs to prove the fix
  live. A separate campaign-specific Hive project is no longer an intended
  validation target. Honeycomb is not a dependency of this named-workflow path.
  The DeepSeek and Grok expansion then reproduced a second false-success path:
  a provider process returned while Hive's pre-spawn `AGENT_WORKING` marker
  remained current. Source tests now rewrite that state to a recoverable
  `ERROR reason=agent_exited_without_terminal_marker`; a post-merge retry on the
  shared current-main Hive deployment remains the required live proof.
- The packaged mixed Sol/Terra/Grok and Opus/Fable profiles, provider-neutral
  model routes, explicit reviewer identities, and combined Sol-runner selection
  are locally test-pinned; the Opus/Fable profiles now have one paid end-to-end
  cell each, while the remaining profiles retain their existing evidence gaps.

## Internal component boundary gap

- The internal graph retains fifteen catalog rows. Eleven are
  `boundary-ready`; Provider Health, Provider Routing Policy, Provider Routing
  Operations, and Attempts remain `candidate`. Patrol Effect Evidence and its
  U3 migration exception were deleted. Attempts remains unready because Hive
  has no demonstrated need for a supported reconciliation, supervision,
  capacity, loss-processing, cancellation, export, or raw-store lifecycle API.
- U1a1vt closes the inherited `U1A1V-R02-ARCH-002` combined metric proof at
  498 lines / 34 callables / 55 decisions while keeping both files inside the
  per-method R43 limits. The candidate must not be described as boundary-ready
  before U1a1c establishes its first production consumer and removes the fence.
  TextSafety accepts exact frozen plain Values shapes as an internal contract;
  those checks are not provenance or origin authentication, and callers must
  not turn them into an external trust claim.
- No ready component has yet earned standalone packaging. There is no named
  non-Hive adopter, independently installed component artifact, separate
  compatibility promise, or explicit release decision. Those proofs belong to
  `docs/plans/2026-07-25-002-feat-standalone-component-gems-plan.md`; internal
  readiness must not be reported as RubyGems publication eligibility.
- The catalog guard parses literal `require`, `require_relative`, and
  `Constant.new` edges. Dynamic loading, aliases, reflection, factories, and
  same-user monkeypatching remain outside that test-only architecture check.
  A future package candidate still needs an independent package harness and
  security claims grounded in its own runtime tests.

## Source-file coverage (representative map)

| Area / file set | Page |
|-----------------|------|
| `bin/hive`, `lib/hive/cli.rb`, command registration | ✓ [[cli]], [[commands]] cover command registration plus the wrapper-level `--version`, command-local help rewrite, leading JSON boolean grammar contracts, first-`--` option-scan termination, snapshot-based last-recognized-JSON-boolean error-mode semantics, and the `hive new PROJECT` lift-and-rebuild contract that lifts recognized `--workflow`/`--depends-on` (and their `=VALUE`/JSON-boolean forms) from anywhere outside an explicit `--`, rebuilds the `PROJECT TEXT...` tail behind a protective `--`, and leaves a trailing/value-less value option as literal task text. |
| `bin/hive`, `lib/hive/cli.rb`, command registration | ✓ [[cli]], [[commands]] cover command registration plus the wrapper-level `--version`, command-local help rewrite, leading JSON boolean grammar, and pre-dispatch JSON usage-error contracts for required-argument command surfaces. |
| `lib/hive/commands/*.rb` | ✓ `wiki/commands/*` pages cover the active command surface, including setup, daemon, bot, web, init, new, generate-name, status/archive listing, run, stage-action, markers, migrate, findings, metrics, update, uninstall, wiki, bench-submit, and rebase-status. |
| `bin/hive`, `lib/hive/cli.rb`, command registration | ✓ [[cli]], [[commands]] cover command registration plus the wrapper-level `--version`, command-local help rewrite, and leading JSON boolean grammar contracts. |
| `lib/hive/commands/*.rb` | ✓ `wiki/commands/*` pages cover the active command surface, including daemon, bot, web, init, new, generate-name, status/archive listing, run, stage-action, markers, migrate, findings, metrics, update, uninstall, wiki, bench-submit, digest, and rebase-status. |
| `lib/hive/commands/{connect,disconnect}.rb`, `lib/hive/screenote/**` | ✓ [[commands/screenote]], [[modules/config]], and [[stages/artifacts]] cover Screenote OAuth setup, credential storage, MCP injection, and fail-soft artifact behavior. |
| `lib/hive/stages/*.rb`, `lib/hive/stages/review/**` | ✓ [[stages/index]] plus per-stage pages; review submodules are covered by [[stages/review]]. |
| `lib/hive/patrol/*`, `lib/hive/commands/patrol.rb` | ✓ [[modules/patrol]] and [[commands/patrol]] cover ordinary discovery, native finding state, direct Patrol Fix admission, scheduling, and launch allowances. |
| `lib/hive/refactor_patrol/*`, `lib/hive/commands/refactor_patrol.rb`, daemon architecture-patrol scheduling | ✓ [[commands/refactor-patrol]], [[modules/daemon]], [[modules/config]], [[modules/gh]], [[state-model]], and [[testing]] cover merge classification, frozen batches, direct v4 jobs, scheduled slices, discovery claims/checkpoints, and direct Patrol Fix admission. |
| `lib/hive/daemon/*` | ✓ [[modules/daemon]] and [[commands/daemon]] cover dispatcher, healer, queues, merge watcher, status consumer, logging, and service/queue command surfaces. |
| `lib/hive/babysitter/**`, `lib/hive/commands/babysit.rb`, `bin/hive-babysitter-stub-git`, `bin/hive-babysitter-stub-gh.rb` | ✓ [[modules/babysitter]] and [[commands/babysit]] cover the experimental PR babysitter process, lifecycle command, GitHub PR repair loop, generated dry-run launcher handoff, and executable `git`/`gh` default-deny stub API boundaries. |
| `lib/hive/bot/*` | ✓ [[modules/bot]] and [[commands/bot]] |
| `lib/hive/web/**`, `public/`, `hive.gemspec`, `lib/hive/commands/web.rb`, `lib/hive/commands/setup.rb`, `.github/workflows/release.yml` | ✓ [[commands/web]], [[commands/setup]], [[commands]], [[architecture]], [[modules/config]], [[dependencies]], and [[testing]] cover the web routes, managed bundle/install payload, config/API surface, agent-login relay/polling boundaries, favicon assets, and manual e2e contract. |
| `lib/hive/tui/**` | ✓ [[commands/tui]], [[architecture]], and [[token-usage]] cover the MVU/TUI surfaces. |
| `lib/hive/agent.rb`, `lib/hive/agent_limit.rb`, `lib/hive/claude_launcher.rb`, `lib/hive/scripts/interactive_claude_wrapper.sh`, `lib/hive/agent_profile*.rb`, `lib/hive/agent_profiles/**` | ✓ [[modules/agent]], [[modules/agent_profile]], [[stages/index]], [[stages/brainstorm]], [[token-usage]] |
| `lib/hive/config.rb`, `templates/project_config.yml.erb` | ✓ [[modules/config]], [[commands/init]], [[state-model]] cover config defaults/validation plus init-rendered `claude.model` / `claude.effort` pins. |
| `Gemfile`, `hive.gemspec`, `Gemfile.lock` | ✓ [[dependencies]] covers runtime gem constraints, development/test gems, Ruby/Bundler lockfile metadata, the local path gem version, and external CLI dependencies. |
| `.github/workflows/ci.yml`, `config/brakeman.ignore`, `web/config/ci.rb` | ✓ [[testing]] and [[dependencies]] cover the RuboCop, Brakeman, and bundler-audit CI/tooling surface; [[commands/web]] covers the task log-tail and media routes behind the current Brakeman false-positive ignores. |
| `lib/hive/task_action.rb`, `lib/hive/diagnostic_evidence.rb`, status/recovery helpers | ✓ [[modules/task_action]], [[commands/status]], [[modules/execute_waiting_action]], [[modules/diagnosis_agent]] cover red-row diagnostics, read-only `--diagnose` evidence fallback, recovery hints, and the diagnosis-agent write path. |
| `lib/hive/gh.rb` | ✓ [[modules/gh]] covers the shared GitHub CLI helper surface; [[dependencies]], stage pages, [[commands/stage_action]], and [[modules/babysitter]] cover its command-level consumers. |
| `lib/hive/pr.rb` | ✓ [[modules/pr]] covers the local PR URL → `#number` formatter used by the TUI PR column. |
| Core task/state helpers: `task`, `markers`, `lock`, `worktree`, `git_ops`, `rebase`, `workflows`, `metrics`, `secret_patterns`, `protected_files`, `events` | ✓ `wiki/modules/*` pages exist for each named domain. |
| `templates/*.erb` and prompt files | ✓ [[templates]] plus stage pages |
| `openclaw/skills/hive/SKILL.md`, `openclaw/README.md` | ✓ [[commands]], [[operating]], and [[commands/wiki]] cover the single ClawHub `hive-cli` skill, `/hive` slash-command dispatch, guided setup, wiki changelog verification, and publish-shape constraints. |
| `test/unit`, `test/integration`, `test/e2e`, `test/eval`, `Rakefile`, `bin/hive-e2e`, `bin/hive-eval` | ✓ [[testing]] and [[e2e]], including manual-gated Hive web Playwright coverage and eval-runner selector coverage. |
| `test/unit`, `test/integration`, `test/e2e`, `test/eval`, `Rakefile`, `bin/hive-e2e`, `bin/hive-eval` | ✓ [[testing]] and [[e2e]], including manual-gated Hive web Playwright coverage and the checkout-only Telegram bot eval runner. |
| `test/unit`, `test/integration`, `test/e2e`, `test/eval`, `Rakefile`, `bin/hive-e2e`, `bin/hive-eval` | ✓ [[testing]] and [[e2e]], including manual-gated Hive web Playwright coverage, eval-runner selector coverage, `bin/hive-eval`'s checkout-local usage boundary, the explicit `HIVE_EVAL_NO_JUDGE` env-clearing contract, and `bin/hive-e2e` replay / leading-JSON-help contracts. |

Uncertainty: this table was refreshed manually from targeted source, dependency-manifest, executable-entrypoint, and wiki reads on 2026-06-16, with the eval-runner row targeted again on 2026-06-17. It verifies domain coverage, not exact one-to-one file coverage or installed release-bundle behavior. The 2026-06-15 wrapper refresh source-inspected `bin/hive` and `test/integration/cli_version_test.rb`, and the 2026-06-16 e2e refresh source-inspected `bin/hive-e2e` plus `test/e2e/lib/hive_e2e_binary_test.rb`; neither found an in-tree artifact proving packaged RubyGems/Homebrew/AUR `hive` wrapper behavior or live patrol/babysitter consumption of `bin/hive-e2e` replay error envelopes. The 2026-06-16 clipboard refresh source-inspected `lib/hive/tui/clipboard.rb` and `test/unit/tui/clipboard_test.rb`; it found the fixture stabilization documented in [[testing]], but no checked-in artifact proving the hosted Ruby 3.4.9 coverage job passed after commit `5389920e` or that the real Wayland/X11/macOS clipboard probes were live-smoked after the test-only fixture change. A future refresh could add a small script that compares `rg --files lib/hive` to `wiki/**/source:` patterns and reports unmapped files.

Latest refresh note (2026-06-16): the babysitter gh-hostname dry-run audit remains source- and unit-pinned only. This refresh found no in-tree artifact for a full live-agent `hive babysit --once PROJECT --dry-run` run after commits `a86ca033` and `ede81ac7`.

## Open questions about the codebase

### 2026-06-22 dependency-stacking placeholder branch investigation

Branch-creator inventory for the U1-U10 inversion dogfood found no separate
in-`lib/` creator for normal task slug branches. The only normal slug branch
creator is `Hive::Worktree#create!`'s `git worktree add -b <slug> <base>` path;
`Hive::Babysitter::Worktree` creates only `hive-babysitter/pr-*` branches from
PR refs, and `Hive::GitOps` branch operations in this area delete/drop branches
rather than pre-create task slugs.

The leading root cause is therefore a stale placeholder left by an earlier
collapsed execute attempt: the first run resolved a dependency override to the
default branch, created `<slug>` from that default, then halted with
`EXECUTE_WAITING reason=no_worktree_changes` or otherwise removed the worktree
while leaving `refs/heads/<slug>` behind. Later runs hit the existing-branch
attach path and kept the placeholder on the default branch. The current fix is
the `Hive::Worktree` hardening documented in [[modules/worktree]] and
[[modules/task_dependencies]]: empty placeholders with a stacked override are
re-pointed, local prerequisite branches are preferred over default fallback,
and branches with real commits remain preserved. Remaining uncertainty: no
checked-in live dogfood artifact yet proves the U1-U10 stacked sequence after
this fix.

1. **Has `hive run` been smoke-tested against a live `claude` v2.1.118?** The plan calls for this before declaring the MVP done. No evidence in tree (no `docs/solutions/` notes, no `docs/smoke-results.md`).
2. **Has `hive init` been run against a real project yet?** Planned pilot, but the working tree shows no first commit on `~/Dev/hive` itself, so the pilot may not have started.
3. **Is `hive/state` reachable after `git gc`?** The plan recommends `git config --add gc.reflogExpire never refs/heads/hive/state`. This is documented in [[decisions]] ADR-003 but not enforced in `Init#call`.
4. **Does the pilot project's pre-commit hook chain (lefthook/overcommit/husky) misbehave on `.hive-state/` commits?** The plan flags this as a known caveat to verify on first init; outcome unrecorded.
5. ~~**macOS PID-reuse fallback**~~ — closed 2026-04-25. `Lock#process_start_time` now tries `/proc/<pid>/stat` first, falls back to `ps -o lstart= -p <pid>` on macOS / BSD / containers without `/proc`. Returns nil only when neither source works.
6. **E2E surface matrix** — `bin/hive-e2e run` is green locally on Linux with tmux 3.6a, but the follow-up matrix across macOS and a different tmux minor version is still open.
7. ~~**Asciinema local verification**~~ — closed 2026-04-30. `/usr/bin/asciinema` 3.2.0 is visible on this shell's PATH, and a smoke run created an asciicast v2 file. `HIVE_ASCIINEMA_BIN=/absolute/path/to/asciinema` remains the fallback for installs outside PATH.
8. **R2 misdiagnosis artifact validation** — e2e artifacts exist, but the "fresh agent course-corrects from a wrong first diagnosis" case needs the first organic failure or a third-party synthetic failure.
9. **Codex and Pi token usage payloads need real-stream refinement.** [[token-usage]] ships zero-fill extractors for missing or unrecognized usage payloads so hive-driven spawns still record rows, but the exact non-zero JSON shapes should be updated after one captured Codex and one captured Pi spawn.
10. **`live_task_lock` daemon behavior is unit-pinned but not live-smoked.** PR #151 adds StatusConsumer parsing, stale-healer skips, and dispatcher capacity accounting for rows whose only liveness signal is a verified task `.lock`. Unit tests cover the contracts; no live daemon restart/rebase smoke artifact was found in-tree.
11. **Claude launch flags should be live-checked against current Claude Code.** Config, init prompts/schema, and headless argv tests now cover `claude.permission_mode` plus the new `claude.model` / `claude.effort` pins. There is still no recorded live run proving every accepted permission mode, `--model default`, and explicit `--effort low|medium|high` still match the installed Claude CLI's current behavior.
12. **Local git index health affected the 2026-06-01 wiki refresh.** `git status --short` failed with `fatal: unable to read 7afa1ea39e410defd0219acecd295e3108f5f93a`; `git ls-files -s` mapped that blob to `plugins/zoom/CONTRIBUTING.md`. The index also staged deletions for several wiki pages while the files still existed in the working tree. This refresh verified the committed docs change via `git show HEAD` and direct source reads, but a normal clean-tree check remains unresolved in this checkout.
13. **PR #244 final verification remains before merge.** The 2026-06-03 repair adds focused coverage for queue claim sidecars, recovery-sequence continuations, and the unbounded timeout default, but the branch still needs its final focused test/rubocop pass, `/ce-code-review`, and hosted CI before merge.
14. ~~**`Markers.current` can mis-read example markers embedded in a tmux-pane-capture `task.md`.**~~ — closed 2026-10-14. The Claude tmux launch runtime was deleted (Claude launches only as headless `claude -p`; see ADR-053 in [[decisions]]), so no stage writes a pane capture carrying the stage prompt into `task.md` any more; `Hive::Agent` writes only markers there. `Markers.current` still returns the last marker in the file, so a hand-edited `task.md` that contains example markers would still mis-read. Original record: `MARKER_RE` in `lib/hive/markers.rb` scans the *entire* state file and `current` returns the *last* match (and `set` -> `replace_last_marker` rewrites the last match). In tmux-mode stages, `task.md` is a pane capture that includes the stage prompt, whose instructions contain literal example markers (e.g. ``the hive runner sets `<!-- REVIEW_COMPLETE pass=1 browser=skipped -->` after...``). Normally the real terminal marker is appended after the capture, so `current` returns it. But the documented manual re-review recovery (`markers.rb:21` - "hand-edit `task.md` and delete the marker comment") removes that trailing marker, after which `current` falls back to an embedded *example* marker and mis-classifies the task - e.g. a reset 6-review task reads as `review_complete`, so the daemon dispatches `hive artifacts` (advance) instead of re-reviewing, and `hive run` short-circuits "already complete". Observed 2026-05-26 forcing a re-review on writero tasks; worked around by appending an authoritative `<!-- EXECUTE_COMPLETE -->` at EOF. Fix options: anchor markers to a sentinel region / dedicated trailing block, strip prompt bodies from the state file, or have `current`/`set` only honor markers outside fenced/quoted prompt content. See [[modules/markers]].
15. **Babysitter dry-run default-deny stubs are unit-pinned but not live-agent-smoked.** As of the 2026-06-24 relative real-binary hardening, `Hive::Babysitter::DryRunEnv` generates `git` / `gh` wrapper launchers that overwrite `HIVE_BABYSITTER_REAL_GIT` / `HIVE_BABYSITTER_REAL_GH` with parent-resolved absolute realpaths and `HIVE_BABYSITTER_DRY_RUN_LOG` with the worktree-root skip log before invoking the shared stubs, so command-local overrides cannot redirect allowlisted passthrough or skipped-command audit records. The shared stubs also exit 127 on unset or non-absolute real-binary handoffs, so relative values such as `bin/git` and `bin/gh` cannot be re-resolved inside the PR worktree. The `gh` stub deletes command-local `HOME`, `GH_CONFIG_DIR`, `XDG_CONFIG_HOME`, `HIVE_BABYSITTER_TRUSTED_GH_CONFIG_DIR`, `GH_HOST`, `GH_REPO`, and enterprise-token env before passthrough, then points both `HOME` and `GH_CONFIG_DIR` at a fresh empty temp dir so `gh` cannot read caller/user config while still having a writable state location. The stubs allow only known read-only `git` / `gh` commands, skip implicit-write `gh api` payload calls unless the method is explicitly GET, still skip explicit-GET local file/input/cache writes, pass plain/non-token `gh auth status` while skipping token-revealing `--show-token`, bare `-t`, clustered shorthand forms such as `-at`, `-ta`, and `-ath`, and hostname forms such as `-h`; block browser-launch flags; block gh host-redirection selectors (`--hostname`, host-qualified `-R` / `--repo`, host-qualified repo/PR operands, and full URL `api` operands); reject read-looking `git` invocations with executable or file-writing options; skip `git log` / `git show` `--show-signature` plus `log` / `show` / `rev-list` `%G` formats; skip `git log` / `git show` remerge-diff options and pin `log.diffMerges=separate` so `-m` / `--diff-merges=on` cannot inherit a repo-local remerge default; reject every leading global config override; fail-closed on known exec-capable git environment seams (`GIT_EXEC_PATH`, `GIT_EXTERNAL_DIFF`, `GIT_SSH_COMMAND`, `GIT_SSH`, `GIT_ASKPASS`, `SSH_ASKPASS`, `GIT_PROXY_COMMAND`, `GIT_CONFIG_PARAMETERS`, `GIT_CONFIG_COUNT`, `GIT_CONFIG_GLOBAL`, and `GIT_CONFIG_SYSTEM`); run git read passthrough hermetically with user config neutralized (HOME/XDG_CONFIG_HOME redirected, `GIT_CONFIG_*=/dev/null`, `GIT_OPTIONAL_LOCKS=0`) plus `core.fsmonitor=false`, `core.askPass=`, `log.showSignature=false`, `--no-ext-diff --no-textconv`, and local external diff/textconv/fsmonitor/helper-path/signature verification disabled; and write skipped-command audit logs only after a regular-file/current-uid preflight plus a no-follow, nonblocking open with control-character escaping. `test/unit/babysitter/dry_run_env_test.rb` verifies those guards with recording fake binaries, including PATH overlay wrapper handoff, relative PATH real-binary canonicalization, non-absolute real-binary refusal, real-binary and skip-log override resistance, gh tempdir config isolation against command-local home/config env, gh host selector skips and host/config env scrubbing, fresh empty gh HOME/config roots, `GIT_EXEC_PATH` skips, `remote show` without `-n`, exact read-only `git branch` forms versus mixed branch mutations, `gh api` file/cache variants, symlinked skip-log refusal, FIFO skip-log refusal without blocking, escaped ASCII control characters, env seam skips including malformed `GIT_CONFIG_COUNT`, `GIT_ASKPASS` / `SSH_ASKPASS`, HOME/XDG config isolation, invalid-real-git diagnostics, subcommand `-p` passthrough, grep/ls-files read-option exceptions, textconv/filter/signature/remerge blocking, and pathspec separator handling. The 2026-06-19 post-fix audit found no artifact showing a full `hive babysit --once PROJECT --dry-run` live-agent run after these dry-run stub changes.
Residual audits of commits `6a6cf990`, `2d15e9ee`, and `5e8723fa` carried this babysitter dry-run uncertainty forward after checking the residual diffs, source commit `f12c46c7`, and current source/tests; no additional in-tree live-agent smoke artifact was found.

16. **Bot suppress-while-answering behavior is unit-pinned but not live-smoked.** Commits `0d9bf875` (merged PR #281) and the PR #281 review follow-up add `ConversationStore#active_for_slug?`, inject the store into `NotificationDispatcher`, wire the same store through `Supervisor` startup and SIGHUP reload, mutex-guard the store for Telegram/status-poll thread sharing, scope suppression by project+slug where possible, and log `notification_skipped_active_conversation`. `test/unit/bot/conversation_store_test.rb` and `test/unit/bot/notification_dispatcher_test.rb` cover TTL expiry, same-slug suppression, different-slug/project non-suppression, nil-project fallback, recovery/error non-suppression, no stale dedup entry, re-alert after conversation end, and concurrent access. No artifact was found showing a live Telegram bot plus daemon WAITING-flap reproduction after the change.
17. ~~**Tmux-session disappearance is unit-pinned but not live-smoked.**~~ — closed 2026-10-14. The Claude tmux launch runtime was deleted (Claude launches only as headless `claude -p`; see ADR-053 in [[decisions]]); no Claude stage runs in a tmux session, so the live smoke can no longer be performed. `daemon/stale_agent_healer.rb` still reads the legacy `tmux_session_terminated` reason for task records written before the upgrade. Original record: Commit `71db09c7` added `test/unit/claude_launcher_test.rb` coverage proving that `Hive::ClaudeLauncher.wait_for_terminal_marker` stamps `ERROR reason=tmux_session_terminated` when `runner.session_exists?` turns false before a marker arrives, and reports a pane-readability error if the tmux session check itself fails. Current recovery tests prove that this marker follows the same cooldown, coordinator admission, marker-id guard, and workflow-derived retry argv as every other `ERROR`; there is no TUI auto-healer or `3-plan`-specific clear/requeue branch. Branch `fix-claude-tmux-ready-detector-260629-50cc` documents the correct local-gem validation path for Claude tmux launcher-script packaging fixes in [[operating]], and source/tests show the gemspec includes `lib/hive/scripts/**/*.sh`; this refresh still found no in-tree artifact of a locally built `hive-cli` install replaying the affected Claude tmux task to `WAITING` or later. No in-tree artifact was found for the full live path: kill a real managed tmux session during a Claude-backed brainstorm/plan/execute/artifacts/finalize run, observe the marker through `hive status`, let the daemon submit it to the coordinator, and verify repeated cooled retries eventually advance after the external fault is repaired.
17a. ~~**Claude/tmux review-fix Stop-hook fallback is integration-pinned but not live-replayed.**~~ — closed 2026-10-14. The Claude tmux launch runtime was deleted (Claude launches only as headless `claude -p`; see ADR-053 in [[decisions]]); the Stop hook and the review-fix completion fallback were removed with it. Tasks already stuck on this marker are covered by the manual evidence check in `docs/recipes.md`, and the `claude_completion_fallback` event type stays readable in journals. Original record: Branch HEAD narrows the manual recovery note for `REVIEW_ERROR phase=fix reason=fix_failed message="claude stop hook did not signal completion"` to require a live tmux session and code-change evidence: a new fix commit, dirty worktree pending Hive post-fix auto-commit, or whole-pass no-change where all findings were dispositioned `RESOLVED/NO-FIX:` with no unapplied `[x] AUTO-FIX:` line. Current source and `test/integration/run_review_test.rb` cover the same predicate through `handle_fix_completion_fallback`, including `claude_completion_fallback` audit emission for commit/no-change evidence and rejection when commit/no-change evidence or escalation clearance is missing; `test/unit/daemon/stale_agent_healer_test.rb` covers unbounded cooldown retries for the residual known stop-hook marker. This refresh did not find an in-tree artifact replaying a real stuck task through a live Claude/tmux review-fix session, nor one proving the documented recovery tasks advanced after applying the narrowed evidence check.
18. **Telegram idea attachments and voice notes need live Bot API/download smoke evidence.** The 2026-06-03 wiki refresh verified commit `af183c0b` against router/handler source and the local unit/integration tests that cover media classification, project-pick collection, and `commit_idea` routing. The 2026-06-05 voice refresh verified commits `e96e024b`, `1e61c1ff`, `9a79198a`, `a740bab7`, and `21813bb2` against Telegram voice metadata parsing, `Hive::Bot::Transcriber`, transcription config validation, transcript draft phases, router/handler confirm/edit/discard routing, and focused unit tests. The checked-in `test/fixtures/voice/voice-idea.oga` fixture now lets the secret-gated voice E2E run when credentials are present, and `TG_IDEA_MODE=voice test/e2e/tg/run_idea_e2e.sh` seeds both a new audio idea and an audio `/answer` path. There is still no in-tree artifact proving a real Telegram `getFile` + download + `Hive::Commands::New#call!` capture or audio answer write has been smoke-tested against the live Bot API, nor an artifact proving live OpenAI audio transcription with `HIVE_WHISPER_API_KEY`.
19. **`hv` unsafe fallback-path removal is unit-pinned but not live-smoked.** Commit `00a8bca5` removed `/usr/bin/hive` and `/opt/hive/bin/hive` from `bin/hv`'s implicit candidate list so the fallback launcher does not accidentally exec Apache Hive from common system locations; `test/unit/hv_test.rb` covers the removed path strings and the `HIVE_BIN_OVERRIDE` custom-path escape hatch. This refresh did not find an in-tree artifact showing a live host with Apache Hive at one of those paths and the installed `hv` wrapper returning the new exit-127/custom-override behavior.
20. **v0.3.0 release prep is source-synced but not artifact-verified in-tree.** Commit `64b11b41` sets `Hive::VERSION` and `Gemfile.lock`'s path gem to `0.3.0`, adds the `CHANGELOG.md` release section for hivebox alpha, session-limit healing, dispatch-request/drop schema v2, golden-path E2E, and Windows installer harness coverage, and points README/install Linux installer snippets at `v0.3.0`. The committed `Gemfile.lock` diff changes only the local `hive-cli` path-gem version; no third-party dependency constraints or resolved versions changed. Commit `aa160a2c` hardens the pinned v0.1.0 install-smoke verifier's `jq` provisioning path, and PR #474's post-push GitHub Actions run `27500473396` passed `verify-release.sh (end-to-end behavior)` at that head. This refresh still did not find an in-tree artifact showing `packaging/verify-release.sh --version=v0.3.0`, channel verification against a published GitHub Release, Homebrew tap update, AUR package, or a published `ghcr.io/ivankuznetsov/hivebox:0.3.0` image after the tag exists.
21. **Daemon/TUI latency reductions are unit-pinned but not live-smoked.** Commits `0f4d9373`, `c1a63370`, and `7375c51d` remove the daemon SUCCESS cooldown, add the `daemon.fast_poll_sec` cheap child-reap/state-file mtime probe, and make `Hive::Tui::StateSource` skip `Status#json_payload` reparses when its watched mtime fingerprint is unchanged. Unit tests cover the controller, dispatcher, config bounds, and TUI state source. This refresh did not find an in-tree artifact showing a live daemon plus `hive tui` run where a completed child advances to the next stage within the intended ~1s window and the TUI avoids unchanged-status reparse work under real project load.
23. **Archive listing is unit-pinned but not live-smoked.** Commits `01e86e1a` through `93fb45fb` add `Hive::ArchiveFilter`, required `tasks[].folder_mtime`, daily text/TUI hiding for old `9-done` rows, an unfiltered TUI Archive pane, and no-target `hive archive` listing/JSON filtering through `Hive::Commands::Status`; the archive-filter cleanup removes the dead `marker_name` input from `ArchiveFilter.hide?`, making the marker-agnostic age policy explicit. Focused unit/integration tests cover the policy, status text/JSON boundaries, TUI projection/cursor behavior, CLI routing, and empty archive message, including marker-independent hiding and fail-open behavior when no timestamp is available. This refresh did not find an in-tree live artifact from a real registered project showing the full operator workflow (`hive status`, `hive tui` -> `z`, `hive archive --json`) after aged done folders exist.
24. **Provider-limit recovery is unit/integration-pinned but not post-fix live-smoked.** `Hive::AgentLimit` and the headless and review writers classify quota/rate/usage-credit walls as `limits_reached` while filtering healthy UI-limit text. Provider reset dates remain visible estimates, but the daemon schedules readiness solely from the latest quota marker mtime, submits after the default one-hour interval even when the provider advertises a later date, and never exhausts a recovery budget. `test/unit/agent_limit_test.rb`, `test/unit/daemon/{stale_agent_healer,recovery_coordinator}_test.rb`, and `test/integration/daemon_auto_retry_test.rb` pin the display/scheduling split, shared cooldown, durable-history retry count, and repeated unbounded retries. No in-tree live artifact yet shows an installed daemon observing a real July-25-style hold, retrying after a user resets usage/switches account/tops up credits, and advancing the task while status/TUI retains the provider estimate. A large cohort limited at the same time can also become eligible in the same daemon tick; normal concurrency caps still bound dispatch, but that synchronized recovery shape has not been live load-smoked. 6-review reuses succeeded reviewer outputs only across a *triage*-limited retry ([[stages/review]] `ReviewerReuse`); a pass parked by a limited CI fixer at the clean boundary, or a `reviewer_partial_failure` whose only failed reviewer was quota-limited (a non-limit reason, so it is paced by the generic retry backoff, not the hourly limit cooldown), still re-runs every reviewer on retry. Reuse is not yet live-smoked against a real limited triage.
25. **Babysitter stale-runtime restart was live-smoked and exposed a restart argv bug.** On 2026-06-07, a live detached babysitter started before the current checkout correctly printed the stale-runtime restart recommendation, but `hive babysit restart --detach` daemonized after running through the `restart` code path and left the long-lived process recorded as `ruby bin/hive babysit restart --detach`. A second restart then blocked while waiting on that same process. The fix re-execs detached restart as the canonical `hive babysit start --detach` command before daemonizing, resolves the stable installed wrapper through `Hive::InvokedBinary.path`, aborts restart if stop leaves a potentially live PID behind, keeps the 600-second stop drain for active PR repair agents, and removes stopped/stale PID files only when the current payload still matches the one being stopped; `test/unit/commands/babysit_test.rb` covers the detached re-exec, wrapper resolution failure, refused-stop abort, re-exec failure, post-grace exit race, and replacement-PID preservation contracts. The branch was live-smoked locally by replacing the stale process and verifying the long-lived argv became `ruby bin/hive babysit start --detach`.
26. **Babysitter dirty-priority selection and pre-fix residue snapshots are test-pinned but not live-smoked.** The dirty-priority change has `Hive::Gh.list_open_prs` request `mergeStateStatus`, sorts `DIRTY` / `BLOCKED` / `UNSTABLE` PRs ahead of `BEHIND` / `UNKNOWN` and neutral states before applying `babysitter.max_concurrent_prs`, and changes the 6-review pre-fix `CleanExit` path so `reason: :pre_fix_dirty_worktree` snapshots all residue even when it is outside `review.fix.auto_commit.scope_check`. `test/unit/babysitter/project_tick_test.rb`, `test/unit/gh_test.rb`, and `test/integration/run_review_test.rb` cover the selector and in/out-of-scope pre-fix residue commits. No in-tree artifact was found showing a live `hive babysit PROJECT` run recovering a newer `DIRTY` PR from a large open-PR backlog, nor a live Claude/Codex-backed 6-review run where an out-of-scope pre-fix residue snapshot is inspected/reverted by an operator.
27. **`bin/hive-e2e` executable JSON/usage contract is focused-test pinned but not live-wrapper smoked.** Commit `d51455e6` starts Thor in `debug: true` and maps `Thor::Error` through the outer rescue so human unknown-command and missing-argument invocations exit `64`, matching the JSON envelope path. Commit `96242e97` removes a duplicate `Hive::E2E::Binary.start` call so successful `list --json`, `clean --json`, and `clean --json --dry-run` invocations emit exactly one top-level JSON document on stdout. Commit `cb986b33` changes `hive-e2e replay` so an existing `repro.sh` must be a regular executable file before `exec`; non-executable repro scripts now exit `78` with JSON `error_kind: unusable_repro` instead of falling through to a generic process failure. Branch HEAD keeps `--json --help run` / `--json -h run` on the human command-help path while preserving JSON envelopes for non-command help trailers such as `--json --help missing` and option trailers such as `--json --help --filter tui`. `test/e2e/lib/hive_e2e_binary_test.rb` covers the source-tree executable, including a temp-run `repro.sh` with mode `0644` and the recognized-command help variants. This refresh did not find an in-tree artifact showing a live patrol/babysitter wrapper consuming those `bin/hive-e2e` JSON surfaces, the `unusable_repro` replay path, or the leading-JSON command-help path; `bin/hive-e2e` is a checkout-only harness rather than a packaged `hive-cli` executable.
28. **Finalize unpushed-commit auto-retry is unit-pinned but not live-smoked.** `Hive::Daemon::StaleAgentHealer` submits an `8-finalize` `ERROR reason=unpushed_commits` row after the universal cooldown when no task lock is live. `RecoveryCoordinator` then owns the identity-guarded transition and workflow-derived `hive finalize` retry, preserving normal clean-exit, auth, and push checks. `test/unit/daemon/{stale_agent_healer,recovery_coordinator}_test.rb` covers live-lock refusal, marker identity, safety, and unbounded retry; `test/integration/run_finalize_test.rb` covers finalize writing the marker on persistent push failure. This refresh did not find an in-tree artifact showing a live daemon observing such a finalized red row, coordinating the retry, and eventually succeeding after the underlying push failure is repaired.
29. **Wrapper help/JSON/new-text grammar is checkout-pinned but not release-install-smoked.** The PR #427 wrapper work keeps `bin/hive` and `bin/hive-e2e` aligned with Thor's boolean grammar: option-bearing help requests like `hive approve --from 2-brainstorm --help` / `bin/hive-e2e run --filter tui --help` stay non-mutating, leading accepted JSON booleans like `--json=true status` dispatch as command-local options, malformed JSON assignments such as `--json=1` / `--json=yes` fail before Thor treats the value as a command argument, task target, or e2e run pattern, and duplicate wrapper booleans use the last recognized flag so a final `--no-json` or `--json=false` chooses prose. Commit `36f7499a` expands `bin/hive`'s pre-dispatch JSON usage-error mapping beyond the original `run` / `approve` / `markers` cases to the required-argument workflow, drop, findings, and rebase-status surfaces; commit `25082ee4` adds the missing patrol mapping so `hive patrol --json` without `PROJECT` emits the `hive-patrol` envelope with `error_kind: "error"` instead of prose-only stderr. Registered schemas use `Hive::Schemas::ErrorEnvelope`, while `hive-rebase-status` remains an unversioned sibling payload. PR #478 added the `hive new PROJECT` text-tail boundary, later superseded by the lift-and-rebuild contract in `bin/hive`'s `lift_new_options!`: allow-listed `--workflow`/`--depends-on` (and their `=VALUE` and JSON-boolean forms) are lifted from anywhere outside an explicit `--`, the remaining `PROJECT TEXT...` tail is rebuilt with a protective `--`, and a trailing/value-less value option stays literal text instead of eating PROJECT; `test/integration/new_wrapper_argv_test.rb` pins this argv behavior. `test/integration/cli_version_test.rb`, `test/integration/cli_usage_error_json_test.rb`, and `test/e2e/lib/hive_e2e_binary_test.rb` cover the checkout binaries and representative schema/new-text mappings. This refresh did not find an in-tree artifact showing the packaged `hive` executable generated by RubyGems/Homebrew/AUR exercising the expanded wrapper path; `bin/hive-e2e` is intentionally excluded from the gem payload and remains a checkout harness only.
30. **Bot Codex draft-assist retirement is source/unit-pinned but not live-smoked.** Commit `723906be` deletes `Hive::Bot::CodexConversation` and `templates/bot_brainstorm_codex_prompt.md.erb`, removes the `codex_write:` / `codex_edit:` / `codex_cancel:` callback parser branches, removes `start_codex` / `confirm_codex_draft` router actions, drops `bot.codex_budget_usd` / `bot.codex_timeout_sec`, and bumps bot structured logs to `hive-bot-log.v2` without the three `codex_*` events. Commit `c680ac29` then removes the leftover `ConversationStore` draft/confirm fields (`history`, `draft`, `awaiting_confirm`), deletes `pending_confirm_count`, and drops the unreachable `/done` pending-draft guard. Focused source-tree tests cover deterministic `:path_a` answer writes, legacy `path_a_yes` / `path_a_type` retirement replies, retired `codex_*` callback-data classification as `:unknown`, config-key removal, schema v2 validation, the smaller conversation-state shape, and `/done` dispatching directly from the active conversation. This refresh did not find an in-tree live Telegram artifact showing old Path-A buttons in a real chat steering to the deterministic answer flow, retired `codex_*` buttons degrading through the unknown-callback path, a live `:path_a` conversation writing an answer and sending the next question, or an installed log consumer accepting `hive-bot-log.v2`.
32. **TUI scrollable help overlay is unit-pinned but not live-terminal-smoked.** Commits `4d31fc65`, `f760bfa0`, and `0f70918a` added the bounded/wrapped help view, scroll keys, offset clamping, resize reclamping, Bubbletea mouse-cell reporting, and mouse-wheel translation. `test/unit/tui/views/help_overlay_test.rb`, `test/unit/tui/key_map_test.rb`, `test/unit/tui/update_test.rb`, and `test/unit/tui/bubble_model_test.rb` cover the renderer, key mapping, state transitions, and mouse-message adapter. This refresh did not find an in-tree PTY or Charm smoke artifact proving the full operator path in a real terminal: launch `hive tui`, press `?`, scroll with keys and mouse wheel, resize while scrolled, close with `q` / `Esc` / `?`, and verify the tiny-terminal fallback.
33. **Merged-PR task closure is not yet live-smoked after the ledger removal.** `Hive::Daemon::PrMergeWatcher` rebuilds current PR-bearing coding candidates in stages 5–8, keeps only process-local poll cadence/fairness, rechecks GitHub facts, and repeats idempotent architecture intake before the same evidence-bound `TaskClosure` transition. Durable closure receipts, not a separate reconciliation ledger, support archive replay. `Stages::Finalize.pr_already_merged?` still short-circuits a normal finalize run. Installed-daemon evidence is still needed for a real out-of-band merge, restart, and receipt rendering on status/web/bot surfaces.
34. ~~**Claude/tmux orphan-sweep server skip is unit-pinned but not post-fix parallel live-smoked.**~~ — closed 2026-10-14. The Claude tmux launch runtime was deleted (Claude launches only as headless `claude -p`; see ADR-053 in [[decisions]]); `sweep_orphan_processes` was deleted with it. Original record: Commit `024b29b0` changes `Hive::ClaudeLauncher.sweep_orphan_processes` from a blanket `pkill -f` to `pgrep` plus per-PID `TERM`, skipping matched `tmux` commands because the tmux server can retain the first session's full `new-session ... --add-dir <task.folder>` argv. `test/unit/stages/brainstorm_tmux_sentinel_test.rb` covers the observed shape: one matched tmux server line plus one matched Claude line must kill only the Claude PID and log `skipped=1`. The 2026-06-11 refreshes did not find an in-tree artifact showing two real Claude/tmux-backed Hive tasks running in parallel after the fix, one finishing, and the sibling session surviving without `tmux_session_terminated`.
35. Hive web-tier residuals after the Rails rewrite (ADR-037): browser-level coverage of agents/telegram/repos pages beyond the pipeline system test (the Telegram page now has source-level integration coverage for its first-run setup guide, strict numeric chat-ID validation, and blank/@handle refusals, but no browser smoke; repos has source-level coverage for the first-run questionnaire, SSH-origin normalization, and non-directory clone-target refusal, but no live GitHub smoke; task-page red recovery now has source/Rails integration coverage and commit-message live verification, and oversized diff rendering is capped by source/Rails integration coverage, but no checked-in browser-system artifact); Action Cable behavior under many tabs; diff happy-path tests; cross-round brainstorm answer-numbering semantics (see `Task#answer_questions!`). The former action-to-verb ownership gap is closed: `TaskAction::READY_COMMANDS` is derived from the classifier table, the bot consumes it directly, and the web projects it through the daemon queue allowlist. Commits `eb971b55`, `463fff29`, `0dea8aa6`, `d7ce55a9`, `70d60980`, `24c41980`, `b47f6627`, `9d0fc9ef`, `65e90ebe`, and `c0630426` add Playwright/system or Rails integration coverage for the task log tail's follow/pause/resume behavior, node-preserving log-frame morph reloads, artifact open-state preservation across pushed morphs, status-grid scroll plus composer draft preservation across a live broadcast, project-rail filtering with URL/composer sync, `+ Add project` routing, and re-application after a live broadcast, Telegram first-timer setup guide open-state/BotFather/userinfobot/three-step rendering and strict chat-ID validation, red-task diagnostic banner plus Retry route queueing, Q&A round replacement without permanent stale forms, finalize-first artifact ordering, chronological ordering for earlier stages, Artifacts-before-Log layout, sanitized markdown rendering, non-directory repo-target refusal, plain-vs-deep health, and bounded diff output. `StatusBroadcaster` is source/model-test pinned for self-healing after a raising broadcast, and commit `65e90ebe` moves the task-page refresh signal before the fallible grid render, but this refresh did not find a focused test or live artifact proving task pages still refresh when the projects partial itself raises. Commit `c52e4e83` styles artifact summaries as filename-tab chrome and rendered markdown as a bordered document panel, but this refresh found no screenshot or visual-regression artifact proving that distinction in a browser. Commit `279a9380` adds `web/script/record_box_demo.rb` for a staged real Rails + daemon + Playwright demo recording, and commit `c0630426` adds a real-resume helper path that reruns a stranded `3-plan` stage through the product CLI before resuming filming, but this refresh only source-inspected the recorder scripts; no checked-in `box-demo` artifact or local run evidence proves the recorder currently completes with Playwright and ffmpeg. Apart from commit `9d0fc9ef`'s live-verified stuck-review recovery note, this refresh also did not find an in-tree live long-running-agent artifact proving the same behavior against a deployed Hive web instance while real agents are appending logs/artifacts and status updates.
The 2026-07-22 subscriber-owned status-feed refactor supersedes gap 35's older
partial-render note: the complete Turbo Stream message is rendered before one
Cable send, canonical snapshot tokens remove process-local counter collisions,
and focused model/browser coverage pins the one-request catch-up and server
lease contracts. The 2026-08-30 client-owner hardening replaces the remaining
shared-client recovery assumptions: each application attempt now owns a
dedicated consumer and transport, transport reconnect stays on that attempt,
and setup or terminal failures retire into `retry_wait` before a fresh attempt.
Focused lifecycle coverage pins confirmation-ordered release, the bounded
transport-before-unsubscribe fallback, exact-once normal close, conditional
`OPEN`/`CONNECTING` fallbacks, first-error preservation, failure-complete DOM
cleanup, queued-open fencing, both reconnect modes, and retry/supersession
recovery. Channel coverage still forces adapter registration to finish after
teardown and proves the late handler removes itself, then forces deferred
registration to raise and proves the lease releases before the transport
reconnects.

The filtered-history composer correction is locally Playwright-smoked; hosted
system-test confirmation is still pending for that repair.

Dedicated client ownership intentionally changes allocation from turbo-rails'
shared consumer to one Cable connection per simultaneously live status source.
Deterministic browser coverage proves one transport for one source, two
isolated transports for two sources, at most a successor plus one bounded
retiring predecessor during repeated supersession, one replacement transport
after cross-URL Turbo navigation, and zero after detach or its bounded pending-
release timeout. Because a permanent element's cross-URL move still invokes
disconnect/connect, every navigation now pays a fresh WebSocket and Action
Cable subscription handshake before `connected` and catch-up instead of
reusing turbo-rails' cached consumer. The older
isolated four-tab profile against the real 15-project registry still confirms
one shared server poller and no idle DOM/HTTP loop, but predates this client
transport allocation and is not current connection-capacity evidence. A fresh
many-tab/load profile under dedicated ownership, real multi-worker Puma
convergence, and live-Docker evidence remain open; last-subscriber shutdown
also retains an unbounded Ruby thread join if a filesystem call becomes
uninterruptible.

36. **Resolved 2026-07-20: root README/FAQ no longer claims there is no built-in web UI.** Maintained onboarding presents native Hive web first, explains that it shares the TUI/CLI file-backed state model, and (until ADR-055 removed it) reserved Hivebox for the container distribution. Loopback, login, service, and proxy details are delegated to [[commands/web]]; the old wording remains relevant only as historical evidence in this gap record.
37. ~~**Hivebox HTTPS-origin push path is source/integration-pinned but not live-Docker-smoked.**~~ — closed 2026-10-15. The Hivebox Docker distribution and its image credential helper were removed (ADR-055), so there is no Dockerized path left to smoke; origin normalization stays Rails-integration-pinned for native Hive web. Original record: Commit `8be458bd` added origin normalization, now owned by the Rails `Repository` model, plus a Rails integration regression proving an existing `git@github.com:` origin is rewritten to `https://github.com/...`, and a Dockerfile system credential helper for `https://github.com` via `gh auth git-credential`. This refresh did not find an in-tree artifact showing the full Dockerized path after a real Agents-page `gh` login: register/clone a repo whose `gh` config prefers SSH, open a Hive PR, and observe `5-open-pr` push succeeding over the rewritten https origin.
38. **Hive web Advanced Drop is source/unit/integration-pinned but not live-browser-smoked.** Commit `4a09cdb9` adds `POST /tasks/:project/:slug/drop`, now handled by `Tasks::DropsController#create` through the filesystem-backed `Task#drop!`, plus the Advanced Drop card and tests proving the card is not a primary action, successful posts delete the task folder, and stale `from` stages return 422 without deletion. Existing `Commands::Drop` tests cover agent kill, folder/log/worktree/branch cleanup, draft-PR close, JSON/error contracts, and TUI Shift+X dispatch; commit `65e90ebe` pins the in-process return payload and the clarified `pr_closed` contract (`true` for no recorded PR, `false` only when a recorded PR could not be closed) so the web notice can stay honest. Commit `279a9380` bumps the current `hive-drop` schema to v2 while preserving v1 for pinned validators; commit `c0630426` fixes the copied v1 `$id`/title in `schemas/hive-drop.v2.json` and adds a schema-identity regression covering every exported schema file. This refresh did not find an in-tree artifact showing a real browser confirmation flow against a running Hive web instance that exercises full cleanup of an active worktree/branch/draft PR.
39. **Resolved 2026-07-25: the bespoke `3-plan` healer requeue was retired.** RecoveryCoordinator now derives the owning workflow argv for every stage and persists it before the sole guarded marker transition. `3-plan` therefore uses the same v4 recovery lifecycle as any other stage; there is no `heal_requeued`, clear-only branch, or alternate scheduler. The remaining installed/live proof is tracked once in gap 50.
40. ~~**Root `Gemfile.lock` still lists `rack-test` after the manifest removal.**~~ — closed 2026-06-12. Commit `2e307a19` relocked the root bundle after commit `b0a31edf` removed `gem "rack-test", "~> 2.2"` from the root `Gemfile`. Current root `Gemfile.lock` no longer resolves `rack-test` and no longer lists it under top-level `DEPENDENCIES`; the separate web bundle still resolves `rack-test` transitively through Rails/Capybara for upload integration tests.
41. **Telegram `/start` welcome is source/unit/E2E-harness-pinned but not live Bot API-smoked.** Commit `4353734f` adds the `:slash_start` router intent and `SlashHandlers#start` welcome reply so Telegram's automatic first-contact command gets concrete `/status`, `/idea`, and `/help` next steps. `test/unit/bot/router_test.rb` and `test/unit/bot/slash_handlers_test.rb` cover classification and copy. The secret-gated Telegram E2E driver now imports `_drive.drive_start` and calls it before the text-mode `/idea` flow, so credentials-present runs exercise the live Bot API `/start` path. This refresh did not find an in-tree run artifact showing a freshly connected real chat sending `/start` to a running bot and receiving the welcome.
42. ~~**Hivebox golden-path install is workflow/diagnostics-pinned but not fully hosted/live-provider-smoked.**~~ — closed 2026-10-15. The Hivebox Docker distribution, its `hivecli.sh/box` installers, and the image release jobs were removed (ADR-055); published images stay in GHCR without updates, so no further install proof is owed. Original record: commit `54fd3455` moved the arm64 image smoke to native `ubuntu-24.04-arm` Docker and recorded a green run against `ghcr.io/ivankuznetsov/hivebox:0.3.1`; public endpoint, Windows Docker Desktop, and live-provider box runs were never evidenced in-tree.

43. ~~**Brakeman registry-laundered task-log ignore is scanner-clean but manually justified.**~~ — closed 2026-07-20. `Tasks::LogsController#show` now resolves the registered project and task, while `Task#latest_log` owns the bounded filesystem read. Brakeman no longer reports the old controller sink, so its obsolete ignore was removed. Focused integration coverage now proves both an unknown project and a valid-shaped unknown task return 404 on `GET /tasks/:project/:slug/log` before a path can be read.
44. **`hive bench submit` is unit-pinned but not live-smoked.** Commit `ef47b9c0` adds `Hive::Commands::BenchSubmit` and CLI wiring for `hive bench submit SLUG [--project NAME]`: it resolves completed `9-done` tasks, requires `worktree.yml` and `pr.md`, derives the source repo from a GitHub `origin`, runs a local secret-token preflight over task spec files, delegates extraction to hive-bench's `harness/extract.rb`, then uses `git` and `gh pr create` in the hive-bench checkout. Commit `c4e2cab5` keeps the extractor subprocess argv-only by splitting the `ruby -I` flag/path and records the remaining `gh pr create` Brakeman finding as an array-form `Open3` false positive. Commit `90aa0501` extends `test/unit/commands/bench_submit_test.rb` beyond injected-seam orchestration: it covers the default local secret scanner, JSON/text reporter, `run_git`, extractor invocation against a stub `harness/extract.rb`, and PR opener through stub `git`/`gh` binaries. This refresh did not find an in-tree artifact showing the command against a real `HIVE_BENCH_PATH` checkout, a generated corpus entry that passes hive-bench validation, a real push, or a created GitHub PR.
45. **Status stage-move race handling is unit-pinned but not live-smoked.** Commits `586b9d31`, `a274bf42`, and `52585bc7` make `Hive::Commands::Status#collect_rows` tolerate task folders that vanish mid-scan and then drop duplicate-slug rows only when one duplicate folder no longer exists, preventing transient old-stage/new-stage duplicates in `hive status --json` and the TUI during ordinary forward workflow moves. Follow-up commits `0976c9ee`, `02ebf151`, `85e76754`, `c6543d8f`, `b018341b`, and `f6f03c59` narrow the `InvalidTaskPath` skip back to `Hive::Task.new`, document the folder-level `ENOENT` re-raise premise, and add focused tests for non-finalize forward moves, surviving-folder state-file `ENOENT`, the vanish test double's `to_path` timing, and three-member duplicate groups. This refresh still found no live TUI/daemon artifact showing a real task stage transition while the dashboard polls at 1 Hz; backward moves to an already-scanned stage are source-documented as a one-poll disappearance rather than live-smoked.
46. **`bin/hive-eval` scenario selector hardening is source-tested but not live-smoked outside the checkout tests.** Commit `822a23bf` adds `SAFE_SCENARIO_BASENAME = /\A[A-Za-z0-9_-]+\z/`, keeps slash/backslash rejection before lookup, strips a trailing `_test`, joins the safe basename under `HIVE_EVAL_SCENARIO_ROOT` or the default `test/eval/scenarios`, and exits 64 before writing a report on invalid selectors. `test/eval/support/reporter_test.rb` covers traversal, Windows-style separators, dotted unsafe names, stray positional scenario args, unknown/missing option usage errors, ambient `TEST` isolation, all-scenario scenario-only filtering, successful report writes, and deliberate failing-scenario report shape. This refresh did not find an in-tree artifact showing a live patrol-triggered or other non-test `bin/hive-eval --scenario ...` invocation after the hardened selector landed.
43. ~~**Brakeman registry-laundered task-log ignore is scanner-clean but manually justified.**~~ — closed 2026-07-20. `Tasks::LogsController#show` now resolves the registered project and task, while `Task#latest_log` owns the bounded filesystem read. Brakeman no longer reports the old controller sink, so its obsolete ignore was removed. Focused integration coverage now proves both an unknown project and a valid-shaped unknown task return 404 on `GET /tasks/:project/:slug/log` before a path can be read.
44. **`hive bench submit` is unit-pinned but not live-smoked.** Commit `ef47b9c0` adds `Hive::Commands::BenchSubmit` and CLI wiring for `hive bench submit SLUG [--project NAME]`: it resolves completed `9-done` tasks, requires `worktree.yml` and `pr.md`, derives the source repo from a GitHub `origin`, runs a local secret-token preflight over task spec files, delegates extraction to hive-bench's `harness/extract.rb`, then uses `git` and `gh pr create` in the hive-bench checkout. Commit `c4e2cab5` keeps the extractor subprocess argv-only by splitting the `ruby -I` flag/path and records the remaining `gh pr create` Brakeman finding as an array-form `Open3` false positive. Commit `90aa0501` extends `test/unit/commands/bench_submit_test.rb` beyond injected-seam orchestration: it covers the default local secret scanner, JSON/text reporter, `run_git`, extractor invocation against a stub `harness/extract.rb`, and PR opener through stub `git`/`gh` binaries. This refresh did not find an in-tree artifact showing the command against a real `HIVE_BENCH_PATH` checkout, a generated corpus entry that passes hive-bench validation, a real push, or a created GitHub PR.
45. **Golden-path CI flake fixes are source-pinned but not post-fix CI-verified in-tree.** Commit `798beb74` changes `web/test/e2e/golden_path_e2e.rb` so the browser test reads the newly created task slug from one current-DOM JavaScript query instead of retaining a `.task-row` Capybara element across daemon-driven Turbo replacements. Follow-up changes wait for the daemon's `needs_input` classification and a distinct `brainstorm.md` mtime tick before submitting the answer, and fix `hive status --json` to emit subsecond `mtime` / `folder_mtime` values so daemon edit-resume baselines are compared against the same precision they store. Commit `d76b3f60` then fixes the adjacent PR #480 failure by capturing the slug while the status grid is still visible and carrying that value into `wait_for_answer_window!`, rather than calling a nonexistent `task_slug` helper after task-page navigation. This refresh inspected the committed diff, row markup, golden-path E2E source, prior wiki fragments, and testing docs; the checked-in fragment records local Rails web/e2e/rubocop verification, but this refresh did not find an in-tree artifact showing the PR #480 `hivebox web (Rails tests + system)` job passing after the `NameError` fix.
46. **`bin/hive-eval` CLI contract is source/test-pinned but not judge-smoked.** Commit `ffa51d56` hardens the checkout-only eval runner's usage surface: positional scenario names are rejected before report creation, `--scenario` is confined to safe basenames under `test/eval/scenarios/`, and path separators/traversal/dotted names exit 64. `test/eval/support/reporter_test.rb` pins those structural paths plus inherited `TEST` isolation and successful report writing; `bundle exec ruby -Itest test/eval/support/reporter_test.rb` passed locally during this refresh. Remaining uncertainty: no in-tree artifact shows a full judge-enabled `bin/hive-eval` run after the hardening; the pinned structural path can run with `--no-judge` without exercising Codex judge subprocesses.
47. **`bin/hive-eval` usage/env contract is focused-test pinned but not full judged-eval smoked.** The eval-wrapper follow-up changes the checkout-local eval wrapper's usage text so one unexpected positional argument prints `unexpected argument: ...`, multiple positional arguments print `unexpected arguments: ...`, path separators report `scenario basename must not contain path separators`, and unsafe separator-free names report a generic safe-basename error without echoing the value. Commit `ed404213` then changes environment propagation so inherited `HIVE_EVAL_NO_JUDGE=1` is cleared unless `--no-judge` is passed, preventing caller environment from silently disabling Codex judge assertions. The patrol follow-up also rejects inherited `RAKEOPT=-n`/`--dry-run`, clears `RAKEOPT` before launching Rake, and refuses a zero child exit unless the report is parseable, identifies itself as `hive-eval-report` version 1, contains at least one scenario, and includes the requested scenario when filtered. The current focused tests pin the first positional scenario argument, a trailing extra argument, the stray positional scenario argument, path separators, unsafe names, invalid options, missing option values, ambient `TEST` isolation, all-scenario filtering, successful report writes, deliberate failing-scenario report shape, the judge-enabled env-clear fixture, inherited Rake dry-run rejection, child `RAKEOPT` scrubbing, missing reports after a successful child, malformed/wrong-schema reports, empty reports, and filtered reports naming the wrong scenario. This refresh did not find an in-tree artifact from a full `bin/hive-eval` run with real Codex judge/persona calls enabled after `ed404213`; the verified surface is the local structural wrapper/test path.
46. **Hive-state runtime commit serialization is process-tested, but first-time bootstrap and the original live workload remain separate gaps.** `Hive::GitOps#hive_commit` now owns the project commit lock for every scoped staging/callback/diff/commit sequence, including display-name and Patrol Fix transition callers. The lock is same-thread reentrant for transactional callers that already hold it, rejects fork-inherited ownership by PID, and is process-tested for contention and `SIGKILL` release. A direct eight-process GitOps regression also pins one successful commit per child. `GitOps#hive_state_init` still creates the orphan worktree and bootstrap commit before a worktree-local `.commit-lock` can safely exist; simultaneous first initialization therefore needs a separate project-level lifecycle lock. The historical fragment for commit `bdd9a9fa` records the original 3-of-8 `hive new` failure, but this refresh still has no external Rails/system-worker artifact reproducing that exact Hive web workload after centralization.
49. **Append-only log.d fragment carries a stale `:marker` kind reference (U11).** `wiki/log.d/20260620T120000Z-task-action-review-fixes.md:7` says the `:none` inert fall-through gate "excludes `:agent`, `:marker`, and `nil`". That was accurate at its 2026-06-20 timestamp, but U11 retired the `:marker` kind: `Hive::Workflow::KNOWN_KINDS` is now `[nil, :agent, :inert, :execute, :review_council, :finalize]` (`refute_includes ..., :marker` pins the absence in `test/unit/workflow_test.rb`), and the live code comment in `lib/hive/task_action.rb` was updated to "coding runtime kinds". Per the repo's append-only `log.d` convention the fragment is NOT rewritten; this note exists so an `rg :marker` reader treats that line as historical, not current. The only authoritative kind list lives in `lib/hive/workflow.rb`. See [[modules/task_action]].

49. **Screenote live capture test-token endpoint is blocked on Screenote-side availability.** The OAuth/MCP implementation has opt-in live discovery, dynamic-registration, and preseeded auth-code exchange coverage in `test/integration/screenote_oauth_live_test.rb`. The live `create_screenshot_upload` round-trip is written in `test/integration/screenote_capture_live_test.rb`, but it skips until the Screenote non-interactive test-token endpoint URL, secret, and project id are provided. As of 2026-06-22 the upload tool's request/response contract is covered in CI by `test_call_tool_create_screenshot_upload_round_trips_through_http_seam` (`test/unit/screenote/mcp_client_test.rb`) through the FakeHttp seam; the remaining gap is narrowed to proving the *signed upload* against a real Screenote bearer, which still requires the blocked live endpoint.

50. **Universal durable-error recovery is source/test-pinned but not post-v4 live-smoked.** `RecoveryCoordinator` is the sole destructive owner for bot, TUI, Rails, CLI/action, recorder, and healer recovery. `hive migrate` performs the one-off marker-ID upgrade; runtime has no v1 identity fallback. Attempt loss remains a separate ledger-owned successor lifecycle and no longer projects a compatibility error marker. Focused tests pin cooldown/safety, durable-history retry counts, canonical identity revalidation, request-lock serialization, restart replay across admitted/cleared/dispatched/terminal phases, bounded terminal retention, adapter authority guards, and one-scan web lifecycle rendering. Remaining uncertainty is operational: no checked-in dogfood artifact yet shows an installed daemon crash-restarting between clear and dispatch, advancing the same real Codex/Claude-limited task, and rendering the terminal receipt on every surface without marker surgery.

51. **Ad-hoc PR review is source/test-pinned but not live-smoked.** `hive review --pr PR` runs through `Hive::Commands::AdhocReview`, `Hive::Gh.pr_metadata`, `Hive::Pr.identifier_to_number`, and `Hive::Worktree.materialize_pr`. Focused unit/integration tests pin PR identifier parsing, project-scoped `gh pr view` lookup via `chdir:`, synthetic `6-review/adhoc-review-pr-N` task creation/reuse/collision behavior, PR-head materialization, head-SHA verification, cleanup after partial creation, reviewer selection, and default fix-off behavior (`review.adhoc.fix: false`). This refresh did not find an in-tree artifact showing a real registered project running `hive review --pr <github-pr>`, materializing the PR head from GitHub, completing review with real reviewer agents, and surfacing the ad-hoc task through `hive status`/TUI/bot. The 2026-06-30 cleanup audit for `make-the-hive-daemon-automatically-260629-223d` rechecked the branch commit, current source/tests, and configured main-wiki context and found no new live ad-hoc PR review evidence closing this gap.

52. **Local setup/web install repair is source/test-pinned, with a real
systemd-user source-deployment smoke but no published-release/launchd proof.**
Branch `add-local-hive-web-install-260629-f4ca` documents `hive setup`, managed
web-bundle refresh/install safety, daemon/web same-binary service install, web
loopback/no-auth gating, and `hive web start --detach` systemd reload behavior.
The 2026-07-26 current-main dogfood installed the exact checkout binary and
managed Rails app through real systemd-user, served `/up`, and held zero
restarts, but exposed that a healthy `0.6.9` version stamp could hide newer web
content after another same-version merge. Explicit `hive web install --force`
now bypasses only that healthy-bundle early return and reuses the existing
staged dependency/asset preparation plus rollback-safe activation path; ordinary
bootstrap stays a no-op. Focused tests cover that split, phase-exit semantics,
AppBundle extraction/stamping, service-installer rendering/parsing, and queue
allowlisting. The remaining release gap is a real Homebrew/AUR/install.sh
published archive running setup and same-version forced repair on systemd-user,
plus equivalent launchd evidence. The 2026-07-20 agent-first setup change
restored `--yes` as the explicit unattended consent boundary, added the
agent-skills-first phase, and pinned zero mutation for JSON/non-TTY runs without
consent. The native-default work adds default-on web-service setup, versioned
service/readiness schemas, release-layout dependency resolution,
signed-manifest/digest enforcement, and a package-layout integration fixture.

The focused eval-wrapper guard now recognizes bundled, abbreviated, underscored,
and shell-quoted Rake dry-run options; validates complete passing scenario
records; and isolates concurrent report generation before atomic publication.
The remaining gap is still a real judge-enabled run, not structural report
integrity.

54. **Drop's descendant cleanup still has a snapshot/concurrent-fork race.** `Hive::ProcessKill` can terminate the agent and every descendant whose parent, process group, and start-time identity agree across two successful process-tree snapshots, and it reports `process_tree_unavailable` when discovery cannot support that claim. The second snapshot closes the PID-reuse window between ancestry and identity reads, but a child created after confirmation can still escape before the captured processes are stopped. Fully closing this race requires durable OS-level containment such as a cgroup (or an equivalent cross-platform process-lifetime boundary); repeated best-effort snapshots can narrow but cannot remove the race.

55. **Evidence-bound task closure is source/focused-test pinned but not yet live-dogfooded.** `Hive::TaskClosure` now verifies merged PR/full commit evidence, default-branch reachability, registered repository identity, live attempts/locks, owned-worktree safety, two-step operator authorization, receipt quarantine, crash resume, status projection, and CLI/web/bot adapters. Focused tests use real local task/state/worktree transitions with an injected GitHub transport plus Rails authentication/CSRF coverage. The remaining uncertainty is the planned U9 dogfood against `fix-and-ship-github-merged-260719-0878`: its real Hive and PRDigest delivery PRs/OIDs must be reverified through the installed GitHub CLI, the exact receipt confirmed by an operator, and the archived closure observed on every live surface.

56. **Stateless merge-watcher rollout is not yet live-evidenced.** The former reconciliation ledger, durable cursor, and remote/intake checkpoints are removed. Candidate reconstruction and process-local oldest-polled selection now provide bounded fair polling; idempotent architecture intake and durable `TaskClosure` receipts own restart safety at the side-effect boundaries. A later authorized deployment must demonstrate restart rediscovery and show that one failing repository or deferred intake does not block a healthy merged task. No retained per-task watcher ledger is expected.

## 2026-06-16/17 refresh uncertainty

The 2026-06-17 audit rechecked recent source, tests, git history, project wiki
pages, and the configured master wiki path, and did not find new in-tree live
evidence closing the following June 16 gaps.

- **Hive web Agents-page login fixes are source/Rails-integration-pinned, not live-provider-smoked.** Commits `5c645734`, `b08703a3`, `c5cd70a9`, `c75f4039`, `70e6ff14`, and `b370e7c3` cover binary PTY output scrubbing, Codex `--device-auth`, URL sanitize behavior, operator-ward Codex/gh polling UI, Claude paste-back preservation, and favicon/icon serving. This refresh did not find an in-tree artifact from a running Hive web instance completing real Codex and `gh` logins against providers, then using the resulting `gh` credentials for a daemon-owned push.
- **Native Codex reviewer transcript trimming is unit-pinned, not live-flow-smoked.** Commit `0d0cac16` trims `codex review` stdout so triage receives the findings block plus final Codex reply without the middle exec/thinking transcript. `test/unit/reviewers/codex_review_test.rb` covers the output shapes, but this refresh did not find a live `hive patrol` or 6-review daemon artifact proving a real large Codex transcript no longer bloats triage.
- ~~**Tmux large-prompt settle is unit-pinned, not live-Claude-smoked.**~~ — closed 2026-10-14. The Claude tmux launch runtime was deleted (Claude launches only as headless `claude -p`; see ADR-053 in [[decisions]]); `Hive::TmuxRunner` is gone and headless Claude receives the whole prompt on stdin. Original record: Commit `f25896a2` makes `Hive::TmuxRunner#send_prompt` wait for a stable pane tail before sending Enter. `test/unit/tmux_runner_test.rb` covers settle/deadline/failure paths with fake tmux, but this refresh did not find a live Claude/tmux run with a large review/triage prompt proving the prompt no longer sits staged in the input box.

47. **Babysitter GH browser-flag parsing is unit-pinned but not live-agent-smoked.** Commit `1dab816a` changes `bin/hive-babysitter-stub-gh` so short `-w` is treated as a browser-launch flag only when the command-specific short-option scanner parses it as an option flag. Value-taking read options now consume attached or following values, allowing examples such as `gh pr diff 42 -eworkflow.yml`, `gh pr list -lwip`, `gh pr view 42 -qweb`, and `gh pr list --search -wip` to pass through. `test/unit/babysitter/dry_run_env_test.rb` pins those cases with a recording fake `gh`, but this refresh did not find an in-tree artifact proving a full live-agent `hive babysit --once PROJECT --dry-run` run after the GH stub parser change.

48. **Fix-prompt whole-defect-class behavior is prose/test-render pinned but not live-smoked.** Commit `ce3f7978` changes `templates/fix_prompt.md.erb` so a 6-review Phase 4 fix agent should grep for and fix every site with the same defect class named by an accepted finding, rather than patching only the cited line. The committed evidence is prompt prose plus the existing `test/integration/prompt_injection_test.rb` render coverage (nonce wrapping, trailers, answered-escalation context); no in-tree artifact yet proves a live review fix agent followed the new instruction by repairing multiple same-defect sites in one pass, named the extra sites, and avoided unrelated refactors.

49. **PR #512 coverage-gate repair is focused-test pinned but not hosted-CI verified in-tree.** Commit `03ba06b9` added regressions for the two lines that made the Ruby CI coverage gate red: `test_wall_clock_returned_from_triage_retry_yields_review_stale` proves `run_triage_with_retries` returning `:wall_clock_exceeded` becomes `REVIEW_STALE reason=wall_clock`, and `test_dry_run_digest_complete_raise_is_isolated_as_a_fatal_event` proves dry-run digest pseudo-child completion write failures log `:fatal` instead of crashing the dispatcher tick. The committed fragment records the failed job's uncovered-line evidence and [[testing]] now names both contracts, but this refresh did not find an in-tree artifact showing the hosted Ruby CI / `bundle exec rake coverage` job passing after `03ba06b9`.
49. **Status/TUI/Telegram PR URL surfacing is unit-pinned but not live-smoked.** Commits `42fd5e2b`, `5e4e1ffa`, `408192cb`, `50552435`, and `06e37a80` add `tasks[].pr_url` to the current `hive-status` task payload, preserve it through `Hive::Bot::StatusWatcher` and `Hive::Tui::Snapshot::Row`, add `Hive::Pr.number`, render fixed PR columns in text status/archive output and the TUI, render Telegram `/status`/`/queue` PR links with HTML escaping, and append a PR link to the existing `ready_for_review` push without changing its fingerprint. Focused tests cover status extraction from `pr.md`, nil behavior before `5-open-pr` / missing / malformed sidecars, quiet mid-scan `pr.md` `ENOENT` degradation, schema required-key drift, bot row parsing, snapshot preservation, PR-number formatting, invalid URI rejection for link safety, text/archive status rendering, TUI column layout, OSC 8 hyperlink sanitization, Telegram HTML PR-link escaping, queue parse-mode forwarding, ready-for-review push enrichment, and fingerprint stability. This refresh did not find an in-tree artifact showing a real task with an opened PR feeding live `hive status` text output, a live `hive tui` TTY frame whose PR number is clickable in the operator's terminal, or a real Telegram dev chat receiving `/status` plus the open-PR push with clickable links.

## Release install follow-ups

Latest refresh (2026-07-22): the source version and installer references are
prepared as v0.6.9. This release-prep branch does not itself prove a public tag,
signed assets, Homebrew/AUR updates, or ClawHub publication. The release boundary uses trusted pre-tag
candidate evidence plus exact-byte tag selection and does not require provider
credentials. The live post-release dogfood evidence
tracked below remains intentionally open until a separately authorized release
is published and installed.
Hivebox images are no longer built or published (ADR-055).
Dependency lock uncertainty is unchanged: the root bundle has
`concurrent-ruby` 1.3.7 and Brakeman 8.0.5, while `web/Gemfile.lock` resolves
`concurrent-ruby` 1.3.6 and Brakeman 8.0.4; release preparation synchronizes only the local
`hive-cli` path-gem version in that independently resolved web bundle.
The web lock's November 2026 security refresh was verified with its isolated
bundle and `bundler-audit`; the root changed-test selector could not run in
that checkout because its unrelated root bundle was not installed.

1. **Release tag creation is protected, while signed git-tag verification remains deferred.** Homebrew and AUR publishing are implemented and public install docs route macOS users to the tap and Arch users to `yay -S hive-bin` (see ADR-032 in [[decisions]], `docs/RELEASING.md`, `README.md`, and `install.md`). The live repository has an active `v*` tag ruleset restricting creation, update, deletion, and non-fast-forward changes to the configured repository-role bypass. Release automation still publishes the commit selected by an authorized tag without independently verifying a maintainer cryptographic git-tag signature.
2. **macOS x86_64 install.sh support remains unsupported.** Current `install.sh` still accepts only `darwin-arm64` on macOS and glibc Linux `x86_64`/`aarch64`; a future follow-up can add best-effort Rosetta behavior once the release smoke matrix covers it.
3. **Authenticated four-agent activation remains optional and unproven for the current candidate.** Offline release tests prove the canonical Hive operating policy, deterministic OpenClaw/Claude/Codex/Pi projections, exact manifest/archive digests, byte-for-byte projection identity, private exact-gem installation, and managed-web setup. `.github/workflows/live-agent-skills.yml` can still run all four authenticated native jobs and create an attested candidate-bound Check Run, but no provider credentials are configured and `release.yml` intentionally does not require it. Therefore local/hosted release gates prove packaging and invocation contracts, not real model discovery or behavior against provider services.
4. **Published OpenClaw v0.1.3 is verified, but the new canonical projection is not yet published or live-proven.** The current public `@ivankuznetsov/hive-cli` v0.1.3 payload completed ClawHub static, Skillspector, ClawScan, moderation, exact-version inspection, and clean-install byte comparison; its immutable version ID is `k9755za2qn954070sytzmw4e958awza0`, fingerprint `c172cc4a4b71ec712512c3ae64ba0c92f36d1432e29096df7b08ddb37b8357f0`, and published `SKILL.md` SHA-256 `f7a0981a6058a7b5e7fa0a385589edb558905cca295fa041c673d46a40395202`. This branch replaces the checked-in source with the generated projection from `skills/hive/`; that new payload has not been published, scanned, or invoked through a real installed OpenClaw. `hive doctor` treats the older ClawHub payload as stale when canonical provenance is absent. A future separately authorized skill publication must choose a new immutable skill version. Shortcut listings remain intentionally absent.

## Patterns detected in code but not yet documented

1. **`Stages::Base::TemplateBindings` reflection pattern** — used as a generic kw-args → instance vars adapter. Worth a one-paragraph note in [[templates]] if the pattern appears elsewhere.
2. **Idempotency conventions** — `Init` exits with code 2 when already initialised; `New` exits with code 1 on slug collision; the `OpenPr` stage idempotent-PR path returns `:complete` without spawning. There's no centralised exit-code policy.
3. **Two patterns for marker writes** — `Markers.set` (now uses flock + tempfile-rename atomic write) vs the agent writing into the state file via `Edit`/`Write`. The orchestrator now owns the terminal marker after every stage (the reviewer template explicitly does not write `task.md`), so concurrent-write races on the state file should not arise during normal flow. The remaining unprotected case is a user editing the state file in vim/VSCode while AGENT_WORKING — documented as "don't do that" in the README.

## Open enhancements

## Separate Patrol launch lanes need installed rollover proof (2026-08-21)

Focused tests prove separate ordinary and Architecture per-project daily launch
allowances, durable pre-spawn reservations, lane-local provider holds, and UTC
rollover. The current source has not yet been installed and observed across a
UTC rollover with both lanes active. Capture one live medium project that
exhausts each four-launch lane independently, emits no fifth process in either
lane, avoids hot retry, and resumes both lanes after rollover. Token totals are
telemetry-only and do not authorize launches.

## Three incident e2e fixtures remain sibling-gated (updated 2026-08-11)

All six production-incident sequences are synthetic and parseable. The #9771
plan-only dependency and repository-routing fixtures now execute as ordinary
green results against the merged fail-closed contracts. The #9770
provider-limit fixture is also green: it now proves a trusted account-scoped
failure, one durable health transition, and one charged
`RecoveryCoordinator` successor on the next route. Three remain visible as
pending entries rather than claimed passes because the current tree does not
expose the exact sibling-owned contracts needed to activate them: #9767's
durable attempt lease and adoption reason, #9768's generation identity and
reconciliation reason, and #9769's finalize lifecycle terminal reason. The
harness deliberately does not infer those formats or strings.

Close this gap one fixture at a time after the corresponding sibling lands:
replace its activation guard with real CLI reconciliation and exact
state/reason assertions, remove `pending: true`, and keep the report-measured
runtime below eleven seconds. Full incident coverage is not complete until the
incident report contains six ordinary green results and zero pending entries.

## Rails-native kanban live-update proof (2026-07-21)

The Board model, route preference, shared task actions, workflow-derived
columns, unknown-stage retention, mobile containment, and affected Turbo morph
flows are covered by focused Rails and Playwright tests. The same coverage now
pins URL-addressed server rendering for project filters, exclusion of
unrelated project markup, canonical handling of stale project names, and
selection preservation across view changes and live refreshes. This branch has not
yet produced a long-running external-browser artifact with two simultaneous
clients watching different Board/Grid/project URLs while a real daemon advances
tasks across both built-in and project-authored workflows. The implementation
deliberately relies on the existing URL-aware Turbo refresh instead of custom
patch cursors, so that live smoke is confidence evidence rather than a missing
contract; retain the gap until post-merge dogfood observes the multi-client
case.

## Areas the wiki could be expanded

- `wiki/troubleshooting.md` — currently lives only in README's Troubleshooting section. Could be lifted into a dedicated page once the project sees real-world failures.
- `wiki/security.md` — dedicated page for the trust model, prompt-injection policy, and the protected-files SHA-256 check. Currently spread across `[[architecture]]`, `[[decisions]]` ADR-008, and `[[modules/agent]]`.
- `wiki/operating.md` — expand the existing page with deeper log rotation, `.hive-state` backup strategy, recovering from a deleted feature worktree, and live daemon restart playbooks once ops practice exists.
- `wiki/roadmap.md` — Phase 2/3 work is listed in [[active-areas]]; a dedicated roadmap with status columns would be more navigable once Phase 2 work begins.

## Backlinks

- [[active-areas]]
- [[index]]
- [[e2e]]

## Resolved Bootstrap Validation

- 2026-05-14: Managed llm-wiki config, agent context, post-commit hook, and daily systemd timer were validated for `hive`.
- 2026-05-15: `qmd status` reports Vulkan GPU offload on AMD Radeon 890M Graphics (RADV STRIX1) after installing the Arch Vulkan stack.
- 2026-05-15: `qmd query "llm wiki managed bootstrap" -c hive --no-rerank -n 3` completed with local Vulkan-backed generation; sandboxed agent sessions still need qmd cache write access via `--add-dir` or host-side maintenance hooks.

## Leaked sandbox daemons from tests/recorders (2026-06-12)

Six `hive daemon start` processes (cwd: pr300-review worktree, throwaway
HIVE_HOMEs) were found running on the dev machine, leaked across the day's
web-suite/E2E/recorder runs. At least one was DETACHED (argv without
--foreground) while bound to a recorder sandbox's HIVE_HOME, fighting the
recorder's own foreground daemon over the pidfile. Open questions:
- What spawns a detached daemon with an inherited sandbox HIVE_HOME?
  (Only Hive::Web::Supervisor uses `hive daemon start` without
  --foreground in-tree.)
- Should `hive daemon start` refuse to detach when HIVE_HOME looks like a
  test sandbox, or should test helpers register an at_exit reaper?
- A daemon whose pidfile is stolen exits silently — no dispatcher_stopping
  event. It should log what it observed before exiting.

## Display-name agent emits activity labels (2026-06-12)

On a real run the display-name agent named the task "Agent Work In
Progress" — an activity description, not a name. The prompt should pin
"a short noun-phrase name for the TASK" with an example or two.

## Triage phase ~5.5-min failure cause unconfirmed (2026-06-17)

**Closed 2026-10-14.** Every candidate cause below lives in the deleted Claude tmux runtime (`wait_for_expected_output`, `expected_output_session_alive?`, `tmux has-session`, pane reads); triage now launches Claude only as headless `claude -p` (ADR-053 in [[decisions]]). A new triage failure should be investigated from its `message=` attr and the headless log. Original record:

Live task `xbookmark` #1333 (`we-need-to-add-an-260616-094b`) failed at the
triage phase ~5.5 min in across two separate runs (5m42s and 5m32s) with a
legacy generic triage failure reason. The real `error_message` was discarded by
`mark_review_phase_failure` (now fixed — it surfaces a `message=` attr and
triage retries; see [[stages/review]]), so the underlying trigger was never
captured. Open questions:
- What exactly made `wait_for_expected_output` exit before its 1800s deadline?
  No 300s/5-min constant exists in `claude_launcher.rb`; the early-exit paths
  are limit-reached, `tmux_session_terminated` (single-shot
  `expected_output_session_alive?` — one `tmux has-session` `TmuxError` →
  `false`, with no streak tolerance unlike the 3-streak pane-read path), or
  3× consecutive unreadable-pane errors.
- The box had ~130 agent procs and fully-exhausted swap (no OOM-kill in the
  kernel log). Did swap thrash make a `tmux has-session` call transiently fail
  and get misread as a dead session? If so, `expected_output_session_alive?`
  should tolerate a transient `TmuxError` like the pane-read streak does.
- Or did the interactive `claude` triage agent end its turn / exit before
  writing `escalations-NN.md` (the log showed it spinning at "5m 0s" right as
  it was about to write its output files)?
Commit `e5c26edc` adds direct helper coverage for bounded `message=`
truncation and capped retry backoff. Commit `c4045dfe` then clamps the retry
loop against `review.max_wall_clock_sec` before another triage spawn and dedups
the retry/backoff/truncation helpers, but it still does not provide a live
post-fix failure sample. Next live triage failure should now carry the
`message=` attr — use it to pick between these before hardening
`expected_output_session_alive?`.
## codex-native review: prose-verdict clean-pass heuristic (2026-06-19)

`Hive::AgentSupport::Codex::Reviewer` accepts a prose (non-checkbox) verdict as a
`:clean` pass only when `clean_verdict?` matches an affirmative no-findings
phrase (`CLEAN_VERDICT`) and no `CONCERN_SIGNAL`. This closed the `all_failed`
regression (genuine clean reviews failing) while preventing a prose-described
finding or an exit-0 soft-error from being laundered into a clean pass. Residual
risk: the patterns are heuristic. A finding phrased with no concern word AND a
"no … issues" hedge could still slip to `:clean`, and an unusually-worded
genuine clean verdict could fail to match and `:error`/retry (worst case
`all_failed`). The robust long-term fix is to get `codex review` to reliably
emit the strict `## High/Medium/Nit` + `No findings.` format so the prose path
is never exercised; until then, watch `reviews/errors-NN.md` tails for
clean-but-rejected verdicts and extend `CLEAN_VERDICT` as new phrasings appear.

## Execute condition shadow rollout lacks live parity volume (2026-07-17)

Generation-scoped execute conditions, deterministic replay, marker/shadow/
conditions modes, and the sanitized task-1849 golden fixture are covered in
source and tests. Authenticated replay, future-schema rejection, short-write
completion, partial-append rollback, journal/telemetry separation, and cached
snapshot attempt revalidation are fault-injection/unit pinned, but have not
been exercised against a live task
journal under real disk pressure. No production project has yet supplied the promotion bar of
at least 100 categorized live transitions across commit success, research
success, no-change, agent-loss, and operator-repair with zero unexplained
mismatches and an empty allow-list. Projects must remain on marker or shadow
authority until operators collect that evidence; Hive never auto-promotes.
The daemon's terminal/lost `AttemptObserver` path is likewise unit-pinned but
has not been live-smoked with a real detached execute worker failing after its
last boundary observation and then surfacing the updated gate through status.
Missing/empty post-handoff journals, failed-first-append retry fsync, causal
predecessor ordering under clock regression, terminal-state snapshot
invalidation, structured condition recovery actions, and durable forced-
override visibility are also unit/fault-injection pinned only. The rollout
still has no project-scoped promotion/rollback CLI or public snapshot-rebuild
command; those are operator-ergonomics follow-ups rather than authority gaps,
because marker mode remains default, status replays snapshots read-only, and
promotion is deliberately explicit/manual.

## Pi/Grok concrete-default config discovery needs live drift monitoring (2026-07-17)

Implementation ownership resolves pi from project/home `settings.json` and Grok from project/home `settings.json` or top-level `config.toml`, extracting only provider/model identifiers. Deterministic tests cover those current shapes and ensure PR opening remains unpinned, but neither CLI publishes a Hive-stable config schema. A future upstream path/key change will intentionally fail before execute capture rather than serialize `default` or route to another provider. The next verified CLI upgrade should re-check these read-only paths and update the headless matrix plus fixtures if native configuration moved.

## Patrol quota-progress fixes need post-release dogfood (2026-07-19)

Historical note: the split ordinary/architecture launch accounting described
below was superseded on 2026-08-20 by the shared mode-derived daily ceiling.
The remaining current live-proof requirement is recorded in “Shared Patrol
launch ceiling needs installed mixed-lane proof” above.

A live medium ordinary-patrol run exposed that the configured 12-feature batch
could consume its three-launch cycle envelope, report the remaining features as
errors, and leave the cursor at zero. Live architecture jobs then exposed the
same exhausted shared 8-launch UTC-day ceiling as one synthetic failure for
every remaining feature and retried it every minute without starting another
provider process. Post-release v0.6.2 ordinary patrol mapped 209 features,
reviewed exactly the launch-aware three-feature batch without errors, advanced
its clean prefix, and ranked one source-anchored systemd startup defect at alpha
80. Architecture Patrol reached the isolated exact checkout and retained its
raw response, proving the dirty-checkout and ephemeral-evidence fixes, but
exposed a valid leading JSON fence followed by plain-text rationale that v0.6.2
rejected. The v0.6.3 parser accepts that canonical document shape; exact-main
dogfood then completed clean PR-scoped reviews and a full scan produced the
meaningful `invert-usage-error-contract-ownership` thesis above the configured
0.25 discovery floor. Automation correctly rejected it for unverified evidence
and missing behavior validation. Cross-feature scope is no longer independently
disqualifying: exact replays of the two bounded PR 785 documentation findings
under the revised policy are admissible and auto-fix eligible, with built-in
docs diff validation before normal PR review. Durable architecture review run
directories still have no automatic retention policy, so long-running
installations should monitor `.hive-state/refactor_patrol/runs/` growth.

Exact-source dogfood on 2026-07-20 replayed merged PR 785 through 13
architecture reviews while ordinary launch accounting remained at zero,
crossing the ordinary eight-launch ceiling without consuming it. The accepted
theses became review issues 811 and 812. A separate non-dry ordinary patrol run
found a reachable bot logger crash, independently proved fail-before and
pass-after, opened pull request 814, and entered 6-review. This closes the local
delivery-path uncertainty, but the installed package is still v0.6.4 and has
not exercised the proposed split accounting or default issue-filing behavior;
v0.6.5 packages those changes. Installed v0.6.4 dogfood also exposed a
separate ordinary-patrol wire-contract gap: reviewers returned meaningful
source evidence as multiline excerpts or annotated paraphrases, while the
validator requires every snippet to be an exact substring of one claimed
source line and therefore rejected the complete finding. v0.6.5 aligns the
reviewer prompt with that existing fail-closed validator. Retain this gap until
the installed v0.6.5 package opens meaningful ordinary and Architecture Patrol
work without dirty-checkout, quota-churn, response-envelope, or evidence-
contract errors.

## Build and Content launch fixtures lack clean live timing (2026-07-21)

The public first-run guide and deterministic fixtures preserve memorable Build
and Content inputs, stage artifacts, native state labels, recovery boundaries,
and explicit next actions. They do not prove provider completion or the
five-minute first-artifact target. Two private live Content tasks initially
failed at the `1-inbox` approval transition under installed Hive 0.6.4 because
durable attempt context resolved `approve` as a workflow verb (`key not found:
"approve"`). Exact supported approval recovered both tasks. At the
2026-07-21T15:23:25Z observation, one research stage had stopped at its provider
budget with its artifact preserved, while one outline stage was running after a
single bounded retry. Private task identifiers, attempt identifiers, costs, and
artifact sizes are intentionally absent from this public gap record. A reviewed
terminal article and measured first-artifact/full-completion times were not yet
available. Keep the fixture and live evidence classes separate until clean
replays close this gap.

## Managed draft-PR handoff needs hosted crash-recovery smoke (2026-07-21)

The terminal worktree-agent and draft-PR handoff are locally pinned with real
Git worktrees plus injected remote/GitHub seams. Tests cover hardened
post-agent Git, exact-OID push intent, PR create intent, ambiguous-result
reconciliation, byte-exact report resume, terminal artifact repair, no-fix
cleanup retry, and quarantine redaction retry. No checked-in artifact yet runs
the complete path against a disposable GitHub repository: ordinary exact-OID
push, draft PR creation/reconciliation, and process death after each mutation
intent followed by a separate-process resume. Keep this as an operational
verification gap; the controller remains fail-closed when a result is not
uniquely observable.

## Large LLM-wiki backlog recovery verified (2026-07-22)

The repaired runner drained the live Hive backlog from 637 complete queue
entries plus five interrupted temp writes to zero pending, hidden, or failed
entries. All five temp writes were reconstructed; 658 receipt refs now cover
the recovered history, and no source-pin, consecutive-failure, or publication
breaker remains. The local and published `llm-wiki/refresh` heads match with a
wiki-only diff from the current default branch. The primary checkout stayed
clean, and the scheduler remained at 13 repository-owned timer/service pairs
before and after recovery; every service retains its 4 GiB memory ceiling and
none was left active or failed.

Live closure also exposed one additional downgrade path: startup
reconciliation invoked from an older linked checkout could overwrite the
shared runner after recovery. Shared-runtime installation is now pinned to the
primary worktree whenever its managed files exist, with regression coverage
for a deliberately stale linked copy. The bootstrap-only fallback remains for
repositories whose primary worktree does not yet contain managed wiki files.
No unresolved recovery gap remains for this incident.

## Legacy root reviewers compatibility removal is not scheduled (2026-07-23)

The project-config loader temporarily promotes a root-level `reviewers` key to
`review.reviewers` so an installed Hive update does not strand older projects;
`hive migrate` persists the canonical form. The release that removes this
read-through alias has not been selected. Remove it only after warned projects
have had a migration window and release notes make the strict boundary
explicit; no version or publication decision is implied by the source change.

## Workflow-creator protected OpenClaw proof awaits a credentialed run (2026-07-24)

The natural-language workflow creator is covered hermetically through AE1–AE5,
including real descriptor loading, human approve/reject decisions, minimal-init
preview, collision refusal, and state-wide task idempotency. The protected
OpenClaw workflow and fail-closed attestor are source/unit tested, but this
implementation session had no release-gate OpenAI credential and therefore did
not produce a trusted live attestation. Keep this gap open until the dedicated
`live-workflow-creator` job succeeds for an exact protected-main candidate and
the resulting Check Run binds the prompt, candidate skill digest, ordered Hive
commands, exact editorial graph, zero task count, secret scan, and cleanup.
U1b owns crash-safe publication of the fixed primary receipt and U14 supplies
the deterministic installed, archive, gateway, capture, process-custody, and
fixed-support-publication substrate. U15 now owns exact dependency/setup
admission, selected-provider credential routing, OpenClaw policy readback, the
two authenticated outer loops, independent task/effect observation, and final
passing translation. This gap remains open only until that runner produces a
successful explicitly authorized artifact on the unchanged exact head; offline
and hosted non-network tests do not substitute for that evidence.
The same proof must also attest one explicitly authorized task, one first-stage
run, a no-op retry with the same idempotency key, and matching operational
status.

U14 process custody is Linux-only and deliberately fails closed on other
platforms. It tests caller loss while the trusted custody root remains alive;
it does not claim recovery after an external actor SIGKILLs that custody root
itself. Coherent arbitrary same-UID compromise is also excluded because such
an actor can rewrite process, filesystem, and private IPC evidence together.
Closing those stronger guarantees would require a separate OS identity or
equivalent protected broker, not a compatibility reader or another in-process
Ruby fence.

## WorkLedger is an internal boundary, not a published format (2026-07-26)

`Hive::WorkLedger` now has clean-load, structural descriptor, durable append,
rollback, idempotency-conflict, replay, adapter-compatibility, historical
fixture, and component-graph tests. This proves the internal mechanism seam; it
does not establish external demand, a stable public journal/projection disk
schema, cross-platform crash semantics beyond Hive's supported filesystem
tests, or independent release/version ownership. The Hive task journal,
projection snapshots, attempts, conditions, workflow overlays, and migrations
remain Hive-owned compatibility contracts. Do not infer a gem or repository
split from `boundary-ready`; future packaging still needs a real non-Hive
consumer and explicit release direction.

## Typed budget and Brainstorm artifact repair need live dogfood (2026-07-25)

Focused source tests pin Claude's structured `error_max_budget_usd` result as a
per-run `budget_exhausted` outcome, keep it separate from provider quota
recovery, and prove that a changed valid Brainstorm artifact can outrank a
trailing diagnostic. They also pin structural WAITING/COMPLETE validation,
failed-spawn rejection of unchanged stale output, and one repair admission for
a successful Brainstorm receipt whose artifact is absent. No installed-main
dogfood artifact yet shows the affected Content writing task rerun with the
fixed stage caps, nor a real detached Brainstorm attempt recovering a terminal
receipt with missing output and then replaying the repaired artifact. Keep
those live checks separate from this source-level contract.

## Portable managed Grok execution is Linux-only (2026-07-26)

Bounded current-generation Honeycomb actors can now run through Codex or Grok
without granting either provider direct task writes. Codex relies on its named
filesystem permission profiles; Grok is confined by bubblewrap because its
native read-only tool rules do not prevent undeclared reads. The Grok adapter
therefore fails closed when `/usr/bin/bwrap` is unavailable. No macOS or Windows
equivalent is implemented yet, and future Codex/Grok CLI changes still require
the focused policy probes and live managed-workflow dogfood before those
platform/version combinations are treated as proven.

## Task-local web and worktree capture need installed dogfood (2026-07-25)

Focused source/Rails tests now pin one single-flight status owner, explicit
unavailable/latest-good degraded rendering, zero fleet scans on task routes,
bounded typed Git diff results, and abortable chained browser polling. Capture
unit tests pin clean-source and lockfile identity, private immutable Ruby bundle
caches, deny-by-default runtime environment, empty-or-same-owner runtime
admission, ownership-verified lifecycle teardown, fail-closed applicability
when implementation evidence is unavailable, required-capture enforcement, and
the three v1 schemas. The
authenticated supplied diff URL, 15-minute CPU/RSS/scan sample, packaged
bootstrap from committed `HEAD`, and one real clean ordinary-worktree
Playwright capture with retained media remain U9 dogfood evidence; source tests
do not close those live checks.

## Recovery pipeline follow-ups need installed-main replay (2026-07-26)

Focused tests pin three failures exposed by the current-main dogfood: an owned
dirty execute worktree is retryable without weakening execute's clean committed
completion boundary; `hive migrate` preflights and rebinds same-generation
managed workflow configuration pins without partial rewrites; and merge
reconciliation quietly skips registrations that have no GitHub identity while
retaining strict identity-drift refusal. The remaining evidence is operational:
merge and install the exact head, replay the stranded patrol execute task and
the stale writing workflow pin, and observe at least one daemon tick with the
local-only registrations present and no merge-reconciliation error. Keep this
gap open until those three live checks are recorded.

## Managed web Bundler resolution needs installed-main replay (2026-07-26)

Dogfood of merged recovery follow-ups reproduced the artifacts-stage failure
against an immutable deployment: `hive web install` could run the CLI while
still failing its internal bare `bundle install` because the Bundler wrapper
was absent from `PATH`. Unit coverage now pins the exact Ruby/locked-Bundler
argv, and the packaged-gem bootstrap passes with `PATH=/usr/bin:/bin` while
installing the real Rails bundle and compiling assets. Exact-head CI then
exposed the second half of the boundary: an isolated candidate `GEM_HOME` did
not contain Bundler at all. The gemspec now makes the web lock's exact Bundler
a runtime dependency, while the package fixture exposes that dependency's gem
home without restoring any executable wrapper. Local replay then caught Rails
activating a newer host Bundler during asset compilation; that phase now runs
through locked `bundle exec` and the current Ruby too. The remaining evidence
is one installed-main service upgrade from the merged fix, followed by a real
worktree capture; keep those operational checks distinct from the packaged
fixture.

Latest refresh (2026-07-26): same-version dogfood also showed that a successful
forced reprovision did not restart an already-running service when its unit was
unchanged. The implementation now serializes refreshes, restores the previous
bundle if activation fails, and restarts a running service exactly once after a
successful refresh. Focused tests cover those contracts. The remaining evidence
is still the installed-main replay: use an explicit checkout bundle URL for
unreleased dogfood, verify the unchanged-unit restart receipt, then confirm the
managed lockfile and live service both identify the merged generation.

## Pre-release upgrade-survivor contracts are implemented but real lanes are not yet run (2026-07-27)

The reviewed catalog and installed-target layer now feed blocking
latest-stable and historical upgrade gates. Fixed runner contracts pin the
v0.4.1 producer, exact legacy bench descriptor/instructions, required v0.4.2
collision observer, candidate migration, named semantic snapshots,
idempotency, process/service teardown, and cloned-prefix Linux/macOS update
oracles. Focused tests use an injected fixed executor with synthetic installed
binaries and never count them as real producer evidence. The default local CLI
keeps those gates unavailable as
`compliant_local_upgrade_executor_unavailable`; it does not start a production
historical container lane.

The real authenticated v0.6.9 and v0.4.1/v0.4.2 packages have not yet run in a
disposable OS sandbox on their required platform cells. The U5 hosted workflow
now encodes staging, containment, freshness, ordinary-CI, closed aggregate, and
checkout-free Check Run publication contracts, but it was not dispatched.
Targeted retry preflight validates the exact source evidence and Check digest,
resolves named/failed/missing gate display names, conditions every matrix
operation on that closed selection, and composes immutable trusted-control
receipts with provenance-preserving predecessor rows. Failed attempts retain
`qa_blocked` evidence and a digest-bound failed Check. This closes the prior
targeted-retry plumbing gap, but does not constitute hosted execution evidence.
Do not treat U3 cache/target proof, U4 fixture proof, or U5 workflow contract
tests as evidence that a historical upgrade or hosted candidate run completed.

The reviewed offline-closure inventories are now checked in with exact
filenames, sizes, and SHA-256 digests, and `plan` returns the explicit cache
materializer argv when they are absent. That closes the manifest-definition
gap, not the execution gap: no real hosted candidate, native-platform matrix,
or historical package lane ran during this implementation. The current source
version and latest-stable row are both 0.6.9, so `candidate_not_newer` must keep
the candidate blocked. No version choice, tag, publication, deployment, or
release was authorized.

## Confirmed fleet cutover needs installed-channel smoke (updated 2026-08-30)

Focused source tests prove that brew, AUR, and bash update commands finish
before the newly resolved Hive binary runs the confirmed, fleet-wide
`hive migrate --all --yes` cutover. The immediately previous packaged release
and each enumerated retired writer have a release-candidate test that requires
real extracted target roots; it remains an honest CI-only skip when those roots
are absent locally. That test reaches the old Update-to-candidate invocation,
the candidate's interactive/non-interactive confirmation boundary, activation,
and exact writer tombstones. No real package-manager installation was mutated
during this implementation. Before calling every installed channel
operationally proven, run one disposable installed upgrade for brew, AUR, and
bash and retain the updater, activation-gate, cutover, and resume output. This
gap does not weaken the focused command or crash-forward cutover contracts.

## Provider transport coverage remains intentionally partial (2026-08-11)

The explicit provider-health implementation now enables only the real Claude
subscription rate-limit shape recorded in the provenance inventory. Synthetic
Claude, Codex, Pi, and Grok contract envelopes were removed from positive
tests because no current CLI emitted them. Before enabling another transport
class, retain a sanitized real subscription capture from that adapter's
structured transport or separately authenticated provider-diagnostic channel,
confirm stable account/model scope, and update the inventory. Until then,
unmatched provider output remains attempt-local and cannot open shared health.

## Live Workflow Creator still needs authorized exact-head evidence (2026-08-04)

U1a2 makes the incumbent attestor and verifier require, retain, and
independently revalidate the exact four-file Workflow Creator bundle. U1b owns
the primary receipt, and U14 adds a boundary-ready deterministic substrate that
can publish only the two installation manifests and execution receipt. U15 now
composes the authenticated OpenClaw run, exact task/effect observations, U1b
primary publication, retained native skill discovery, exact operational task
binding, external control-root revalidation, and U14 finalization into that
four-file bundle. The old
one-file shape remains rejected and no compatibility reader exists. No
provider-backed exact-head run, publication, or release qualification was
performed here; hostile/property campaigns remain optional and outside the
normal merge gate.

## Plan-review native route still needs an authorized live capture (2026-08-12)

Deterministic policy, adapter, lineage, decision, transition-bypass, status/TUI,
and Rails Web tests pin the conditional plan-review contract, including
requested native Grok Build / `grok-4.6`, its `grok-4.6-build` served identity,
and different-family independence.
`test/smoke/plan_review_smoke_test.rb` now provides the credential-preserving
real route proof, but it deliberately requires `HIVE_LIVE_PLAN_REVIEW=1` and is
excluded from normal CI. Until an operator runs that opt-in smoke on the exact
candidate and retains its sanitized receipt, native route/model/effort and
real-provider JSON-file behavior remain source/offline-test evidence rather
than an authenticated live claim. The default runtime still fails mandatory
coverage closed when that capability is unavailable.

## Outcome evidence needs one fully accepted live package (2026-08-14)

A read-only retrospective ran the completed conditional-plan-critique task at
source `48223ab9c2fab1b9c8716d759da6eea968d3fb7e` over its reconstructed exact
159-path implementation range. Inference produced four outcome claims with the
appropriate video, screenshot, and terminal proof kinds, plus two supporting
documentation/test exclusions. Three fresh reviewer passes accepted both
exclusions but rejected every behavior claim: the producer repeatedly supplied
fixture-like summaries, selected test output, terminal-styled composites, or
curated commandless output instead of real product surfaces and transitions.
The controller exhausted its two recaptures and published a semantic blocked
package rather than accepting the historical synthetic Hivebox screenshot and
two-second board-to-task video.

This proves the fail-closed reviewer and bounded-recapture path against the
historical bad-evidence class.

Latest refresh (2026-08-14): Hive now ships one preflighted capture toolkit:
pinned native agent-browser plus managed Chrome for Web, a native Ruby PTY
recorder for terminal/TUI, and ffmpeg/ffprobe/Tesseract admission. Mechanical
source identity, sizes, hashes, and reviewer hash inventory moved into the
controller, and missing claim proof can be retained as `revise` instead of
collapsing into an undurable StoreError. Focused tests, a native terminal CLI
smoke, and a real 0.34.0 agent-browser bootstrap/managed-Chrome launch produced
and decoded a PNG/WebM locally. A second exact-range retrospective then inferred
three grouped claims. Its actual Hive Web coverage-blocked task screenshot was
independently accepted: it showed review identity, failed/unsupported coverage,
reviewer routes, audit receipts, state-valid waiver/downgrade controls, and no
execution action. Both terminal claims remained `revise` because their casts
summarized probes rather than driving critique, planner revision, verification,
real cross-surface actions, and stale-token denial. After three attempts Hive
published `blocked` with those exact reasons; it did not discard the accepted
Web proof or overstate package completion. The run also exposed and fixed
keep-alive Host rewriting and raw browser-daemon output custody. (The prewarmed
Hivebox image named here as a CI merge gate was later removed by ADR-055.) Keep this gap open until a current task publishes a fully accepted
package from genuine Web/CLI/TUI or document behavior without weakening the
reviewer contract.

The 2026-08-14 review hardening replaced the producer-visible gateway socket
with a bounded controller mailbox, enabled Codex's managed limited network proxy
with local binding but no domains, moved browser state outside the producer
write root, and requires controller receipts for screenshot/video/terminal
representations. Media sizes are checked before hashing/copying, and Hive web
package listing now validates immutable metadata without rerunning OCR/ffmpeg
for every retained file; selected downloads still recheck exact size/digest.
Focused tests pin these boundaries, but a fully accepted live provider package
through the new mailbox/network configuration remains part of this open gap.

A frozen four-task retrospective over 350 exact changed paths sharpened this
gap. Legacy marked all four tasks complete even though manual policy review
found zero complete evidence packages; the new controller blocked all four,
preventing every false completion. It accepted 2 of 9 final claims and all 9
supporting exclusions, but accepted zero complete packages. Managed Web,
terminal, and document capture all operated; the runs instead exposed omitted
promised outcomes, claims too broad for one artifact, unreachable historical
Web fixtures, and a producer substituting a custom script for the shipped CLI.
One visual-custody contract defect was fixed, and a post-fix CLI inference rerun
restored the omitted compatibility outcome and split one broad claim into three.
Keep the gap open until at least one exact-range Web package and one CLI/TUI
package are fully accepted without weakening the 4/4 false-completion result.

## Controller receipt retention remains unbounded (2026-08-21)

Artifact custody now uses one manifest with a 128-entry default and a hard
4096-entry ceiling; execute and plan review may widen that manifest only to
their exact current protected inventory. This deletes multi-manifest batching
but makes the actual deferred wall explicit: context receipts, activity
operations, and plan-review attempt records currently have no compaction or
retention policy. A sufficiently long-lived task will eventually reach the
hard custody ceiling and fail closed before provider launch. Solve this with a
durable receipt retention/compaction design that preserves authority evidence,
not by adding another custody topology or raising the hard ceiling again.

## Patrol Fix has no interrupted-attempt recovery (2026-08-21)

Ordinary patrol used to settle a process-interrupted local fix attempt in
`Patrol::Fixer#recover_interrupted_attempt`: adopt the exact patch receipt, or
prove the deterministic checkout disposable before recording
`interrupted_fix_attempt`. Consolidating discovery and fixing removed both
`Patrol::Fixer` and `RefactorPatrol::Fixer`, and the unified
[[modules/patrol]] Fix workflow has no equivalent — a killed Patrol Fix child
can leave a worktree and branch behind with no receipt, for either source.
`Commands::Patrol` no longer calls `recover_pending_fix_attempts!` at all.

This is a known regression against `main`, not a resolved gap. The replacement
belongs in the Patrol Fix stage machinery (worktree generations plus the
admission store already hold the durable identity the old proof reconstructed
from Git), so port it there rather than reviving the deleted engines. Keep this
gap open until Patrol Fix proves an interrupted local generation either
adoptable or disposable before reuse, and preserves dirty, broken-registration,
or uniquely committed residue as operator-owned.

## Open PR custody documentation lost detail in the publication merge (2026-08-21)

`wiki/stages/open-pr.md` was rewritten around the shared
`Hive::GithubPublication` engine while `main` independently documented the
open-pr agent custody window and the pre-push secret-scan ordering. The merge
kept the consolidated engine description, so the custody anchor set, the
`open_pr_tampered` restore contract, and the ownership-lock interaction with a
late terminal execute observation are no longer described on the page even
though the behaviour still exists in `lib/hive/stages/open_pr.rb`. Re-document
those steps against the consolidated engine.

## Benchmark-only plan-review opt-out live parity proven (2026-08-22)

The local benchmark runtime can now grant an explicit process-local exception
for projects that serialize `plan_review.enabled: false`; ordinary Hive loads
still reject that configuration. The completed Ox Alpha campaign proved the
grant and replacement transition live across six Pi cells and six OpenCode
cells: all 12 reached generated terminal results without plan-review dispatch,
pending rows, or failed rows. Focused coverage continues to pin that disabled
review bypasses prepare, locked verification, and execute entry as well as
policy dispatch. Keep the exception benchmark-local; the parity-evidence gap
itself is closed.

## Compact running status is not yet installed-plugin-smoked (2026-08-24)

`hive status --json` has focused source coverage and has been run from
the source checkout against the live Hive registry. That proves the compact
producer over current task data, but not the final installed dogfood binary plus
authenticated Omarchy plugin invocation. Keep this gap open until the feature
PR is deployed and the plugin's unchanged bare status command consumes
`hive-running-status.v2` below its 1 MiB capture limit.

The public fleet-wide v7 status mode is removed, but daemon, bot, TUI, and web
still share parts of its in-process producer. Daemon and bot temporarily reach
it through a hidden internal transport. Separate consumer-specific projection
PRs must remove those fields and then delete the v7 schema/producer entirely;
this PR deliberately does not combine those independent scheduler and UI
optimizations.

## Dogfood runtime identity awaits installed replacement proof (2026-08-25)

Source contracts now expose the active runtime channel, exact build SHA, and
deployment ID through version, operational, daemon, and web status. The
canonical Hive skill tells plugins to use the normal `hive` command and not
bypass dogfood for another binary, registry, daemon, or web service. The
machine-local dogfood launcher and service overrides are deployment-owned and
not stored in this repository, so this remains unproven as an end-to-end
installed flow until a later authorized dogfood cutover supplies all three
`HIVE_RUNTIME_*` values, restarts the single existing daemon/web units, and an
unchanged installed plugin observes the matching status identity.

## Active-only status projections and Patrol cadence still need installed dogfood (2026-08-28)

As repaired during the 2026-09-09 PR sweep, in-process daemon, operational
status, TUI, Web, and watch use the active projection; TUI/Web archive history
is loaded on demand. The bot's internal CLI graph retains ordinary rows while
its terminal notification recovery policy is unresolved. Focused source tests
cover exact dependency loading and archive separation. Earlier live-registry
measurements below predate these repairs and have not been repeated.
This has not yet been installed or dogfooded through the managed daemon, Web,
bot, and TUI runtimes, so do not treat source-checkout evidence as rollout
proof.

The active projection is smaller, but it is not small: the sampled registry
still contained 249 active rows, including 152 active Patrol Fix rows. The rich
v7 producer emitted 1,578,516 JSON bytes and took 9.56 seconds; its admission
pre-scan alone took 2.16 seconds before the 6.30-second rich row projection.
Removing terminal transport therefore prevents unbounded archive growth but
does not solve active-controller scale or the duplicate active metadata reads.
Patrol candidate enumeration is now decoupled from scheduler cadence through a
one-slot background worker. The dispatcher can publish another authoritative
task snapshot while a prior discovery pass is still running; it harvests the
completed hints later and keeps reservation, capacity gates, and spawn on the
main thread. Architecture discovery's durable maintenance stays under its
existing store locks, with stale diagnostic writes rejected by an observation
fence. Focused source tests prove non-overlap, repeated publication carrying a
fresh task source, once-only stall telemetry, truthful non-drained shutdown,
retry-deadline enforcement, and rejection of candidates made stale by newer
failure backoff or registration/config changes. This has not yet been installed
and observed through a discovery pass longer than the snapshot-validity window,
so the live cadence claim remains a dogfood gap, not a source-code gap. The
harvest-time reservation/ownership checks still run on the dispatcher thread;
live timing should determine whether they need a separate bounded optimization.
The PR sweep also identified competing process waits between discovery and the
ancillary supervisor. Its focused regression uses real subprocesses and the
Gh capture path; it does not replace the installed slow-discovery cadence proof.

Finally, bot delivery of `auto_residue` on a row that becomes archived between
polls has not been proven under the active-only transport. If that terminal
transition carries a notification that was not visible before the move, the
bot needs an exact event/receipt source instead of periodic archive scanning.

## Sealed benchmark controller hardening awaits a live canary (2026-08-27)

The sweep ran a network-disabled Docker canary through the actual root-controller
origin setup with candidate-created `hive`/`git` shims, a pre-push hook, and a
malicious global `init.templateDir` pointing at the sealed bundle. The shallow
push and actual ManagedGit environment-scrubbing call passed; no hook, shim, or
template copy ran, and uid 1000 could not read the control bundle. Executable
Pi extension checks covered both GLM routes and unchanged other-model payloads.
This is boundary/setup proof, not a complete model-driven offline review cycle.
Keep the full-cycle gap open until that lifecycle has its own packaged canary.
Resumed review also needs verification: recreated offline origins omit prior
published branches, while the existing remote-CI gate rejects local repository
identity before that expected-head path. Setup proof does not establish that
these older offline lifecycle limitations are solved.

## Benchmark egress preflight awaits a live Docker bypass canary (2026-08-27)

Focused tests inject Docker network metadata and prove that strict topology is
checked before the parallel campaign matrix starts. The 2026-09-09 sweep also
ran real Docker network inspection: an internal network with only the named
proxy container was admitted, and adding a peer was rejected. That proof used
inert containers; it did not run the packaged CONNECT proxy or attempt direct
HTTPS from a candidate. Keep this gap open until the packaged CI gate proves direct egress
fails while the allowlisted proxy route still succeeds end to end.

## Generic rewind rearming lacks managed-workflow live proof (2026-08-29)

Backward `hive approve --to` now rearms descriptor-owned state files across the
destination-through-source interval and has focused coding-workflow integration
coverage, including exact rollback and shared-file scoping. The algorithm is
descriptor-driven and therefore also applies to project-authored and managed
workflows, but no live managed-workflow task has yet been rewound through a
deployed daemon. Keep this gap open until such a workflow proves that its
destination reruns and later revisited stages do not consume prior terminal
markers.

## Durable capacity deferrals do not expose their limiting scope (2026-08-29)

`Hive::Attempts::Dispatcher` currently returns the generic reason `capacity`
when any global, per-project, or daily attempt limit closes between the
daemon's controller precheck and durable admission. The daemon therefore
conservatively treats that result as a global priority fence through the next
authoritative full scan, including intervening changed-task ticks. This
prevents lower-priority leapfrogging, but a rare project-only race can leave an
unrelated slot unused for the full-scan interval plus scan time. Keep this gap
open until durable admission emits a typed capacity scope that the row
scheduler can preserve directly.
## Attempt request-provenance upgrade awaits deployment (2026-09-06)

The exact-schema upgrade removing the dispatch-request foreign key is tested
against a reconstructed copy of the preceding schema, including row preservation
and transaction rollback. It has not been applied to dogfood. Stop all writers
and take an external SQLite backup before the explicit upgrade described in
[[modules/attempts]]. Request IDs already cleared by the old foreign key are not
recovered by this change; retained IDs and future attempts are preserved.

## Conservative Git index-lock recovery (2026-09-07)

Automatic recovery requires successful process and open-file probes (`ps` and
`fuser`). Missing tools, inaccessible process state, any Git process, and
nonempty locks deliberately leave recovery to a later retry or operator.
This is not general recovery of interrupted Git operations; preserved lock
files may still require inspection on platforms without these probes.

## Current-format-only conversion boundary (2026-09-09)

Historical installation conversion is manual through
`docs/guides/current-format-migration.md`. No live installation has been converted
by this cleanup. Old attempts, usage and incompatible task evidence may remain in
external backups; exact conversion coverage depends on the inventoried source.
Markers still serve current stages outside execute; `legacy_baseline` remains a
current ad-hoc task initialization event, and provider routing's `legacy` mode
still denotes current default routing. Their names do not imply removable code.

## Increment-1 quiescence cannot create its own idle window (2026-09-25)

The first daemon-quiescence increment can safely acknowledge only an already-
idle registry. Its audited launch table has no surface classified as unable to
spawn unregistered descendants, and any agent attempt root remains
`ownership_unverifiable` without the later delegated-cgroup custody proof.
Operators must stop direct submissions and managed ingress with existing
service controls, let attempts finish, and retry. A pre-drain refusal leaves
admission open, so another submission can race that preparation. Do not close
this gap by weakening the ownership predicate; it needs either a first-class
idle-window coordinator or the separately verified custody increment.

## Unverified-custody owned-process reconciliation trusts the session boundary (2026-11-05)

`ProcessRegistry#reconcile_exited_processes!` closes an attempt-linked row
without cgroup custody once its attempt has settled and no live process carries
its recorded session or process group. A descendant that called `setsid` (or
was handed to another service manager) has left that session and is invisible
to this evidence, exactly as it is invisible to the attempt supervisor's own
group termination. The root cause of most leaked direct-CLI rows is also still
open: `bin/hive`'s `at_exit` `CommandRegistration#finish!` makes one write and
swallows `Sequel::Error`, so a `database is locked` at exit leaves the row
active until the daemon reconciles it. A bounded exit-time retry, or moving the
release off the contended writer, is not yet designed.

## Increment-2 Linux custody is not qualified on the execution host (2026-09-25)

The execution host uses unified cgroup v2, and a real transient
`systemd-run --user --scope --property=Delegate=yes` scope reports delegation.
That is not a containment proof. Both the attempt scope and its `app.slice`
parent are owned by the same unprivileged user; the parent's directory and
`cgroup.procs` are writable. A real workload moved its own PID from the
delegated attempt scope into a sibling cgroup and `/proc/self/cgroup` confirmed
the escape. The capability adapter therefore reports
`parent_cgroup_writable`, and the arbitrary-descendant U2b/U6b success path is
not qualified here. Increment 1 remains the delivered fail-closed behavior;
this host must not advertise Linux backup readiness for active attempt roots.

Qualifying increment 2 still needs an installation custody parent that the
workload identity cannot write or create siblings beneath, plus real-process
proof across fork, reparenting, `setsid`, controller restart, attempted escape,
permission loss, and legacy work outside custody. A transient user scope alone
continues to provide OOM isolation, not the required adversarial ownership
boundary.

- 2026-09-11: Three blocked adversarial reviews recorded Haiku for an Opus
  request. The mixed-model attribution defect is reproduced and fixed in code;
  native task diagnostics expose no correlated raw stream for those attempts,
  so their exact subagent provenance remains unverified. Existing records need
  an explicit `request-review` after deploying the corrected runtime.

- 2026-09-13: Decision-triage fixtures cover duplicate correction consolidation, retained choices, and legacy recovery. Real-provider replays of three existing reviews are in progress; live installed-task recovery is not yet verified for this change.

## Numeric dependency lookup registration coverage (2026-09-14)

Registered IDs resolve through the runtime subject alias and exact stage-folder
checks. Older or never-run tasks without that registration still use metadata
discovery. This change does not claim every numeric dependency is scan-free.
The targeted path verifies the selected folder ID and detects copies of its
slug across stages; it is not an audit for hand-copied duplicate IDs under
unrelated slugs. Full admission scans retain that broader ambiguity check.

- PR #1331 integrated active-row reuse has a fresh classification-count regression
  (two calls on the repaired parent, one after reuse), but no fresh fleet-scale
  wall-clock measurement. Earlier percentage improvements are historical.

## 0.7.3 distribution follow-up

- Built-in browser capture on Linux ARM64 needs an explicit supported browser
  strategy; Chrome for Testing has no ARM64 Linux payload. (The discontinued
  Hivebox image skipped prewarming there; native ARM64 hosts share the gap.)
- The Homebrew release-dispatch credential returned HTTP 401 during 0.7.3.
  A maintainer dispatch published the exact verified formula; the automation
  credential still needs renewal.

## PRDigest document integration

- PRDigest 0.4.0 and agent-cli-runtime 0.2.4 are published and clean-install
  verified. Local Web and real test Telegram formatting/deduplication passed.
  Installed Hive generation and presentation remain to be verified after cutover.

## Digest numerical scope

- Digest commit and LOC totals describe the PRs merged that day. Direct commits
  outside merged PRs are not counted. The Web label makes that scope explicit.

- Direct Git workflow imports support initial authored installation. Automatic upstream update/merge and companion service installation are not implemented; those remain explicit owner operations.

## Hidden Web tabs (2026-09-24)

- Browser regressions simulate document visibility and exercise real Cable
  subscriptions and feed scans. CPU and memory savings in the installed local
  service have not yet been measured for this change.

## Command receipt activation boundaries (2026-09-27)

- The compatibility rollback package remains a production-activation
  dependency; source support does not prove a published, retained package can
  be fetched.
- Receipt maintenance is CLI-only in this increment. There is no shipped web
  route for prune, retirement, pin release, batch abandonment, or enrollment.
- Project identity and receipt continuity cover one intact host database plus
  its bound marker. Multi-host continuity and decommission witnesses remain a
  follow-up.
- Terminal prune reclaims reusable SQLite pages. It does not guarantee that the
  database or WAL files shrink on disk.

## Read-only operational inspection boundaries (2026-10-14)

- Immutable inspection assumes stable database bytes: no concurrent writer may
  modify the same database through another read-write mount while the audit is
  running. A torn read can surface as SQLite corruption and retain the existing
  backup guidance even when the durable database is healthy. The one-shot
  fallback does not coordinate writers it cannot see across mounts.
- Paired WAL/SHM inspection depends on the host SQLite and kernel being able to
  open or recover the WAL index without writing to the mounted state. The Docker
  gate accepts only a recovery-specific typed SQLite failure for that excluded
  host capability; it does not treat unrelated command or storage failures as a
  valid degraded outcome. This documents the exclusion and does not claim that
  a degraded run was observed.

## Read-only `worktree status` and `runtime projects` worktree roots (2026-10-30)

- The real-mount Docker gate (`test/integration/status_read_only_test.rb`)
  still covers only `runtime status` and `status --operational`. `worktree
  status` under inspection is covered by a unit test with a stubbed mount
  confirmation and a manual user-namespace read-only bind-mount run, not by
  the Docker gate.
- `hive runtime projects` reports a relative `worktree_root` override
  expanded against the caller's current directory because that is what
  `Hive::Worktree.canonical_root` does everywhere; whether Hive should
  instead resolve relative overrides against the project root is undecided.
- `worktree_root` is read from raw project config without full validation, so
  a project whose config Hive would otherwise reject still reports a root.

## Multi-dependency review verification (2026-10-15)

- Focused tests cover cycle fan-in, declaration/gate/base-mode freshness,
  schema-safe malformed metadata, batched status inputs, and consumer
  projections. They do not measure a long-running installed daemon, TUI, or Web
  process against a production-sized cyclic graph; hosted review and CI remain
  separate verification boundaries.

## Deprecated native-web `HIVEBOX_*` aliases (2026-10-15)

ADR-055 removed the Hivebox Docker distribution and every container-only
`HIVEBOX_*` read, but kept the six deprecated native-web aliases
(`HIVEBOX_WEB_APP_DIR`, `HIVEBOX_ORIGIN`, `HIVEBOX_STORAGE_DIR`,
`HIVEBOX_LOCAL_LOOPBACK`, `HIVEBOX_DIFF_TIMEOUT_SEC`,
`HIVEBOX_CLONE_TIMEOUT_SEC`) because native installs may still set them and
their warning promises support through the next major release. Open question:
whether to drop them in that next major release or earlier now that the
container is gone. The built-in capture manifest's evidence type also keeps the
literal `hivebox` value because `hive-artifact-capture.v2` is a closed
published contract; renaming it needs a new schema version.

## Task ids are not unique across state homes (2026-10-16)

`Hive::TaskCounter` allocates from the runtime database of the current state
home. A fresh `HIVE_HOME` (for example an agent copying the global config into
`mktemp -d` to run `hv new` against a real project) infers its first id from
its own empty `task_subjects` and writes `id: 1` into the shared project's
`meta.yml`. That is how topgreendeals.co.uk task
`preview-only-prepare-the-top-260901-b765` collided with the hive project's
task 1 on 2026-09-01. The live installation now detects and parks such tasks
as an operator repair, but nothing prevents a second state home from minting
the ids, and there is no CLI command that re-keys a task (`hive migrate` no
longer exists). Open question: whether `hive new` should refuse to write into
a project registered in a different installation, or whether a supported
re-key command should exist.

## Ubuntu 26.04 CI compatibility (2026-10-26)

CI is pinned back to Ubuntu 24.04 after the `ubuntu-latest` transition exposed
Playwright 1.60.0's unsupported-platform error and two artifact-sandbox test
failures. The Playwright cause is confirmed; the sandbox failures passed on the
local host but have not been reproduced on Ubuntu 26.04, so their precise
platform incompatibility remains unconfirmed. A future runner/Playwright
upgrade should validate both paths before the pin is removed.

## Plan dependency adoption and legacy review generations (2026-10-30)

`PlanDependencyAdoption` now runs at plan-review candidate promotion, and the
plan-review task generation excludes `meta.yml`'s `depends_on`. A review
recorded before this change carries the legacy raw-bytes generation; if its
revised candidate adds a dependency, adoption at promotion changes the raw
bytes and that one review goes stale and restarts critique once (no worse than
the previous operator hand-edit). Not exercised against a live in-flight
legacy review. Tasks already parked on `plan_dependency_missing` or
`plan_dependency_mismatch` with a cleared review are not healed retroactively;
the plan stage's cleared-plan short-circuit does not run adoption. Equal sets
that differ only in spelling or order (`slug` vs `app:slug`, `[a, b]` vs
`[b, a]`) are deliberately not adopted and still need a human.

- The November 8 contention fixture did not create detached supervisor sessions,
  so its terminal-replay claim depended on the caller's session layout. The
  November 9 review fix mirrors production `setsid` and asserts wrapper/worker
  session custody and group absence before restart replay. Local qualification
  does not replace the hosted merge gate or the historical incident proof below.

- Runtime contention qualification has not reproduced the historical long
  publisher hold. Initial measurements retain one residual manual hold over
  one second as negative evidence. The November 8 named gate runs the fixed
  comparison three times plus real daemon/four-supervisor held-lock scenarios;
  it establishes deterministic recovery and invocation counts, not historical
  long-hold reduction or a long-running steady-state WAL maximum.

- The bounded bookkeeping interface now has default full-envelope invariants,
  restart pending-receipt replay, typed stage/recovery attribution and a named
  daemon/four-supervisor gate. Its real contention cases shorten retry budgets;
  injected-clock tests independently check 30/600-second bounds. Legacy claimed
  rows without a valid persisted `diagnostics.claimed_at` cannot derive the
  fixed unverifiable-owner ceiling and retain the conservative old policy.

- The November 3 runtime CI repair is locally reproduced and checked against
  the failed test files and both dependency audits. Hosted checks for the new
  commit remain pending; this does not close the workload qualification gaps.

- November 8 local changed-source coverage encounters `Errno::ESRCH` when
  unchanged `InvocationProcessCustody` reads `/proc/2067241/environ` for a
  defunct 1Password process on this host. Both OpenCode integration tests
  reproduce the error in isolation; this blocks a clean wider validation
  receipt independently of the runtime bookkeeping regressions.

- The November 8 broad checkpoint completed with three failures and 23 errors.
  Besides independently reproduced OpenCode procfs errors, its public-help
  snapshot assertion observed concurrent checkout/test/Git writes. The focused
  bookkeeping tests and named contention gate pass. The unmodified public-help
  snapshot file passes with a quiet checkout (2 tests / 52 assertions); this
  is not broad-suite success evidence.

## Muse support boundaries (2026-11-04)

Muse (`muse` 1.4.14) is a built-in agent profile, but these boundaries are
deliberately open. (Compound Engineering provisioning is not one of them:
Hive stages a dereferenced copy of the upstream bundle, whose symlinks Muse
otherwise rejects, and installs it as a native plugin.)

- Managed (Honeycomb/workflow-package) actors fail closed for Muse with
  `cannot enforce managed workflow policy`: there is no
  `Hive::AgentSupport::Muse::Runtime` facet yet, and Muse cannot enforce
  Hive's portable tool/path rules natively. Ordinary coding-workflow stages
  are unaffected.
- Prompt transport relies on the host materializing stdin as a regular
  file: Muse rejects `--prompt-file=/dev/stdin` when stdin is a pipe
  (`not a regular file`). Hive spawns stage agents (`Hive::Agent`) and
  diagnosis agents (`Hive::DiagnosisAgent#popen_with_stdin_file`) with stdin
  redirected from a 0600 tempfile, so this only affects direct
  `agent-cli-runtime` consumers who pipe `stdin_data` themselves.
- No Hive MCP isolation: there is no `Hive::AgentSupport::Muse::Mcp`
  renderer, so `Hive::Mcp.prepare` launches Muse with `isolation: :none`
  (the operator's own Muse MCP config, not the Hive-granted servers).
  Provider routing therefore does not advertise the `mcp` tool for Muse.
- Default launch binding only: Muse has no private config-dir variable and
  `XDG_CONFIG_HOME` is shared by every XDG tool, so the Muse profile has no
  `configuration_environment_key` and `LaunchBindings.resolve` refuses
  named Muse bindings.
- No USD pricing: the pricing catalog carries no Meta rate cards and Muse
  reports subscription allowance rather than cost, so Muse token counts are
  recorded with unknown cost. Muse's `read-only` mode also disables the
  shell (`--disable-write --disable-shell`) because Muse has no read-only
  filesystem sandbox; reviewers that need read-only shell commands cannot
  use that mode yet.

## Patrol-fix tasks can be created without a task id (2026-11-05)

A todero `patrol-fix` inbox task (`confirmation-email-form-re-renders-after-validat-43470975e497`)
has `id:` null in `meta.yml`. `hive new` documents a null id when the global
`Hive::TaskCounter` lock is unavailable, but nothing backfills it later.
Such a task cannot be admitted as an attempt (record identity validation) and
cannot be closed with `hive archive --reason` (the closure lease needs a stable
id). Since the 2026-11-05 fix the daemon blocks it as `attempt_admission_failed`
instead of exiting. Unresolved: whether patrol task creation should retry the
counter lock or whether an id backfill command is needed.

## Daemon restarts that exit 1 with no stderr (2026-11-05)

During the 2026-11-05 SQLite-busy incident three of the six daemon restarts
(18:28:09, 18:38:01, 18:38:48 UTC) exited with status 1 about 17 s after
start, before `dispatcher_started` was logged, and wrote nothing to stderr or
the daemon log. 17 s matches the 15 s runtime busy timeout plus boot time, so
these were probably startup-path busy waits, but the silent exit path is
unconfirmed. Also unresolved: an `opencode.exe` process (pid 3135344) stayed
in the `hive-daemon.service` cgroup across restarts. `KillMode=process`
leaves it there by design, but durable attempts are supposed to run in
sibling `hive-attempt-*.scope` units, so which daemon-spawned path launched a
provider inside the service cgroup is unknown. Existing installs keep the old
`StartLimitBurst=3` unit until `hive daemon install --force` rewrites it.

## Daemon exit on exhausted admission bookkeeping (2026-11-20)

At 18:39:31 the daemon (deployment `cc0628924`) logged a 13.26 s
`attempt.observe_task_source` lock hold, then
`runtime_bookkeeping_busy: admission exhausted after 0.0s (0 busy tries)`, and
exited 75. A large container image build was loading the host. The fix gives
pre-admission operations their own budgets, starts the durable chain budget at
the admission write, and has the daemon defer instead of exit. Still
unresolved:

- The log cannot show how the remaining ~17 s of the old 30 s admission
  budget went. It could have been busy `observe_source` tries before the
  committed one, or the unbudgeted admission-view reads and context work
  between observation and admission.
- Worst case, one admission can now block a tick for longer. `observe_source`,
  `read_admission` and the durable chain each have up to 30 s, plus commit
  holds that no budget bounds. Before, one 30 s deadline covered all of them.
  The row loop still stops the pass after the first busy row.
- `record_attempt_admission` and `capture_launch_context` run inside the
  chain budget, between the admission write and `arm_handoff`. Under heavy
  load they can still leave `arm_handoff` a spent deadline. The attempt is
  then recorded as pending bookkeeping and recovered as lost after its launch
  timeout; it is not admitted twice.
- The detached launcher and supervisor still report bookkeeping `elapsed_sec`
  from their own construction (see [[modules/attempts]]).
- A 13 s hold on a small `task_subjects` upsert suggests fsync stalls under I/O
  pressure (FULL synchronous WAL). This has not been measured.


## Plan review: stale reviews held by dependencies (2026-11-06)

A stale plan review on a dependency-blocked task (hivedev C11) is still not
superseded automatically: the daemon gates `plan-review-run` on unmet
dependencies, and the overdue-retry report deliberately defers to the
dependency wait. The operator escape is `hive plan-review TARGET restart`.
Whether a stale review should be superseded (a paid review) before its
dependencies settle is undecided. Reviews recorded under the legacy raw
`meta.yml` generation formula still stale on any `depends_on` edit.

## Dogfood receipt rollback target (2026-11-07)

`DogfoodRollbackDeployment` orders retained deployments by commit time, not
git ancestry, so a cherry-picked or rebased build could be chosen over a true
predecessor. Its `bin/hive+lib` digest excludes `Gemfile.lock` and the installed
gem set; a rollback deployment whose bundle no longer resolves is not caught by
the pin. Receipt-awareness is proven from source literals (schema digests), not
by booting the deployment against the live database. The manual rollback
(`dogfood-current` link swap) is documented in [[commands/receipt]] but not
automated or exercised; `hive-dogfood-deploy` only moves forward. The
release-channel published package remains #1550.

## Remote answer replay retention compatibility (2026-11-07)

New remote answer receipts retain the exact native binding and a digest of the
submitted handle, independently of bounded read-registry eviction. Older answer
receipts lack this metadata and still need the original read-registry record
for replay; an already-evicted legacy binding cannot be recovered safely.
Focused controller regressions cover new receipt eviction, advancement, and
changed-input conflicts plus replay of older receipts with retained handles.

### Manual retry recovery limitations

Stranded manual recovery requests have no automatic reaper when no daemon is
running. Status is query-only; a fresh local `workflow.retry` invokes guarded
coordinator reconciliation and terminal/failure repair after caller loss.
Web/TUI retry-button execution remains on its existing path and can still
strand a request when no dispatcher consumes it. Remote `workflow.retry` now
refuses admission for daemon-disabled projects with 503
`dispatcher_unavailable` and an exact local attached action command.

The reported live operator-attempt orphaning after service restart remains
unreproduced. Disposable Linux user services modeling daemon/web/babysitter
kill policies preserved real external supervisors and leases, including
attached review retry. Actual application-service restarts, installed policy
drift, historical logs and macOS launchd remain unexercised; see
[[log.d/20261108-004-operator-attempt-restart-investigation]].

The manual-retry broad checkpoint reproduced the existing procfs/custody and
process-registry failures documented above. Its new component-construction
failure was repaired through the Attempts API facade and the component boundary
suite passes. The wiki read-only snapshot check passes alone; the broad check
observed concurrent scratch/log writes. Focused lifecycle, HTTP, schema, skill
projection and restart-policy checks pass, but no green full-suite result is
claimed for this host.

## Babysitter Git option compatibility evidence (2026-11-01)

The fixed six-token `cat-file` boundary (`--filters`, `--fi`, `--fil`, `--filt`,
`--filte`, `--filter`) intentionally over-blocks some errors and reads with
synthetic success and empty stdout, independently of Git version. For
external-diff options, only exact `--ext-diff` is denied; its recorded rejected
prefixes remain Git's responsibility on otherwise allowlisted reads.

Only the exact versions and cases recorded in
`test/fixtures/babysitter/git_option_spellings.v1.json` are proven: Git 2.45.4,
2.55.0, and host 2.56.0 were re-probed locally with executable helper markers.
The latest successful security-matrix CI run reports `/usr/bin/git` 2.56.0;
that version identity is recorded separately from locally reproduced parsing.
Unrecorded versions/cases fail the compatibility test with a characterization
request, while production continues to deny the same six bare tokens.
Fixture coverage cannot prove every future Git parsing behavior. In particular,
allowed glued `cat-file --filter=<spec>` is parsed as `--filters` on Git
2.45.4 and rejected because that option takes no value. Its safety on that
version depends on the valueless option continuing to reject attached values.

A broader multi-version compatibility matrix and an audit of other
abbreviation-dependent option execution seams remain deferred. Git launchers
outside the babysitter policy's direct stub/overlay consumers also remain
outside this fix. Exact `--filters` is the sole raw smudge positive control;
ambiguous spellings and object-filter options are not claimed as helper seams
on versions that reject them or use them for ordinary reads.

## Historical status lock holder remains unknown (2026-10-30)

The original reported status crash has no retained lock-holder or duration
capture. A separate SQLite writer reproduces the raw Sequel/SQLite busy escape
in the prior implementation; it does not establish that historical cause.
The runtime-contention CI gate now proves bounded default status, retained
15-second ordinary registration, transient release beyond five seconds, and
conservative cleanup/reconciliation against isolated real databases. Historical
lock attribution remains unverified and is not a prerequisite for this policy.
Transient busy errors during table-presence probes are covered at startup and
quiescence read boundaries, plus a real exclusive-lock catalog-query test;
these establish error propagation, not the original lock holder's identity.

## Archive merge truth covers only the ordinary archive verb (2026-11-08)

`hive archive <slug>` from `8-finalize` now refuses unless `Hive::Gh.pr_state`
reports the recorded PR `MERGED`. Not covered: a direct
`hive approve <slug> --to 9-done` still moves a finalize task without a merge
check, and `Hive::Gh` itself invokes `gh` from `PATH` (only managed git's
credential helper honours `HIVE_GH_BIN`), so the archive check uses whatever
`gh` the controller's PATH resolves. The related 2026-11-08 gaps from the same
task idea — CONFLICTING/BEHIND detection in the review CI gate and finalize,
guarded update-branch before merge, and generation-scoped review pass counters
after backward recovery into `6-review` — remain open. Finalize's summary.md
gate treats a legacy `summary.md` without a recorded `head_oid` as drift and
re-runs finalize once; no live task has been observed in that shape.

## Review publication PR-head lag bound (2026-11-09)

Exact-head confirmation after a review or CI-repair push waits at most about
19 seconds (1+2+3+5+8) for GitHub's PR `headRefOid` to reach the pushed head.
Observed lag on PR #1419 was under 3 seconds; GitHub documents no upper bound.
A longer lag still ends `pr_head_moved`, and a workflow retry confirms the
already-pushed head. A record anchor left stale by earlier review pushes is an
ancestor of the hosted head, so the next review push admits and advances it.

## Publication scan upstream scoping

`SecretScanner.git_findings(upstream_branch:)` trusts the local
`refs/remotes/origin/<base>` tip. If it is older than the upstream commit the
task merged, those newer upstream commits are not excluded by `^<upstream>` and
their findings stay reported (fail closed; fetch and retry). Content moved to a
new path during conflict resolution is reported because the match is path-bound.
Review does not yet reconcile `github-publication.json` automatically after a
manual operator push that descends from the anchor; the `base_conflict` hint
documents the manual `hive publication-reconcile` step instead.

## Review limit fallback limits (2026-11-09)

`review.limit_fallback` substitutes a whole provider profile. It has no
per-role or per-reviewer override, and no `fallback_model`, so the substitute
always runs the fallback profile's default model. The fix and CI-fix fallbacks
bypass the task's pinned implementation identity for one run instead of
re-pinning it. Every later retry therefore tries the limited primary first
and spends one failed launch before substituting again, and the
implementation-identity journal does not record that a substitute produced
the commit; only the `limit-fallback-NN.jsonl` receipt and the log do. The fix
commit trailers do not name the substitute. A substitute that fails partway
through a fix can leave edits for the CleanExit residual commit, as the
primary can. The fallback is never attempted under explicit provider-account
routing, or for hosted-CI account walls. The integration test asserts the
pin-bypass log line only when the test attempt actually resolves a pinned
identity.

## Rebase conflict-agent limit fallback scope (2026-11-09)

The auto-rebase conflict agent applies `review.limit_fallback` only when the
task's current stage runs the review runner. A rebase ahead of execute or
open-PR still aborts as `agent_failed` on a provider limit, because the rebase
consults only `review.limit_fallback` (not `implementation.limit_fallback`,
added 2026-11-20). The receipt pass is `next_pass_for` as seen
before the review runner starts; if review later resolves a different pass,
the rebase receipt sits in the neighbouring `limit-fallback-NN.jsonl`. A
failed rebase substitute writes no marker attrs (the rebase writes no marker
at all); only the log line and receipt record it.

## Patrol Fix agent-failure retry (2026-11-15)

- **Attached recovery request never completes (resolved).** After a daemon
  restart, a first-sight `advance` dispatch and a queued markerless recovery
  request targeted the same generation; the request attached as
  `existing_live` and stayed `dispatched` overnight. The daemon now closes
  such a request when its attempt ends; see "Attached recovery request
  closure (2026-11-15)" below and [[modules/daemon]] "Attached recovery
  requests". The cause is reproduced in
  `test/integration/manual_workflow_retry_test.rb`.
- Provider-owned Patrol Fix failures still go through the healer's
  markerless recovery, paced by the one-hour `patrol_retry_delay` and the
  RecoveryCoordinator ladder, not the attempt failure ladder.
- Markerless recovery requests queued before this change keep running on the
  old route until they finish or go stale, and the operational snapshot shows
  their receipt instead of the new disposition.
- The series counts identical exit statuses only. Patrol Fix failures exit 1,
  so three different agent-owned codes in a row reach the limit. Receipts
  carry no code; the operator reason names the latest one.
- `agent_cancelled` (a non-TEMPFAIL cancellation) is agent-owned and retried
  on the ladder. Cancelled outcomes never count toward the limit.
- A failure that changes the generation (state file, dependency fingerprint,
  or Patrol receipts) starts a new series. Only the daily dispatch caps bound
  a failure that changes its generation every time.
- An integrity hold also ignores operator edits to the state file: while the
  latest attempt's diagnostic is Hive-owned, only `hive run SLUG --project
  NAME` re-runs the stage.
- One-shot readiness reports an agent-failure retry as `runnable_now` even
  while admission will defer it for backoff, as for `plan-review-run`.
- The first two ladder steps are 5 s and 10 s, so a deterministic agent
  failure costs three runs within a few daemon ticks before the operator stop,
  and three more after each Hive deploy.
- The route trusts the status producer's `diagnostic` binding to
  `current_attempt`. An unreadable diagnostic artifact falls back to the
  markerless path.
## Attached recovery request closure (2026-11-15)

- Closing an attached request is driven by the attempt record, not a bound
  delivery, so the attached request gets no `dispatch_result` row and no
  sequence promotion. Recovery requests carry neither today.
- A `lost` attempt closes the attached request as `lost` instead of following
  the lost-attempt replacement the way bound deliveries do; the healer or a
  rearm takes over from there.
- The reconcile runs only for projects this daemon owns. In a dispatch-disabled
  project, a stuck `dispatched` request still waits for an operator
  `workflow.retry` (which already finishes it from the attempt record) and
  status keeps reporting `project_dispatch_disabled`.
- `dispatched_attempt_unknown` maps to terminal outcome `lost`, so marker
  recoveries get the guarded ERROR-marker repair. Whether a pruned or
  never-recorded attempt should instead stay operator-owned is unverified.

## Implementation limit fallback scope (2026-11-20)

- `implementation.limit_fallback` substitutes for one attempt only. While a
  multi-day wall lasts, every attempt (and every downstream stage inheriting
  the execute pin) spends one limited launch on the primary before
  substituting. There is no "skip the primary until its reset" mode, because
  Hive keeps provider reset hints display-only.
- The artifacts producer never substitutes: its capture toolkit, permission
  arguments, and runtime policy are prepared for the producer profile before
  launch. Its limit is annotated `fallback_outcome=unsupported`; artifacts'
  best-effort policy still lets most tasks continue without evidence.
- A substitute is not route-observed, so an OpenCode fallback's
  requested-versus-actual route is not journaled.
- Review fix and CI-fix substitutions (`review.limit_fallback`) are still not
  journaled as `implementation_identity_substituted`; only their
  `limit-fallback-NN.jsonl` receipts record them.
- The auto-rebase conflict agent still uses `review.limit_fallback` only in
  the review stage. A rebase ahead of execute or open-PR could use
  `implementation.limit_fallback` but does not.
- Status derives `held.fallback.outcome=available` from config alone. It does
  not see explicit provider-account routing, under which the next attempt
  will not substitute.
- An execute substitute runs on the same worktree after the limited primary,
  so partial primary edits are its starting point, exactly as on a retry.

## Plan-review reviewer routing and resolved reviews (2026-11-20)

- A legacy policy artifact (written before `reviewer_routing` was recorded)
  proves route-only drift only when its route receipts rebuild the old routing
  exactly. Some changes cannot be rebuilt: a rerouted role the review never
  ran (such as the adversarial leg of a standard review, or every role of a
  `skipped` review), a changed
  `routes.fallbacks`, or a `models.plan_review*` override that changed the
  requested model. Such a review stays stale and needs the old remedy (back to
  `3-plan`, restart the review). This affects only reviews resolved before the
  change.
- `degraded_cleared(review_unavailable)` counts as resolved, so fixing the
  reviewer route no longer triggers a real review of it. Whether a degraded
  clearance should be re-reviewed once its reviewer is available is an open
  product question.
- `plan_review.adversarial_min_level` and `max_revision_rounds` change what a
  review requires but are not in `policy_affecting_config`, so changing them
  stales no review, resolved or not. Unverified whether that is intended.

## External fast-forward adoption of review branches (2026-11-22)

- Adoption requires the PR head's commit to be in the local object store. Hive
  does not fetch it: the `remote_object_unavailable` refusal asks the operator
  to `git fetch origin <branch>` first. A remote that moves ahead with objects
  never fetched is recorded at publication as `pr_reference_unavailable`. That
  reason is not an adoption candidate, so it keeps the old route.
- A fix-mode review run does not observe the PR before its CI-fix and fix
  agents run. If someone pushes onto the PR branch during such a run, the
  run's own fix commits make the history truly divergent, which still needs
  operator reconciliation. Only verify-mode runs publish (and so observe)
  before agents. An observe-only preflight was out of scope.
- The coordinator's `resume` re-evaluates a blocked request on every daemon
  tick, so a request blocked by adoption (including `dirty_worktree`) re-observes
  the PR branch over the network once per tick until it clears. Observation
  precedes the local cleanliness check on purpose: a dirty worktree with a
  truly divergent PR must keep the ordinary path rather than block. Each
  observation is bounded by the managed-Git 60s deadline. Whether that load is
  acceptable on hosts with flaky remotes is unmeasured.
- Only `review_publication_failed` markers are candidates. A PR head that
  fast-forwards after Hive's own publication surfaces as
  `review_publication_confirmation_failed publication_reason=pr_head_moved`.
  The retry re-runs the review, whose publication then stops as
  `remote_fast_forward_adoptable`, so adoption takes one extra cycle there.
- Adoption does not secret-scan the adopted commits; they were already
  published to the PR by whoever pushed them. The next Hive publication of a
  descendant head goes through the usual paths.
- The failure fingerprint of `review_publication_failed` does not include the
  task head. Repeated adoptable failures after successive operator pushes
  therefore count as identical failures. Each retry adopts, so this does not
  park in practice, but it is not head-keyed like the CI-gate reasons.
- The journal activity `adopted_remote_fast_forward` is written only when the
  task has an attempt binding (`TaskActivity.for_task`). The always-written
  durable record is `reviews/archive/<label>/retirement.json` plus the budget
  audit expiry.

## Base-merge adoption under a review grant (2026-11-24)

See [[publication-recovery]] (Base merge under an active review grant).

- **The fresh generation gets the configured pass budget.** Adoption resets
  to pass 1 with `review.max_passes`, the same reset a rewind or a
  fast-forward adoption applies. The expired grant's unspent slots are never
  carried or refunded. Unverified whether a base merge under a grant should
  instead get only a verification pass.
- **Active stacked PRs and retargets away from `worktree.yml` `base_branch`
  fail closed.** Coding tasks write `base_branch: default_branch` (with
  `base_ref: origin/<prereq>`) into `worktree.yml` while `5-open-pr` opens a
  stacked PR against `<prereq>`. Merging `origin/<prereq>` on an active
  stacked PR, or merging a new base after a PR is retargeted away from
  `worktree.yml` `base_branch` (only `github-publication.json` records
  retargets), is then not on `origin/<base_branch>`, so the grant refusal
  stands and the operator rewinds as before. Retargeting a stacked coding PR
  back to `default_branch` matches `worktree.yml` `base_branch`.
- **No fetch.** The merge's second parent must already be on the local
  `refs/remotes/origin/<base>`. The documented `git fetch origin` before the
  merge provides it. A merge made in another clone and only pushed leaves the
  worktree on the blocked head, so nothing is adopted.
- **Merge content is not inspected.** Conflict resolutions reach review in
  the fresh pass 1, not through `FixGuardrail`. That matches the ungranted
  fix-mode retry, but differs from a spent grant, whose verify-only path
  guardrails the merge diff first.
- **Only `review_ci_stale reason=base_conflict` markers are candidates.** A
  base merge made while any other marker is current keeps the
  `review_grant_evidence_changed` refusal.
- The `adopted_base_merge` journal activity needs an attempt binding
  (`TaskActivity.for_task`). The durable record is `retirement.json` plus the
  audit expiry.
- **Not validated against live state.** The uk-new-companies task that
  exposed this had already been rewound by hand. Coverage is unit and
  integration tests only.

## Managed service agent discovery (2026-11-15)

- Filesystem discovery preserves installed executable paths; it does not prove
  agent authentication or the success of a real PR repair.
- Paths selected from version-specific installation directories can become
  stale after tool removal. Re-run service installation after moving tools;
  stable shims/symlinks are preserved when present in the installation PATH.
- launchd rendering and executable lookup are covered with fake CLIs on Linux;
  a live macOS launchd restart remains unverified.
- Shipped agent profiles and Node/Bun/Python launchers are covered. Custom
  profile executables and launchers needing additional environment variables
  still require explicit service configuration.

## Antigravity CLI (`agy`) profile boundaries (2026-11-25)

- `agy 1.5.17` does not expose a working headless workspace-write or read-only
  sandbox (`--mode auto` is account-gated; `--mode accept-edits` and
  `--mode plan` remain in `request-review`). `:workspace_write` and `:read_only`
  flags stay empty so `agy` fails closed for `7-artifacts` and
  `refactor_patrol` discovery.
- `agy` has no `Runtime` or `Mcp` support facet yet; managed-workflow actors
  fail closed and `provider_routing` advertises `%w[filesystem shell web]`.
- `~/.gemini/config` has no CLI-specific config-dir env override (follows
  `HOME`), so non-default named launch bindings remain unsupported.
- A stream without a concrete model or an opening conversation ID, or with
  conflicting or unattributed generation models,
  leaves the served model unknown. No provider cost or model is inferred from the requested pin.
- `UsageExtractors::AGY` records `output_includes_reasoning: true` when
  `thinking_tokens` is present; `input_includes_cache_read` and USD pricing
  stay unknown (`nil`).

## Benchmark external ranking consumers (2026-11-03)

The canonical hive-bench checkout and Hive's packaged runtime share
generation/evaluation admission semantics and deterministic local regressions.
Follow-up review hardening in Hive's packaged harness (legacy finalized-manifest
status reconciliation, decoupled gate `evidence_binding`, `--plan-source`
alignment, single-doc diagnostic merge preservation, legacy bucket/park
deduplication, resumed delta recovery, `RunAll` rescue hygiene, eligible-only
deliberation, parked-only campaign snapshots, and empty timeout-patch guard)
must be synced back to `ivankuznetsov/hive-bench` after this PR merges.
The external hivecli.sh/bench site's source and unknown downstream readers were
outside the accessible checkouts. Retained `judged`/`gated` keys narrow their
populations under writer schema version 2; external readers ignoring version
metadata are not protected by the version bump. No installed campaigns or
historical results were deployed or rewritten. Canonical's configured
cross-project main wiki path was unavailable during this delivery.
