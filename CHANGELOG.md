# Changelog

All notable changes to Sleipnir are recorded here.

## [0.3.0-alpha] — Safe Application Runtime

**Version history note:** the prior tree was `0.1.0`. The developer-runtime
milestone the ROADMAP labels `0.2.0-alpha` landed under `0.1.0` and was never
separately tagged, so this release jumps `0.1.0 → 0.3.0-alpha`. No `0.2.0-alpha`
release is fabricated.

This release turns Sleipnir from a developer-friendly WebView wrapper into a safe,
structured, inspectable application runtime: native OS capabilities implemented in
Odin, controlled from a typed, framework-agnostic TypeScript API, gated by explicit
permissions, and described by a deterministic contract that also generates the
TypeScript surface.

### Added

- **Native capability system** — a centralized, permission-gated registry
  (`capability()` / `authorize()`); native OS features are invoked only through
  reserved `sleipnir:` RPC commands, with no per-operation application command.
- **Reserved `sleipnir:` RPC namespace** — `command()` refuses it; every capability
  call funnels through one `authorize()` gate in `dispatch()`, so raw `invoke`
  cannot bypass permissions.
- **Dialog & clipboard TypeScript APIs** (`dialog`, `clipboard`) over the existing
  Odin implementations.
- **Scoped filesystem capability** (`fs`) implemented in Odin — the `$APP_DATA`,
  `$APP_CONFIG`, `$APP_CACHE`, `$USER_SELECTED` path variables, realpath
  component-prefix containment, traversal + symlink-escape rejection, and base64
  binary transport (`Bytes` → `Uint8Array`).
- **Temporary user-selected path authorization** (`fs.authorizePath` /
  `fs.revokePath`) — a dialog-selected path is authorized explicitly, temporarily
  and revocably; selected files never authorize siblings, selected directories
  never authorize parents; all grants are revoked at shutdown.
- **Application-owned state** — `App_Config.state` + `sleipnir.state(ctx, T)`.
- **Background task runtime** — one worker thread per task, progress, cooperative
  cancellation, structured failure; controllable and inspectable from TypeScript
  (`tasks.start/get/list/cancel` + `on*`).
- **Typed application events** — `register_event`, registry-enforced `emit`,
  generated typed listener wrappers.
- **Deterministic application contract + TypeScript generation** — `sleipnir
  generate` writes byte-stable `sleipnir-contract.json` + `.ts` wrappers from a
  build-time `Type_Info` walk (no dispatch-path reflection); `sleipnir generate
  --check` is a git-free drift guard; `sleipnir inspect` prints native APIs +
  permissions.
- **Config `capabilities` block** and **`build.linkLibraries`** in `sleipnir.json`;
  grants flow into the runtime through a generated `generated/capabilities.odin`
  (deny-all default). The runtime resolves its embedded assets + grants through the
  `gen:` named collection, so an app builds from its own directory.
- **`CHANGELOG.md`** (this file) and focused docs under `docs/`.

### Changed

- SDK package renamed **`@sleipnir/api` → `@sleipnir/runtime`** (folder
  `packages/api` → `packages/runtime`); named exports (`invoke`, `listen`,
  `dialog`, `clipboard`, `fs`, `tasks`, `events`, `commands`) are the canonical
  style, with generated wrappers as sibling named exports.
- The Notes example gains JSON-file and Markdown-directory import through the
  official capability APIs (dialog → authorize → background task); `cmd_copy` is
  removed (copy is `clipboard.writeText`), `cmd_export` is thinned to a data-only
  JSON string the frontend writes via `fs.writeText`.
- The CLI can now build capability apps: Notes builds through `sleipnir build`
  (linking its declared `linkLibraries`), not bespoke Makefile targets.

### ⚠️ Breaking changes (from `0.1.0`)

1. **Reserved-command rename:** `sleipnir.runtimeInfo` (dot) → `sleipnir:runtime:info`
   (colon). The `sleipnir:` prefix is now reserved.
2. **Transport error codes collapsed:** `INVALID_MESSAGE` + `PROTOCOL_MISMATCH` +
   `INVALID_REQUEST` → a single `PROTOCOL_ERROR` (specific reason in
   `details.reason`); new `SERIALIZATION_FAILED`.
3. **TypeScript error surface flattened:** `SleipnirErrorKind`, `SleipnirError.kind`
   and `RUNTIME_ERROR_KINDS` are removed — `error.code` is the sole discriminant.
4. **Lifecycle ownership:** the runtime now cancels and joins its own task threads
   during shutdown (a new internal `.Closing` state folded into `run()`); the app
   lifecycle stays `create → run → destroy`.

The error envelope gains an optional `operation` key (additive); `PROTOCOL_VERSION`
stays `1` — binary rides as base64 inside the existing envelope, so there is no
breaking wire change.

### Platform support

```text
Linux:   tested
macOS:   planned
Windows: planned
```

Unsupported platforms never silently succeed — a capability call on a non-tested
host returns `CAPABILITY_UNAVAILABLE`.

### Security limitations

Filesystem enforcement is **application-level**, not OS sandboxing. Traversal and
symlink escape are rejected by realpath + component-prefix containment; the
check→open TOCTOU window is accepted and documented, with a race-free `openat`
walk deferred as post-0.3.0 hardening.
