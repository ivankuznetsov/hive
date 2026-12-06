# 2026-12-05 — Strip conflicting tier suffix from `agy --model` when `--effort` differs

- Fixed `AgentCliRuntime::Profiles::AGY`, `Hive::AgentProfiles::AGY`,
  `Hive::AgentSupport::Agy`, `AgentCliRuntime::Profile#identity_arguments`, and
  `Hive::AgentProfile#{identity_arguments,routing_arguments}` so Antigravity
  CLI (`agy`) never emits a conflicting `--model <base>-<tier> --effort <other>`
  pair (which `agy` rejects with `invalid model selection: --model ... conflicts
  with --effort=...`).
- When an explicit `--effort` flag differs from a trailing tier suffix
  (`-low`, `-medium`, `-high`, `-xhigh`, `-max`), Hive strips only the
  conflicting suffix from the emitted `--model` argument (for example
  `gemini-4-neon-high` + `medium` renders `--model gemini-4-neon --effort medium`,
  and `gemini-4-neon-xhigh` + `high` renders `--model gemini-4-neon --effort high`)
  while preserving the recorded `model` identity field, matching tiers,
  effort-free/sentinel launches (`nil`, `default`, `inherit`), and non-tiered
  orchestrator model IDs (`gemini-pro-orchestrator-neon`).
- Fixes both `models:` routed stages (such as `finalize` and `babysitter`) and
  `ImplementationIdentity::Resolver` downstream stages (`review.ci`,
  `review.fix`, `limit_fallback`, and `materialize_persisted` for already-journaled
  tasks) where `DOWNSTREAM_EFFORT` pairs with a tier-suffixed `agy` execute or
  `settings.json` default model.
- Kept `Hive::AgentSupport::Agy.model_for_effort` local alongside
  `AgentCliRuntime::Profiles.agy_model_for_effort` so installed Hive remains
  compatible with published `agent-cli-runtime 0.2.5`.
- See [[modules/agent_profile]].
