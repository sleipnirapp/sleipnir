# Native menus

Related: [system-tray.md](system-tray.md) (shares the `build_menu_shell` builder; tray activations
also arrive as `sleipnir:menu:activated` with `source: "tray-menu"`),
[capabilities.md](capabilities.md) (the `menu` grant group), [windows.md](windows.md) (menus mount
on windows), [events.md](events.md) (the typed event system menu activations ride),
[platform-support.md](platform-support.md) (per-platform states).

Sleipnir menus are declared as **data** — a tree of items — never as platform callbacks. Activating
an item does exactly one thing inside the runtime: it emits a typed
`sleipnir:menu:activated` event. A menu action can never invoke an arbitrary Odin procedure; the
application listens for the event and decides what to do. Platform handles stay private behind the
webview seam — the runtime holds only the model and an id index, never a GTK type.

## Data model

A menu is a `Menu` — an ordered list of top-level `Menu_Item`. For an in-window menubar the
top-level items are the bar entries (typically submenus like "File").

```odin
Menu :: struct {
	items: []Menu_Item,
}

Menu_Item :: struct {
	id:          string,
	label:       string,
	kind:        Menu_Item_Kind,
	enabled:     bool,
	checked:     bool,
	accelerator: string,      // optional "Ctrl+O"-style shortcut
	children:    []Menu_Item, // non-empty only for a submenu
}

Menu_Item_Kind :: enum {
	Action,    // fires an activation
	Separator, // non-interactive divider; may be anonymous
	Checkbox,  // carries a toggled `checked` state
	Submenu,   // nests further items via `children`
}
```

This enum is the **whole** supported set — Sleipnir does not attempt a universal desktop menu
abstraction. There is **no callback pointer anywhere in the model**: an item carries only its `id`,
and activation is delivered as a typed event keyed by that id.

`id` is required for every kind except `Separator`, which may be anonymous. `children` is non-empty
only for `Submenu`. `accelerator` is optional and validated (see below).

## Validation

`validate_menu(menu) -> Maybe(Command_Error)` walks the tree depth-first and returns `nil` on
success, or a structured error naming the first problem:

| Condition | Error code |
| --- | --- |
| Non-separator item with an empty `id` | `INVALID_MENU` |
| A `Submenu` with no children | `INVALID_MENU` |
| A non-submenu carrying children (incl. a separator with children) | `INVALID_MENU` |
| A repeated non-empty `id` anywhere in the tree | `DUPLICATE_MENU_ITEM` |
| A malformed `accelerator` | `UNSUPPORTED_ACCELERATOR` |

Separators may be **anonymous** (empty `id`) and are excluded from the uniqueness check.

An accelerator is a `Modifier+…+Key` form (e.g. `Ctrl+O`, `Ctrl+Shift+Q`, `F5`): the last token is
the key and must be non-empty; every earlier token must be a recognised modifier
(`Ctrl`/`Control`, `Shift`, `Alt`, `Super`, `Meta`, `Cmd`/`Command`). An unrecognised modifier or an
empty token fails at validation rather than being silently dropped on the platform. The check is
deterministic and platform-neutral; the Linux adapter maps the accepted modifiers onto GDK modifiers
when it wires the accelerator.

## Per-window registry and lifecycle

Installed menus live in an app-owned registry keyed by hosting window: `app.menus`
(a `map[string]^Installed_Menu`) guarded by `app.menu_mutex`. Installing a menu:

1. Validates the tree (any failure returns before state is touched).
2. Takes `menu_mutex`, and refuses if the runtime is shutting down
   (`state >= .Stopping` → `RUNTIME_SHUTTING_DOWN`).
3. Resolves the hosting window; an unknown target fails with `MENU_OPERATION_FAILED` before any
   state is replaced.
4. **Deep-clones** the model into app-owned storage and builds an **id index**
   (`map[string]^Menu_Item`, excluding anonymous separators) for O(1) mutation and lookup.
5. When a native window backs it, builds the in-window menubar through the seam; if that fails the
   fresh record is freed and `MENU_OPERATION_FAILED` is returned.
6. Replaces any existing menu on that window — the old record is freed and the new one inserted — so
   there is exactly one menu per window and nothing leaks.

An `Installed_Menu` records its `source` (carried into every activation event), its `window_id`
(`"main"` for the application menu), the cloned `root`, the `index`, and a stable per-menu
`activation` binding handed to the seam on every (re)build (`nil` in headless builds and tests, where
no window is opened).

Because the deep clone is app-owned, TypeScript state updates persist across native rebuilds. In a
headless app (no window opened) the menu is still stored and indexed — only the native mount is
skipped — so the model logic is fully testable.

**Native lifetime is correct-by-construction.** The seam owns every GTK widget it builds, and the
menubar is a *child* of its window, so destroying the window tears the menu down. The runtime never
destroys a native menu; it frees only its own Odin memory (the cloned model, the index, the window-id
string and the activation binding). Re-installing a window's menu just calls the seam again, which
swaps the menubar in place.

### Mutation

`set_menu_item` backs the three item setters (enabled / checked / label). It looks the id up across
all installed menus via each index, applies the change to the cloned model, and rebuilds the affected
menu's native menubar so the change shows — rebuild-on-change keeps the model the single source of
truth and avoids per-item native-handle bookkeeping. Errors:

| Condition | Error code |
| --- | --- |
| No menu installed at all | `MENU_NOT_FOUND` |
| The id matches no installed item | `MENU_ITEM_NOT_FOUND` |
| Runtime is shutting down | `RUNTIME_SHUTTING_DOWN` |

