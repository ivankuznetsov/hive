# Managed Bash command authorization

From the source checkout, submit three Bash tool events to the Ruby entrypoint
used by the compiled policy. The fixture permits any literal arguments after
`git commit` and requires an exact match for `git status`. Each command string
travels on stdin as JSON. Only the policy hook runs.

```sh
(
  policy=$(mktemp) || exit 1
  trap 'rm -f "$policy"' EXIT
  cat > "$policy" <<'JSON'
{"allowed_tools":["Bash"],"executables":{"git":"/usr/bin/git"},"commands":["git commit *","git status"],"domains":[]}
JSON
  hook() {
    ruby -r./lib/hive/scripts/workflow_policy_hook -e 'Hive::Scripts::WorkflowPolicyHook.run(ARGV.fetch(0))' "$policy"
  }
  hook <<'JSON'
{"tool_name":"Bash","tool_input":{"command":"git commit -m \"fix; bug\" && git status"}}
JSON
  hook <<'JSON'
{"tool_name":"Bash","tool_input":{"command":"git status; git diff"}}
JSON
  hook <<'JSON'
{"tool_name":"Bash","tool_input":{"command":"git status | git status"}}
JSON
)
```

Read `hookSpecificOutput` from each response. All three should report the
event name `PreToolUse`. Check the decision and its reason in order.

| Submitted action | Decision | Reason |
| --- | --- | --- |
| Commit with a quoted semicolon, then read status | `allow` | `declared by managed workflow policy` |
| Follow status with undeclared arguments to Git | `deny` | `shell command is not declared by the managed workflow` |
| Join two declared commands with a pipe | `deny` | `shell syntax is outside the declared command contract` |
