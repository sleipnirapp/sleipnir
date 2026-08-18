# Changelog

All notable changes to Sleipnir are recorded here.

## [0.5.0-alpha] — Native Capability Library

This release turns the 0.4.0 capability *foundation* into a first-party native
**capability library**: one shared capability descriptor and a runtime availability model,
then nine native capabilities — safe external URLs, application directories, desktop
notifications, global shortcuts, file drag-and-drop, filesystem watchers, deep links, richer
window controls and richer dialogs (plus clipboard extensions) — each flowing through the same
`dispatch()` → `authorize()` gate, described by the deterministic contract and the generated
TypeScript, and cleaned up deterministically at shutdown. Linux is the tested platform; macOS
and Windows seams stay portable but unimplemented. See
[native-capabilities.md](docs/native-capabilities.md),
[capability-availability.md](docs/capability-availability.md) and
[platform-support.md](docs/platform-support.md).

### Added

- **Shared capability descriptor** — the `Capability_Entry` is confirmed as the one
  source of truth every capability registers through; registration, contract
  generation, TypeScript generation and inspection all read it, never a parallel
  metadata struct. A capability's stable public name (the dotted TypeScript path,
  `sleipnir:tray:get` → `tray.get`) is a pure projection of its reserved command
  (`capability_public_name`), so it is never stored redundantly and cannot drift.
  Registration now refuses a command that maps to no valid public name and two
  distinct commands that collide on one public name (`DUPLICATE_CAPABILITY_NAME`).
  See [native-capabilities.md](docs/native-capabilities.md).
- **Capability availability model** — a read-only availability axis distinct from
  permission: `Capability_Status{available, unavailable, unsupported, permission-denied}`
  computed from platform support, an optional runtime backend `probe`, and the grant —
  in that precedence, so an enabled grant never implies availability and an unsupported
  capability never silently succeeds. Exposed through two reserved, ungated
  introspection commands `sleipnir:runtime:get-capability` /
  `sleipnir:runtime:list-capabilities`, returning `CapabilityInfo { name, available,
  enabled, platform, status, reason }`. Wrapped in the SDK as
  `sleipnir.runtime.getCapability(name)` / `sleipnir.runtime.listCapabilities()`.
- **Safe external URLs** — `sleipnir.shell.openExternal(url)` opens a validated external
  URL with the operating system's default handler, and nothing more: no command
  execution, shell script, executable path, argument or environment injection. The OS
  opener (`xdg-open`) receives the URL as a separate `argv` element, so no shell ever
  interprets it. Deny-by-default (permission `shell.openExternal`, reserved command
  `sleipnir:shell:open-external`) and strictly validated through the same `authorize()`
  gate — a malformed URL, a missing/unsupported scheme, or shell-metacharacter input is
  rejected before the opener is ever reached, so a raw RPC cannot bypass validation.
  Allowed schemes default to `https`/`http`/`mailto` and may be extended (never narrowed)
  through `capabilities.shell.openExternal.schemes`; the effective allowlist is recorded
  in the contract's `urlSchemes` policy. New error codes `INVALID_URL`,
  `URL_SCHEME_DENIED`, `OPEN_EXTERNAL_FAILED`. This is the first capability through the
  shared descriptor and establishes the authoring pattern the remaining 0.5.0 capabilities
  follow — see [native-capabilities.md](docs/native-capabilities.md).
- **Global shortcuts** — `sleipnir.shortcuts.register({ id, accelerator })` /
  `unregister(id)` / `list()` register application-scoped global keyboard shortcuts that
  fire while the app is unfocused. Accelerators are normalised (`Shift+Ctrl+Space` and
  `Ctrl+Shift+Space` are one shortcut); ids are unique and accelerators cannot conflict.
  Activating a shortcut emits a single typed `sleipnir:shortcuts:activated` event
  (`{ id, accelerator }`) carrying the **effective** trigger the compositor bound — never
  arbitrary native code (prompt §4). Deny-by-default behind `shortcuts.manage`
  (register/unregister) and `shortcuts.read` (list), through the same `authorize()` gate.
  The Linux backend is the XDG `org.freedesktop.portal.GlobalShortcuts` portal (spike 04,
  zero new dependencies); where no portal backend, matching `.desktop`/app_id, or effective
  trigger is present, registration fails honestly with `SHORTCUT_UNAVAILABLE` — never a fake
  grab. Every registered shortcut is unbound and the portal session closed during the
  deterministic shutdown sequence. New error codes `SHORTCUT_ALREADY_REGISTERED`,
  `SHORTCUT_NOT_FOUND`, `SHORTCUT_CONFLICT`, `INVALID_ACCELERATOR`, `SHORTCUT_UNAVAILABLE`,
  `SHORTCUT_REGISTRATION_FAILED`.
