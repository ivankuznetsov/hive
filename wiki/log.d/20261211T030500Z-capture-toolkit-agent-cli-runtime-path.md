# 2026-12-11 — Admit monorepo `components/agent-cli-runtime/lib` in `CaptureToolkit#hive_runtime_paths`

- Added `File.join(root, "components", "agent-cli-runtime", "lib")` to
  `Hive::Artifacts::CaptureToolkit#hive_runtime_paths` whenever
  `components/agent-cli-runtime/lib/agent_cli_runtime.rb` exists beside
  `bin/hive`, matching `bin/hive`'s source-checkout load-path check.
- Previously, Codex's closed filesystem sandbox (`artifacts-producer`) mounted
  `bin/hive`, `lib`, Ruby runtime paths, and `Gem.path`, but hid
  `components/agent-cli-runtime/lib`, causing `bin/hive evidence *` calls in
  source/dogfood checkouts to fall back to a stale global `agent-cli-runtime`
  gem and crash with `AgentCliRuntime::UnknownProvider: unknown provider :muse`.
- Added portable unit tests (present, empty-dir, and absent layouts) and a
  bubblewrap end-to-end test proving sandboxed `bin/hive evidence browser`
  loads the monorepo component instead of a stale gem on `GEM_PATH`.
- Pages: [[stages/artifacts]].
