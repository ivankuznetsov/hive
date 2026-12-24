---
title: Hive::WorkflowPackage
type: module
source: lib/hive/workflow_package/
created: 2026-08-13
updated: 2026-12-24
tags: [module, workflow-package, honeycomb, registry, permissions, disclosure, managed-store]
---

<!-- documentation-owner: managed-honeycomb-policy -->

**TLDR**: Reviewed Honeycomb packages cross a stricter trust boundary than owner-authored workflow descriptors. Hive verifies immutable catalog and package identity, stores digest-addressed generations and operator configuration snapshots, binds tasks to exact provenance, distinguishes coarse disclosure from exact actor enforcement, installs after informing the operator of declared access, and fails closed when the selected runtime cannot enforce a declared scope. The legacy `hive workflow install|list|update|remove` commands are a compatibility projection over the generalized managed-module lifecycle.

## Managed Honeycomb boundary

Package installation and publication run full security scanning. Reads of an
already installed generation (workflow loading, manifest inspection, integrity
verification, and configuration reconstruction) do not launch Betterleaks or
repeat package security lint. They still check the pinned manifest digest, file
inventory and hashes, filesystem shape, descriptor, and runtime policy. Changed
installed bytes fail integrity verification rather than being silently rescanned
and accepted. This keeps package admission work out of routine status scans.

An unchanged `honeycomb-manifest/v1` package normalizes to a one-workflow,
hook-free `Hive::ModulePackage` with the same immutable identity, mappings,
inputs, and disclosure. That compatibility relationship does not make this
page the owner of native-module hooks, grants, or activation; those belong to
the dedicated [`docs/modules.md`](../../docs/modules.md) module guide. No
package republish is required. Install and update automatically migrate retained
tasks to the selected generation before runtime dispatch resumes.

`Hive::WorkflowPackage` defines a second, stricter trust boundary without
weakening owner-authored descriptor compatibility:

- `Manifest`, `RegistryManifest`, `CanonicalJSON`, `CanonicalYAML`, `Validator`, and `SecurityScanner` enforce
  canonical metadata, full path/hash coverage, safe package filesystem shapes,
  package-name descriptor binding, redacted diagnostics, and objective
  warning/error rules. Scanner documentation negation is fail-closed: only a
  narrowly recognized prohibition or absence statement that directly governs
  the matched behavior suppresses a finding. Exhortations and double negatives
  such as `do not forget`, `never fail`, `not only`, or `without exception`,
  plus affirmative behavior after a comma or semicolon, remain reportable.
- `RegistryClient` consumes canonical `honeycomb-catalog/v2` flat entries,
  applies listed/latest plus exact soft-hidden/yanked and revoked-blocked
  lifecycle semantics, materializes `packages/NAME/VERSION/` only from the
  exact catalog commit, and rejects tree, release fingerprint, source
  provenance, description, or permission metadata that does not bind to the
  canonical `manifest.yml`. Failed git operations include bounded stderr in the
  typed registry error rather than discarding the underlying cause. Review head
  SHA remains audit data; upstream
  `source_sha` remains source provenance, and neither is the install tree.
