# 2026-12-05 — Integrate project-owned verification contract (`.hive/verify/`)

- Added the versioned `.hive/verify/` v1 project verification contract
  (`schemas/hive-verify-{adapter,launch,adapter-doctor,doctor}.v1.json`) and
  controller-owned host-side lifecycle runtime (`Hive::Verify::{Contract,Custody,ContainerCustody,Doctor,OptOut,Runner,StubDetector,SurfaceDetector}`):
  - Executes `info`, `launch`, `doctor`, and `cleanup` host-side outside agent
    sandboxes under Linux `PR_SET_CHILD_SUBREAPER` custody (reaping stopped
    supervised daemons during active cleanup/restart verbs), positive
    listener-ownership checks, pre-readiness `HIVE_VERIFY_RUN_ID` container
    custody, and reserved `<data_dir>/control/` separation.
- Added `hive verify doctor` and `hive verify init` (`Hive::Commands::Verify`,
  `Hive::Verify::{Setup,SetupAuthor,SetupManifest,SetupProof,SetupPublication,SetupRepository}`):
  - `hive verify doctor` emits `hive-verify-doctor` v1 JSON (with subcommand-scoped
    pre-dispatch usage contract) and checks starting-checkout baseline
    immutability.
  - `hive verify init` runs confined authoring in an independent-Git
    exact-commit bubblewrap checkout (delegating provider rules to
    `Hive::AgentSupport`), binds custom/shared-dir paths strictly to individual
    contract documents in `.hive-state/verify-manifest.json`, self-proves in a
    fresh isolated checkout via real `CaptureToolkit`, and publishes atomically
    with durable source and `.hive-state` worktree/index preimages.
  - `hive init` adds deterministic surface detection hints in human output
    while keeping `schemas/hive-init.v3.json` unchanged; `hive doctor` runs
    verification probes only for trusted registered initialized projects, warns
    when deprecated `review.browser_test` is enabled, and emits v2-compatible
    `kind: "dependency"`, `status: "present"` for healthy `runtime/sqlite`.
- Folded fail-closed verification and anti-sabotage guardrails into existing
  `coding` stages (`3-plan`, `4-execute`, `6-review`, `7-artifacts`) with zero
  new stages:
  - Published `schemas/hive-outcome-evidence-current.v2.json` (`rework_source`)
    while retaining `CurrentV1Schema` for historical pointers; replaced
    Hive-Web-only `ManagedWebServer` auto-detection with `Hive::Verify::Runner`,
    single-endpoint `--unshare-all` `EndpointBridge`, quiesced `CaptureProxy`
    + `hive evidence restart` / Pi `evidence_restart`, full FIFO mailbox drain,
    and cleanup-before-review eligibility.
  - Added all-stage operator-only `verify_opt_out` custody (`idea.md` in
    `ORCHESTRATOR_OWNED`/`PROTECTED_FILES`, safe single-scalar YAML in
    `Commands::New#render_idea`, coordinated `Hive::Reviewers::Custody` across
    all reviewer adapters and `BrowserTest`), `FixGuardrail` anti-sabotage
    detectors, and identity-bound controller `[unrun]` `High` escalation gating
    (`Hive::Stages::Review::UnrunHigh`).
- Shipped Hive's own `.hive/verify/` CLI + Web vertical proof
  (`task-status-and-brainstorm-lifecycle`) and registered the required CI merge
  gate `bundle exec rake test:verify_vertical_proof`
  (`test/integration/hive_verify_vertical_proof_test.rb`).
- See [[commands/verify]], [[stages/artifacts]], [[stages/review]],
  [[stages/plan]], [[stages/execute]], [[commands/init]], [[commands/doctor]],
  [[modules/config]], and [[modules/protected_files]].
