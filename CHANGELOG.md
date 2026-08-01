# Changelog

All notable changes to Sleipnir are recorded here.

## [0.4.0-alpha] — Resident Application Model

This release separates the lifetime of the **application** from the lifetime of any
individual **window**. The application becomes the root runtime object with an explicit
lifecycle state machine and a configurable lifetime policy; windows are managed through a
synchronized registry with their own status, events and close behavior. It adds native
menus and a system tray on Linux, extends the typed TypeScript surface with `window`,
`application`, `menu` and `tray` namespaces behind permission-gated capabilities, and
grows the deterministic contract to describe all of it. An existing single-window
`0.3.0-alpha` application runs unchanged — see [migration](docs/migration-0.3.0-to-0.4.0.md).

### Added

- **Explicit application lifecycle** — one state machine
  `Created → Starting → Running → Stopping → Stopped → Destroyed` (`lifecycle.odin`),
  a legal-transition table that fails clearly (`.Invalid_State`) on illegal edges, and
  the lifecycle vocabulary `create → configure → run → shutdown → destroy`. See
  [application-lifecycle.md](docs/application-lifecycle.md).
- **Lifetime policy & startup modes** — `Application_Lifetime{Exit_On_Last_Window_Close,
  Explicit_Exit}` and `Startup_Mode{Visible, Hidden, Minimized, Windowless}` in
  `App_Config` (immutable after `create()`); zero values reproduce 0.3.0-alpha behavior.
- **Exit reasons** — `Application_Exit_Reason` (Explicit_Request, Last_Window_Closed,
  Tray_Action, Menu_Action, Platform_Request, Runtime_Failure); the first accepted
  shutdown request wins and its reason is frozen; only `Runtime_Failure` implies a
  non-zero exit code.
- **Typed lifecycle events** — `sleipnir:application:starting|ready|stopping|stopped`
  (stopping/stopped carry the exit reason and code).
- **Window model & synchronized registry** — `Window_Config`, `Window_Status`
  (`Creating → Ready → Visible ⇄ Hidden → Closing → Destroyed`), and an app-owned,
  mutex-guarded registry that keeps native handles private. Eight-op Odin window API
  (create/get/list/show/hide/focus/close/destroy) with the distinct verbs close vs hide
  vs destroy, plus typed window events (created/ready/shown/hidden/focused/
  close-requested/closed/destroyed). See [windows.md](docs/windows.md).
- **Multi-window frontend runtime** — one shared run loop services every window; each
  window binds its own bridge so every invocation carries its originating window id;
  per-window route loading; Odin-side event targeting (`emit_to_window`,
  `emit_to_all_windows`); `window.current()`. See
  [multiple-windows.md](docs/multiple-windows.md).
- **Window & application TypeScript APIs** — `window` and `application` namespaces over
  ten reserved permission-gated capabilities (`window.read`/`window.manage`/
  `window.create`, `application.read`/`application.exit`), each denied by default and
  funnelled through the same `dispatch()`→`authorize()` gate as any invoke.
- **Native menus** — `Menu`/`Menu_Item` model (Action/Separator/Checkbox/Submenu),
  `validate_menu`, the `sleipnir:menu:activated` event (a menu action only emits — it
  never invokes arbitrary Odin), and a `menu` TypeScript namespace gated by
  `menu.manage`. The Linux surface is the in-window `GtkMenuBar` (`setApplicationMenu`
  on the main window, `setWindowMenu` per window). See [menus.md](docs/menus.md).
- **System tray** — an application-owned single tray (`Tray_Config`, asset- or
  file-icon), a Linux backend over `libayatana-appindicator3` (StatusNotifierItem) with
  honest degradation (`TRAY_UNAVAILABLE` and no fake tray when no host is present), the
  tray menu sharing the native menu machinery (activations flow through
  `sleipnir:menu:activated`, source `tray-menu`), and a `tray` TypeScript namespace gated
  by `tray.read`/`tray.manage`. Tray creation is static app-config only. See
  [system-tray.md](docs/system-tray.md).
- **Main-window hide-on-close** — `App_Config.main_window_close_behavior` (zero value
  `.Destroy` = 0.3.0-compatible; `.Hide` = the resident pattern).
- **Deterministic shutdown order** — the eight-step sequence is complete and tested: task
  workers are cancelled and joined before any state is freed, windows/tray/menus are torn
  down in a fixed order, temporary authorizations are revoked, a command that races into
  shutdown gets a structured `RUNTIME_SHUTTING_DOWN`, and every resource is released
  exactly once. See [shutdown.md](docs/shutdown.md).
- **Tray Monitor reference application** (`examples/tray-monitor/`) — the resident-model
  validation vehicle, built entirely on public APIs.

### Changed

- The lifecycle enum evolved from the 0.3.0 `Lifecycle` (added `Starting`; renamed
  `Closing/Closed` → `Stopping/Stopped` so the word "close" belongs to windows).
- The TypeScript SDK now **generates** the `window`, `application`, `menu` and `tray`
  namespaces from the contract; the previously hand-written modules were retired.
- The deterministic contract additively describes the application lifetime/startup, the
  static main window and tray, and the new capability/event/error entries.
- Version bumped **0.3.0-alpha → 0.4.0-alpha** from the single source of truth
  (`RUNTIME_VERSION`) and propagated to the SDK package, example configs, generated
  contracts and the handshake. `PROTOCOL_VERSION` and the contract `schemaVersion` stay
  **1** — every 0.4.0 change is additive, so a 0.3.0 consumer that ignores unknown keys
  still reads the contract.

### Compatibility

- **No breaking changes for a standard single-window 0.3.0-alpha application** — the
  additive zero-value defaults map an unmodified `create({title, …})` to a `main` window
  that is visible, destroys on close, participates in lifetime, and exits the app when it
  closes. The 0.3.0 frontend surface (`invoke`, `listen`, `dialog`, `clipboard`, `fs`,
  `tasks`, `events`, `commands`) is unchanged; `window`/`application`/`menu`/`tray` are
  net-new and opt-in behind capabilities. Full details in
  [migration-0.3.0-to-0.4.0.md](docs/migration-0.3.0-to-0.4.0.md).

### Platform support

- **Linux — tested** (WebKitGTK 4.1 / GTK 3, StatusNotifierItem host present). macOS and
  Windows remain **planned**: the platform seams stay portable but unimplemented, and no
  cross-platform support is claimed. See [platform-support.md](docs/platform-support.md).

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
