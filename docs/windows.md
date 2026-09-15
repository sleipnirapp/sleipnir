# Window model & per-window lifecycle

Related: [multiple-windows.md](multiple-windows.md) (TS/frontend window control + event
targeting), [application-lifecycle.md](application-lifecycle.md) (exit policy, shutdown),
[menus.md](menus.md) (window/app menus), [events.md](events.md) (the typed event channel these
ride).

0.4.0 makes the **window** a first-class, handle-independent model, separate from the lifetime of
the **application**. A window's `Closing`/`Destroyed` are its own vocabulary, distinct from the
application state machine. This doc covers the Odin runtime side: the config, the state machine, the
application-owned registry, the eight-op window API, and the typed window events. The
TypeScript/frontend surface and cross-window event targeting live in
[multiple-windows.md](multiple-windows.md).

**Linux (GTK3 / WebKitGTK) is the tested platform.** Only fields and events reliably observable on
that backend are modelled — nothing is added merely to imitate other frameworks (AGENTS.md).

## `Window_Config` — the public, handle-independent config

```odin
Window_Config :: struct {
    id:                       string,                // app-scoped stable id; unique within one app
    title:                    string,
    width:                    int,
    height:                   int,
    visible:                  bool,                  // shown on screen (false = created-but-hidden)
    minimized:                bool,                  // start iconified
    resizable:                bool,                  // zero value pins the window to width×height
    decorations:              bool,                  // native title bar / border
    close_behavior:           Window_Close_Behavior, // what closing the window does (§21)
    participates_in_lifetime: bool,                  // counts toward the last-window exit decision
    route:                    string,                // frontend route/entry this window loads
}
```

Only the GTK3-reliable field set is modelled. Strings (`id`, `title`, `route`) are **copied into
`app.allocator` at registration**, so the caller keeps ownership of its own storage and may free or
reuse it immediately.

## `Window_Status` — the per-window state machine

Ordinal order is meaningful; `Destroyed` is terminal and greatest. Wire strings are lowercase.

```text
Creating = 0  record created; native window not yet realised    -> "creating"
Ready         native window created, not yet shown              -> "ready"
Visible       mapped and shown on screen                        -> "visible"
Hidden        created but not shown (hidden-but-alive)          -> "hidden"
Closing       close requested; teardown in progress             -> "closing"
Destroyed     native window destroyed; record removed           -> "destroyed"
```

The legal transitions (the executable spec is `is_valid_window_transition`, enforced by every
window op so an out-of-order effect fails clearly):

```text
Creating -> Ready                        native window realised
Ready    -> Visible | Hidden | Closing   shown, created-but-hidden, or closed straight away
Visible  <-> Hidden                      show / hide toggles
Visible | Hidden -> Closing              close requested
Closing  -> Destroyed                    teardown complete; the registry removes the record
```

A record may also be **born** at `Ready` or `Visible` (the main-window extraction opens the native
window first, then registers it already-shown). Birth state is not a transition, so the table
governs only subsequent moves. `status` is atomic — a background caller may read it while the UI
thread transitions the window. `window_status_string` is an explicit switch (never enum reflection,
never allocates).

## The synchronized registry — application-owned, never global

Every window is tracked in an application-owned, mutex-guarded map:

```odin
windows:      map[string]^Window   // key is the window id
window_mutex: sync.Mutex
```

It lives on `^App`, **never a mutable global** (no shared window collection): two `App` instances
never share one; instances are isolated by construction. Records are owned by `app.allocator`,
removed deterministically, and released at teardown (the same idiom as the fs_auth store).

The native handle (`view`) is **PRIVATE runtime state**. It never appears in the public
`Window_Info` and never crosses the wire — `list`/`get` return public metadata only:

```odin
Window_Info :: struct {
    id, title, status, route:  string  // status is the lowercase wire spelling
    visible:                   bool     // DERIVED from live status (Visible == shown)
    minimized:                 bool
    participates_in_lifetime:  bool     // json: "participatesInLifetime"
}
```

`visible` is derived from the live atomic status rather than a mutable field, so show/hide only ever
flips the one atomic — reported visibility can never disagree with the state machine.

### Registry operations and their errors

