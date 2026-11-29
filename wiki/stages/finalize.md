---
title: 8-finalize stage
type: stage
source: lib/hive/stages/finalize.rb, lib/hive/task_closure.rb, templates/finalize_prompt.md.erb, templates/finalize_summary.md.erb
created: 2026-05-13
updated: 2026-11-29
tags: [stage, finalize, pr, github, clean-exit, closure]
---

**TLDR**: Wraps up an already-open draft PR after 7-artifacts completes. If GitHub already reports the PR as merged, finalize short-circuits to `COMPLETE merged=true` without refreshing the body or touching the stale local branch. Otherwise it self-heals worktree residue via the `CleanExit` backstop (auto-commits only in-scope, non-symlink, secret-clean edits; surfaces rejection as `:error reason=ensure_clean_on_exit_failed`), refreshes the PR body, writes `summary.md`, and flips the PR from draft to ready-for-review. Auto-rebase now safely publishes rewritten PR branches at the rebase boundary; finalize's patch-identical force path remains a recovery backstop for older or externally produced stale histories.

## Preconditions

1. `worktree.yml` must exist and point at a live worktree.
2. `pr.md` must already exist with `pr_url` frontmatter from 5-open-pr; missing PR metadata records `ERROR reason=missing_pr_md` or `ERROR reason=missing_pr_url`.
3. Unless the PR is already `MERGED`, `gh auth status` must succeed. A `Hive::Gh.pr_state` lookup error does not skip finalize; it falls through to the normal auth/status/body-refresh path.
4. The feature worktree must be clean on exit. The clean-exit invariant (`Hive::Stages::CleanExit`, gated on `stages.ensure_clean_on_exit`) runs as both an entry backstop (Finalize delegates every successful preflight status read to CleanExit rather than short-circuiting on empty default output, so repositories using `.gitmodules` or local `submodule.<name>.ignore` settings to hide nested edits still block before commit or push) and a `with_stage_events` exit hook on every WORKTREE_OWNING stage. Before mutating the index, CleanExit reads strict status (`git --no-optional-locks status --porcelain=v1 -z --untracked-files=all --no-renames --ignore-submodules=none`) and worktree-aware Git operation sentinels (`MERGE_HEAD`, `rebase-merge`, `rebase-apply`, `CHERRY_PICK_HEAD`, `REVERT_HEAD`); any unmerged entry (`DD`, `AU`, `UD`, `UA`, `DU`, `AA`, `UU`), active Git operation, or unreadable/non-UTF-8 read fails closed without touching the index or worktree. An empty initial strict snapshot returns `:clean` immediately without rewriting the index stat cache. Otherwise CleanExit stages with `git add -A` (so enabled projects must keep `.gitignore` strict), enumerates strict cached paths (`--ignore-submodules=none`), and re-reads strict status. Returning `:clean` after staging requires both an empty strict status and an empty strict cached path set (allowing stale-index `MM` entries to normalize clean without an empty commit while rejecting dirty tracked submodules). Returning `:auto_committed` requires an exact staged-only pre-commit snapshot matching the strict cached set, passing `review.fix.auto_commit.scope_check`, rejecting unsafe staged modes (such as symlinks or gitlink mode `160000`) before invoking the secret scanner, scanning exact regular staged blobs with the shared secret detectors while subtracting identical matches already committed at `HEAD`, and a successful commit. Any further change introduced later by a Git hook is evaluated at the next enabled CleanExit check, including this finalize entry backstop. A scope, safety, residue, or git failure uses CleanExit's canonical marker serializer and overwrites the marker to `<!-- ERROR reason=ensure_clean_on_exit_failed failure_kind=<kind> residue_paths=... -->` (with mixed residue recording only the blocking paths, and non-UTF-8 reads failing pathless). For dirty submodule residue, discard refuses the full selection when a selected submodule has nested dirt; save desired work and clean the nested edits **inside the submodule**, confirm the intended pointer and remaining ordinary edits with `hive worktree status` (which surfaces the gitlink even under ignore settings), refresh `hive status --operational --json`, and invoke its generation-guarded `workflow.retry` so remaining ordinary edits are re-evaluated through the usual commit checks (see [[modules/worktree]]). Successful finalize-backstop commits emit the same structured `clean_exit_auto_committed` event as stage-exit commits, in addition to the dated finalize log. Legacy `<!-- ERROR reason=git_status_failed -->` markers continue to write when entry preflight `git status` itself fails before CleanExit runs.
5. The branch must be published at the exact remote ref. Finalize compares
   local `HEAD` with `git ls-remote --heads origin refs/heads/<branch>` instead
   of resolving `<branch>@{u}`: managed project clones may intentionally fetch
   only the default branch, which leaves a published feature branch outside
   the local fetch refspec and makes Git reject the upstream expression.
   Auto-rebase publishes a successfully rewritten PR branch immediately with
   an exact pre-rebase remote-OID lease, so later stage commits normally remain
   fast-forward pushable. Finalize still attempts one push before writing
   `<!-- ERROR reason=unpushed_commits -->`. If that push fails because the
   local worktree is the stale side of older or externally produced remote
   auto-rebase history, `resync_stale_rebase!` runs `git cherry
   <branch>@{u} HEAD`; only when every local commit is patch-identical upstream
   (`-` lines, no `+` lines) does it `git reset --hard <branch>@{u}` and
   continue. A genuinely unpushed local change still writes
   `ERROR reason=unpushed_commits` and is not discarded. Like every finalize
   error, it remains eligible for the unbounded shared-cooldown retry when no
   task lock is live and current safety evidence passes. The scheduler submits
   the observation; `RecoveryCoordinator` owns the marker-id guard and
   workflow-derived finalize request, so re-entry still runs the ordinary
   clean-exit, auth, secret, and push checks. Independently, the durable
   task-bound merge reconciler observes PR-bearing tasks in stages 5–8. Once it
   verifies the exact task PR as merged, checkpoints required architecture
   intake, and revalidates generation/ownership/worktree safety, it writes a
   daemon-owned closure receipt and uses the centralized transition to
   `9-done`; no special finalize error allowlist or archive bypass remains.

