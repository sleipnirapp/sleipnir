# Platform support, versioning & CLI build


## Platform states

Use exactly three states; never claim support that isn't runtime-tested. State is per-capability, so a
platform can be partially tested. The macOS port (0.5.0) is now complete: every native capability seam has
a Cocoa/WebKit backend and reports `macos = .Tested`, with the same honest `*_UNAVAILABLE` degrade as Linux
where a runtime prerequisite is absent (e.g. an unbundled binary for notifications, or an OS-refused hotkey).

```text
Linux:   tested
macOS:   tested (0.5.0 port — Cocoa/WKWebView across every capability seam)
Windows: planned
```

**Linux is the tested platform for the whole 0.5.0-alpha surface:** the application lifecycle and
lifetime policy, the window registry and its lifecycle/events, the multi-window frontend runtime,
native dialogs, clipboard and scoped filesystem, background tasks, native menus (in-window
`GtkMenuBar`), the system tray (StatusNotifierItem via `libayatana-appindicator3`) and the whole
0.5.0 **native capability library** (below). The system tray requires a StatusNotifierItem host;
where none is present it degrades honestly to `TRAY_UNAVAILABLE` and shows no fake tray (see
[system-tray.md](system-tray.md)). The on-screen render of windows, menus and the tray is validated
by the `examples/tray-monitor` reference app, and the whole capability library by the
`examples/capability-showcase` reference app, on a real display.

### Native capability availability (Linux)

Availability is distinct from permission and is computed at runtime (see
[capability-availability.md](capability-availability.md)). Every capability degrades **honestly** —
where the platform cannot deliver it, the runtime reports `*_UNAVAILABLE` and never fakes success.
On the tested GNOME 50 / Wayland target:

| Capability | Linux state | Honest degradation |
| --- | --- | --- |
| Safe external URLs (`shell.openExternal`) | tested | `OPEN_EXTERNAL_FAILED` if no opener ([external-urls.md](external-urls.md)) |
| Application directories (`paths.*`) | tested | `CAPABILITY_UNAVAILABLE` if no identifier ([application-directories.md](application-directories.md)) |
| Desktop notifications (`notifications.*`) | tested | `NOTIFICATIONS_UNAVAILABLE` if no daemon ([notifications.md](notifications.md)) |
| Filesystem watchers (`fs.watch.*`) | tested | scope-checked; `WATCHER_CREATION_FAILED` at the seam ([filesystem-watchers.md](filesystem-watchers.md)) |
| Richer window controls (`window.setTitle`/`setSize`/`minimize`/`maximize`/`restore`/`setResizable`) | tested | `WINDOW_OPERATION_FAILED` at the seam ([window-controls.md](window-controls.md)) |
| Window placement/stacking (`window.setPosition`/`getPosition`/`setAlwaysOnTop`) | present, unavailable on Wayland | `WINDOW_OPERATION_UNAVAILABLE` (compositor owns placement) |
| Richer dialogs (`dialog.message`/`confirm`) | tested | `DIALOG_FAILED` at the seam ([dialogs.md](dialogs.md)) |
| Clipboard (`clipboard.readText`/`writeText`/`hasText`/`clear`) | tested | `CLIPBOARD_READ_FAILED`/`CLIPBOARD_WRITE_FAILED` |
| File drag-and-drop (`sleipnir:drag-drop:*`) | tested | `DRAG_DROP_UNAVAILABLE` if the drop target cannot install ([drag-and-drop.md](drag-and-drop.md)) |
| Deep links (`deepLinks.*`) | reception tested; OS scheme registration planned | `DEEP_LINK_UNAVAILABLE` after shutdown ([deep-links.md](deep-links.md)) |
| Global shortcuts (`shortcuts.*`) | backend tested; on-screen unfocused activation not yet validated on GNOME/Wayland | `SHORTCUT_UNAVAILABLE`, never a fake grab ([global-shortcuts.md](global-shortcuts.md)) |

**Global shortcuts** deserve a specific note: the XDG GlobalShortcuts portal backend is proven, but
the runtime does not yet export a Wayland parent-window handle at bind time and ships no installed
matching `.desktop`, so on GNOME/Wayland the compositor commonly binds the shortcut inactive. That is
surfaced as `SHORTCUT_UNAVAILABLE` — the honest state — and firing a shortcut on-screen while the app
is unfocused is a documented follow-up, not a shipped-and-validated behaviour this release.

### macOS (0.5.0 port — complete)

