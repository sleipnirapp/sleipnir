# Research: what it takes to run Sleipnir on macOS

Resolves the README/`platform-support.md` statement that "Linux is the tested platform; macOS and
Windows seams stay portable but unimplemented." This note turns that into a sourced inventory of the
concrete changes needed to build and run Sleipnir on macOS, grounded in the actual source.

Scope note: this is a *reading* of the current tree (0.5.0-alpha), not a port. Every claim below cites a
repo `path:line` or a first-party external URL. Where an Odin binding's existence is uncertain it is
called out as an open question rather than asserted.

## Question & short answer

**What must change to run Sleipnir on macOS?** It is a **medium-to-large port, not a seam-fill** — but a
*first launching window* is a small, well-bounded slice. The architecture already anticipated macOS: the
native WebView is the cross-platform [`webview/webview`](https://github.com/webview/webview) C API (its
macOS `cocoa_webkit.hh` backend is already vendored —
`platform/webview/native/webview/include/webview/detail/backends/cocoa_webkit.hh`), the runtime already
computes a Darwin `PLATFORM` (`runtime/handshake.odin:46-47`) and every capability already carries a
per-OS `Platform_Support{linux, macos, windows}` availability field (`runtime/capabilities.odin:44-48`,
`330-338`). **However, none of it is wired for Darwin yet.** Concretely: (1) the runtime package does not
even compile on macOS because `runtime/watch_inotify.odin:7` unconditionally imports `core:sys/linux`;
(2) the entire `platform/` layer (webview core, dialogs, clipboard, tray, menu, drag-drop, notifications,
shortcuts) is hard-bound to GTK/GDK/GLib/GDBus/appindicator `system:` libraries with **no `when ODIN_OS`
guards** — the only `when ODIN_OS` in the whole runtime/platform/capabilities tree is
`runtime/handshake.odin`; (3) the build system (Makefile, `build_libwebview.sh`, and the CLI's
`link_flags_for`) is pkg-config/WebKitGTK-only and errors out on any non-Linux host
(`cmd/sleipnir/build.odin:246-249`); and (4) OS-facing conventions (XDG data/config/cache dirs,
`xdg-open`, `.desktop` deep-link registration) are Linux-specific. So: getting a window on screen with the
embedded frontend is a few days of work; **full capability parity is a per-capability Darwin
reimplementation** of roughly nine platform seams against Cocoa/WebKit/FSEvents/UNUserNotification/etc.

## Current state — how platform selection works today

**Odin compile-time OS switch.** Odin selects platform code with `when ODIN_OS == .Darwin { … }` (the
macOS arm), mirroring the existing `.Linux` arms. The tree uses this in exactly **one** place today:

- `runtime/handshake.odin:44-51` — sets the `PLATFORM` string constant (`"linux"` / `"macos"` /
  `"windows"` / `"unknown"`). The Darwin arm already exists and yields `PLATFORM == "macos"`.

Everything else that touches the OS is **unconditionally Linux**. Verified: `grep -rl "when ODIN_OS"`
over `runtime/ platform/ capabilities/` returns only `runtime/handshake.odin`.

**The availability model is already macOS-shaped (but declares nothing for macOS).**

- `runtime/capabilities.odin:37-48` — `Platform_State {Planned, Compiles, Tested}` and
  `Platform_Support {linux, macos, windows}`.
- `runtime/capabilities.odin:329-338` — `platform_tested()` returns `p.macos == .Tested` when
  `PLATFORM == "macos"`. Because every capability today registers `LINUX_TESTED` (e.g.
  `capabilities/paths/paths.odin:52-54`, `LINUX_TESTED :: Platform_Support{linux = .Tested}`), on a
  macOS build `p.macos == .Planned`, so `authorize()` returns `CAPABILITY_UNAVAILABLE` for *every*
  native capability (`runtime/capabilities.odin:311-317`). This is the honest degrade the docs promise
  (`docs/platform-support.md:52-57`) — a macOS build that *linked* would deny every capability rather
  than fake success. Each capability must flip its own `macos` state to `.Tested` only once a real
  Darwin backend exists.

