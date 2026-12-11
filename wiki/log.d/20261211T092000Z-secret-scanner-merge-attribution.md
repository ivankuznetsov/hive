# 2026-12-11 — Drop inherited merge-commit secret findings across all parents fail-closed

- Fixed a `Hive::SecretScanner#git_findings` re-attribution bug hit on live
  dogfood (`hivedev` F5 and C11) where merging `origin/main` into a task branch
  caused Betterleaks (`--diff-merges=separate`) to diff the merge commit against
  the upstream parent and re-emit unmodified task-branch findings under the
  merge commit's new SHA, bypassing operator-approved exact-commit exceptions in
  `~/.config/hive/betterleaks.ignore`.
- Added hardened `:blob_content` (`git cat-file blob <oid>:<path>`, rejecting
  trees, commits/gitlinks, and tags) and `:merge_bases` (`git merge-base --all`)
  reads to `Hive::AgentGitGate` (`lib/hive/agent_git_gate.rb`).
- Replaced `drop_upstream_merge_findings` with `drop_inherited_merge_findings`
  in `lib/hive/secret_scanner.rb`: a finding on a merge commit (`parents.length
  >= 2`) is dropped only when some parent already carries that exact finding as
  a Git blob at that path (byte-identical blob, or at least as many occurrences
  of the same rule and secret SHA-256) **and** is not resurrecting a secret
  remediated before `base_oid`/`upstream` (either a maximal exclusion tip still
  carries the finding, or no `merge-base --all` boundary commit carries
  `[name, sha256]` at that path). Missing/non-blob/unreadable parent blobs and
  unreadable boundary blobs fail closed (keep finding); ancestry, merge-base,
  and commit-object read failures raise `Unavailable`.
- Added unit tests in `test/unit/secret_scanner_test.rb` and
  `test/unit/agent_git_gate_test.rb` covering repeated upstream merges,
  incremental `published_head..HEAD` scans, clean three-way merges shifting line
  numbers, different secret digests/rules, extra occurrences, moved paths,
  re-introductions, non-upstream and orphan side branches, octopus merges,
  tree-to-file and gitlink-to-file impersonation, stale side-branch,
  criss-cross, and direct strict-ancestor resurrection, stale upstream refs,
  and fail-closed boundary/blob/commit/merge-base error handling.
- Pages: [[publication-recovery]], [[modules/secret_patterns]], [[modules/agent_git_gate]], [[gaps]].