- **Application directories** — `sleipnir.paths.getApplicationDirectories()` returns the app's
  logical directories `{ data, config, cache, resources }` as absolute paths (prompt §11).
  `data`/`config`/`cache` are the identifier-scoped `$APP_DATA`/`$APP_CONFIG`/`$APP_CACHE` roots
  under the XDG base directories (reused from the filesystem capability, not re-implemented);
  `resources` is the running executable's read-only directory. Obtaining a path grants **no**
  filesystem access — `paths.read` hands out the strings only, and reading or writing any of them
  still requires the scoped filesystem capability. No raw environment variables are exposed and a
  missing application identifier fails honestly with `CAPABILITY_UNAVAILABLE`, never a silent
  `$HOME` fallback. Deny-by-default (permission `paths.read`, reserved command
  `sleipnir:paths:get-application-directories`), through the same `authorize()` gate. No new error
  codes.
- **Filesystem watchers** — `sleipnir.fs.watch.start({ path, recursive?, events? })` / `get(id)` /
  `list()` / `stop(id)` observe a file or directory subtree and report changes as a typed
  `sleipnir:fs:watch:event` (`FileWatchEvent { watcherId, kind, path, oldPath? }`, `kind` one of
  `created`/`modified`/`removed`/`renamed`). This is the first **nested** capability namespace
  (`fs.watch.*`, from the four reserved `sleipnir:fs:watch:*` commands) and the first with a real
  background worker thread. The watched path is authorized against a new, separate
  `capabilities.filesystem.watch` scope list — the *same* realpath + component-prefix containment as
  read/write, so a watcher cannot escape its scope and a symlink out of the tree is `SYMLINK_ESCAPE`;
  watching is independent of read/write and grants change observation, never file contents. The Linux
  backend is inotify (stdlib `core:sys/linux`, **zero new dependencies**): one instance and one reader
  thread for the whole application, recursive watches add a watch per real subdirectory (symlinked dirs
  are not followed) and pick up new ones as they are created. The reader thread never touches the
  WebView — it delivers changes solely through the thread-safe event channel, broadcast to every window
  (watchers are application-scoped). Moves are correlated into a `renamed` (with `oldPath`); consecutive
  `modified` events are coalesced; the optional `events` filter narrows the reported kinds. Deny-by-
  default behind `filesystem.watch`, through the same `authorize()` gate. Every watcher and the reader
  thread are stopped and joined during the deterministic shutdown sequence — there are no persistent
  watchers. New error codes `WATCHER_NOT_FOUND`, `WATCHER_ALREADY_STOPPED`, `WATCHER_CREATION_FAILED`,
  `WATCH_PATH_NOT_ALLOWED`, `WATCH_LIMIT_REACHED`. See
  [native-capabilities.md](docs/native-capabilities.md) and [filesystem.md](docs/filesystem.md).
