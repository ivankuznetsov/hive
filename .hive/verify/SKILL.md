---
name: hive-project-verification
description: Verify Hive CLI and Hive Web journeys, including waiting brainstorm persistence and GitHub transport error handling.
---

# Verify Hive

Use the journeys in [features/README.md](features/README.md) to drive the seeded project:

- [Task status and brainstorm lifecycle](features/task-status-and-brainstorm-lifecycle.md)
- [GitHub transport error handling](features/github-transport-error-handling.md)

The controller starts Hive Web and supplies the browser origin. The fixture uses a disposable `HIVE_HOME`, a local Git project named `fixture-repo`, an isolated service manager, and an isolated loopback GitHub verification proxy on `127.0.0.1`. Its daemon stays stopped and zero live GitHub API calls occur.

Run captured commands from the checked-out Hive source. The terminal tool accepts an argv array. Use the exact project and slug below so the CLI reads the fixture.

```sh
bin/hive status --operational --project fixture-repo --json
bin/hive answer verify-brainstorm-lifecycle-261128-cafe --project fixture-repo --json
```

The operational task row identifies the project, stage and slug. The answer inventory includes each slot's round, question number, text, answer and binding. For a CLI write, pass the current slot's binding to `bin/hive answer verify-brainstorm-lifecycle-261128-cafe --project fixture-repo --binding TOKEN --json` and supply the literal answer on stdin. The browser form also supports this write and is suitable for a terminal capture interface without stdin.

Open `/` on the issued browser origin to see the project board. The brainstorm task is at `/tasks/fixture-repo/verify-brainstorm-lifecycle-261128-cafe`. Use the textbox labeled **Answer to question 1** and the **Send answers** button. After submitting, expect “All questions answered — waiting for the daemon to resume this stage.” Read the saved answer itself in the rendered brainstorm document and the CLI inventory, then repeat both reads after a controller-managed restart.

For GitHub transport error handling, follow [GitHub transport error handling](features/github-transport-error-handling.md) to verify the HTTP 422 device sign-in error page on `/login`, the inline alert banner on `/repos`, and Publication refresh, cache-only read-back, JSON diagnostics, and non-network label preservation on `/tasks/fixture-repo/verify-publication-network-261206-cafe` and `/tasks/fixture-repo/verify-publication-rate-limit-261206-cafe`.

Treat a same-origin HTTP 5xx, including a 502, or an uncaught browser `pageerror` as a failed run. Offline third-party CDN fonts or styles can fail independently. Continue only if the claimed product behavior and exact read-backs remain observable. Report the disposable fixture and the surfaces you actually exercised with the retained evidence.
