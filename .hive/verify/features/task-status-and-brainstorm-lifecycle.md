# Task status and brainstorm lifecycle

1. **Find the waiting task.** Capture `bin/hive status --operational --project fixture-repo --json`. Locate `verify-brainstorm-lifecycle-261128-cafe` in `2-brainstorm`. Open the issued browser origin at `/`, find the project and its waiting task, then open `/tasks/fixture-repo/verify-brainstorm-lifecycle-261128-cafe`. Round 1 Q1 asks “Which result should survive a restart?” Capture the empty slot with `bin/hive answer verify-brainstorm-lifecycle-261128-cafe --project fixture-repo --json`.

2. **Answer once and read it back twice.** Enter a distinctive literal such as `Keep the copper notebook.` in **Answer to question 1** and choose **Send answers**. Take a fresh snapshot. Find “All questions answered — waiting for the daemon to resume this stage.” and the exact literal in the rendered brainstorm document. Run the answer inventory command again. Confirm that Round 1 Q1 has `answered: true` and that `answer` equals the literal you submitted.

3. **Restart and repeat both reads.** Use the controller's `evidence_restart` tool or `hive evidence restart --json`. It checks the replacement server and reuses the same data directory. Reopen the task page on the issued origin and take a fresh snapshot. Confirm that the saved literal and the waiting banner are visible. Run the same CLI inventory again and confirm the same answered slot and exact literal. Capture this read-back in the requested proof format.

4. **Identify what the proof covers.** Name the fixture project, task, saved answer and post-restart observations. The CLI and Hive Web ran against one disposable Hive home and local repository with isolated service management. The daemon stayed stopped and no GitHub API calls were made. The controller owns teardown.
