# 2026-12-11 — Surface 25s recording auto-stop warnings and clarify recapture replacement semantics

- Updated `Hive::Artifacts::BrowserGateway` so `arm_recording_deadline!` marks
  auto-stopped recordings under `@recording_mutex` and tracks subsequent
  producer browser commands (`actions_after_auto_stop`, including `fill-env`
  while excluding `record` commands and controller-internal
  `collect_page_errors!`). `record stop` stays non-fatal and appends a clear
  `WARNING` with the missed command count and basename when `actions_after_auto_stop > 0`
  (or a concise auto-stop `Note` when `0`), while normal manual stops before
  the deadline remain unchanged. Starting a new `record start` after an
  unstopped auto-stop removes the abandoned private recording file and resets
  state cleanly.
- Updated `templates/artifacts_producer_prompt.md.erb` to document the 25-second
  wall-clock auto-stop (preparing state before `record start`, chaining tight
  CLI `<web.argv_prefix> record start && ... && record stop` sequences,
  splitting multi-state `video` claims into multiple short focused `video`
  recordings without attaching `screenshot` entries to a `video` claim, and
  retaking under a new basename whenever `record stop` warns of missed
  commands) and exact recapture merge semantics (returning a
  revised claim ID replaces all prior evidence entries for that claim ID rather
  than appending, and all returned representation paths must be newly produced
  under the current attempt's writable root rather than citing prior retained
  paths).
- Added unit tests in `test/unit/artifacts/browser_gateway_test.rb` and
  `test/unit/stages/artifacts_test.rb`.
- Pages: [[stages/artifacts]].
