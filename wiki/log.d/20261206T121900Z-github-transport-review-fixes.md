# 2026-12-06 — Harden GitHub transport warning sink, tests, and timeout caveat

- Made `Hive::Web::GithubAuth.warn_transport` (`lib/hive/web/github_auth.rb`)
  best-effort (`logger&.warn(...)` with `rescue StandardError`) so a failing or
  `nil` logger cannot replace the typed transport error or re-attach the raw
  cause chain, with unit coverage in `test/unit/web/github_auth_test.rb`.
- Hardened Rails transport and publication tests:
  - Isolated the cached publication refresh test in
    `web/test/integration/tasks_test.rb` on a dedicated `create_hive_project!`
    project so it does not mutate the shared `demo-app` registration.
  - Wrapped test loggers in `ActiveSupport::BroadcastLogger` (matching Rails
    8.1 production shape) and asserted original formatter preservation in
    `web/test/integration/sessions_flow_test.rb` and
    `web/test/models/github_api_test.rb`.
  - Raised the simulated stall in `web/test/models/github_api_test.rb` total
    deadline tests from `sleep 0.05` to `sleep 5` to eliminate timing races
    against the 10ms timeout.
- Updated `wiki/commands/web.md` to document shipped-default `GithubApi` total
  timer precedence (`deadline_exceeded` on post-connect stalls) and best-effort
  warning emission.
- See [[commands/web]].
