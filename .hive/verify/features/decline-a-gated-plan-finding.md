# Decline a gated plan finding

Use the controller's disposable `fixture-repo` project and task `verify-decline-sidecar-261224-cafe`. The plan has two independent open choices. The second choice keeps the task waiting while you verify the saved decline.

1. Open `/tasks/fixture-repo/verify-decline-sidecar-261224-cafe` on the issued origin. Under **Plan critique**, find the open **Require absent WAL sidecars** finding with **Approve exact finding** and **Decline finding**. Read its current observation from the terminal.

   ```sh
   bin/hive plan-review verify-decline-sidecar-261224-cafe show --project fixture-repo --json
   ```

2. Enter `A long-lived read-only connection can block quiesce indefinitely.` under **Reason for declining**. Enter `Run a TRUNCATE checkpoint and record the sidecar state.` under **Alternative (optional)**. Click **Decline finding**.

   To drive the same action through the CLI on a fresh fixture, substitute the values from the show result in the command below. Use the fingerprint of the open finding titled **Require absent WAL sidecars**.

   ```sh
   bin/hive plan-review verify-decline-sidecar-261224-cafe decline-finding --project fixture-repo --json \
     --review-id REVIEW_ID --task-generation TASK_GENERATION --policy-fingerprint POLICY_FINGERPRINT \
     --expected-artifact-digest OBSERVATION_DIGEST --target-fingerprint FINDING_FINGERPRINT \
     --reason 'A long-lived read-only connection can block quiesce indefinitely.' \
     --alternative 'Run a TRUNCATE checkpoint and record the sidecar state.'
   ```

3. Reload the task page. Check the targeted finding's **declined** lifecycle and both literal values. **Choose report retention** still offers the operator a choice. Run the show command again and record the `decision_id` for `action: decline_finding` from `decisions`. Confirm its `target_fingerprint`, `reason` and `value.alternative` match the choice you made. The open findings list now contains only the report-retention choice. In `bin/hive status --operational --project fixture-repo --json`, the plan task's `finding_counts` has `declined: 1` and `open_gated: 1`.

4. Use controller-managed `evidence_restart` or `hive evidence restart --json` to restart the server against the same data. Read the task page, CLI show document and counts again. Capture the same decision ID, reason, alternative and counts after restart.