The macOS backend is Cocoa + WKWebView, behind the same platform seams as Linux. The Odin↔AppKit
**binding approach** (chosen in ticket 03, reused by every later capability ticket): Odin's standard
library already binds a broad AppKit surface in `core:sys/darwin/Foundation` (NSWindow, NSApplication,
NSMenu, NSPasteboard, NSOpenPanel/NSSavePanel, NSScreen, plus the Objective-C runtime and a
`WindowDelegate` builder), and Odin has first-class Objective-C interop via `intrinsics.objc_send`. So a
Darwin seam calls the bound `NS.*` procedures where they exist and drops to
`intrinsics.objc_send(Ret, obj, "selector:", args…)` for the few methods Odin has not bound — mirroring how
the Linux side hand-binds the GTK symbols it needs, and keeping the smallest dependency surface (no
third-party binding set). No AppKit type crosses a public seam; the native window handle comes from
`webview_get_native_handle` (an `NSWindow*` / `WKWebView*`). See
`platform/webview/bindings_darwin.odin` for the reference pattern (window controls + an `NSWindowDelegate`
`windowShouldClose:` close-veto).

**Build / link:** the vendored webview compiles its Cocoa/WKWebView backend as Objective-C++ (no
pkg-config); binaries link `-framework WebKit -framework Cocoa` and libc++ (the macOS analog of Linux's
`-lstdc++`). `build.linkLibraries` entries map to plain `-l<name>` flags on macOS (e.g. `"sqlite3"` →
`-lsqlite3`); a `-framework`/multi-library mapping is a documented follow-up.

**Bundling (ticket 04):** on macOS `sleipnir build` emits a `.app` bundle
(`<ProductName>.app/Contents/{MacOS/<exe>, Info.plist, Resources/}`) rather than a bare executable — the
structure the OS requires for notifications and deep-link URL types, and the anchor for later signing. The
`Info.plist` carries the bundle id, name and version from `sleipnir.json` and a `CFBundleURLTypes` entry
for every declared `capabilities.deepLinks.schemes` scheme (ticket 15 delivery relies on it). Code signing
and notarization are a documented follow-up, out of scope for this release.

| Area | macOS state | Notes |
| --- | --- | --- |
| Compile + toolchain (whole Odin tree, `sleipnir build`) | tested | ticket 01/02 |
| Window controls (`show`/`hide`/`focus`/`minimize`/`maximize`/`restore`/`setSize`/`getSize`/`setResizable`) | tested | drive the `NSWindow` (ticket 03) |
| Window placement (`setPosition`/`getPosition`/`setAlwaysOnTop`) | tested | supported on macOS (unlike Wayland) — Cocoa screen coordinates (ticket 03) |
| Native close interception + application lifecycle | tested | `NSWindowDelegate windowShouldClose:` veto; clean shutdown (ticket 03) |
| `sleipnir://` embedded asset scheme | tested | WKWebView `WKURLSchemeHandler`, registered on the configuration at view-creation via a minimal vendored-backend hook; resolver serves bytes + content type and 404s misses (ticket 05) |
| Application directories (`paths.*`) + `$APP_*` roots | tested | `~/Library/Application Support/<id>` (data, config), `~/Library/Caches/<id>` (cache) (ticket 06) |
| Safe external URLs (`shell.openExternal`) | tested | opens via `/usr/bin/open` with the URL as a separate argv element (ticket 06) |
| Clipboard (`clipboard.readText`/`writeText`/`hasText`/`clear`) | tested | NSPasteboard general pasteboard (ticket 07) |
| Richer dialogs (`dialog.message`/`confirm`; open/save/directory) | tested | NSAlert + NSOpenPanel/NSSavePanel, app-modal (ticket 08) |
| Native menus (`menu.*`) | tested | global NSMenu main menu bar (NSApp.mainMenu), not an in-window bar (ticket 11) |
| Filesystem watchers (`fs.watch.*`) | tested | FSEvents, recursive by design; rename degrades to remove+create, best-effort (ticket 09) |
| File drag-and-drop (`sleipnir:drag-drop:*`) | tested | `NSDraggingDestination` on the WKWebView (per-instance subclass); file-URL drops only (ticket 10) |
| Global shortcuts (`shortcuts.*`) | tested | Carbon `RegisterEventHotKey` — application-scoped, fires unfocused, no accessibility permission; `SHORTCUT_REGISTRATION_FAILED` if the OS refuses the combo (ticket 13) |
| System tray (`tray.*`) + windowless resident model | tested | NSStatusItem/NSStatusBar + a windowless NSApplication/CFRunLoop loop; menu shares the NSMenu builder (ticket 12) |
| Deep links (`deepLinks.*`) | tested | Apple Event (`GURL`) OS adapter delivers cold + warm URLs; `CFBundleURLTypes` in the bundle declares the schemes (tickets 04/15) |
| Desktop notifications (`notifications.*`) | tested | UNUserNotificationCenter; needs a `.app` bundle + bundle id (ticket 04) and authorization — both gated honestly to `NOTIFICATIONS_UNAVAILABLE` (ticket 14) |

