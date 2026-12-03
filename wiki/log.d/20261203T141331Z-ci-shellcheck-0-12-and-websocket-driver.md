# 2026-12-03 — Fix ShellCheck 0.12.0 warnings and `websocket-driver` advisory (`GHSA-pf93-24xc-xgxc`)

- Fixed all 12 ShellCheck 0.12.0 warnings failing `Install smoke / Shell checks`:
  - Replaced piped `grep -q` calls under `set -euo pipefail` (`SC2337`) with
    here-strings (`<<<`) or process substitution (`< <(...)`) in
    `.llm-wiki/post-commit-refresh.sh` and its synced template
    `templates/llm-wiki/post-commit-refresh.sh` (lines 237, 242, 244, 651),
    `packaging/verify-release.sh` (line 737), and `packaging/verify-channel.sh`
    (lines 171, 190).
  - Moved `exec` out of the candidate loop in `bin/hv` (`SC2093`) by recording
    `selected_candidate`, breaking on the first valid candidate, emitting the
    existing error diagnostics and `exit 127` when none match, and running
    `exec "$selected_candidate" "$@"` as the final top-level statement.
- Updated `websocket-driver` in `web/Gemfile.lock` from `0.8.2` to `0.9.2`
  (along with its direct dependency `websocket-extensions` `0.1.5` -> `0.3.0`,
  required by `websocket-driver 0.9.2`'s `>= 0.2.0` constraint) via
  `bundle update --conservative websocket-driver` in `web/` to resolve
  Critical advisory `GHSA-pf93-24xc-xgxc` reported by `CI / bundler-audit`
  (`Gemfile.lock` does not include `websocket-driver`; `actioncable` already
  allows `>= 0.6.1`).