| Operation | Behavior / error |
|---|---|
| `window_register` | Clones id + config strings, inserts, born `Visible` if `config.visible` else `Ready`. |
| `window_lookup` / `get_window` | `found = false` → callers raise `WINDOW_NOT_FOUND`. |
| `window_unregister` | Deterministic removal + frees the record; unknown id is a safe no-op. |
| `window_list` / `list_windows` | Snapshots public metadata under the lock; never the native handle. |
| `window_count` | Number of registered windows. |
| `window_participating_count` | How many count toward the last-window exit decision. |
| `window_close_all` | Unregister, natively destroy, and free every window (shutdown). |

Registration (and the leak-free `window_precheck` used before opening a native window) refuses,
returning a **structured `Command_Error`, never crashing**, on three admission checks in guard
order:

- empty id → `INVALID_WINDOW_CONFIG`
- shutdown has begun (`state >= .Stopping`) → `RUNTIME_SHUTTING_DOWN`
- id already registered → `WINDOW_ALREADY_EXISTS`

The shutdown guard sits inside the lock so it cannot race a concurrent shutdown clearing the map.

## The eight-op public window API

All eight are **UI-thread-only** — they touch the WebView, which is not thread-safe. Registry
mutation is mutex-guarded via the registry helpers, but native-seam calls and event emits run
**outside any lock** (locks are never held while invoking frontend callbacks). Each enforces the
state machine, emits the typed event it causes, and returns a structured error.

| Op | Effect | Event | Notable errors |
|---|---|---|---|
| `create_window` | Precheck → resolve route → open native → register → wire → load | `created`, `ready`, (`shown` if visible) | `INVALID_WINDOW_CONFIG`, `WINDOW_ALREADY_EXISTS`, `RUNTIME_SHUTTING_DOWN`, `INVALID_WINDOW_ROUTE`, `WINDOW_CREATION_FAILED` |
| `get_window` | Public metadata by id | — | `found=false` → `WINDOW_NOT_FOUND` |
| `list_windows` | Snapshot of all public metadata | — | — |
| `show_window` | Legal from `Ready`/`Hidden`; already-`Visible` is idempotent | `shown` | `WINDOW_NOT_FOUND`, `WINDOW_DESTROYED`, `WINDOW_OPERATION_FAILED` |
| `hide_window` | Legal from `Ready`/`Visible`; already-`Hidden` is idempotent; keeps WebView + frontend state alive | `hidden` | `WINDOW_NOT_FOUND`, `WINDOW_DESTROYED`, `WINDOW_OPERATION_FAILED` |
| `focus_window` | Raise + keyboard focus; **requires `Visible`** | `focused` | `WINDOW_NOT_READY` (not shown — no silent show), `WINDOW_NOT_FOUND`, `WINDOW_DESTROYED` |
| `close_window` | Follows `close_behavior` (see below) | `close-requested{closeBehavior}`, then `closed`+`destroyed` or `hidden` | `WINDOW_NOT_FOUND`, `WINDOW_DESTROYED` |
| `destroy_window` | Unconditional teardown regardless of `close_behavior` | `destroyed` | `WINDOW_NOT_FOUND`, `WINDOW_DESTROYED` |

Post-destroy, the record is gone, so any op targeting that id → `WINDOW_NOT_FOUND` (a window still
mid-teardown but not yet unregistered answers `WINDOW_DESTROYED`).

## Richer window controls (0.5.0)

0.5.0 extends the window subsystem with the common per-window controls a desktop app expects. They
are **more operations on the same `sleipnir.window` namespace**, reusing the existing **`window.read`**
(getters) / **`window.manage`** (mutators) permissions — not a new capability. Each is UI-thread-only
and shares the 0.4.0 addressing contract (unknown id → `WINDOW_NOT_FOUND`, terminal record →
`WINDOW_DESTROYED`).

