# 2026-12-06 — Fix verification adapter launch timeout and add GitHub transport journey

- Updated `.hive/verify/runtime.rb` to reuse verified preinstalled locked gems from
  `HIVE_VERIFY_RUBY_GEM_PATH` (`BUNDLE_FROZEN=1`, clean-HEAD validated) whenever
  `HIVE_VERIFY_BUNDLE_CACHE_ROOT` and `HIVE_VERIFY_SELF_PROOF_MANIFEST` are unset
  (falling back to `Hive::Web::SourceBundle` otherwise), skip redundant
  `assets:precompile`/`db:prepare` on same-SHA restarts, and persist a private
  per-data-dir `SECRET_KEY_BASE`. This resolved the `7-artifacts`
  `verification verb timed out` rework (uncached `launch` dropped from ~122s to ~13s
  under the default 120s timeout).
- Added `.hive/verify/github_proxy.rb` and seeded two eligible PR tasks
  (`verify-publication-network-261206-cafe` PR `#42` and
  `verify-publication-rate-limit-261206-cafe` PR `#43`) in `.hive/verify/fixture.rb`
  alongside `.hive/verify/features/github-transport-error-handling.md` so verification
  runs can exercise device sign-in 422 guidance, `/repos` inline error guidance,
  Publication refresh/cache-only HTML and JSON diagnostics, and non-network `Rate limited`
  preservation strictly on `127.0.0.1` with zero live GitHub calls.
- Added regression coverage in `test/unit/verify/github_proxy_test.rb` and
  `test/integration/hive_verify_vertical_proof_test.rb`, and verified:
  - `bundle exec rake test:verify_vertical_proof` (8 runs, 184 assertions, 0 failures)
  - Focused gem/verify/CI/wiki tests (138 runs, 1398 assertions, 0 failures)
  - Focused Rails tests (`github_api_test.rb`, `sessions_flow_test.rb`, `repos_test.rb`,
    `tasks_test.rb`: 143 runs, 1451 assertions, 0 failures)
  - `bundle exec rake coverage:changed` (76 runs, 905 assertions, 100% line coverage on
    both changed gem sources)
  - `hive verify doctor . --json` (`ok: true`) and root + web RuboCop (0 offenses)
- See [[commands/web]] and [[commands/verify]].