Requirements (prompt §27): Linux native-capability implementations must run; Linux dialogs, clipboard,
and filesystem scopes must be **runtime-tested**; dev mode and embedded production mode must work;
the generated TS API must work in the reference apps; unsupported platforms must **not** silently
succeed (`CAPABILITY_UNAVAILABLE` — see [error-model.md](error-model.md)); no unverified claims. The
platform seam stays macOS/Windows-ready but unimplemented — a **spec statement**, not build work this
release. `platforms` availability appears per-capability in the contract and in `inspect` output (see
[application-contract.md](application-contract.md)).

## Versioning (X4)

### Single source + propagation

`RUNTIME_VERSION` (`runtime/handshake.odin:24`) is the **single authoritative source**, currently
**`"0.5.0-alpha"`**. There is no generated/derived version machinery (the mirror surface is tiny and
Odin/npm live in different toolchains); symbol-following consumers auto-track, and the few string
mirrors are hand-carried on each bump:

- 2 golden-JSON handshake test strings: `runtime/handshake_test.odin`, `tests/handshake_test.odin`
  (these fail otherwise — the intended catch).
- SDK `package.json` version (`frontend/packages/runtime/package.json`) + its `package-lock.json`
  mirror.
- Example/reference-app `sleipnir.json` versions (`examples/notes`, `examples/tray-monitor`,
  `examples/capability-showcase`, and the repo-root `sleipnir.json` hello config) — these are
  *application* versions that happen to track the framework in-repo.
- Regenerated, never hand-edited: the generated contract JSON (`sleipnir generate <app>` embeds
  `runtimeVersion` from `RUNTIME_VERSION` and the app version from its `sleipnir.json`). The
  `runtime-slice` and `generate --check` drift guards fail if a committed artifact is stale.

**`PROTOCOL_VERSION` stays `1`** (`runtime/protocol.odin`) and the contract `schemaVersion` stays `1`
— every 0.5.0-alpha change is **additive** (new capability/event/error/permission entries plus the
two top-level policy lists `urlSchemes` and `deepLinkSchemes`), so a 0.4.0 consumer that ignores
unknown keys still reads the contract. Don't bump the protocol or schema merely because the framework
version changes.

**Left untouched** (documented choices, not oversights): `config/config_test.odin` `0.1.0` is fixture
data; `frontend/**/package.json` `0.0.0` scaffolds are private, never published.

## CLI build-gap fix (X3)

Today the CLI can't build a capability app: link flags are **WebKit-only**, the `generated/` location
is fixed at `../generated`, and Notes builds via bespoke Makefile targets (it links GTK + sqlite3).
Two config-declared inputs fix it — no build-graph engine, no source scanning, no plugin system.

### (a) Native libs → config-declared `build.linkLibraries`

An optional array of **pkg-config module names** (e.g. `["gtk+-3.0", "sqlite3"]`). The CLI always
links the base `webkit2gtk-4.1 -lstdc++` and appends `pkg-config --libs <declared…>`. A faithful port
of the Makefile's `NOTES_LDFLAGS`; `link_flags()` (`cmd/sleipnir/build.odin:207`) stays a pure,
unit-testable pkg-config call; deny-by-default (an app links only what it declares). Module names only
for now — a raw-`-l` passthrough is deferred until an app needs a lib with no `.pc` file.

Lands in `Build_Config` + its strict allowed-key set (`config/config.odin:196-206`) — the **same
schema bump** as X1's `capabilities` block (see [capabilities.md](capabilities.md)).

### (b) `generated/` location → an Odin named collection

Change the runtime import `import "../generated"` (`runtime/window.odin:6`) to a **named collection**;
the CLI passes `-collection:generated=<project_dir>/generated` on every `odin build`/`odin run`,
writing each app's archive **beside its own config**. This removes the fixed-`../generated` coupling
and lets an app live in its own directory with **no repo-root clobbering** when apps coexist. It is
also the substrate the `generate`-mode build and the [config grants embed](capabilities.md) ride.

**Accepted cost (document it):** touches one runtime import line, and **every non-CLI build path must
also pass the flag** — the Makefile `build`/`notes`/`dev-app`/`test` targets and `odin check
generated`; a bare `odin build examples/hello` without the collection flag stops compiling.

### Consequence for Notes

Notes now **builds through the CLI** (retiring the bespoke `make notes` targets); the per-app
`generated/` is what lets it build from `examples/notes/`. Same link-flag + collection substrate
serves the headless `-define:SLEIPNIR_MODE=generate` build
([application-contract.md](application-contract.md)).