- `ManagedStore` places immutable generations plus digest-addressed
  `configurations/<sha256>.json` execution snapshots and selects both through
  an atomic lock-schema-v2 pointer. Each snapshot maps stable actor slots to
  operator-selected agent/model/effort identity, mapping role/contract, profile
  fingerprint, and per-actor policy fingerprint. Snapshot construction rejects
  non-null pins that the selected profile cannot express as native arguments;
  unsupported project defaults remain nil. Strict registry metadata may carry
  sorted `mapping_recommendations` for known executable slots, containing no
  agent/model identity and only an optional portable `low`/`medium`/`high`
  effort. Resolution is field-stable: an explicit install override wins, then a
  compatible installed mapping, then the package recommendation, then the
  project default. Unsupported recommended effort is recorded and disclosed as
  unpinned rather than failing or falling through to another default. Automatic agent suggestions also
  fall back to Claude when the project-default profile cannot enforce a
  non-`yolo` actor scope; explicit mappings are preserved for the existing
  fail-closed runtime admission check. Managed council reviewers and
  revisers launch exclusively from their child-slot snapshot identity, so a
  nil child model/effort cannot leak the parent stage's provider-specific
  defaults. Owner-authored unmanaged councils retain their historical parent
  fallback. `TransactionJournal` plus the workflow mutation lock reconcile an
  interrupted activation/removal before Loader or lifecycle access. Opaque
  lock bytes use a base64 envelope, and malformed envelopes fail through the
  same typed `ConfigError` boundary as invalid journal JSON. Selection reads
  participate in that lock. Invalid selected configurations are skipped
  independently with one named warning, so one missing, malformed, or
  digest-tampered snapshot cannot hide itself or suppress healthy siblings.
  Immutable task reads apply their saved mapping without resolving the process's
  current agent profile, so status and retained history survive later profile
  renames, capability changes, and compatible upgrades. Runtime-context
  preparation verifies current pin support for the exact executable slot about
  to launch. Saved profile fingerprints describe installation-time metadata;
  they do not veto updated executables or compatible adapter changes. Updates
  preserve the selected agent/model/effort without reconfirming a fingerprint.
  Runner availability and explicit permission capabilities are still checked
  by the launch boundary.
  Configuration-only activation against an
  unchanged package generation compares the selected source, manifest, and
  configuration digests before swapping the pointer. Cleanup is serialized
  with managed task creation and stage moves and aborts on unreadable or
  incomplete managed pin provenance. A legacy pin may omit only its
  configuration digest; workflow, source commit, and manifest digest remain a
  required tuple. `workflow list --json` schema v2 reads the selected
  digest-addressed snapshot back through this store to expose per-slot identity
  and redacted optional-input binding/availability. Diagnostic retained rows
  expose only a pinned configuration digest, when available, so historical
  identity is not confused with the active selection.
  Activation distinguishes "no baseline check" from an explicit "still
  unselected" baseline; selected baselines compare source commit, manifest
  digest, and configuration digest under the mutation lock. The mutation lock
  classifies only acquisition/open failures as contention; I/O errors raised by
  the protected mutation retain their original type and message.
- `Hive::Workflow#executable_slots` is the single actor-topology boundary for
  configuration snapshots, package validation, and runtime admission. The
  configuration object also owns the redacted mapping/input disclosure used by
  lifecycle commands, so JSON surfaces cannot drift from snapshot semantics.
- `Loader` registers selected managed workflows beside built-ins and authored
  descriptors while rejecting id collisions and reloading when its managed
  fingerprint changes. Runtime accepts only the selected source commit,
  manifest digest, and configuration digest. A stale task fails closed with a
  pointer to the current-format migration guide. Managed install/update is the
  in-product boundary that loads an old descriptor: it maps the old directory
  through the stable semantic stage name, preflights every destination and
  non-creating task lease, renames the stage artifact when its filename changed,
  and repins the task to the selected generation. Install and update coordinate
  pointer activation and retained-task changes in one state commit; failure
  rolls back both.
  They also remove stale nonterminal delivery requests, while consume-time task
  identity checks fence requests that raced the migration. Unreferenced
  generations and configurations are removed only after the cutover commits,
  and `workflow remove` refuses while retained tasks name the workflow.
  For a legacy lock-schema-v1 selection, task creation derives the compatibility
  snapshot with the effective project agent profiles and writes that
  digest-addressed snapshot before `meta.yml` can pin it. The snapshot therefore
  remains resolvable after an update replaces the selected pointer with schema
  v2; cleanup retains it while any task references its digest.
- `TaskMigrator` carries a retained directory observation across an authorized
  source-to-destination move and requires every pin rewrite to be applied before
  success counts, pathspecs, the commit callback, recovery pruning, or package
  cleanup. Same-filesystem moves retain the original inode; cross-device moves
  go through `TaskMeta.relocate_across_devices!` in both directions (see
  [[modules/task]]): the copy is created exclusively and held by handle before
  any byte is copied, and is deleted on failure or rejection only while the
  path still names that directory; a substituted destination is preserved. An unexpected destination identity is rejected, and every completed move enters the rollback
  set before fallible observation rebinding. Its transaction rollback validates
  that same observation before moving artifacts or restoring metadata. A dropped
  task is not recreated and a copied same-path replacement is left untouched;
  rollback skips are reported alongside the original migration failure. Open-file
  descriptor exhaustion closes already-owned observations and returns a typed
  availability error naming the process descriptor limit.
- `SemanticDiff` reports prompt/descriptor changes by hash (never prompt text),
  dependency and policy set changes, file inventory changes, and semantic
  escalation reasons.
