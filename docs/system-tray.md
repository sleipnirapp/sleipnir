# System tray

Related: [menus.md](menus.md) (the shared menu model and activation event this reuses),
[capabilities.md](capabilities.md) (the `tray` permission group), [application-lifecycle.md](application-lifecycle.md)
(where the tray is created, mounted and destroyed), [platform-support.md](platform-support.md) (the
`libayatana-appindicator3` link line and platform states).

Sleipnir gives an application **one** system tray. It belongs to the **application**, not a window:
it can exist without any window, survives window destruction, and is torn down only by shutdown. Its
presence **never** changes the application lifetime policy — a running tray does not, by itself, keep
the app alive (see [application-lifecycle.md](application-lifecycle.md)).

There is **one tray per application** this release. A second install is refused with
`TRAY_ALREADY_EXISTS`.

## Model

The application declares its tray in `App_Config.tray` as a `Tray_Config`:

```odin
Tray_Config :: struct {
	id:      string,     // non-empty identity; also names the tray-menu activation surface
	icon:    Tray_Icon,  // embedded asset (preferred) or a static host path
	tooltip: string,     // the SNI accessible title (see "Tooltip" below)
	menu:    Menu,       // the ticket-10 menu model — the tray's interaction surface
	visible: bool,       // false starts the tray hidden (SNI passive), true active
}
```

The runtime **deep-clones** the config at `create()`, so the caller keeps ownership of its own
storage. `menu` reuses the shared menu model — a tray menu and a window menu share one contract.

### Icon (§16)

```odin
Tray_Icon :: union {
	Tray_Asset_Icon,  // { asset: string } — a key into the embedded archive, e.g. "/icons/tray.png"
	Tray_File_Icon,   // { path: string }  — an absolute host image path, static config ONLY
}
```

Embedded-asset icons are **preferred and portable**: the icon rides in the compiled-in archive, and
the generated contract records only its **asset key**, never a machine path. Because the SNI backend
takes an icon name or a filesystem path (not in-memory bytes), an asset icon is **materialised to a
temporary file** at native mount; that temp file lives for the tray's lifetime and is deleted on
destroy.

A `Tray_File_Icon` is a **static-config convenience** for a host image. It is **never** accepted from
the frontend — the TypeScript `setIcon` takes an **asset key only** — so a page can never point the
tray at an arbitrary host path and thereby bypass filesystem permissions.

### Inspection

`sleipnir.tray.get` returns `Tray_Info`, which carries **no native handle**:

```odin
Tray_Info :: struct {
	id:        string,
	tooltip:   string,
	visible:   bool,
	available: bool,  // did the backend actually show it? false ⇒ no StatusNotifier host (TRAY_UNAVAILABLE)
}
```

## Validation

- `validate_tray_icon` — a `Tray_Asset_Icon` needs a non-empty `asset`; a `Tray_File_Icon` needs a
  non-empty, **absolute** `path`. Both must use a supported extension — **`.png` or `.svg`** only
  (the two the SNI backend renders dependably); anything else fails with `INVALID_TRAY_ICON`. A union
  with no set variant is `INVALID_TRAY_ICON` ("the tray config has no icon"). Asset/file **existence**
  is checked later, at native mount (the archive is not present in headless builds); this is the pure,
  always-runnable shape check.