- **Deep links** — `sleipnir.deepLinks.getInitial()` resolves to the custom-scheme URL the app was
  launched with (or `null`), and `sleipnir.deepLinks.onOpen(handler)` subscribes to links that arrive
  while running as the reserved `sleipnir:deep-links:opened` event (`DeepLink { url, scheme }`). Schemes
  come only from `capabilities.deepLinks.schemes`; a link whose scheme is not declared is
  `DEEP_LINK_SCHEME_DENIED`, a malformed one `INVALID_DEEP_LINK`, and validation (pure, mirroring
  `shell.openExternal`) runs on every entry point including the `argv`-captured launch link. Declaring at
  least one scheme grants `deepLinks.read` (the list *is* the grant); `getInitial` is gated through the
  same `authorize()` choke point. The runtime never navigates on the app's behalf and never creates a
  window implicitly — it stores the launch link and broadcasts later links to every window; the frontend
  interprets the route. A link handed in during shutdown is `DEEP_LINK_UNAVAILABLE`. **Deep-link
  *reception* is validated and shipped; OS *scheme registration* (binding `myapp://` to the app) is a
  packaging concern documented for a future release, not claimed here** — every link funnels through one
  `accept_deep_link` string seam, so that later step adds only an OS adapter. New error codes
  `INVALID_DEEP_LINK`, `DEEP_LINK_SCHEME_DENIED`, `DEEP_LINK_UNAVAILABLE`. See
  [deep-links.md](docs/deep-links.md) and [native-capabilities.md](docs/native-capabilities.md).
- **Richer window controls** — the `sleipnir.window.*` namespace gains ten operations on the existing
  `window.read` / `window.manage` permissions (no new grant): `setTitle`, `getSize`, `setSize`,
  `minimize`, `maximize`, `restore` and `setResizable` ship on the tested GNOME/Wayland backend, each
  emitting the typed event it drives (`sleipnir:window:resized|minimized|maximized|restored`).
  `setSize` validates geometry before touching the toolkit (`INVALID_WINDOW_GEOMETRY`). Because the
  Wayland compositor owns window placement and stacking, `setPosition`, `getPosition` and
  `setAlwaysOnTop` return `WINDOW_OPERATION_UNAVAILABLE` rather than faking success — shipped
  present-but-unavailable so the typed surface is complete and the platform seam stays forward-portable;
  `sleipnir:window:moved` is omitted for the same reason. New error codes `INVALID_WINDOW_GEOMETRY`,
  `WINDOW_OPERATION_UNAVAILABLE`. See [windows.md](docs/windows.md) and
  [multiple-windows.md](docs/multiple-windows.md).
- **Clipboard extensions** — `sleipnir.clipboard.hasText()` reports whether the clipboard holds text
  *without* reading its contents (resolves to `{ hasText }`), and `sleipnir.clipboard.clear()` replaces
  the contents with empty text. Both are cleanly and deterministically supported on the tested
  Linux/WebKitGTK backend with no new dependencies (`gtk_clipboard_wait_is_text_available` /
  `gtk_clipboard_set_text("")`), so they ship rather than defer (prompt §12). They reuse the existing
  `clipboard.readText` / `clipboard.writeText` permissions respectively — `hasText` reveals strictly
  less than a read, and `clear` confers no authority beyond a write — so there is no new permission,
  config key, or error code. Richer clipboard formats (HTML, images, file lists) remain out of scope.
  See [native-capabilities.md](docs/native-capabilities.md).
- **Notifications** — `sleipnir.notifications.show({ title, body, icon? })` posts a desktop notification and
  `sleipnir.notifications.isAvailable()` reports whether the platform can deliver one, without posting.
  Deny-by-default behind a single `notifications.show` permission (reserved commands
  `sleipnir:notifications:show` / `sleipnir:notifications:is-available`), through the same `authorize()`
  gate. Activating a notification emits one typed `sleipnir:notifications:activated` event — never
  arbitrary native code. A malformed request, an invalid icon, or a platform that cannot deliver fails
  honestly (`INVALID_NOTIFICATION`, `INVALID_NOTIFICATION_ICON`, `NOTIFICATION_FAILED`,
  `NOTIFICATIONS_UNAVAILABLE`) rather than silently dropping the notification, and any temporary icon file
  is released deterministically. See [native-capabilities.md](docs/native-capabilities.md).
