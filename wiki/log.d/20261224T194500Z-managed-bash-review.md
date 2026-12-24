# 2026-12-24 — Harden managed Bash command authorization

The managed hook denies NUL, CTLESC and CTLNUL before parsing, recognizes
`]]` in command position and rejects variable-writing conversions in bare
`printf` formats. A non-string Bash command returns a denial to direct
callers as well as through the generated hook. Hook subprocess tests now
check stderr with all three character-locale variables unset.

`wiki/gaps.md` records the open shell-selection issue for hosts with zsh.