- `validate_tray_config` — requires a non-empty `id` (`INVALID_TRAY_CONFIG`), a valid icon
  (`INVALID_TRAY_ICON`), and a well-formed menu (the menu's own `MENU_*` code). The first problem is
  returned.

## Operations

All operations run on the **UI thread** (the tray/menu seam must be driven there). The mutating ops
are shutdown-guarded and require a live tray.

| Op | Behaviour | Errors |
| --- | --- | --- |
| `install_tray` | Validates, refuses a second tray, deep-clones the config into app-owned storage and indexes the menu. Stores the **model only**; the native tray is built later by `tray_mount_native`. Called by `create()` for the static config tray. | `INVALID_TRAY_CONFIG` / `INVALID_TRAY_ICON` / `MENU_*`; `TRAY_ALREADY_EXISTS`; `RUNTIME_SHUTTING_DOWN` |
| `get_tray` | Reads current facts (`Tray_Info`). `available` is false after an unavailable native mount. | `TRAY_NOT_FOUND` |
| `set_tray_tooltip` | Updates the model and, when mounted, the SNI title. | `TRAY_NOT_FOUND`; `RUNTIME_SHUTTING_DOWN` |
| `set_tray_icon` | Validates, updates the model, and — when mounted — re-materialises and applies the icon (old temp file removed). Frontend only ever supplies an asset icon. | `INVALID_TRAY_ICON`; `TRAY_NOT_FOUND`; `TRAY_OPERATION_FAILED` (native icon could not be resolved/applied); `RUNTIME_SHUTTING_DOWN` |
| `set_tray_visible` | Flips the SNI status (active/passive). | `TRAY_NOT_FOUND`; `RUNTIME_SHUTTING_DOWN` |
| `set_tray_menu` | Validates the tree, updates the model + id index, and — when mounted — rebuilds the native menu behind the seam. | `MENU_*`; `TRAY_NOT_FOUND`; `RUNTIME_SHUTTING_DOWN` |
| `destroy_tray` | Tears down the native handle, frees Odin memory, clears `app.tray`. Idempotent against a second frontend destroy (the second is `TRAY_NOT_FOUND`). | `TRAY_NOT_FOUND`; `RUNTIME_SHUTTING_DOWN` (the shutdown sequence destroys the tray itself) |

### Error codes

Seven `TRAY_*`-family codes appear across the surface:

- `INVALID_TRAY_CONFIG` — empty tray id.
- `INVALID_TRAY_ICON` — empty/missing source, unsupported format, non-absolute file path, or a
  missing embedded asset at mount.
- `TRAY_ALREADY_EXISTS` — a second install (one tray per application).
- `TRAY_NOT_FOUND` — no tray configured, or it was destroyed.
- `TRAY_UNAVAILABLE` — no StatusNotifier host on this desktop; the tray is not shown.
- `TRAY_OPERATION_FAILED` — a native icon could not be resolved/applied.
- `RUNTIME_SHUTTING_DOWN` — a mutating op during shutdown.

## Backend — StatusNotifierItem via `libayatana-appindicator3`

The Linux backend is **StatusNotifierItem (SNI)** implemented with `libayatana-appindicator3` (the
spike-09-locked choice). No GTK or AppIndicator type crosses the platform seam: the runtime hands the
backend plain values (an id, an icon name/path, a tooltip, a menu-node tree) and holds only an opaque
`Tray_Handle`.

The tray menu is an ordinary `GtkMenu` built by the **same `build_menu_shell`** machinery as the
in-window menubar (see [menus.md](menus.md)). `app_indicator_set_menu` serialises that menu over
`com.canonical.dbusmenu`, and item activations arrive on the GTK UI thread. A rebuild is a plain
re-attach — `app_indicator_set_menu` takes ownership of the new menu and releases the previous one.

### One event system, not two

A tray action **reuses the menu activation path**. `tray_mount_menu` wires every leaf to the shared
menu trampoline with source `.Tray_Menu`, so a tray click emits the same typed
**`sleipnir:menu:activated`** event as a window menu — with `source: "tray-menu"`. There is **no
second event system** for the tray. The tray id names the menu surface in that event.

### No click events

Sleipnir ships **no** `tray:clicked` / `tray:double-clicked` events. SNI gives no dependable icon-click
signal distinct from the menu opening, and Sleipnir does not fake one. **The tray's interaction
surface is its menu.**

### Tooltip

The tooltip maps to `app_indicator_set_title` — the SNI **accessible title**, the closest dependable
equivalent of a hover tooltip on StatusNotifierItem.

## Availability — honest degradation

A tray icon only shows where a StatusNotifier **host** runs (stock GNOME without the appindicator
extension, or a plain X session without a tray, has none). Before creating an indicator,
`tray_available()` does a **non-variadic GDBus probe**: it asks the session bus whether
`org.kde.StatusNotifierWatcher` has an owner. The `(s)` parameter for `GetNameOwner` is built with
`g_variant_new_string` + `g_variant_new_tuple`, not a format string. Any failure to reach the bus is
treated as **unavailable**.

When no host is found, `tray_mount_native` degrades honestly:

- `unavailable` is set on the tray, and `get().available` becomes `false` (`TRAY_UNAVAILABLE`);
- a clear line is logged:
  `[sleipnir] tray "…" not shown: no StatusNotifier host on this desktop (TRAY_UNAVAILABLE)`;
- **no fake tray is shown** and the app does not crash.

The same honest path covers an unresolvable icon or a failed indicator creation: `unavailable` is set,
a clear line is logged, no handle is created.

## Lifecycle — static creation only (§32)

The tray is **static application config**. There is **no** frontend `tray.create` command — the
frontend never mints a tray; it only inspects and mutates the one the application declared.

```text
create()   validate App_Config.tray → install_tray (model only, headless-testable)
run()      tray_mount_native on the UI thread (after the window / GTK exists):
             probe availability → resolve icon (materialise asset) → create indicator
             → mount menu → apply initial visibility
shutdown   the shutdown tray hook destroys the native handle and frees memory
```

Like the main window opening without a `window.create` grant, the runtime creates the configured
tray without any grant. A tray's existence never changes the application lifetime policy.

## Frontend control surface

The generated TypeScript namespace `sleipnir.tray.*` (`tray.ts`) maps to reserved `sleipnir:tray:*`
commands. A hand-typed command name reaches the **same `dispatch()` → `authorize()` choke point** as
the generated wrapper, so it cannot bypass the permission check.

| TS call | Reserved command | Permission |
| --- | --- | --- |
| `get` | `sleipnir:tray:get` | `tray.read` |
| `setTooltip` | `sleipnir:tray:set-tooltip` | `tray.manage` |
| `setIcon` | `sleipnir:tray:set-icon` | `tray.manage` |
| `setVisible` | `sleipnir:tray:set-visible` | `tray.manage` |
| `setMenu` | `sleipnir:tray:set-menu` | `tray.manage` |
| `destroy` | `sleipnir:tray:destroy` | `tray.manage` |

`tray.read` gates the inspector (`get`); `tray.manage` gates every mutation. The commands are
registered unconditionally but **deny-by-default** — `authorize()` refuses unless the build declared
the matching grant. Unknown fields under `capabilities.tray` fail validation. See
[capabilities.md](capabilities.md) for the `tray` group.

`setIcon` takes an **asset key** (`{ asset: string }`), never a host path — so no host filesystem path
crosses the bridge. The handlers are thin: decode, delegate to the tested runtime ops; no tray logic
lives in the capability layer.

## Build dependency

The tray adds one link dependency, `libayatana-appindicator3` (`ayatana-appindicator3-0.1` via
pkg-config), alongside WebKit/GTK. It is **always linked** as part of the runtime — threaded through
both the Makefile and the `sleipnir` CLI. `gtk-3` / `gobject` / `glib` / `gio` are already linked
(WebKit transitively); the availability probe re-imports gio/glib symbols file-scoped, resolved to the
one shared `.so`.

## Platform honesty

On Linux **with an SNI host present**, the following are exercised: the model, permission gate, state,
events, config and TypeScript surface (headless units), plus the **availability-positive path**, the
**on-screen render**, and **icon materialisation** — the last three first human-confirmed by the Tray
Monitor reference app.

The **host-absent** `TRAY_UNAVAILABLE` branch is "compiles but not runtime-tested" this release — it is
only runtime-verifiable on a host-less desktop, and none was available. The GTK3 Ayatana variant is
deprecated upstream (steering new code toward `libayatana-appindicator-glib`, which drops the
hand-it-a-`GtkMenu` convenience), but the whole GTK3 stack Sleipnir targets is in maintenance mode, so
staying on this variant for 0.4.0-alpha is consistent, not a new risk.

The **macOS** backend (0.5.0 ticket 12) is `NSStatusItem` / `NSStatusBar`: the status item is created with
a variable length, starts hidden (matching the SNI PASSIVE start), and shows its icon on the status
button. Its menu is an ordinary `NSMenu` built by the **same** `build_menu_into` machinery as the global
main menu, parameterised by the activation selector so a tray click routes to the tray callback (source
`tray-menu`) with no duplicated tree walk. The resident, window-less model runs on a windowless
`NSApplication` loop (`init_windowless` brings the app up as an Accessory app — a status-bar app with no
Dock icon; `run_windowless` finishes launching and pumps `NSEvent`s until `terminate_windowless` sets the
stop flag), which also keeps Carbon global-shortcut events and status-item menu tracking live. The system
status bar is always available in a GUI session, so the tray is `available` on macOS whenever one is
configured. **Windows is planned.** See [platform-support.md](platform-support.md) for the platform-state
vocabulary.
