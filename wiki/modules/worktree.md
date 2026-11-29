---
title: Hive::Worktree
type: module
source: lib/hive/worktree.rb, lib/hive/commands/worktree.rb, lib/hive/draft_pr_receipt.rb, lib/hive/agent_git_gate.rb, lib/hive/stages/agent_worktree.rb
created: 2026-04-25
updated: 2026-11-29
tags: [worktree, git, pointer, dependencies, draft-pr, handoff]
---

**TLDR**: Wrapper around Git worktree lifecycle with a YAML pointer file (`worktree.yml`) inside the task folder, path-prefix validation, an origin-only exact-base path for controller-owned draft-PR workflows, and hardened exact detached analysis materialization through [[modules/agent_git_gate]].

## Class shape

```ruby
Hive::Worktree.new(project_root, slug, worktree_root: nil)
#path   → "<worktree_root>/<slug>"
#exists? → bool (sees both filesystem dir and `git worktree list`)
#create!(branch_name, default_branch:, base_override: nil) → :created
#fetch_strict_origin_base!(base_branch) → exact origin OID or raises
#create_strict_origin!(branch_name, base_branch:, base_oid:) → :created
#validate_strict_resume!(branch_name:, base_oid:) → current HEAD or raises
#remove! → :removed
#write_pointer!(task_folder, branch_name, execute_base_head: nil) → writes worktree.yml
```

Class methods:

```ruby
Hive::Worktree.read_pointer(task_folder) → Hash | nil
Hive::Worktree.read_owned_pointer(
  task_folder, project_root:, slug:, expected_root:
) → Hash or raises
Hive::Worktree.read_strict_pointer(task_folder, expected_root:, expected: nil) → Hash or raises
Hive::Worktree.validate_pointer_path(path, expected_root) → expanded_path | raises
Hive::Worktree.materialize_pr(repo_root:, pr_number:, path:, branch:) → {path:, branch:, head_sha:}
```

## `worktree_root` resolution

If passed explicitly, that's used. Otherwise:

1. `cfg["worktree_root"]` from the project's `.hive-state/config.yml`.
2. Fallback: `<base>/<project_name>.worktrees`, computed by `Hive::Worktree.default_worktree_root(project_name)`. The `<base>` is `Hive::Worktree.worktree_base`, which reads `ENV["HIVE_WORKTREE_BASE"]` and defaults to `~/Dev`.

`File.expand_path`-ed so `~` works.

`Hive::Worktree.canonical_root` accepts a **project repository root**, plus an
optional already-loaded `config:`, and returns the resolved worktree root.
Callers that
already have a `Hive::Task` pass `task.project_root`; they must not pass an
already-resolved `cfg["worktree_root"]` back through this project-root API.
Doing so would load config relative to the worktree container and append the
default `.worktrees` suffix a second time. The `hive worktree` recovery command
uses the same project-root contract as the owning stages before validating
`worktree.yml`. Supplying the command's already-loaded config preserves this
single resolution rule without reading the project config twice.

### `HIVE_WORKTREE_BASE` override

`Hive::Worktree.worktree_base` returns `ENV["HIVE_WORKTREE_BASE"] || File.expand_path("~/Dev")`, and every fallback site (`worktree.rb`, `task.rb`, `diagnosis_agent.rb`, `stages/execute.rb`, `stages/review.rb`, `commands/init.rb`) routes the default through `default_worktree_root`. The env override exists so the test suite can point the default base at a tmp sandbox (`test_helper.rb` sets `HIVE_WORKTREE_BASE ||= Dir.mktmpdir("hive-test-wtbase")`); previously the hardcoded `~/Dev/<project>.worktrees` fallback seeded the developer's real `~/Dev` with thousands of `hive-test<...>.worktrees` dirs. When unset, behavior is identical to the old hardcoded `~/Dev` default.

## `create!(branch_name, default_branch:, base_override: nil)`