- `Publisher`, `AuthoringMetadata`, and `SourceSnapshot` enforce disjoint
  descriptor/metadata/README ownership and snapshot referenced instructions
  plus declared assets once without following links. `RegistryManifestBuilder`
  emits the immutable Honeycomb version directory and canonical digests;
  `AuthoringLint` runs the pinned pure-analysis policy before publication. Its
  payment-card rule ignores digit runs wholly contained in exact SHA-256 tokens,
  while continuing to reject ordinary Luhn-valid card numbers.
- `PublishStore` retains owner-private immutable bundles and monotonic receipts;
  `RegistrySubmission` journals mutation intent and verifies direct/fork branch,
  commit, package, and PR identity; `PublishResolver` combines exact current
  catalogue evidence with PR state and labels offline prior evidence cached.

Managed locks/generations/configurations are Hive-owned. Lifecycle commands cannot overwrite a
built-in or `<id>.yml` authored descriptor, and task metadata rewrites preserve
all three managed provenance fields.

Honeycomb v2 permission summaries are disclosure data, not executable policy.
Owner-trusted actors declare `permissions: yolo`. They run directly with the
ordinary agent environment plus explicit package input bindings, without a
Hive Bubblewrap wrapper, tool allowlists, private agent home, or JSON-to-file
adapter. Agents write their stage outputs normally. Package provenance, task
locks, recovery, and completion validation remain unchanged. Restricted actors
still use their declared scoped policy; installing from Honeycomb alone is not
a reason to restrict an explicitly trusted actor.

Managed execution uses each stage/reviewer/reviser descriptor's exact
`permissions:` block. Install reports explicit `yolo`, scoped shell, and
unqualified scoped file-write actors without adding a second approval gate; a v2
manifest hiding that actor surface behind a narrower disclosure is rejected.
Bounded actors admit only on profiles that enforce the bound. Claude uses its
native tool rules. Codex and Grok may also execute read-only actors through the
portable managed-output adapter: Codex gets a generated named filesystem
profile plus ephemeral user-config/rules isolation, while Pi and Grok get
bubblewrap mount namespaces. All receive a strict JSON output contract, and Hive alone
writes the path-qualified `Edit(...)` targets. Hive validates the complete
response before writing, rolls back already-published companion files on a
later publication failure, and publishes the requested stage/state artifact
last as the completion commit point. Grok returns the schema result on its
terminal `end.structuredOutput` field after streaming human-readable prose;
its profile explicitly declares the `:grok_end` output protocol, so Hive
normalizes that terminal object as the final structured message without
teaching the shape to custom or non-Grok profiles. Parsed and conservatively
recognized unparseable terminal payloads stay out of durable logs, plain
fallback, and quota diagnostics. For managed output, a malformed terminal
value invalidates the preceding stream before host validation, so a
schema-looking prose rendering cannot be published after Grok's terminal
validation failed. Codex executable discovery accepts valid
runtime provenance even when unrelated aggregate doctor checks fail, while a
dedicated bounded probe and executable-path validation remain fail-closed. The
probe uses an ephemeral empty Codex state root, so executable discovery does
not scan the operator's rollout archive or inherit its user configuration. It
also sets `MISE_QUIET=1` so a mise-backed `codex` shim cannot prepend a version
selection notice to the machine-readable doctor JSON.
Exact, non-wildcard `Read(path)` rules are enforced for Codex by granting its
named filesystem profile only the resolved declared targets, without mounting
the task or package root. Targets must remain under a descriptor-declared root,
must exist at launch, and must not resolve outside that root through a symlink;
other portable runners still reject path-qualified reads they cannot enforce.
Pi's namespace mounts only declared read roots plus its immutable runtime and
mode-0600 auth file, exposes read-only Pi tools, disables extensions, skills,
prompt templates, context files, and agent web tools, and keeps the writable
runtime home disposable. Host-owned-output actors also receive a system-level
single-JSON response contract, so a provider cannot mistake an instruction to
produce an artifact for permission to write it directly. The namespace shares the network only because the Pi
process must reach its configured model provider; no shell or web tool is
available to the model.
When a launch is built from typed model/effort selection, its private spawn log
and `agent_start` event record only the normalized model, requested/effective
effort, pin state, and effort-support state. They never serialize the provider
argv or prompt, so short-lived managed reviewers retain an auditable execution
identity without expanding the secret-bearing log surface.
Bare/unbounded file edits and unsupported tools still fail admission. Strict `x-hive`
metadata declares manifest-hashed executable tools, manifest-hashed prompt
assets exposed as absolute paths in the managed prompt preamble, and optional
environment names with authorized stable slots. Package-declared process
control names are rejected before a value can enter a child environment. Git modes survive
catalog materialization and generation placement. Generation directories and
ordinary files are hardened to 0555 and 0444 before same-parent atomic
publication, trusted executable payloads remain 0555, and reuse repairs mode
tampering after content validation. Snapshots store environment variable names
only and inject a current value only into its executing slot. Each actor spawn
loads that immutable runtime context once for both prompt and permission setup;
preset actor compilation is in-memory and does not create empty policy state.
`gh` and `qmd` remain baseline Hive dependencies. New publication is v2-only:
it does not detect, convert, resubmit, or bulk-migrate legacy registry layouts,
and it exposes no separate public status or Hive web mutation route.

