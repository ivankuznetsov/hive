---
title: hive Wiki
type: index
source: wiki/**/*.md
created: 2026-05-14
updated: 2026-11-28
tags: [index, wiki]
---


**TLDR**: Catalog of the LLM-maintained wiki for `hive`. Hive is a durable,
local-first workflow engine for AI agents; software delivery is its flagship
proof, while built-in content/bench, installable Honeycomb, and owner-authored
workflows use the same folder-backed execution model.

Page count: 124
Updated: 2026-11-28

Folder-as-agent workflow engine: a Ruby 3.4 / Thor CLI control plane where descriptor-backed workflows move task folders through filesystem stages, stage agents compile provider-neutral invocations through `Hive::AgentRuntime` and configurable AgentProfile adapters (`claude` default, `codex`, `pi`, `grok`, `opencode`, `muse`, `agy`), and `mv` between directories remains the approval primitive. The built-in `coding` workflow drives the nine-stage PR pipeline (`1-inbox` → `2-brainstorm` → `3-plan` → `4-execute` → `5-open-pr` → `6-review` → `7-artifacts` → `8-finalize` → `9-done`), while the built-in `content` and `bench` workflows and project-authored workflows share the same generic runner/status/action machinery. Agent operation is centered on bounded default liveness status, lock-checked memoized task-journal folds, the operational workflow contract, coherent daemon scheduler snapshots, bounded semantic `hive watch`, tokenized routine `hive act`, native semantic `hive task` inspection, a durable host-global [[commands/digest]] activity record, and stable-ID semantic E2E profiles; the former public full-fleet status graph is now internal-only pending consumer-specific projection extraction. Hive packages one canonical operating skill projected to OpenClaw `/hive`, Claude `/hive`, Codex `$hive`, Pi `/skill:hive`, OpenCode `/hive`, Muse `/hive`, and Antigravity CLI (`agy`) `/hive`, with read-only `hive doctor`, consent-safe setup, deterministic trusted pre-release proof, and optional authenticated live diagnostics.

Project-level [[modules/proposals]] retain immutable skill/workflow candidate
revisions, evaluations, authoritative lifecycle facts, rollback evidence, live
CLI discovery, deterministic wiki views, and bounded typed context. The entire
surface is tracking-only and cannot activate or revert an active artifact.

Reusable mechanisms remain in this monorepo behind the canonical
[[component-boundaries]] catalog. The seventeen-row internal graph has thirteen
`boundary-ready` facades—Runtime Control Plane, UserService, Agent Support, Agent ABI, Agent Artifact Firewall,
Skillpack, Safe Agent Git Gate, WorkLedger, Patrol Fix Workflow Core, and Workflow Creator Values/Text
Safety plus the composed Workflow Creator and deterministic Workflow Creator
Execution custody—and four guarded candidates: Provider Health, Provider
Routing Policy, Provider Routing Operations, and Attempts admission. The graph has twelve declared component edges, including the
read-only routing projection's dependencies on Attempts, Provider Health, and
routing policy plus Patrol Fix's downward dependency on the Safe Agent Git
Gate for exact local worktree reads. Patrol's U3
qualification fence is the only migration exception. Hive
is the first and primary consumer, and internal readiness does not imply a gem,
version, repository, or release.

Agent spawns that own controller artifacts use the boundary-ready
`Hive::ArtifactFirewall` for same-user protected-anchor custody, required
regular-output admission, bounded redacted reports, and verified safe restore;
stage markers and success policy remain above that boundary.
Post-agent Git plus coding and Patrol Fix publication use the boundary-ready
`Hive::AgentGitGate`: a closed read vocabulary, exact detached materialization,
and exact expected-OID publication with non-secret before/after receipts.

The public native release surface is the `hive-cli` rubygem plus authenticated managed Hive web bundle installed through Homebrew, AUR, or `install.sh`, with `hive setup` installing the loopback service by default on Linux/macOS and `hv` as the Apache Hive collision fallback. Release bytes are built and proven once before a tag; the explicit tag workflow selects the exact trusted evidence and bytes without rebuilding. Windows runs native Hive inside WSL with systemd; people who would rather not self-host use the hosted Hive cloud product. The Hivebox Docker distribution is discontinued (ADR-055). Hive web, `hive init` workflow selection and normal-vs-patrol reviewer split, project-global Claude model/effort pins, `hive connect screenote`, ordinary and architecture patrol, `hive babysit`, `hive bench submit`, and the single ClawHub `hive-cli` listing are covered by dedicated command/module pages.

