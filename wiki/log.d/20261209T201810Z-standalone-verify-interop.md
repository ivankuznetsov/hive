# 2026-12-09 — Standalone `agent-verify` (`.verify/`) interoperability

- Added fail-closed verification adapter path resolution and auto-discovery
  (`Hive::Verify::PathResolver`, `Hive::Verify::AmbiguousAdapterError`, and
  `Hive::Config.explicit_verify_path` / `VERIFY_PATH_PROVENANCE_KEY`):
  - Honors explicit `verify.path` in `.hive-state/config.yml` verbatim.
  - When `verify.path` is omitted (`templates/project_config.yml.erb` now
    comments out `# path: .hive/verify/run`), uses `.hive/verify/run` if only
    it exists, auto-discovers standalone `.verify/run` if only it exists, fails
    closed with an ambiguity diagnostic if both exist, and stays cleanly
    unconfigured if neither exists.
  - Wired `hive init`, `hive doctor`, `hive verify doctor`, `hive verify init`
    (detects auto-discovered `.verify/run` without duplicating into
    `.hive/verify/run`), `3-plan`, `4-execute`, `6-review`, and `7-artifacts`
    through `Hive::Verify::PathResolver`.
- Added dual v1 schema and protocol parity (`Hive::Verify::Contract`,
  `Hive::Verify::Runner`, `Hive::Verify::ContainerCustody`):
  - Accepts both `hive-verify-*` (`hive-verify-adapter`, `hive-verify-launch`,
    `hive-verify-adapter-doctor`) and standalone `verify-*` (`verify-adapter`,
    `verify-launch`, `verify-adapter-doctor`) at `schema_version: 1`, while
    enforcing single-family consistency across a runner session.
  - Exports both `HIVE_VERIFY_RUN_ID` and `VERIFY_RUN_ID` and accepts container
    custody labels `hive.verify.run_id` and `verify.run_id` (failing closed if
    both are present and disagree).
  - Supports the optional `"restart"` capability verb in `Runner#restart!`
    alongside additive capabilities such as `"reset"` and `"fuzz"`.
- Extended dedicated verification directory and anti-sabotage parity to
  `.verify/`:
  - `Hive::Verify::SetupManifest` and `Hive::Web::SourceBundle` treat both
    `.hive/verify` and `.verify` as dedicated verification directories.
  - `FixGuardrail` (`verify_harness_edit`) and default
    `review.fix.auto_commit.scope_check.denied_paths` protect `.verify/**`
    alongside `.hive/verify/**` (with `wiki/modules/config.md` regenerated via
    `ConfigDefaultsDoc`).
  - `3-plan`, `4-execute`, and `7-artifacts` read/reference `<resolved_dir>/SKILL.md`
    and `<resolved_dir>/features/*.md` for both `.hive/verify` and `.verify`.
- See [[commands/verify]], [[stages/artifacts]], and [[modules/config]].