## The activation event

Activating any leaf emits a single typed event on the **existing** typed event system — the same
`__sleipnir_receive` channel and typed registry as the window and task events. There is no second
event system.

```
sleipnir:menu:activated
{
  menuId:   string,  // the hosting window id for a window/application menu
  itemId:   string,  // the activated item's id
  windowId: string,  // the same hosting window
  source:   string   // "application-menu" | "window-menu" | "tray-menu"
}
```

The reserved event name is `sleipnir:menu:activated`, registered by the runtime during built-in
registration (so its reserved `sleipnir:` name passes the namespace guard). The native activate
handler runs on the UI thread — menu activations already land there, so no marshalling is needed —
re-establishes an Odin context, and emits the event. Emitting this event is the **only** thing a menu
action does inside the runtime.

## TypeScript control surface and capabilities

The frontend drives menus through five reserved RPC commands under the `sleipnir:` namespace, all
gated by the `menu.manage` permission:

| Command | TS API | Effect |
| --- | --- | --- |
| `sleipnir:menu:set-application` | `setApplicationMenu(menu)` | Mounts on the **main** window; source `application-menu` |
| `sleipnir:menu:set-window` | `setWindowMenu(windowId, menu)` | Mounts on the named window; source `window-menu` |
| `sleipnir:menu:set-item-enabled` | `setItemEnabled(itemId, value)` | Enable/disable the item |
| `sleipnir:menu:set-item-checked` | `setItemChecked(itemId, value)` | Set a checkbox's state |
| `sleipnir:menu:set-item-label` | `setItemLabel(itemId, label)` | Replace the item's label |

Every one of these **mutates** menu state, so all five require `menu.manage`. A `menu.read`
permission is declared in the grant model (see [capabilities.md](capabilities.md)) but reserved for
the menu-inspection surface a later ticket exposes.

Each command is gated by `authorize()` **before any native work**, through the same
`dispatch()` → `authorize()` choke point as the generated TypeScript wrapper. A hand-typed raw invoke
of `sleipnir:menu:set-application` reaches the *same* gate and cannot bypass the permission check. The
handlers are thin: decode the request, map the wire `kind` string
(`"action"`/`"separator"`/`"checkbox"`/`"submenu"`) to the model enum, and delegate to the tested
runtime ops (`install_menu` / `set_menu_item`). No menu logic lives in the capability layer.

The `menu` capability group accepts only the `read` and `manage` fields; **unknown
`capabilities.menu` fields fail validation** (deny-by-default, strict allowed-key sets — see
[capabilities.md](capabilities.md)). **Static** menus declared in Odin need no grant; only
**frontend-driven** mutation consults `menu.manage`.

`setApplicationMenu` targets the implicit main window. A windowless app has no such window, so the op
fails with `MENU_OPERATION_FAILED` — never a crash.

### The six MENU_* error codes

- `INVALID_MENU` — the tree is not well-formed (empty id, empty submenu, illegal children).
- `DUPLICATE_MENU_ITEM` — a non-empty id repeats within a menu.
- `UNSUPPORTED_ACCELERATOR` — an accelerator is not a supported `Modifier+Key` form.
- `MENU_OPERATION_FAILED` — no window can host the menu, or the native build failed.
- `MENU_NOT_FOUND` — a mutation was attempted with no menu installed.
- `MENU_ITEM_NOT_FOUND` — a mutation named an id that no installed item carries.

## The Linux menu surface

The one dependable menu surface on Linux (GTK3 + Wayland) is the **in-window `GtkMenuBar`** packed
above a window's WebView. Both menu operations mount such a menubar and differ only in which window
hosts it and the source they report:

- `setApplicationMenu(menu)` → the **main** window's menubar; source `application-menu`.
- `setWindowMenu(windowId, menu)` → **that** window's menubar; source `window-menu`.

The seam builds the bar with `build_menu_shell`, which recursively populates a `GtkMenuShell`
(a menubar or a submenu): a `Submenu` builds a child `GtkMenu` and attaches it; an `Action` or
`Checkbox` becomes a (check) menu item wired to the runtime callback carrying the item's id; a
`Separator` becomes a divider. On first mount the seam reparents the WebView under a fresh vbox with
the menubar on top; a later call finds that vbox, destroys the previous menubar (freeing its per-leaf
bindings via their destroy-notify), and swaps the new one in place. There is no cross-boundary free
and no double-free.

This exact `build_menu_shell` machinery is what the **system tray** hands to `app_indicator_set_menu`
(see [system-tray.md](system-tray.md)) — the only difference between the two surfaces is the root
shell type. Tray activations flow through the same `sleipnir:menu:activated` event with
`source: "tray-menu"`.

### Out of scope: the global application menu bar

Sleipnir deliberately does **not** ship the global / shell-hosted application menu bar (the
macOS-style GMenu app-menu exported to a desktop-shell panel). GNOME removed it and it renders
inconsistently across desktops. The one supported surface is the in-window `GtkMenuBar` above.

## Platform support

On Linux the model, validation, per-window state, the activation event, the permission gate and the
config are **tested** with headless unit tests. The on-screen in-window menubar **render** is
exercised on a real display by the Tray Monitor reference app (it shares the same `build_menu_shell`
builder as the tray). macOS and Windows menus are **planned**. See
[platform-support.md](platform-support.md) for the platform-state vocabulary.