**What is Linux-only, by area (with `file:line`):**

- **Build — native lib.** `platform/webview/native/build_libwebview.sh:13-37` hardcodes
  `PKG=webkit2gtk-4.1`, `CXX=g++`, `pkg-config --cflags webkit2gtk-4.1`, and compiles `lib.cc` as C++.
  The vendored `lib.cc` is just `#include <webview/webview.h>` (`platform/webview/native/lib.cc:7`), which
  is backend-agnostic — the script, not the source, is Linux-bound.
- **Build — Makefile.** `Makefile:7-30` — `WEBKIT_PKG := webkit2gtk-4.1`,
  `TRAY_PKG := ayatana-appindicator3-0.1`, `GTK_PKG := gtk+-3.0`, all link lines built from
  `pkg-config --libs … -lstdc++`.
- **Build — CLI.** `cmd/sleipnir/build.odin:27-33` defines `WEBKIT_PKG`/`TRAY_PKG` only
  `when ODIN_OS == .Linux`; `link_flags_for` (`cmd/sleipnir/build.odin:229-250`) has a Linux arm that
  shells `pkg-config` and an `else` arm that prints *"sleipnir build currently supports Linux/WebKitGTK
  build hosts only"* and returns failure. So `sleipnir build` refuses to run on macOS by design today.
- **Runtime — filesystem watch.** `runtime/watch_inotify.odin:7` imports `core:sys/linux` and uses
  `linux.inotify_init1` / `inotify_add_watch` (`:94`, `:200`). This file is `package sleipnir`, so its
  unconditional Linux import **prevents the entire runtime package from compiling on Darwin** — the
  single biggest blocker.
- **Platform seams — all GTK/GDBus, no Darwin arm** (each is `package webview`/`dialogs`/`clipboard`,
  unconditional `system:` imports):
  - `platform/webview/bindings.odin:84-87,221` — `system:webkit2gtk-4.1`, `gio-2.0`, `gobject-2.0`,
    `glib-2.0`, `gtk-3`. The window ops (`show`/`hide`/`focus`/`iconify`/`maximize`/`resize`/…,
    `:377-491`) call `gtk_*` directly, and the production `sleipnir://` asset scheme
    (`register_asset_scheme`, `:318-362`) is written against WebKitGTK's
    `webkit_web_context_register_uri_scheme`. Close interception (`on_close_request`, `:152-162`) hangs a
    GTK `delete-event` signal.
  - `platform/webview/tray.odin:34-36` — `system:ayatana-appindicator3`, plus GDBus probe.
  - `platform/webview/menu.odin:60-84` — `system:gtk-3` `GtkMenuBar`/`GtkMenu`.
  - `platform/webview/dragdrop.odin:93-102` — `system:gtk-3` drag-dest on the WebKit widget.
  - `platform/webview/notifications.odin:107` — `org.freedesktop.Notifications` over GDBus
    (`:5-13`, `47-56`).
  - `platform/webview/shortcuts.odin:110` — XDG `org.freedesktop.portal.GlobalShortcuts` over GDBus
    (`:5-61`).
  - `platform/dialogs/dialogs.odin:104-106,152` — `GtkFileChooserNative` over GTK/GLib/GObject.
  - `platform/clipboard/clipboard.odin:56-58` — GTK/GDK clipboard.
- **Capabilities — Linux OS conventions:**
  - `capabilities/filesystem/paths.odin:253-272` (`xdg_base`) — resolves `$APP_DATA/$APP_CONFIG/$APP_CACHE`
    from `XDG_*_HOME` and `$HOME/.local/share|.config|.cache`. This is the single source
    `paths.getApplicationDirectories` reuses (`capabilities/paths/paths.odin:80-98`), so both capabilities
    hand out Linux paths.
  - `capabilities/shell/shell.odin:130` — the external-URL opener execs `{"xdg-open", url}`.
  - `runtime/deeplinks.odin:138-145` — the only deep-link OS adapter reads the URL from `os.args[1:]`
    (the `.desktop` `Exec=… %u` convention), and `docs/deep-links.md:13-21` notes OS scheme registration
    needs an installed `.desktop`.