| Op (TS) | Command | Permission | Effect | Event |
|---|---|---|---|---|
| `setTitle` | `sleipnir:window:set-title` | `window.manage` | Change the native title | — |
| `getSize` | `sleipnir:window:get-size` | `window.read` | Read the current logical size `{ width, height }` | — |
| `setSize` | `sleipnir:window:set-size` | `window.manage` | Resize (geometry validated) | `resized{width,height}` |
| `minimize` | `sleipnir:window:minimize` | `window.manage` | Iconify | `minimized` |
| `maximize` | `sleipnir:window:maximize` | `window.manage` | Maximize | `maximized` |
| `restore` | `sleipnir:window:restore` | `window.manage` | Un-maximize + un-minimize | `restored` |
| `setResizable` | `sleipnir:window:set-resizable` | `window.manage` | Toggle user resizability | — |
| `getPosition` | `sleipnir:window:get-position` | `window.read` | **Unavailable on Wayland**; supported on macOS | — |
| `setPosition` | `sleipnir:window:set-position` | `window.manage` | **Unavailable on Wayland**; supported on macOS | — |
| `setAlwaysOnTop` | `sleipnir:window:set-always-on-top` | `window.manage` | **Unavailable on Wayland**; supported on macOS | — |

**Geometry validation.** `setSize` rejects a non-positive dimension, or one beyond
`MAX_WINDOW_DIMENSION` (32767), with **`INVALID_WINDOW_GEOMETRY`** *before* any native call — a pure,
headless-testable check. `getSize` returns the live toolkit size for a mapped window (authoritative
after a user drag-resize).

**Honesty over completeness (prompt §9).** On the tested **GNOME/Wayland** backend the compositor owns
window **placement** and **stacking**, so a client cannot reliably position a window, read its global
coordinates, or force it above others. Rather than fake success, `setPosition`, `getPosition` and
`setAlwaysOnTop` return **`WINDOW_OPERATION_UNAVAILABLE`** — the honest *per-operation* degradation,
distinct from `CAPABILITY_UNAVAILABLE` (which the gate raises when the whole window capability is
unavailable on a platform). They are shipped present-but-unavailable, not omitted, so the typed API
surface is complete and the platform seam stays forward-portable. **macOS (0.5.0 port) DOES implement
them** — `setPosition`/`getPosition` drive and read the `NSWindow` frame origin and `setAlwaysOnTop` sets
the window level (floating vs normal) — so on macOS these return success, not `WINDOW_OPERATION_UNAVAILABLE`.
**Coordinate semantics:** on macOS positions are **Cocoa screen coordinates** — the origin is the window
frame's bottom-left — so `setPosition`/`getPosition` round-trip; on Wayland no coordinate-based operation
is honoured this release.

`moved` is **not** emitted (see the events section) — setPosition is unavailable and a
compositor-driven move cannot be observed honestly on Wayland.

## Four distinct §21 verbs: close vs hide vs destroy vs closed

The runtime keeps four terms rigorously distinct:

- **Hide** — `hide_window`, or `close_window` under `.Hide`. Stays registered, WebView + frontend
  state alive, can be shown again. **Never triggers exit.**
- **Close request** — `close_window`. Emits `close-requested` carrying the configured
  `closeBehavior`, then **branches on `close_behavior`**. A close never cancels this release (no
  frontend veto, prompt §9) — the configured behavior decides.
- **Destroy** — `destroy_window`, or `close_window` under `.Destroy`. Native resource gone, record
  removed, no future event may target it.
- **Application exit** — a global shutdown (`request_exit`/`begin_shutdown`), reached from a window
  close only via the last-participating-window rule below.

`close_window` branching:

```text
emit close-requested{closeBehavior}
  .Hide    -> hide_window (stays registered, never exits)
  .Destroy -> emit closed, then window_destroy_core:
                status Closing -> Destroyed, emit destroyed (terminal),
                native teardown, window_unregister, then apply the exit rule
```

## Close behavior and the main window

```odin
Window_Close_Behavior :: enum {
    Destroy = 0, // default; closing destroys and unregisters the window
    Hide,        // closing hides but keeps the window registered (hidden-but-alive)
}
```

`App_Config.main_window_close_behavior` sets the implicit main window's behavior. Its **zero value
`.Destroy` is 0.3.0-compatible**; an app opts into `.Hide` for the resident pattern
(hide-but-stay-registered on close, kept alive by a tray or background work).