The worktree precondition is enforced by `Hive::Stages::Base.worktree_pointer_or_exit`, shared with [[stages/open-pr]] so both stages preserve the same missing-pointer and missing-directory UX.

Tasks delivered by a later or replacement PR do not fabricate an empty PR or
weaken this stage's preconditions. An authenticated operator instead uses the
evidence-bound closure flow documented in [[commands/stage_action]]. It
verifies immutable GitHub evidence, writes a task-bound `closure.json`, and
invokes the centralized archive transition through a receipt-only guard.
Ordinary `hive archive <slug>` still requires a valid completed
`8-finalize` task.

The daemon uses a narrower internal authority for a task's own
same-repository PR: `TaskClosure.reconcile_remote_merge!` writes
`authority=remote_merge`, `channel=daemon`, and cannot take over an
operator-owned closure. It does not authorize cross-repository or semantic
supersession. The final closure re-read must match the reconciler's exact PR
head and merge OIDs. Remote facts and architecture acceptance are checkpointed in
the project-local reconciliation ledger before archive so restart replay does
not repeat accepted work.

## Steps performed (`Stages::Finalize.run!`)

0. **Idempotency gate.** An existing `summary.md` short-circuits to
   `already complete (<canonical pr_url>)` only when
   `completed_finalize_state` confirms the finalize is still true: `pr.md`
   has a canonical `pr_url` and a controller-recorded `head_oid`, the current
   marker is `COMPLETE is_draft=false` bound to that URL, and GitHub
   (`Hive::Gh.pr_metadata` by URL) reports the same PR as `MERGED`, or as
   `OPEN`, non-draft, with `headRefOid` equal to the recorded head. Any drift
   (`pr_url_unresolved`, `marker_not_complete`, `recorded_head_missing`,
   `pr_identity_mismatch`, `pr_state=<STATE>`, `pr_not_ready`,
   `pr_head_moved`, or `pr_state_unobservable` on a gh error) prints
   `summary.md exists but finalize is not complete (<drift>); re-running
   finalize` and falls through to the normal path below, which re-validates
   identity, re-readies a draft, re-records the head, or fails closed with its
   own typed marker. The gate never mutates the marker and no longer prints
   `(no url)`. Consequence: a legacy `summary.md` without a recorded
   `head_oid` re-runs finalize once.