## Managed Bash commands

The compiled policy's `PreToolUse` hook accepts literal simple commands joined
by unquoted `&&` or `;`. It parses the whole input before checking each command's
executable, exact argument list or declared prefix, and network domains. A final
semicolon is valid. An empty command, an empty segment, or a final `&&` is denied.
A terminal `*` in a declaration permits additional literal arguments. The hook
no longer screens quoted argument text for shell operators. A declaration such
as `bash -lc *` therefore authorizes any program text passed as a literal
argument, including `bash -lc 'a | b'`. The launcher interprets that text
under the managed sandbox.

Only unquoted ASCII space and horizontal tab separate words. Vertical tab and
form feed stay in the word. The hook rejects NUL (`0x00`), CTLESC (`0x01`)
and CTLNUL (`0x7f`) anywhere in the command before tokenization because Bash
can discard or reinterpret these bytes. Ordinary quotes can be concatenated,
and an empty quoted argument counts. Single quotes keep enclosed text literal.
Double quotes allow spaces, separators and literal CR/LF in an argument, as in
`git commit -m "fix; bug"`. Within double quotes a backslash escapes a dollar,
backtick, double quote or backslash. A backslash followed by LF contributes
neither character. Other backslashes in double quotes stay literal. An unquoted
backslash protects one character, so escaping the first ampersand in `&&` leaves
an unsupported lone ampersand. Unquoted LF and CR are denied even after a backslash.

Active parameter expansions, including positional and special parameters, are
denied in both executable and argument words. `git log --grep="^fix$"` uses a
literal dollar. Single-quoted `'$(id)'` is literal too, while `"$(id)"` requests
command substitution and is denied. Quote or escape pathname patterns and
expanding tildes to pass them as text. The hook also denies pipes, `||`,
background operators, grouping, redirections, here-documents, backticks used for
substitution, and arithmetic forms including `$[...]`. Control structures,
functions, leading assignments, comments and Bash's special quote forms are
outside the supported grammar.

Quote braces even when the declaration passes admission. For `git diff`, write
`git diff 'HEAD@{1}'`. The exact declaration `gh api repos/{owner}/{repo}/pulls`
matches the invocation `gh api 'repos/{owner}/{repo}/pulls'`. The hook denies
both invocations when the braces are unquoted.

Bash can select its builtins for bare `printf`, `test` and `[` even when the
policy resolved external executable paths. Because their variable operations
can evaluate subscripts, the hook rejects a decoded `-v` argument anywhere in
these commands. For bare `printf` it also rejects arguments starting with
`-v` and format conversions such as `%n` that write a count to a shell
variable. The check reads the format after an optional `--` and permits
`%%n`, date formatting within `%(...)T`, and `%n` passed as data to `%s`.
Quote removal happens before these checks.

The first unsupported construct yields `shell syntax is outside the declared
command contract`. If the supported scan reaches end of input with an open
quote or dangling backslash, the reason is `shell command has invalid quoting`.
The hook reads both policy and event JSON as UTF-8 in every locale. Invalid
bytes, JSON parse or read errors, and exceptions during evaluation produce a
normal JSON denial with `managed workflow policy evaluation failed`. The reason
omits the input and exception detail. Hook timeouts, failure to load the Ruby
file, and failures writing the response fall outside this error handler.

## Manifest bytes and v1 compatibility

`CanonicalYAML.dump_manifest` is a lossless, non-mutating Honeycomb writer.
It selects field order by the complete structural path, including an explicit
sequence-item step. A local key named `author`, `source`, or `permissions` inside
extension data never acquires a core schema role.

