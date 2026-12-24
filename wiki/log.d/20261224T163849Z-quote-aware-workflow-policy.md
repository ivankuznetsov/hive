# 2026-12-24 — Parse managed Bash policy commands with quote-aware boundaries

`lib/hive/scripts/workflow_policy_hook.rb` now checks every literal command in a
supported compound and returns a JSON denial for unreadable or malformed UTF-8
input and evaluation errors. `test/unit/workflow_package/runtime_policy_test.rb`
covers lexical decisions, existing declaration checks across boundaries, and
the generated Ruby hook's response with locale variables unset.

Both regression assertions failed before the parser change. The hook denied
a quoted semicolon in a commit message as invalid quoting and allowed a
partially escaped `&&` when both executables were declared. The fixed hook
allows the literal message and denies the unsupported separator.

The hook no longer screens quoted argument text for operators. A trailing
wildcard on an interpreter or launcher such as `bash -lc *` permits any
program text passed in that argument.

`wiki/modules/workflow_package.md` describes the grammar and diagnostics.
`.hive/verify/SKILL.md` and `.hive/verify/features/README.md` link to the
repeatable JSON read-back in `.hive/verify/features/managed-bash-command-authorization.md`.