1. Read `pr_url` from `pr.md`, parse its canonical host/repository/number, and
   resolve that number through the task worktree's repository context. A
   mismatched URL or cross-repository observation fails before the URL reaches
   a remote scan, lifecycle read, edit, or ready action.
2. Secret-scan the local source and current remote PR body before agent,
   ready-state, or branch mutation. Fetch failure writes
   `ERROR reason=secret_scan_fetch_failed`; a hit best-effort redacts the
   remote body and writes `ERROR reason=secret_in_pr_body`.
3. Ask `Hive::Gh.pr_state(pr_url)` whether the PR is already `MERGED`. If yes, append `<!-- COMPLETE pr_url=... is_draft=false merged=true -->` and return `finalize_already_merged` without spawning the finalize agent, running `gh pr ready`, or requiring a healthy local branch.
4. Verify git status and upstream state, publishing legitimate review/fix
   commits through the existing push gate. Then refresh the PR metadata and
   require its remote head to equal the exact local `HEAD` before any
   controller-owned mutation.
5. Render `templates/finalize_prompt.md.erb` with plan, review files, task folder, worktree path, and PR URL.
6. Spawn the finalize agent in the worktree. Controller-owned task files are
   captured before spawn; any changed bytes are restored atomically before
   `ERROR reason=finalize_tampered restored=true|false` is written. The prompt
   instructs the agent to update the PR body, write `summary.md`, append
   `<!-- COMPLETE pr_url=... is_draft=false -->` to `pr.md`, and leave the
   ready-state mutation to the controller. If the agent hits a provider limit
   (`Hive::Agent` writes `ERROR reason=limits_reached`) and the opt-in
   `implementation.limit_fallback` maps `finalize.agent` to another profile,
   the agent is relaunched once on that profile under fresh custody, with
   log label `finalize-fallback-<agent>` and the profile's default model
   (`finalize.model` / `effort` name the primary's model and are withheld).
   The substitution is journaled as `implementation_identity_substituted`.
   `finalize.agent` is read from config on every attempt, so there is no pin
   to bypass. A successful substitute's own marker decides the stage. When
   the fallback is deferred, unresolvable, or the substitute also fails, the
   primary's limit marker is republished with `provider=`,
   `primary_agent=`, `fallback_agent=`, and `fallback_outcome=`. See
   [[stages/execute]] and [[modules/config]].
7. Re-check the marker/frontmatter URL binding and refresh exact local/remote
   PR head identity again after the agent. Head or URL drift fails before the
   post-agent remote scan or ready mutation.
8. Secret-scan `pr.md` and the PR body again after the authored update. On a
   hit, best-effort reverts to draft with `gh pr ready --undo` and writes
   `ERROR reason=secret_in_pr_body`.
9. Call `gh pr ready` only after identity and the scan are clean, and ensure
   `summary.md` exists, rendering
   `templates/finalize_summary.md.erb` as a fallback.

## Marker → commit action

- Agent-written `:complete` → `pr_finalized`.
- Already-merged short-circuit `:complete merged=true` → `finalize_already_merged`; no `summary.md` is expected because the PR is already terminal on GitHub.
- Archive-ready is not delivered: ordinary `hive archive` additionally requires GitHub to report the PR `MERGED` (see [[commands/stage_action]] step 8) and otherwise refuses with `ArchivePrNotMerged` / `ArchivePrStateUnobservable`.
- Status only treats an `8-finalize` `:complete` marker as archive-ready when it carries `is_draft=false` and a `pr_url` matching `pr.md` frontmatter. A carried-over `5-open-pr` marker with `is_draft=true` remains ready to run finalize, not ready to archive.
- Missing `pr.md` / missing `pr_url`, dirty worktree, or genuinely unpushed state writes an `ERROR` marker and commits the corresponding error state. Patch-identical stale rebase duplicates are fast-forwarded to the upstream instead of becoming terminal `unpushed_commits`.

## Backlinks

- [[stages/open-pr]] · [[stages/review]] · [[stages/done]]
- [[state-model]] · [[commands/stage_action]]