- **File drag & drop** — dropping files onto a WebView window emits the typed events
  `sleipnir:drag-drop:entered` / `:left` / `:dropped` (the last carrying the dropped paths). This surface
  is deliberately **event-driven, not command-driven**: the frontend invokes no native command, so there
  is no `capability()` entry and nothing on the `authorize()` invoke path. It is gated once, at window
  mount, by a deny-by-default `dragDrop.files` permission — with no grant the native drop target is never
  installed, so no event fires and no path is authorized. Each dropped path is minted a *temporary*
  filesystem read authorization through the same store the scoped filesystem capability uses, so a drop
  grants exactly the paths dropped and nothing wider; the number of paths per drop is capped
  (`MAX_DROP_FILES`) and a path that fails validation is rejected (`INVALID_DROPPED_PATH`,
  `DRAG_DROP_UNAVAILABLE`). Text/URL drops are deferred, documented as not-yet-implemented rather than
  faked. See [native-capabilities.md](docs/native-capabilities.md).
- **Richer dialogs** — the `sleipnir.dialog.*` namespace gains `message({ title, message, level })`, a modal
  informational alert with a single OK button, and `confirm({ title, message, confirmLabel? })`, which
  resolves to `{ confirmed }` — a cancellation is `confirmed: false`, **not** an error. Each is
  deny-by-default behind its own permission (`dialog.message` / `dialog.confirm`, reserved commands
  `sleipnir:dialog:message` / `sleipnir:dialog:confirm`), through the same `authorize()` gate, and ships on
  the tested Linux/WebKitGTK backend. The wire carries a message level and plain button captions, never a
  toolkit response id. See [dialogs.md](docs/dialogs.md).

- **Native Capability Showcase reference app** — a reference application (built entirely on the
  public SDK) that renders and exercises every capability end-to-end, the release-validation
  vehicle for this milestone. See [examples/capability-showcase](examples/capability-showcase).

### Changed

- The deterministic contract and the generated TypeScript additively describe every new
  capability, event, error code and permission, plus two new top-level policy lists
  (`urlSchemes`, `deepLinkSchemes`). No capability-specific generator code was added — every
  capability flows through the one shared descriptor.
- Version bumped **0.4.0-alpha → 0.5.0-alpha** from the single source of truth
  (`RUNTIME_VERSION`) and propagated to the CLI, the SDK package (`@sleipnir/runtime`) and its
  lockfile, the example configs, the generated contracts and TypeScript, the handshake, the
  `inspect` output and the docs. `PROTOCOL_VERSION` and the contract `schemaVersion` stay
  **1** — every 0.5.0 change is additive, so a 0.4.0 consumer that ignores unknown keys still
  reads the contract.

### Compatibility

- **No breaking changes.** Every 0.5.0 change is additive: new capabilities, permissions,
  TypeScript namespaces, events, error codes and the two policy lists. A 0.4.0-alpha
  application compiles and runs unchanged; the new capabilities are inert until their grants
  are declared in `sleipnir.json` (deny-by-default).

### Known limitations (Linux)

- **Global shortcuts on GNOME/Wayland may bind inactive.** The runtime does not yet export a
  Wayland parent-window handle at bind time and ships no installed matching `.desktop`, so the
  compositor commonly registers the shortcut without a trigger. The runtime reports this
  honestly as `SHORTCUT_UNAVAILABLE` — never a fake grab. On-screen activation while unfocused
  is a documented follow-up. See [global-shortcuts.md](docs/global-shortcuts.md) and
  [platform-support.md](docs/platform-support.md).
- **`window.setPosition` / `getPosition` / `setAlwaysOnTop` are unavailable on Wayland** (the
  compositor owns placement and stacking); they return `WINDOW_OPERATION_UNAVAILABLE` rather
  than silently no-op. See [window-controls.md](docs/window-controls.md).
- **Deep-link OS registration is documented, not shipped.** Reception of a launch URL (via
  `argv`) is implemented and tested; installing a `.desktop` scheme handler and second-instance
  forwarding are planned for a later release. See [deep-links.md](docs/deep-links.md).
- **`dragDrop.text` / URL drops** — only file drops ship this release; text and URL drops are
  documented as not-yet-implemented rather than faked.
- **macOS and Windows are not implemented.** Platform seams stay portable but unimplemented; no
  cross-platform support is claimed. See [platform-support.md](docs/platform-support.md).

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