**§22 main-window compatibility:** an existing single-window app that sets only `App_Config`'s
window fields still runs unchanged — `create` maps that config (`main_window_config`) into a derived
window with the stable id **`main`**, `close_behavior = main_window_close_behavior`, and
`participates_in_lifetime = true`, so the registry becomes the single source of truth for "what
windows exist" without the app touching the registry API. `visible`/`minimized` derive from the
startup mode; a `Windowless` startup never opens a main window and never reaches here.

The wire spelling (`close_behavior_string`, an explicit switch) is `"destroy"` / `"hide"` — the
`closeBehavior` string in the contract, the `close-requested` event, and the TS `"destroy" | "hide"`
union.

## Last-participating-window exit

After `window_destroy_core` removes a record, it applies the exit rule (prompt §2/§9/§14): **if** the
destroyed window participated in lifetime **and** no participating window remains **and** the policy
is `Exit_On_Last_Window_Close`, it calls `request_exit(app, .Last_Window_Closed)`. `request_exit` is
**first-wins** — a safe no-op if shutdown was already claimed by a prior `close()`/tray Quit.

What keeps the app alive instead:

- `Explicit_Exit` lifetime — closing every window does not exit; a tray or background task keeps it
  running, and exit happens only through `request_exit`.
- **Non-participating windows** (`participates_in_lifetime = false`) are never counted.
- **`.Hide` closes** — a hidden window stays registered, so no exit can follow.

See [application-lifecycle.md](application-lifecycle.md) for the lifetime policy and shutdown
sequence.

## Typed window events

Windows are first-class, so each op the runtime drives emits a typed runtime event on the same
`__sleipnir_receive` channel and typed event registry as the task and lifecycle events — no second
event system. Every event is produced **by the Odin op that causes it**, so it is genuinely
observable; emission is best-effort and self-silencing (no-ops when there is no live delivery
target). Native handles never appear in a payload.

| Event | Emitted by |
|---|---|
| `sleipnir:window:created` | `create_window` |
| `sleipnir:window:ready` | `create_window` |
| `sleipnir:window:shown` | `create_window` (visible), `show_window` |
| `sleipnir:window:hidden` | `hide_window`, `.Hide` close |
| `sleipnir:window:focused` | `focus_window` |
| `sleipnir:window:close-requested` | `close_window` (carries `closeBehavior`) |
| `sleipnir:window:closed` | `.Destroy` close (a close request that resolved by destruction) |
| `sleipnir:window:destroyed` | `window_destroy_core` — **terminal**; no event targets a window after it |
| `sleipnir:window:resized` | `set_window_size` (carries `width`, `height`) |
| `sleipnir:window:minimized` | `minimize_window` |
| `sleipnir:window:maximized` | `maximize_window` |
| `sleipnir:window:restored` | `restore_window` |

Payloads: every event carries `Window_Event { windowId }` except `close-requested`
(`Window_Close_Requested_Event { windowId, closeBehavior }`) and `resized`
(`Window_Resized_Event { windowId, width, height }`) so the frontend can react with the new size.
Frontend cancellation of a close is out of scope this release.

**`sleipnir:window:blurred` and `sleipnir:window:moved` are deliberately OMITTED.** Neither is driven
by a runtime op — a spontaneous window-manager focus loss or compositor-driven move would need GTK
focus-out / configure-event wiring to observe honestly (and moves are Wayland-restricted anyway), so
they are not registered this release rather than **faked**.

Cross-window event **targeting** (delivering to a specific window rather than the current one) is
covered in [multiple-windows.md](multiple-windows.md).

## Window error codes

`WINDOW_NOT_FOUND`, `WINDOW_ALREADY_EXISTS`, `WINDOW_DESTROYED`, `WINDOW_CREATION_FAILED`,
`WINDOW_OPERATION_FAILED`, `WINDOW_NOT_READY`, `INVALID_WINDOW_CONFIG`, `INVALID_WINDOW_ROUTE`, plus
the 0.5.0 richer-control codes `INVALID_WINDOW_GEOMETRY` (a rejected `setSize`) and
`WINDOW_OPERATION_UNAVAILABLE` (a Wayland-restricted op — setPosition/getPosition/setAlwaysOnTop), and
`RUNTIME_SHUTTING_DOWN` from the registration guard — catalogued in
[error-model.md](error-model.md).