| Manifest role | Known field order |
| --- | --- |
| Root | `schema`, `name`, `version`, `description`, `author`, `license`, `hive_min_version`, `source`, `permissions`, `files`, `release_sha256` |
| Root `author` / `source` | `name`, `url` / `url`, `revision` |
| Root `permissions` | `risk`, `capabilities`, `network_hosts`, `filesystem_read`, `filesystem_write`, `secrets` |
| Root `files` | Lexical file paths |
| Root `x-hive` | `tools`, `prompt_assets`, `optional_inputs`, `external_skills`, `mapping_recommendations` |
| `x-hive.tools[]` / `x-hive.prompt_assets[]` | `path` |
| `x-hive.optional_inputs[]` | `name`, `authorized_slots` |
| `x-hive.mapping_recommendations[]` | `slot`, `effort` |

Each recognized mapping emits present known fields followed by every remaining
key in lexical order. Unrecognized or ambiguous mappings sort all keys
lexically and recurse through every descendant. Sequences keep their element
order, including scalars and empty containers, while contained maps are
normalized. `include_release: false` omits only the root `release_sha256`.
Scalar encoding and `hive-module/v1` bytes are unchanged. `CanonicalYAML.key_text`
quotes YAML 1.1 boolean/null keywords (`true`, `false`, `yes`, `no`, `on`, `off`,
`null`, case-insensitive) in addition to non-identifier keys so Psych round-trips
every string key losslessly. `RegistryManifest.load_bytes` and
`CanonicalYAML.legacy_v1_release_input` compare validated UTF-8 bytes
consistently regardless of binary (`ASCII-8BIT`) file-read encoding.

Serialization preserves fields before validation. `RegistryManifest` validates
root/core shape before matching bytes; `WorkflowPackage::Validator` owns
contextual `x-hive` semantics after lossless admission. Unlisted core fields
therefore reach their existing shape diagnostic, and malformed owned extension
data reaches its contextual diagnostic. Direct manifest dumping rejects every
non-string mapping key before sorting with `ArgumentError: canonical YAML keys
must be strings`; non-finite numbers and unsupported scalar classes retain
their serializer failures. `RegistryManifest.load_bytes` converts
`ArgumentError` only around its full and unsigned `dump_manifest` calls to
`PackageError` / `manifest.non_canonical`. It does not attempt legacy acceptance
after that error. Unrelated `ArgumentError`s propagate, and the existing
`Psych::Exception` / `EncodingError` YAML diagnostics remain unchanged.

Hive's builder and publication path emit one path-aware form with stable
unsigned release and final package digests. Byte admission remains as
permissive as before for valid `honeycomb-manifest/v1` documents, including new
third-party or hand-authored submissions with insertion-ordered extension maps.
The reader first matches the new form, then uses the reader-only legacy-v1
helper to match exact historical bytes. It computes the unsigned release input
with the same selected strategy and retains accepted bytes and digest identities
unchanged. The legacy accepted byte set contains the new canonical form; on
that overlap both unsigned strategies agree. Mixed extension orders are accepted
when the legacy writer reproduces the bytes and their matching digest verifies.
Bytes reproduced by neither strategy and mismatched release digests still fail.
No retained/installed-only flag or stored-package rewrite is involved.

Single-form admission requires a future schema version and an explicit migration
contract. The conservative operational rollback window ends at the first
new-form publication: after that, recover by re-landing the compatible reader
or shipping a forward-compatible reader. This boundary does not imply an
admission-set change; the previous reader also accepts new canonical bytes.

## Publishing and recovery internals

The CLI id must equal the descriptor `id`, and strict SemVer `--version` is
required. Adjacent authored `honeycomb.yml` owns description, author name/URL,
SPDX license, minimum Hive version, immutable source URL and 40/64-hex revision,
and a sorted unique asset list. `README.md` must contain authored
non-placeholder `Behavior`, `Prerequisites`, `Inputs`, `Outputs`, `Permissions
and Risks`, and `Recovery` sections. Only referenced local instructions and
declared regular assets are snapshotted; named `skill:` dependencies become
`x-hive.external_skills` and are never copied.

