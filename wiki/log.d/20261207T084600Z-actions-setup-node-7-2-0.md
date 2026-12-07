# 2026-12-07 — Update setup-node pin to v7.2.0

**Why:** Dependabot bumped `actions/setup-node` from v7.1.0 to v7.2.0 in
`.github/workflows/live-agent-skills.yml` and
`.github/workflows/agent-cli-runtime-release.yml`, breaking the pinned SHA
expectation in `test/unit/release_contract_test.rb`.

**Change:** Updated `SETUP_NODE_ACTION` in `test/unit/release_contract_test.rb`
and `wiki/dependencies.md` to the v7.2.0 commit
`8fccf151e3ba8038c300f83b40c8fd1e94f9c5ce`.