## Pages

- [[publication-recovery]] — PR identity, rebase recovery, external fast-forward adoption, revalidation and exact secret-scan exceptions.

- [[active-areas]] — `wiki/active-areas.md`
- [[architecture]] — `wiki/architecture.md`
- [[cli]] — `wiki/cli.md`
- [[remote-access]] — remote CLI deployment prerequisites, authority and incident response.
- [[commands]] — `wiki/commands.md`
- [[commands/answer]] — `wiki/commands/answer.md`
- [[commands/answer-digest]] — `wiki/commands/answer-digest.md`
- [[commands/approve]] — `wiki/commands/approve.md`
- [[commands/babysit]] — `wiki/commands/babysit.md`
- [[commands/bench-submit]] — `wiki/commands/bench-submit.md`
- [[commands/bot]] — `wiki/commands/bot.md`
- [[commands/context]] — `wiki/commands/context.md`
- [[commands/daemon]] — `wiki/commands/daemon.md`
- [[commands/digest]] — `wiki/commands/digest.md`
- [[commands/doctor]] — `wiki/commands/doctor.md`
- [[commands/drop]] — `wiki/commands/drop.md`
- [[commands/evidence]] — `wiki/commands/evidence.md`
- [[commands/findings]] — `wiki/commands/findings.md`
- [[commands/forget]] — `wiki/commands/forget.md`
- [[commands/generate-name]] — `wiki/commands/generate-name.md`
- [[commands/help]] — `wiki/commands/help.md`
- [[commands/init]] — `wiki/commands/init.md`
- [[commands/markers]] — `wiki/commands/markers.md`
- [[commands/mcp]] — `wiki/commands/mcp.md`
- [[commands/metrics]] — `wiki/commands/metrics.md`
- [[commands/migrate]] — `wiki/commands/migrate.md`
- [[commands/module]] — `wiki/commands/module.md`
- [[commands/new]] — `wiki/commands/new.md`
- [[commands/operation]] — `wiki/commands/operation.md`
- [[commands/patrol]] — `wiki/commands/patrol.md`
- [[commands/pairing]] — `wiki/commands/pairing.md`
- [[commands/prune]] — `wiki/commands/prune.md`
- [[commands/proposal]] — `wiki/commands/proposal.md`
- [[commands/receipt]] — `wiki/commands/receipt.md`
- [[commands/publication-reconcile]] — `wiki/commands/publication-reconcile.md`
- [[commands/rebase-status]] — `wiki/commands/rebase-status.md`
- [[commands/refactor-patrol]] — `wiki/commands/refactor-patrol.md`
- [[commands/run]] — `wiki/commands/run.md`
- [[commands/review-grant]] — `wiki/commands/review-grant.md`
- [[commands/runtime]] — `wiki/commands/runtime.md`
- [[commands/screenote]] — `wiki/commands/screenote.md`
- [[commands/setup]] — `wiki/commands/setup.md`
- [[commands/setup-agents]] — `wiki/commands/setup-agents.md`
- [[commands/stack]] — `wiki/commands/stack.md`
- [[commands/stage_action]] — `wiki/commands/stage_action.md`
- [[commands/status]] — `wiki/commands/status.md`
- [[commands/task]] — `wiki/commands/task.md`
- [[commands/token]] — `wiki/commands/token.md`
- [[commands/tree]] — `wiki/commands/tree.md`
- [[commands/watch]] — `wiki/commands/watch.md`
- [[commands/tui]] — `wiki/commands/tui.md`
- [[commands/uninstall]] — `wiki/commands/uninstall.md`
- [[commands/update]] — `wiki/commands/update.md`
- [[commands/version]] — `wiki/commands/version.md`
- [[commands/web]] — `wiki/commands/web.md`
- [[commands/wiki]] — `wiki/commands/wiki.md`
- [[commands/workflow]] — `wiki/commands/workflow.md`
- [[component-boundaries]] — `wiki/component-boundaries.md`
- [[decisions]] — `wiki/decisions.md`
- [[dependencies]] — `wiki/dependencies.md`
- [[e2e]] — `wiki/e2e.md`
- [[gaps]] — `wiki/gaps.md`
- [[update-flow]] — `wiki/update-flow.md`
- [[index]] — `wiki/index.md`
- [[log]] — `wiki/log.md`
- [[modules/agent]] — `wiki/modules/agent.md`
- [[modules/agent_cli_runtime]] — `wiki/modules/agent_cli_runtime.md`
- [[modules/agent_git_gate]] — `wiki/modules/agent_git_gate.md`
- [[modules/agent_profile]] — `wiki/modules/agent_profile.md`
- [[modules/agent_support]] — `wiki/modules/agent_support.md`
- [[modules/attempts]] — `wiki/modules/attempts.md`
- [[modules/atomic_file]] — `wiki/modules/atomic_file.md`
- [[modules/babysitter]] — `wiki/modules/babysitter.md`
- [[modules/bot]] — `wiki/modules/bot.md`
- [[modules/conditions]] — `wiki/modules/conditions.md`
- [[modules/config]] — `wiki/modules/config.md`
- [[modules/daily-digest]] — `wiki/modules/daily-digest.md`
- [[modules/daemon]] — `wiki/modules/daemon.md`
- [[modules/decision_client]] — typed OpenAI decisions, private receipts, offline replay, and direct usage.
- [[modules/diagnosis_agent]] — `wiki/modules/diagnosis_agent.md`
- [[modules/events]] — `wiki/modules/events.md`
- [[modules/execute_waiting_action]] — `wiki/modules/execute_waiting_action.md`
- [[modules/findings]] — `wiki/modules/findings.md`
- [[modules/gh]] — `wiki/modules/gh.md`
- [[modules/git_ops]] — `wiki/modules/git_ops.md`
- [[modules/lock]] — `wiki/modules/lock.md`
- [[modules/markers]] — `wiki/modules/markers.md`
- [[modules/mcp]] — `wiki/modules/mcp.md`
- [[modules/metrics]] — `wiki/modules/metrics.md`
- [[modules/model_routing]] — `wiki/modules/model_routing.md`
- [[modules/patrol]] — `wiki/modules/patrol.md`
- [[modules/plan_review]] — `wiki/modules/plan_review.md`
- [[modules/pr]] — `wiki/modules/pr.md`
- [[modules/protected_files]] — `wiki/modules/protected_files.md`
- [[modules/proposals]] — `wiki/modules/proposals.md`
- [[modules/provider_routing]] — `wiki/modules/provider_routing.md`
- [[modules/rebase]] — `wiki/modules/rebase.md`
- [[modules/reviewers]] — `wiki/modules/reviewers.md`
- [[modules/secret_patterns]] — `wiki/modules/secret_patterns.md`
- [[modules/stages]] — `wiki/modules/stages.md`
- [[modules/task]] — `wiki/modules/task.md`
- [[modules/task_action]] — `wiki/modules/task_action.md`
- [[modules/task_dependencies]] — `wiki/modules/task_dependencies.md`
- [[modules/task_resolver]] — `wiki/modules/task_resolver.md`
- [[modules/task_workspace]] — `wiki/modules/task_workspace.md`
- [[modules/user_service]] — `wiki/modules/user_service.md`
- [[modules/workflows]] — `wiki/modules/workflows.md`
- [[modules/workflow_package]] — `wiki/modules/workflow_package.md`
- [[modules/worktree]] — `wiki/modules/worktree.md`
- [[operating]] — `wiki/operating.md`
- [[release-candidate]] — `wiki/release-candidate.md`
- [[stages/agent]] — `wiki/stages/agent.md`
- [[stages/artifacts]] — `wiki/stages/artifacts.md`
- [[stages/brainstorm]] — `wiki/stages/brainstorm.md`
- [[stages/council]] — `wiki/stages/council.md`
- [[stages/done]] — `wiki/stages/done.md`
- [[stages/execute]] — `wiki/stages/execute.md`
- [[stages/finalize]] — `wiki/stages/finalize.md`
- [[stages/inbox]] — `wiki/stages/inbox.md`
- [[stages/index]] — `wiki/stages/index.md`
- [[stages/open-pr]] — `wiki/stages/open-pr.md`
- [[stages/plan]] — `wiki/stages/plan.md`
- [[stages/review]] — `wiki/stages/review.md`
- [[state-model]] — `wiki/state-model.md`
- [[templates]] — `wiki/templates.md`
- [[testing]] — `wiki/testing.md`
- [[token-usage]] — `wiki/token-usage.md`

## Maintenance

- Managed config: `.llm-wiki/config.json`
- Headless refresh: `.llm-wiki/refresh-wiki.sh`
- Post-commit refresh: `.llm-wiki/post-commit-refresh.sh`
