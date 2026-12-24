---
name: hive-project-verification
description: Verify managed Bash policy decisions through the Ruby hook or a durable brainstorm answer through the CLI and Hive Web.
---

# Verify Hive

For managed Bash policy changes, submit the JSON events in the
[command authorization journey](features/managed-bash-command-authorization.md)
and capture the decisions and reasons from the shipped hook's stdout.

Use the [brainstorm lifecycle journey](features/task-status-and-brainstorm-lifecycle.md) to drive the seeded project. The controller starts Hive Web and supplies the browser origin. The fixture uses a disposable `HIVE_HOME`, a local Git project named `fixture-repo`, and an isolated service manager. Its daemon stays stopped. The journey makes zero GitHub API calls.

Run captured commands from the checked-out Hive source. The terminal tool accepts an argv array. Use the exact project and slug below so the CLI reads the fixture.

```sh
bin/hive status --operational --project fixture-repo --json
bin/hive answer verify-brainstorm-lifecycle-261128-cafe --project fixture-repo --json
```

The operational task row identifies the project, stage and slug. The answer inventory includes each slot's round, question number, text, answer and binding. For a CLI write, pass the current slot's binding to `bin/hive answer verify-brainstorm-lifecycle-261128-cafe --project fixture-repo --binding TOKEN --json` and supply the literal answer on stdin. The browser form also supports this write and is suitable for a terminal capture interface without stdin.

Open `/` on the issued browser origin to see the project board. The task is at `/tasks/fixture-repo/verify-brainstorm-lifecycle-261128-cafe`. Use the textbox labeled **Answer to question 1** and the **Send answers** button. After submitting, expect “All questions answered — waiting for the daemon to resume this stage.” Read the saved answer itself in the rendered brainstorm document and the CLI inventory, then repeat both reads after a controller-managed restart.

Treat a same-origin HTTP 5xx, including a 502, or an uncaught browser `pageerror` as a failed run. Offline third-party CDN fonts or styles can fail independently. Continue only if the claimed product behavior and the exact answer remain observable. Report the disposable fixture and the surfaces you actually exercised with the retained evidence.