**What is already portable (no change needed):**

- The vendored webview C API and its macOS backend header
  (`platform/webview/native/webview/include/webview/detail/backends/cocoa_webkit.hh`; version 0.12,
  `.../webview/version.h:36-41`). The Odin binding surface (`platform/webview/bindings.odin:52-67`) is the
  backend-agnostic C API (`webview_create`/`run`/`navigate`/`bind`/`eval`/`dispatch`/…), so it does not
  change per-OS.
- The frontend (`frontend/`, Vite) and the SDK — no OS-specific code; `grep` for
  `linux|darwin|gtk|xdg|platform` in `frontend/vite.config.*`/`package.json` returns nothing.
- SQLite in the Notes example is `foreign import sqlite "system:sqlite3"`
  (`examples/notes/store/store.odin:68`) — resolvable on macOS (system libsqlite3 / Homebrew), no code
  change, only a link-flag path.

## Change inventory

Effort/risk are rough (S ≈ hours, M ≈ 1–3 days, L ≈ a week+), relative to a solo implementer already
fluent in Odin + the target platform API.

### A. Build system

| # | What exists now | What macOS needs | Effort / risk | Source |
|---|---|---|---|---|
| A1 | `build_libwebview.sh` compiles `lib.cc` with `g++ -DWEBVIEW_STATIC` + `pkg-config --cflags webkit2gtk-4.1` | Darwin branch: compile the same TU as Objective‑C++ (`clang++ -ObjC++` / `.mm`) with no pkg-config; the macOS backend needs the **WebKit** (and Cocoa) frameworks. Static `ar` archive step is unchanged. | M | `platform/webview/native/build_libwebview.sh:13-39`; webview macOS build = Cocoa+WebKit, link `-framework WebKit`, C++11 ([webview/webview README](https://github.com/webview/webview)) |
| A2 | CLI `link_flags_for` errors on non-Linux (`"…supports Linux/WebKitGTK build hosts only"`) | A `when ODIN_OS == .Darwin` arm returning `-framework WebKit -framework Cocoa` (+ per-app libs like `-lsqlite3`) instead of a pkg-config line; note `-lstdc++` becomes libc++ (drop it on mac). Keep `build.linkLibraries` but its Linux entries are pkg-config module names — need a Darwin mapping or a raw `-l`/`-framework` passthrough (deferred per `docs/platform-support.md:100`). | M | `cmd/sleipnir/build.odin:229-250`, `:27-33` |
| A3 | Makefile link vars are pkg-config/WebKitGTK/appindicator | Darwin variants (or a `$(UNAME)`/`ODIN_OS` switch) producing `-framework` flags; the `test`/`build`/`notes`/`dev-*` targets all consume these | M | `Makefile:7-30`, `50-88`, `133-188` |
| A4 | `RUNTIME_VERSION`/`PLATFORM` already Darwin-aware | none for the version machinery; `PLATFORM` already resolves `"macos"` | — | `runtime/handshake.odin:24,46-47` |

External facts: the webview macOS backend is Cocoa + WKWebView behind WebKit.framework, C++11, link
`-framework WebKit` ([webview/webview README](https://github.com/webview/webview)). Odin can produce and
link this: it ships `vendor:darwin/Foundation` and `core:sys/darwin/Foundation`, and links Cocoa via
`@require foreign import "system:Cocoa.framework"`
([pkg.odin-lang.org core/sys/darwin/Foundation](https://pkg.odin-lang.org/core/sys/darwin/Foundation/),
[Odin issue #1825](https://github.com/odin-lang/Odin/issues/1825)).

### B. Runtime compile blocker (do this first)

| # | What exists now | What macOS needs | Effort / risk | Source |
|---|---|---|---|---|
| B1 | `runtime/watch_inotify.odin` (`package sleipnir`) unconditionally imports `core:sys/linux` + inotify | Guard the whole file `when ODIN_OS == .Linux` and add a Darwin sibling behind the existing `Watch_Backend` seam (`runtime/watch.odin`). Darwin backend = **FSEvents** (recursive by design) or `kqueue`. Until then, a stub that reports `WATCHER_CREATION_FAILED`/unavailable keeps the runtime compiling. | S to make it compile; **M/L** for a real backend | `runtime/watch_inotify.odin:7,94,200`; seam at `runtime/watch.odin` |

This is the gating item: **the runtime package will not build on Darwin at all** until B1 is resolved,
which blocks every capability test and example.

### C. WebView core (the minimal launch path)

| # | What exists now | What macOS needs | Effort / risk | Source |
|---|---|---|---|---|
| C1 | Window open/title/size/navigate/bind/eval/run/dispatch via the webview C API | **Nothing at the Odin level** — the C API is cross-platform; these bind straight to the Cocoa backend once A1/A2 link it | S (verify only) | `platform/webview/bindings.odin:52-67`, `267-539` |
| C2 | `register_asset_scheme` serves `sleipnir://` via WebKitGTK `webkit_web_context_register_uri_scheme` + GLib streams | Darwin reimplementation using WKWebView's `WKURLSchemeHandler` (register a custom scheme handler on the `WKWebViewConfiguration`, answer with `WKURLSchemeTask`). This is the main *core* port item — embedded/production mode depends on it. Dev mode (`navigate` to `http://localhost:5173`) needs no scheme handler and works via C1. | **L** | `platform/webview/bindings.odin:318-362`; WKWebView `WKURLSchemeHandler` (Apple) |
| C3 | Window controls `show/hide/focus/iconify/deiconify/maximize/unmaximize/resize/get_size/set_resizable` call `gtk_*` on the `GtkWindow*` (`UI_WINDOW` handle) | Darwin arms operating on the `NSWindow*` from `webview_get_native_handle(UI_WINDOW)` (`orderFront:`/`orderOut:`/`makeKeyAndOrderFront:`/`miniaturize:`/`deminiaturize:`/`zoom:`/`setContentSize:`/`styleMask` resizable). Behind the same Odin procedures, so the runtime is unchanged. | M | `platform/webview/bindings.odin:216-243`, `377-491` |
| C4 | Close interception hangs a GTK `delete-event` signal to veto destroy | Darwin equivalent: `NSWindowDelegate windowShouldClose:` returning `NO` to keep the runtime in control of close behavior | M | `platform/webview/bindings.odin:145-195` |
| C5 | Windowless run loop iterates the GLib `GMainContext` | Darwin windowless loop drives the `NSApplication`/`CFRunLoop`; only needed for the tray/resident (0.4.0) path, not a first window | M | `platform/webview/bindings.odin:198-214`, `541-586` |

### D. Native capability seams (parity work — each a separate Darwin backend)

Each already degrades honestly to `*_UNAVAILABLE` on a platform that isn't `.Tested`
(`docs/platform-support.md:33-43`), so these can land incrementally; each flips its capability's
`Platform_Support.macos` to `.Tested` only when its Darwin backend is real.

| Capability | Linux backend (now) | macOS equivalent to build | Effort / risk | Source |
|---|---|---|---|---|
| Application directories (`paths.*`) + fs `$APP_*` roots | XDG `$HOME/.local/share`, `.config`, `.cache` | `~/Library/Application Support/<id>` (data & config), `~/Library/Caches/<id>` (cache); `resources` (exe dir) is already portable | M | `capabilities/filesystem/paths.odin:253-272`; `capabilities/paths/paths.odin:80-119`. Apple File System Programming Guide (Library dirs) |
| Safe external URLs (`shell.openExternal`) | execs `xdg-open` | exec `/usr/bin/open` with the URL as a separate argv element (same no-shell safety) | S | `capabilities/shell/shell.odin:124-133` |
| Notifications (`notifications.*`) | `org.freedesktop.Notifications` over GDBus | `UNUserNotificationCenter` (UserNotifications.framework); action/close callbacks map onto its delegate. (Requires a bundled `.app` w/ bundle id.) | L | `platform/webview/notifications.odin:5-13,107` |
| Global shortcuts (`shortcuts.*`) | XDG GlobalShortcuts portal | Carbon `RegisterEventHotKey` or a `CGEventTap`/`NSEvent` global monitor (input-monitoring permission) | L | `platform/webview/shortcuts.odin:5-61,110` |
| Drag-and-drop (`sleipnir:drag-drop:*`) | GTK drag-dest on the WebKit widget | `NSDraggingDestination` on the `WKWebView`/content view (`registerForDraggedTypes:` with file URLs) | M/L | `platform/webview/dragdrop.odin:5-12,93-102` |
| Richer dialogs (`dialog.message`/`confirm`; open/save) | `GtkFileChooserNative` / GTK dialogs | `NSAlert` (message/confirm), `NSOpenPanel`/`NSSavePanel` (open/save) | M | `platform/dialogs/dialogs.odin:104-152` |
| Clipboard (`clipboard.*`) | GTK/GDK clipboard | `NSPasteboard` (`generalPasteboard`, `stringForType:`/`setString:forType:`) | S/M | `platform/clipboard/clipboard.odin:56-58` |
| Native menus | in-window `GtkMenuBar` packed above the WebView | `NSMenu`/`NSMenuItem` as the app's main menu bar (macOS menus are global, not in-window — a UX difference to reconcile) | M/L | `platform/webview/menu.odin:60-84,142-201` |
| System tray | `libayatana-appindicator3` + com.canonical.dbusmenu | `NSStatusItem`/`NSStatusBar` with an `NSMenu` | M | `platform/webview/tray.odin:34-36` |
| Deep links (`deepLinks.*`) | reads `os.args[1:]` (`.desktop` `%u`); OS registration is a documented follow-up | macOS delivers URLs via Apple Events / `application:openURLs:`, not argv — needs an `NSApplicationDelegate` adapter and `CFBundleURLTypes` in `Info.plist`. Registration already "planned" on Linux too. | M/L | `runtime/deeplinks.odin:138-145`; `docs/deep-links.md:13-21` |
| Window placement (`setPosition`/`getPosition`/`setAlwaysOnTop`) | present, `UNAVAILABLE` on Wayland (compositor owns placement) | macOS *can* place windows (`NSWindow setFrameOrigin:`, `level`), so macOS could move this from unavailable→tested | M | `docs/platform-support.md:38` |

### E. Packaging / tooling

| # | What exists now | What macOS needs | Effort / risk | Source |
|---|---|---|---|---|
| E1 | CLI emits a bare executable into `outputDir` | Notifications/deep-links (and code signing) require a `.app` bundle with `Info.plist` (bundle id, `CFBundleURLTypes`); no bundling step exists today | M/L | `cmd/sleipnir/build.odin:104-130` |
| E2 | Frontend (Vite) + SDK | none — portable | — | `frontend/` (no OS refs) |
| E3 | `examples/capability-showcase`, `tray-monitor`, `notes` are validated "on a real display" on Linux | macOS analogs of the on-screen validation once seams land; `notes` links `system:sqlite3` (fine on mac) | S–M | `docs/platform-support.md:20-22`; `examples/notes/store/store.odin:68` |

## Ordering / suggested approach

**Phase 0 — make it compile (unblocks everything).**
1. B1: guard `runtime/watch_inotify.odin` with `when ODIN_OS == .Linux` and add a Darwin
   stub/`Watch_Backend` that reports unavailable. Without this nothing in `package sleipnir` builds on
   macOS.
2. Split each `platform/` seam into `*_linux.odin` (guarded/renamed with the existing GTK bodies) and a
   `*_darwin.odin` stub that satisfies the same Odin procedures. The seams are already clean — no GTK type
   crosses them (`platform/webview/bindings.odin:6-8`) — so this is mechanical.

**Phase 1 — a first launching macOS window (dev mode).**
3. A1 + A2/A3: build `libwebview.a` with the Cocoa backend and link `-framework WebKit -framework Cocoa`.
4. C1 (verify the C API binds) + C3/C4 (`NSWindow` controls + `NSWindowDelegate` close). Run
   `examples/hello` against the Vite dev server (`navigate` → `http://localhost:5173`), which needs **no**
   custom scheme handler. This is the smallest end-to-end proof and mirrors the Linux spike in
   `docs/research/webview-library.md`.

**Phase 2 — embedded/production single binary.**
5. C2: `WKURLSchemeHandler` for `sleipnir://`. Now `sleipnir build` produces a standalone macOS binary.
6. D-paths + D-shell: `~/Library/...` resolution and `open` — cheap, high-value, unblock
   `paths`/`shell`/scoped-fs on macOS.

**Phase 3 — capability parity (incremental, each flips its own `macos = .Tested`).**
7. Clipboard, dialogs (S/M) → notifications, tray, menus, drag-drop (M/L) → shortcuts, deep links,
   FSEvents watcher (L). Order by effort/value; each is independently shippable thanks to the honest
   availability model.

**Phase 4 — packaging.** E1: `.app` bundling + `Info.plist` (prerequisite for deep-link URL types and
notifications), code signing/notarization if distributed.

Minimal path to "runs on Mac" = Phase 0 + Phase 1 (window on screen, dev mode). Minimal path to a
distributable single-file app = through Phase 2. Full parity = Phase 3–4.

## Open questions / unknowns

- **Odin ↔ Cocoa ergonomics.** Odin *does* ship Darwin/Foundation bindings and Cocoa linkage
  ([core/sys/darwin/Foundation](https://pkg.odin-lang.org/core/sys/darwin/Foundation/)), but how much
  AppKit surface (`NSWindow`, `NSStatusItem`, `NSMenu`, `NSPasteboard`, `NSOpenPanel`,
  `UNUserNotificationCenter`, `WKURLSchemeHandler`) is covered by `vendor:darwin`/`core:sys/darwin` vs.
  needs hand-written `foreign` / `intrinsics.objc_send` bindings is **not verified here**. Community
  bindings exist ([darwodin](https://github.com/harold-b/darwodin)) but adopting a third-party binding set
  conflicts with AGENTS.md's "smallest dependency surface." Likely a mix: thin hand-rolled objc-msgSend
  bindings behind each seam, matching how the Linux side hand-binds GTK symbols.
- **FSEvents in Odin stdlib.** Whether `core:sys/darwin` exposes FSEvents/kqueue, or these need custom
  bindings, is unconfirmed — flagged as the main unknown for the `fs.watch` Darwin backend (B1).
- **`webview_get_native_handle` on Cocoa.** The Linux code assumes `UI_WINDOW` → `GtkWindow*` and
  `BROWSER_CONTROLLER` → the WebKit view (`platform/webview/bindings.odin:69-73,319`). The macOS backend
  returns `NSWindow*` / `WKWebView*` for the same selectors, but this should be confirmed against the
  vendored `cocoa_webkit.hh` before relying on it for C2/C3.
- **Custom-scheme handler timing.** On WebKitGTK the scheme is registered on the existing
  `WebKitWebContext` *after* `webview_create` (`platform/webview/bindings.odin:311-317`). WKWebView
  requires the `WKURLSchemeHandler` to be set on the `WKWebViewConfiguration` **before** the `WKWebView`
  is created — the vendored lib creates the view internally, so whether webview 0.12 exposes a hook to
  register a scheme handler pre-creation (or whether the asset scheme must be served differently, e.g.
  `loadFileURL:`/a loopback server) is an open design question for C2.
- **Menu placement UX.** Linux packs a `GtkMenuBar` inside the window; macOS menus are a single global
  menu bar owned by the app. The runtime's menu model (application-menu vs window-menu, per
  `runtime/menu.odin`) will need a macOS mapping decision, not just a binding.
- **`build.linkLibraries` semantics.** These are pkg-config module names on Linux
  (`config/config.odin:48`); macOS has no pkg-config for system frameworks. The Darwin story
  (framework names? a mapping table? raw passthrough?) is undesigned — the docs already defer a raw
  passthrough (`docs/platform-support.md:100`).
</content>
