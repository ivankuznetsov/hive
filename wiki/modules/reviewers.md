---
title: Hive::Reviewers
type: module
source: lib/hive/reviewers.rb, lib/hive/reviewers/{base,agent,runtime,synthetic_task,plan_context}.rb, lib/hive/prompts/untrusted.rb, lib/hive/agent_support/codex/reviewer.rb
created: 2026-04-26
updated: 2026-11-28
tags: [reviewer, dispatch, agent, codex, patrol, architecture]
---

**TLDR**: Reviewer adapter layer for the 6-review stage's Phase 2. `Hive::Reviewers.dispatch(spec, ctx)` returns an adapter keyed by the spec's `kind`: `"agent"` (default → `Reviewers::Agent`, spawns an LLM CLI with the configured CE skill+prompt; the agent writes the findings file itself) or `"codex_review"` (→ `AgentSupport::Codex::Reviewer`, runs codex's native single-pass `codex review` and captures its stdout — the cheap patrol default). Both adapters write `<output_path>.partial` and atomically publish complete findings to `reviews/<output_basename>-<pass>.md`; a failed retry therefore cannot erase an earlier successful result for the same pass. `Reviewers::Context` carries per-spawn fields; `Reviewers::Result` is the return shape; `Reviewers::SyntheticTask` is the task-shaped facade `spawn_agent` requires for headless sub-spawns inside the review stage. `Reviewers::PlanContext` renders the task's `plan.md` into an authoritative-on-scope block embedded in every reviewer system prompt, so reviewers stop flagging plan-deferred scope as defects. Tool-specific linters are NOT a reviewer kind — they belong in `review.ci.command` per ADR-014. References ADR-014 / ADR-015.

## Public API

```ruby
Hive::Reviewers.dispatch(spec, ctx)            # → Reviewers::Agent.new(...)
Hive::Reviewers.backoff_seconds_for(n)         # → capped retry delay in seconds
Hive::Reviewers::Context.new(worktree_path:, task_folder:, default_branch:, pass:)
Hive::Reviewers::Result.new(name:, output_path:, status:, error_message:)
Hive::Reviewers.synthetic_task_for(ctx)        # → SyntheticTask facade
Hive::Reviewers::PlanContext.render(task_folder, user_supplied_tag)
# adapter.failure_output_path                  # → failure-only cleanup target
```

`dispatch`'s `kind` discriminator defaults to `"agent"`; `"codex_review"` lazily selects `AgentSupport::Codex::Reviewer`. An explicit `kind: "linter"` raises `UnknownKindError` (exit code `CONFIG = 78`) with a message pointing the user at `review.ci.command` rather than silently ignoring the request. Any other value also raises `UnknownKindError`.

`backoff_seconds_for(failed_attempt)` is the shared capped exponential retry formula: 1s, 2s, 4s, 8s, then 8s for later failed attempts. `Reviewers::Agent#backoff_seconds_for`, `AgentSupport::Codex::Reviewer#backoff_seconds_for`, and `Stages::Review#triage_retry_backoff` delegate to this helper while keeping their thin wrappers as test seams. This keeps Phase 2 reviewer retries and Phase 3 transient-triage retries on the same delay contract.

## `Reviewers::Base`

Shared shell for adapter classes. Subclasses set:

- `name` — derived from `spec["name"]`.
- `output_path` — `<task_folder>/reviews/<output_basename>-<pass>.md`.
- `failure_output_path` — the path orchestration may delete after failure;
  defaults to `output_path` for legacy/custom adapters and is the staging path
  for adapters that preserve canonical evidence across retries.
- `ensure_reviews_dir!` — `FileUtils.mkdir_p(File.dirname(output_path))`.
- monotonic deadline clamping — preserves an adapter's configured timeout when
  no outer deadline exists and otherwise caps each spawn to the review stage's
  remaining whole-second budget.

`Result` (from Base) is a `Data.define(:name, :output_path, :status, :error_message)` with a `#error?` predicate.

## `Reviewers::Agent`

The v1 reviewer adapter. `run!`:

1. Resolves the agent profile via `AgentProfiles.lookup(spec["agent"])`.
2. Reads `spec["prompt_template"]`; resolves it via `Stages::Base.resolve_template_path` (path-escape guard).
3. Renders the prompt with bindings: `project_name`, `worktree_path`, `task_folder`, `default_branch`, `pass`, `output_path`, `skill_invocation` (formatted via `profile.format_skill_invocation`, which honors profile-specific syntax — pi receives `/skill:<name>`), `user_supplied_tag`.
4. Spawns via `Stages::Base.spawn_agent(synthetic_task, prompt:, add_dirs: [task_folder], cwd: worktree_path, profile:, status_mode: :output_file_exists, expected_output: "#{output_path}.partial", max_budget_usd: spec["budget_usd"] || 50, timeout_sec: spec["timeout_sec"] || 7200, log_label: "review-#{name}-pass#{NN}")`.
5. On success, atomically renames the staged file to `output_path`. On failure,
   deletes only the staged file and returns it as `Result#output_path`, allowing
   orchestration cleanup without deleting a prior successful canonical file.

Claude agent reviewers take the same `run!` / `spawn_agent` path as every other reviewer: each is an independent headless `claude -p` spawn with its own staging path, permission scope, and routing arguments. There is no shared per-pass Claude session, so a review pass may get less prompt-cache reuse across Claude reviewers than the retired tmux session did.

`status_mode: :output_file_exists` is critical: reviewer spawns own a per-pass output file, not the task marker — the orchestrator's `REVIEW_WORKING` marker must persist across each reviewer's spawn (per ADR-021).

All branch-based reviewer prompts scope their work with `git diff <default_branch>...HEAD`. The three-dot range compares `HEAD` with the merge-base, so a reviewer sees only changes introduced by the task branch; the former two-dot tip comparison could show inverse changes that had already landed on the default branch.

## `AgentSupport::Codex::Reviewer`

Native Codex review adapter (added 2026-06-10; `codex exec review` since 2026-10-16). The **patrol-default** reviewer: one cheap, tuned, read-only native Codex review pass instead of the multi-persona `ce-code-review` fan-out (6–18 subagents). `run!`:

Provider code owns Codex argv, prompt, transcript parsing, findings
normalization, and retry decisions. `Hive::Reviewers::Runtime` owns the generic
bounded combined-output process, timeout TERM/KILL/reap lifecycle, UTF-8
normalization, and findings-file write/delete operations. This keeps process
and authoritative artifact authority in core while a Codex parsing bug remains
local to the selected provider.

1. Resolves the codex profile via `AgentProfiles.lookup(spec["agent"])` and calls `check_version!` (preflight; missing binary → `:error "preflight failed: …"`).
2. Renders `templates/reviewer_codex_native_review.md.erb` (no `skill_invocation` binding — codex review takes no CE skill).
3. Spawns `codex [routing] exec review [Hive MCP launch args] -c sandbox_mode="read-only" --title <title> <prompt>` with `cwd = worktree_path` and stdin `/dev/null` (`codex exec` otherwise waits on an inherited stdin), capturing combined stdout+stderr under a wall-clock timeout (`spec["timeout_sec"]`, default 7200; process-group TERM on timeout). The MCP args come from `Hive::Mcp.with_launch(scope: "review")` — `--ignore-user-config` once, granted servers, carried personal settings whose defaults yield to routed `--model`/effort — and `mcp.inherit_user: true` drops them, so the run reads the operator's `config.toml` again. Top-level `codex review` was replaced because it has no `--ignore-user-config`. A real codex-cli 0.162.1 comparison (2026-10-16) found both forms print the same stream: banner + echoed prompt + `exec`/`codex` transcript on stderr, the final message alone on stdout; so the parser below is unchanged, except that the final message, which therefore appears twice in the merged capture, is collapsed to one copy (`collapse_repeated_reply`) before publishing.
4. Validates: stdout must contain at least one `## High|Medium|Nit` header AND must NOT be the prompt template echoed back. codex occasionally returns the prompt's own example block (the literal `- [ ] <finding>: <one-line justification>` placeholder under each header) instead of reviewing; that passes the header check but is hollow, so `TEMPLATE_ECHO` rejects it as a failure (it retries rather than recording a fake clean pass — a real `No findings.` review still passes). Valid → trims the codex banner to the first severity header, drops the middle `exec` / `thinking` / `codex` tool-call transcript that `codex review` streams after the findings block, keeps codex's final assistant message when present, writes the normalized body to `<output_path>.partial`, and atomically promotes it. Invalid / template-echo / non-zero exit / timeout → deletes only the staged file and returns `:error` (so triage never sees malformed findings and any earlier successful canonical result survives). On failure the captured combined stdout+stderr **tail** (last `FAILURE_TAIL_BYTES = 2000`) is appended to the `:error` message, so it lands in `reviews/errors-NN.md` and a `reviewer all_failed` becomes diagnosable instead of an opaque `exited status=1`; surfacing it also lets `Hive::AgentLimit.limit_reached?` (which only sees the error message) catch a codex usage-limit and route the phase to the cooldown `limits_reached` path instead of `all_failed`. Shares Agent's `max_attempts` retry, `Hive::Reviewers.backoff_seconds_for` delay formula, and monotonic `deadline:` handling.
4. Classifies codex's **real answer** — NOT the raw stdout. `codex review` always echoes the prompt (which carries the template's own `## High/Medium/Nit` headers AND the literal `- [ ] <finding>: <one-line justification>` placeholder) at the top of its session, then streams an `exec`/`thinking`/`codex` tool-call transcript, then a final assistant message. `review_body` strips the echoed prompt (a leading findings block whose only content is the `TEMPLATE_ECHO` placeholder is dropped) and the middle transcript, keeping a *real* leading findings block plus codex's final message. The decision then runs on that answer:
   - **structured findings** (`## High|Medium|Nit` present, no placeholder) → `:findings`, published as-is;
   - **native `codex review` findings** (no `## High|Medium|Nit` header, but ≥1 `[Pn]` priority bullet — the format codex emits when it ignores the prompt's GFM coercion, notably on the "No plan was found" patrol path) → `:findings`, but `findings_markdown` first normalizes them via `normalize_native_findings`: each `- [P1] …` bullet becomes a `## High/Medium/Nit` checkbox (P1→High, P2→Medium, P3+→Nit, per `NATIVE_SEVERITY`), folding the finding's indented justification onto its line and de-duplicating codex's repeated echoes. This is what fixes the second `all_failed` regression — a real codex finding in native format used to fail every retry as "missing High/Medium/Nit headers";
   - **an AFFIRMATIVE no-findings prose verdict** (`clean_verdict?`: matches `CLEAN_VERDICT` — "did not find", "found no/nothing", "no … regressions/findings/issues", "the diff is/looks clean" — AND not `CONCERN_SIGNAL`) → `:clean`: publish the canonical `## High/Medium/Nit` + `No findings.` pass (`CLEAN_FINDINGS`) plus codex's verdict as an inert one-line trailing comment, so triage sees a well-formed zero-finding file instead of failing the whole pass;
   - **the answer is still the unfilled template, or only the echoed prompt survived** → `:template_echo` failure (retries, not a fake clean pass);
   - **anything else** — a prose reply that neither carries findings nor clearly says "nothing found" (a prose-described bug, a soft-error/abort message), banner-only / interrupted output, non-zero exit, or timeout → `:error`. Requiring an *affirmative* clean verdict (not merely a non-empty reply) is deliberate: it stops a finding codex states in prose, or an exit-0 "couldn't complete the review" message, from being silently laundered into a clean pass.

   This reading-the-answer rule is what fixes the `all_failed` regression where a genuine clean review failed because its transcript echoed the prompt (the placeholder lived only in the echo, never in codex's verdict). Any failure deletes the partial file and returns `:error` (so triage never sees a malformed findings file). On failure the captured combined stdout+stderr **tail** (last `FAILURE_TAIL_BYTES = 2000`) is appended to the `:error` message, so it lands in `reviews/errors-NN.md` and a `reviewer all_failed` becomes diagnosable instead of an opaque `exited status=1`; surfacing it also lets `Hive::AgentLimit.limit_reached?` (which only sees the error message) catch a codex usage-limit and route the phase to the cooldown `limits_reached` path instead of `all_failed`. Shares Agent's `max_attempts` retry + monotonic `deadline:` handling.

**Why no `--base`**: the codex CLI's parser makes `--base <BRANCH>` mutually exclusive with a custom `[PROMPT]` (`"the argument '--base <BRANCH>' cannot be used with '[PROMPT]'"`), and the native `--base` review emits codex's own free-form summary, not Hive's GFM-checkbox format. So the adapter uses custom-PROMPT mode and the prompt itself scopes the review to `git diff <default_branch>...HEAD` and coerces the output format. argv never includes `--base`.

**Usage**: the review transcript has no per-token usage line, and `codex exec review --json` reports all-zero usage on `turn.completed` (codex-cli 0.162.1), so the adapter intentionally does NOT record `UsageDb` usage — fabricating zeros would pollute the ledger.

## `Reviewers::PlanContext`

`Hive::Reviewers::PlanContext` (`lib/hive/reviewers/plan_context.rb`) renders a task's `plan.md` into the authoritative-on-scope section embedded into agent review (`Reviewers::Agent`), native Codex review (`AgentSupport::Codex::Reviewer`), and review triage (`Stages::Review::Triage`) prompts.

- **Standalone load contract:** `lib/hive/reviewers/plan_context.rb` requires `hive/prompts/untrusted` directly at the top of the file before defining `Hive::Reviewers::PlanContext`. A clean Ruby process that requires only `hive/reviewers/plan_context` (without top-level `hive` or `Hive::Stages::Base`) can render through `Hive::Prompts::Untrusted` without `NameError`. If that nested dependency load fails with `LoadError`, loading aborts before module definition so no partial callable renderer is left behind and a subsequent `require` retry succeeds once the dependency is available.
- **Locally loaded helper and caller-supplied tag:** `PlanContext.render(task_folder, user_supplied_tag)` reads `<task_folder>/plan.md`, scrubs invalid UTF-8 bytes to U+FFFD, strips trailing whitespace, and delegates to `PlanContext.present(plan_content, user_supplied_tag)`. `present` wraps the plan body with `Hive::Prompts::Untrusted.wrap(plan_content.rstrip, tag: user_supplied_tag, content_type: "plan_md")` so the canonical untrusted-data instruction and matched `<user_supplied_<hex16> content_type="plan_md">` wrapper carry the caller's single per-spawn nonce, while the scope-authority framing (deferred-finding and High-severity missing-plan rules) stays outside the wrapper.
- **Absent-note and failure fallback:** When `plan.md` is missing, zero-byte, whitespace-only, or raises `SystemCallError` (at either the plan-read or `Untrusted.wrap` seam), `PlanContext.render` returns `PlanContext::ABSENT_NOTE` verbatim with no `plan_md` wrapper and no raw plan bytes. Non-`SystemCallError` boundary failures propagate fail-closed rather than returning partial prompt state.

## `Reviewers::SyntheticTask`

`Stages::Base.spawn_agent` expects a task-shaped object (`folder`, `state_file`, `log_dir`, `stage_name`). For sub-spawns inside the review stage there is no real task object per spawn — every reviewer / triage / ci-fix / browser-test invocation needs its own task-like facade so `Hive::Agent` can write per-spawn logs and locks without colliding with the orchestrator's outer task.

`Hive::Reviewers.synthetic_task_for(ctx)` is the shared helper (M-04 dedup). Used by `Reviewers::Agent`, `Stages::Review::Triage`, `Stages::Review::CiFix`, `Stages::Review::BrowserTest`.

## Configuration

Reviewers live in `cfg.review.reviewers`. Each entry:

```yaml
- name: claude-ce-code-review        # required (validated unique)
  kind: agent                        # optional; default "agent"
  agent: claude                      # required (must resolve in AgentProfiles)
  skill: ce-code-review              # required (passed into skill_syntax_format)
  prompt_template: reviewer_claude_ce_code_review.md.erb  # required
  output_basename: claude-ce-code-review                  # required (validated unique, non-empty)
  budget_usd: 50                     # optional; default 50
  timeout_sec: 7200                  # optional; default 7200
```

A `codex_review` entry omits `skill` and `budget_usd`:

```yaml
- name: codex-native-review
  kind: codex_review
  agent: codex
  prompt_template: reviewer_codex_native_review.md.erb
  output_basename: codex-native-review
  timeout_sec: 5400
```

`Hive::Config.validate_reviewers!` enforces uniqueness on `name` and `output_basename`, non-empty `output_basename`, registered `agent`, a `kind` in `REVIEWER_KINDS = %w[agent codex_review linter]`, and presence of `name` / `prompt_template`. `skill` is required for every kind EXCEPT `codex_review` (which runs codex's built-in review and needs none). The Array replaces wholesale on per-project override (no per-element merge — see [[modules/config]] deep-merge semantics).

The DEFAULTS `patrol.review.reviewers` is the single `codex-native-review` entry above; normal `review.reviewers` (human PRs) keeps the ce-code-review set. `hive init`'s patrol-reviewer multiselect now offers `codex-native-review` (index 1, the blank default), `codex-ce-code-review`, and `claude-ce-code-review`.

## Tests

- `test/unit/reviewers_test.rb` — dispatch (agent / linter / unknown), Context / Result shape.
- `test/unit/reviewers/agent_test.rb` — adapter render + spawn integration, retry-loop behavior, atomic publication, and prior-result preservation through the adapter seam.
- `test/unit/reviewers/codex_review_test.rb` — `codex exec review` argv (one `--ignore-user-config`, read-only sandbox, stdin `/dev/null`, routed model wins over carried model, no `--base`), replays of the real `test/fixtures/codex_exec_review` capture (findings, clean, usage limit) and a twice-printed GFM final message, cwd, stdout→findings, atomic publication and prior-result preservation, banner trim, template-echo rejection, session-transcript drop with and without a trailing codex reply, native `[Pn]`-format normalization (P1→High/P2→Medium checkboxes, indented-justification folding, duplicate de-dup), malformed/empty/non-zero → error + no file, timeout kill, version gate, retry/deadline, dispatch, prompt render. Fakes the codex subprocess via `test/fixtures/fake-codex` + `HIVE_CODEX_BIN`.
- `test/unit/reviewers/synthetic_task_test.rb` — facade shape.
- `test/unit/reviewers/plan_context_test.rb` — standalone clean-process loading, exact `24dc69d` fixed-tag output characterization, repeated present/absent/zero-byte/whitespace-only rendering, one-shot nested `LoadError` fail-closed retry, idempotent double-require, `SystemCallError` vs non-`SystemCallError` boundary failures with restored retries, and invalid UTF-8 scrubbing.
- `test/unit/prompts/untrusted_test.rb` — standalone `Hive::Prompts::Untrusted` nonce generation, canonical data-only wrapping, and `Hive::Stages::Base.user_supplied_tag` delegation.

## Backlinks

- [[stages/review]] · [[modules/agent_profile]] · [[modules/config]] · [[templates]]
- [[decisions]] (ADR-008 / ADR-014 / ADR-015 / ADR-019)