1. `mkdir -p` the parent of `path`.
2. Probe `git show-ref --verify refs/heads/<branch_name>`:
   - If it exists with no stacked `base_override`, run `git worktree add <path> <branch_name>` (attach to existing branch).
   - If it exists with a stacked `base_override`, `empty_placeholder?` measures `git rev-list --count <base>..<branch_name>` against **both** default refs that exist — `origin/<default>` (when its tracking ref `refs/remotes/origin/<default>` exists) and fully-qualified local `refs/heads/<default>` (never the bare short name, which a same-named tag would shadow under gitrevisions precedence, making an emptiness count resolve against the wrong commit and deleting a branch that carries unique work) — and treats the branch as an empty placeholder if it carries **no unique commits beyond either** ref. Consulting both refs catches placeholders left by drift in either direction: one created from `origin/<default>` (via `freshest_base`) sits ahead of a lagging local default, while one created from a local default that runs ahead of a stale origin (`freshest_base`'s fetch-failure fallback) sits ahead of `origin/<default>` — measuring against only one ref would misread the other as carrying work. This emptiness check is a *heuristic* and its base differs from the origin→local→default base the branch is recreated on. When some ref measures zero, Hive deletes the branch with `git branch -D <branch_name>` and falls through to the normal first-creation path below. If every measurable ref is non-zero the branch is preserved and attached as-is; a branch is deleted only on positive proof of emptiness, so any git error skips that ref (warned to stderr) rather than counting as proof, and if no default ref could be measured the branch is preserved (fail-closed) and warned. Delete failure raises `Hive::WorktreeError` naming the branch (and hinting it may be checked out in another worktree).
   - If not, resolve the base via `base_override` when present, otherwise `freshest_base(default_branch)` (see below), then run `git worktree add <path> -b <branch_name> <base>`.
3. On non-zero exit, raise `Hive::WorktreeError` with the captured stderr.

This handles re-attaching to a previously-created branch (e.g. after manually deleting a worktree) without losing history, while allowing dependency-stacked empty placeholders to be recreated on the intended prerequisite base.

### Strict draft-PR creation and resume

Managed stages that opt into `workspace: worktree` plus `handoff: draft_pr` do
not use `create!`'s offline/local fallback. `fetch_strict_origin_base!` fetches
an explicit `refs/heads/<base>` and returns the exact `origin/<base>` commit;
missing origin, fetch failure, or a missing branch blocks before creating a
task branch or worktree.

`create_strict_origin!` refuses unfamiliar same-named branches, registered
worktrees, and filesystem paths. It never deletes, resets, or attaches them.
`validate_strict_resume!` is read-only and requires the saved path to remain
registered, the slug-named branch to remain checked out, the local ref to equal
worktree HEAD, and the recorded base OID to remain an ancestor. Any mismatch
preserves the unfamiliar state and blocks.

`Hive::Stages::AgentWorktree` preflights one GitHub.com origin fetch URL whose
identity matches the single push URL, controller `gh` authentication, no
dependency stacking, and a structured base branch. It atomically initializes
the pointer and versioned `handoff.yml`, then requires their immutable
repository, branch, base OID, and worktree identities to agree on every
resume. The receipt's phase is independent monotonic recovery state, so an
advanced handoff resumes without being compared to the pointer's initial
`worktree_created` shape; `DraftPrReceipt.read(expected_identity:)` makes that
narrow comparison explicit while ordinary `expected:` reads remain
phase-sensitive. It then launches exactly one configured stage profile in the saved
worktree, protects controller-owned task state across the spawn, parses
task-root `fix-report.md`, and validates the reported decision against the
actual branch, base ancestry, cleanliness, and descendant commit count. Remote
push/PR reconciliation is a later controller phase; the agent report alone has
no publication or terminal-marker authority.

The prompt includes the controller-recorded repository, task branch, base
branch, and base OID as trusted identity context. Across the spawn Hive hashes
the task-owned control files plus the worktree `.git` pointer and repository,
worktree, global, XDG, and configured Git config paths. Any change replaces
untrusted report output with a private controller `ERROR
reason=managed_agent_failed` marker. Git config environment aliases are
expanded relative to the managed worktree and deduplicated by absolute path
before the strict firewall manifest is built; this preserves one custody
anchor when, for example, `XDG_CONFIG_HOME=$HOME/.config` or
`GIT_CONFIG_GLOBAL=$HOME/.gitconfig`. Every subsequent Git read, scan,
cleanup, remote observation, and exact push uses `Hive::ManagedGit`, which
ignores global/system config and disables hooks, fsmonitor, external
diff/textconv, custom transports, and arbitrary credential/SSH helpers.

### `freshest_base(default_branch)` — origin-first base resolution

New branches always start at `origin/<default>` (after a quick fetch) rather than local `<default>`. The reason is concrete: a contributor who hasn't pulled in a while has a stale local default — `git worktree add -b <slug> <local_default>` would silently produce a worktree missing every upstream commit, and reviewers in 5-review would surface those missing commits as phantom deletions (this was the agent-plugins-was-7-commits-behind incident). Auto-rebase (PR #69) handles drift in long-running worktrees; this handles drift at *creation* time.

The helper:
1. Checks `git config remote.origin.url` — if no `origin` is configured (early-stage repos, internal forks without upstream), return `refs/heads/<default>` (local fallback). No fetch attempted. The ref is fully qualified because under gitrevisions precedence a same-named tag (`refs/tags/<default>`) shadows `refs/heads/<default>`: a bare short name would either fail with git's ambiguity error or silently base the worktree on the tagged commit.
2. Runs an explicit `+refs/heads/<default_branch>:refs/remotes/origin/<default_branch>` fetch. Fully qualifying the source prevents a same-named tag from shadowing the branch. The fetch uses non-interactive env (`GIT_TERMINAL_PROMPT=0`, `GIT_SSH_COMMAND="ssh -oBatchMode=yes -oConnectTimeout=10"`, plus HTTPS low-speed limits), a 60-second absolute deadline, a bounded 64 KiB capture per stream, and process-group TERM/KILL cleanup so a connected-but-stalled transport cannot hang worktree creation or patrol.
3. On fetch failure (network down, auth missing, dead remote), warn to stderr (`[hive] worktree base: fetch origin <default> failed (<err>); branching from local <default>`) and return `refs/heads/<default>` (fall back, fully qualified for the same tag-shadowing reason as above). The worktree is still created so the operator can keep working offline.
4. On fetch success, return `"origin/#{default_branch}"`.

Local `<default>` is never modified — any unpushed commits there are preserved. Only the new feature branch's starting point is affected.

### Dependency base override

`base_override` is used by [[modules/task_dependencies]] when a dependent task
enters `4-execute`; `DependencySnapshot` supplies it only for an undelivered
prerequisite (a `9-done` or PR-merged prerequisite yields no override, so the
dependent bases on the default branch). Hive tries to fetch and branch from
`origin/<base_override>` so stacked tasks start from their prerequisite branch.
If there is no origin, the fetch fails, or the remote branch is unavailable,
Hive next checks local `refs/heads/<base_override>` and stacks on that local
branch when present, with a loud warning (`stacking on local <prereq>
(undelivered prerequisite with no remote branch; the local branch is unverified
and may be stale ...)`). It warns and falls back through `freshest_base(default_branch)`
only when neither the remote nor local prerequisite branch is available.

`create!` exposes the start-point it branched from as `#resolved_base`
(`origin/<default>`, `refs/heads/<default>`, `origin/<prereq>`, or
`refs/heads/<prereq>`; nil when it attached an existing branch). Execute
records it as `base_ref` in `worktree.yml`, so `base_oid` is always traceable to
the ref it came from.

## `remove!`

`git -C <project_root> worktree remove <path>`. Raises `WorktreeError` on failure (most commonly when the worktree has uncommitted changes — git refuses to remove dirty worktrees without `--force`).

## `materialize_pr`

`materialize_pr` is the shared fork-agnostic PR-head materializer for `hive review --pr` and the babysitter. It runs:

```bash
git -C <repo> fetch origin +pull/<n>/head:refs/<branch>
git -C <repo> worktree add -B <branch> <path> refs/<branch>
git -C <path> rev-parse HEAD
```

The caller chooses `path` and `branch`; ad-hoc review uses the normal `worktree_root/<slug>` path and branch `hive/review/pr-N`, while babysitter keeps its own babysitter worktree path. The returned `head_sha` lets callers compare the materialized checkout to GitHub's `headRefOid`. Failures raise `Hive::WorktreeError`.

## Exact detached analysis materialization

`create_detached_exact!(base_sha:)` delegates to
`Hive::AgentGitGate.materialize`. The destination is constrained below the
worktree's configured root; the OID must resolve to that exact commit; and the
result must be detached, clean, and at the expected HEAD. An interrupted stale
registration may be pruned only for the same missing destination. An existing
tree is reusable only when it passes all three checks. The gate's typed
`created`/`existing` disposition is translated back to the historical symbol
return contract, while failures remain `Hive::WorktreeError`.

`create_exact!` also repairs the stricter registered-but-broken case used by
Architecture Patrol fixes. When Git still lists the exact worktree but its
reported repository root is not that exact path, Hive first moves
the entire remaining directory into the sibling `.hive-quarantine/` tree,
warns with that recovery path, removes only that stale registration, and then
reattaches the already-validated branch. A symlinked path, failed quarantine,
registration that remains after targeted removal, or a second unresolved
quarantine for the same slug fails closed instead of growing disk use.

Patrol Fix resolves a first-generation coding checkout through
`fetch_strict_origin_base!` before passing the returned OID to `create_exact!`.
The inbox decision's observed local `HEAD` remains evidence about the snapshot
the reviewer saw; it is never branch ancestry authority. A missing origin or
failed fetch parks the stage without launching an agent, so dirty, stale, or
locally divergent primary checkouts cannot leak unrelated commits into a fix
branch. Same-generation retries and rework continue in the exact worktree bound
by the existing custody receipt rather than refetching or moving its recorded
base.

## `exists?`

Two checks: `File.directory?(path)` AND `path ∈ git worktree list --porcelain`. Both must be true. This catches the "directory deleted via Finder/`rm -rf`" case where git still thinks the worktree exists but the filesystem doesn't, and also the inverse (filesystem dir but no git registration).

## Pointer file

`write_pointer!` writes `<task_folder>/worktree.yml`:

```yaml
path: /home/asterio/Dev/<project>.worktrees/<slug>
branch: <slug>
created_at: 2026-04-25T10:23:45Z
execute_base_head: <sha>   # optional; set by 4-execute for commit-baseline checks
base_branch: main          # integration/PR-target branch (4-execute and strict draft-PR path)
base_oid: <sha>            # commit the task branch started from (4-execute and strict draft-PR path)
base_ref: origin/main      # optional; 4-execute only — exact start ref of base_oid (origin/<prereq> or refs/heads/<prereq> when stacked)
repository: github.com/owner/name # strict draft-PR path only
```

`read_pointer` is the permissive compatibility reader for cleanup and
inspection. Runtime coding stages and automatic-retry safety use
`read_owned_pointer`: a bounded no-follow read that requires unique `path` and
`branch` keys, the exact deterministic `<worktree_root>/<slug>` path, the exact
slug branch, a live registration in this project's `git worktree list`, the
expected branch checked out, and the same Git common directory as the project.
A sibling task worktree, unregistered directory, branch mismatch, symlinked
pointer, or different repository fails closed.
`Hive::Stages::Base.worktree_pointer_or_exit` shares this policy across
open-PR, review, and finalize; execute continuation and the healer use it
directly.

The strict reader uses a bounded owner-side no-follow read and additionally
rejects symlinks, oversized input, malformed or duplicate fields, out-of-root
paths, invalid branch/OID/repository values, and
contradictions with controller-expected state. The companion `handoff.yml`
starts at schema `version: 1`, phase `worktree_created`; it contains only the
canonical repository, base branch/OID, task branch, and worktree path—never
credentials or agent output.

`execute_base_head` records the worktree HEAD immediately after 4-execute creates the task branch. Execute completion compares later HEADs against this baseline, not just against the current spawn's starting HEAD, so a dirty-worktree pause can be recovered by cleaning the worktree without requiring a second empty commit.

## Residue recovery command

`hive worktree status <slug> [--json]` exposes the owned worktree's porcelain
entries, residue paths, branch, HEAD, and untracked count. Paths remain exact
for internal recovery operations, while every JSON, text, and diagnostic
surface bounds and redacts secret-shaped path text.

`status` is a pure observation: task resolution, raw project config, the
`worktree.yml` pointer, and read-only Git (`worktree list`, `branch
--show-current`, `rev-parse`, and `--no-optional-locks status --porcelain=v1 -z
--untracked-files=all --no-renames --ignore-submodules=none`). It takes no
task lock, writes no marker, opens no runtime transaction, and never prunes.
Plain `git status` opportunistically rewrites the index stat cache, which is
why the porcelain read passes `--no-optional-locks` (for every subcommand), and
`--ignore-submodules=none` ensures projects using `.gitmodules` or local
`submodule.<name>.ignore` settings to hide nested edits still show the dirty
gitlink in operator status and block at stage exit. Raw NUL-delimited stdout is
parsed as bytes before UTF-8 path validation; malformed records or non-UTF-8
filenames fail closed through the existing pathless `Hive::WorktreeError`
without embedding raw bytes.
Because of that, `worktree status` is the second route eligible for the
read-only [[commands/status]] operational-inspection fallback: on a
procfs-confirmed read-only state root, startup's typed
`state_storage_read_only` failure activates the one-shot inspection authority
instead of exiting 69. The route matcher fails closed on any switch other
than `--json`, `--project`, and `--stage`, so `commit-residue`,
`discard-residue`, and `repair` stay ineligible. The consumer is hivedev's
read-only workspace audit.

The mutating verbs are admitted only while the task carries `ERROR
reason=ensure_clean_on_exit_failed`, the current execute contract's `ERROR
reason=dirty_worktree`, or the historical `EXECUTE_WAITING
reason=dirty_worktree`, and they run under the task lock:

```text
hive worktree commit-residue <slug> [--message "one line"] [--json]
hive worktree commit-residue <slug> --complete-execute [--json]
hive worktree discard-residue <slug> [--paths path [path ...]] [--json]
hive worktree repair <slug> --strategy commit|discard [--json]
```

Ordinary commit recovery reuses the full CleanExit scope, symlink,
secret-content, and signing policy gates. Owned-pointer validation resolves the
expected worktree root from the task's project root and its already-loaded
configuration; it never feeds an already-resolved worktree directory back into
the project-root configuration resolver. Discard recovery accepts only
normalized paths that are currently dirty; without `--paths` it uses the
marker's complete inline path payload or an integrity-checked task-local
sidecar. Oversized lists keep only a bounded display summary, count, and SHA-256
identity in the marker so they cannot exceed the marker reader's tail window;
if the sidecar is unavailable, an unchanged current residue set can satisfy the
same count and digest. Legacy comma-delimited markers remain supported.
CleanExit keeps diagnostic paths separate from this recovery identity:
secret-shaped filenames are redacted in the marker and forced into the
owner-private sidecar, while signing, configuration, and Git failures retain
the exact known-dirty path set for recovery. For a mixed post-staging residue
failure (for example an ordinary in-scope edit alongside a dirty tracked
submodule), the CleanExit marker records only the blocking residue paths so
committable ordinary edits stay out of marker-selected discard. Git failure
detail, including any reset failure appended during unstage cleanup, is
terminal-sanitized, secret-redacted, and bounded before it enters either the
command error message or the durable marker, and full diagnostic paths are
redacted before their display byte bound is applied so a detector match cannot
be cut into a near-complete credential. The recovery-specific path validator
accepts literal POSIX backslashes and whitespace bytes because every Git
mutation uses `--literal-pathspecs`; it still rejects NUL, absolute paths, dot
traversal, and platform path separators.

Before any restore, reset, or clean runs, both `discard-residue` and `repair
--strategy discard` inspect the entire literal selection with a bounded
internal `git --no-optional-locks status --porcelain=v2 -z --no-show-stash
--ignore-submodules=none --no-renames --untracked-files=all` read and check
every selected gitlink's tracked (`M`) and untracked (`U`) submodule bits. If
any selected submodule has nested edits (or if the inspection fails or returns
malformed data), discard raises `Hive::WorktreeError` before mutating any path,
leaves all ordinary edits and nested bytes intact, and emits no
`discarded_paths` list. Tracked-path restores always pass
`--no-recurse-submodules`, and untracked paths are cleaned only by exact name.
To recover from dirty submodule residue (including repositories whose
`.gitmodules` or local `submodule.<name>.ignore` config previously hid nested
dirt): save desired work and clean the nested edits **inside the submodule**,
confirm the intended gitlink pointer and any remaining ordinary edits with
`hive worktree status`, refresh `hive status --operational --json`, and then
invoke its generation-guarded `workflow.retry` (which re-evaluates ordinary
edits through the usual commit checks). Ordinary commit/discard mutation does
not clear the marker: the returned `next_action` always requires a fresh
`hive status --operational --json`, followed by that snapshot's
generation-guarded `workflow.retry` action.

`--complete-execute` is narrower than ordinary residue commit: it requires the
current `4-execute` `ERROR reason=dirty_worktree`, a now-clean task-owned
worktree on its expected branch, and a new `HEAD` descending from the saved
`execute_base_head`. It then applies Execute's normal completion boundary and
writes `EXECUTE_COMPLETE` without launching the implementation model again.
This preserves the already-produced candidate and avoids a recovery loop where
a shell-less model makes another edit solely because it was relaunched. Because
this boundary snapshots the whole already-produced implementation, it bypasses
the review-fix filename allowlist like the pre-fix residue snapshot does; the
staged-symlink, secret-content, signing, owned-pointer, branch, ancestry, and
cleanliness gates remain mandatory.

CleanExit rejection markers also carry `failure_kind=<scope_violation|
safety_violation|git_failed>`. A rejection from Review's pre-fix snapshot adds
`origin=review_pre_fix`, `phase=fix`, and `pass=N`; it uses the same canonical
`ERROR reason=ensure_clean_on_exit_failed` admission path as a stage-exit
failure. This lets an operator discard only a rejected generated artifact and
then commit the remaining meaningful residue with the native verbs above.

## Path-prefix validation

`validate_pointer_path(path, expected_root)`:

1. `File.expand_path` both.
2. Require `path == expected_root` OR `path.start_with?(expected_root + File::SEPARATOR)`.
3. Otherwise raise `WorktreeError` with both paths.

This prevents an agent (with Write access to `worktree.yml`) from setting `path: ../../etc/passwd` and then having a later `Worktree#remove!` walk into a path-traversal attack.

## Used by

- `Stages::Execute#run_init_pass` — creates the worktree, writes the pointer, validates the prefix.
- `Stages::Execute#run_iteration_pass` — re-reads the pointer, re-validates.
- `Stages::OpenPr#run!` — uses the shared stage-entry pointer validator before `git push` runs in the worktree.
- `Stages::Finalize#run!` — uses the same validator before verifying the final branch state.
- `Stages::Done#run!` — reads pointer to print cleanup instructions.
- `Hive::Commands::AdhocReview` — materializes a PR head at the normal worktree root before creating a synthetic `6-review` task.
- `Hive::Babysitter::Worktree` — delegates PR-head materialization here while keeping babysitter-specific cleanup and fork policy around it.
- `Hive::Commands::Worktree` — inspects and repairs residue only through a strictly owned coding worktree pointer.

## CLI serialization and exit codes

`hive worktree --json` uses the shared envelope emitter with serialization
policy `raise`: `JSON::GeneratorError` is raised and no fallback JSON document
is emitted.

| Code | Meaning |
|---:|---|
| 0 | Status or the guarded repair completed. |
| 1 | A recovery-state invariant failed outside the typed categories below. |
| 64 | The subcommand, target, strategy, path list, or message was invalid. |
| 70 | Worktree ownership, Git, or clean-exit repair failed. |
| 75 | The task lock was busy or freshness changed concurrently. |
| 78 | Project/workflow configuration was invalid. |

## Examples

Use `hive worktree status TASK --json` to inspect owned residue. A guarded
repair is explicit, for example
`hive worktree repair TASK --strategy commit --json`.

## JSON schema

All machine-readable status and repair results use `hive-worktree.v1`, with
`schema: "hive-worktree"` and `schema_version: 1` on success and error arms.

## Tests

- `test/unit/worktree_test.rb` — create attach-vs-new, dependency override stacking (incl. narrow-refspec and origin-ahead-of-local **and** local-ahead-of-origin placeholders), explicit remote-head fetching despite a same-named tag, stalled-transport process-group timeout, empty placeholder re-pointing, fail-closed preservation when the emptiness check errors, local-only prerequisite fallback, real-commit preservation, PR-head materialization/retry/failure handling, delete-failure errors, `local_branch_ref_exists?` blank-name guard, remove, exists?, pointer round-trip, prefix-validation rejection.
- `test/unit/commands/worktree_test.rb` — exact status output (including `--ignore-submodules=none` and pathless `worktree_error` on real non-UTF-8 filenames), guarded commit/discard, pre-mutation refusal of dirty submodules across both discard entry points and both `submodule.recurse` modes, `--no-recurse-submodules` on tracked restores, secret/control-character diagnostic sanitization, marker preservation, and explicit repair strategy.
- `test/unit/draft_pr_receipt_test.rb` — versioned initialization, exact and
  identity-only advanced-phase resume, duplicate/malformed/symlink rejection,
  root containment, and per-field contradictory-state rejection.
- `test/unit/stages/agent_test.rb` — draft-PR setup delegation, auth-first
  failure, exact pointer/receipt creation, initial and advanced-phase resume,
  incomplete-state preservation, exact-cwd one-agent execution,
  protected-state enforcement, and runtime/report outcome separation.
- `test/unit/agent_git_gate_test.rb` and `test/unit/managed_git_test.rb` — prove
  exact/root-confined detached materialization and that agent-selected fsmonitor and
  `.gitattributes` external-diff helpers execute under ordinary Git but never
  at the managed controller boundary; they also pin environment and closed
  operation allowlists.
- `test/unit/stages/agent_report_test.rb` — strict evidence grammar plus actual
  branch, ancestry, cleanliness, and commit-count validation.

## Backlinks

- [[modules/git_ops]]
- [[stages/execute]] · [[stages/open-pr]] · [[stages/finalize]] · [[stages/done]]
- [[state-model]]
