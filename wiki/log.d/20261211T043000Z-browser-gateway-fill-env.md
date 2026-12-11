# 2026-12-11 — Add secret-safe controller-side `fill-env` to `BrowserGateway`

- Added `fill-env <selector> <ENV_KEY>` to `Hive::Artifacts::BrowserGateway` and
  wired `verify_env: -> { @verify_runner&.env || {} }` from
  `Hive::Artifacts::CaptureToolkit#prepare!` so authenticated browser flows can
  submit per-launch adapter credentials listed in `env_keys` without exposing
  secret values in prompts, mailbox payloads, or process `argv`.
- `fill-env` validates exact arity, rejects leading-`-` selectors and invalid
  env-var names, resolves only non-empty keys from live `verify_runner.env`
  (never host `ENV`, staying fresh across `hive evidence restart`), invokes
  `agent-browser batch --bail` over a controller-private mode-0600 stdin file
  so leading-`-` and flag-shaped secrets (such as `--json`, `--headed`, or
  `SecureRandom.urlsafe_base64` starting with `-`) are filled literally without
  CLI flag parsing, and scrubs resolved secret values from stdout, stderr, and
  error messages for the remainder of the session.
- Advertised `fill-env <selector> <ENV_KEY>` in `CaptureToolkit#browser_receipt`,
  `templates/artifacts_producer_prompt.md.erb`, and Pi's `evidence_browser` tool
  description, with unit coverage in `browser_gateway_test.rb`,
  `capture_toolkit_test.rb`, and `runtime_policy_test.rb`.
- Pages: [[stages/artifacts]], [[commands/evidence]].