Optional top-level descriptor `x-hive` authoring metadata owns `tools`,
`prompt_assets`, and `optional_inputs`. Tool and prompt-asset paths must also
appear in `honeycomb.yml`'s closed asset list; only explicitly declared tools
retain executable mode. Optional inputs carry sorted portable names and sorted
authorized executable-slot IDs. Hive removes this authoring block from the
packaged `workflow.yml` and projects its validated values into generated
manifest `x-hive` metadata. Authoring-only `honeycomb.yml` and generated
`manifest.yml`/`workflow.yml` paths cannot enter the package as assets.

The canonical builder emits only `packages/NAME/VERSION/` with generated
`manifest.yml`, packaged `workflow.yml`, authored `README.md`, referenced
instructions, and declared assets. The manifest owns normalized permissions,
the complete registry-relative hash map, and `release_sha256`; the final
manifest byte hash is `package_digest`. The current consumer validator and
pinned Honeycomb lint contract run before remote access. Both import scanning
and authoring lint delegate credential detection to bundled Betterleaks;
authoring lint emits the stable `secret.detected` rule without maintaining a
second credential regex catalog or entropy classifier. Permission, network,
and personal-data lint remain separate checks. The installed gem
ships the pinned Markdown corpus and upstream SafeYAML parity cases as runtime
contract data, so packaged Hive does not depend on the source checkout's test
tree. Bounded safe-file reads treat a zero-byte regular file as empty bytes;
an empty YAML behavior asset is therefore reported as malformed YAML instead
of escaping into the generic scanner-error boundary. The lint receipt
identity binds the upstream policy, fixture corpus, expected output, and local
contract checksums. Dry-run returns
`state: validated`, both digests, and `freshness: not_checked` without durable
publication state.

The real invocation must pass the confirmed full digest through
`--expected-release-digest`. Destination repository/base come only from trusted
`honeycomb.repository`/`honeycomb.base_branch` configuration. Owner-private
receipts and digest bundles under `Hive::Paths.state_home/workflow-publish/v1`
journal fork, push, and PR intent before effects. Retry identity is registry,
name, version, and full release digest; a different digest is an immutable
conflict. The same digest verifies exact fork parent/owner, head
repository/branch, commit parent/OID, package bytes, and non-draft PR head/base
before reuse. An open PR still requires its live branch to resolve to the
immutable recorded head. A merged or closed PR remains observable when GitHub
has deleted that branch, because its immutable PR head and commit/package
evidence remain independently verified; if a terminal PR's branch still
exists, it must not have moved. A branch name is only a locator, so a matching
external PR can be adopted after those authority checks. PR-body metadata is
likewise only a locator: discovery paginates the complete PR set and derives
same-version identity from exact remote package bytes and Git modes. Receipt
steps and observations are monotonic under one per-version lock spanning
discovery through PR verification. Expected-absent pushes use an atomic
absent-ref lease; they never replace an existing branch. No merge,
approval, close, branch/fork deletion, or catalogue edit path exists.

Retained publication Git objects live only under an owner-private, non-symlink
root. Reused and newly cloned checkouts must be real current-user directories
with a real current-user `.git` directory, and checkout mode is narrowed to
`0700` before Git reads. Once a PR has been verified, its disposable retained
checkout is removed best-effort; cleanup failure becomes a warning without
changing the lifecycle result. Exact `listed` observation marks the digest
bundle GC-eligible while retaining the compact receipt indefinitely.

Schema v2 reports `pending_review`, `merged_pending_listing`, `listed`, or
`closed_unmerged`, separately from `freshness: current|cached`. Only a current
exact catalogue name/version/release-digest entry yields `listed`; offline
reconciliation may return a prior state as cached with its original
`observed_at`. A newer blocking lint policy is reported during retained
read-only reconciliation and stops only a still-required remote mutation.
Publication ends at registry review. Hive web has no publish or
status route, and no legacy conversion/migration command is provided.

## Documentation ownership

This page is authoritative for managed Honeycomb package trust, immutable storage, mapping and input resolution, permission disclosure versus runtime enforcement, and publish/recovery identity. Command syntax and operator-visible output belong to [[commands/workflow]]; owner-authored descriptor semantics belong to [[modules/workflows]]; user-facing permission presets belong to `docs/permissions.md`.

## Backlinks

- [[commands/workflow]] — lifecycle verbs, flags, consent UX, status values, and JSON fields
- [[modules/workflows]] — descriptor, registry, verb, and runner semantics
- [[modules/agent_profile]] — provider capability and model/effort pin enforcement
- [[modules/task]] — managed task provenance pins
