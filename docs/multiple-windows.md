# Multi-window frontend runtime

Related: [windows.md](windows.md) (the low-level window model, status machine and native close
behavior — **not** restated here), [application-lifecycle.md](application-lifecycle.md) (the
create/run/shutdown states `application.exit` drives), [capabilities.md](capabilities.md) (the
`authorize()` gate and grant delivery these commands ride), [typescript-api.md](typescript-api.md)
(the consumer SDK surface), [events.md](events.md) (the typed event registry the targeting variants
extend).

Sleipnir 0.4.0-alpha turns the single implicit window of 0.3.0 into a general **multi-window
frontend runtime**: every window carries its own RPC bridge, loads its own frontend route, is an
addressable event target, and is drivable from TypeScript through a small, permission-gated control
surface. This document covers the *frontend runtime* side of multiple windows. The window model
itself — statuses, close behavior, lifetime participation — lives in [windows.md](windows.md).

**Tested platform: Linux** (WebKitGTK / GTK3). The macOS and Windows arms are seam-ready but report
`CAPABILITY_UNAVAILABLE`, per the [AGENTS.md](../../AGENTS.md) platform states.

## One run loop, many windows

There is **no per-window event loop**. The vendored WebView's loop iterates the process-global
default `GMainContext`, and every window's `WebKitWebView` is created on that same shared default
context. So a single run loop — the one `run()` enters — services *every* window: their draw,
input, navigation and scheme-handler callbacks all pump through the one loop. This keeps the
threading model identical to the single-window case (prompt §29): everything UI-facing still happens
on the one loop thread, and nothing introduces a second scheduler.

## Per-window RPC bridge

Every window binds its **own** `window.__sleipnir_invoke`, carrying a `Window_Bridge` that captures
which window the binding belongs to:

```odin
Window_Bridge :: struct {
    app:       ^App,
    window_id: string,           // aliases Window.id — the originating-window id (§23)
    view:      webview.Instance, // the window's own native handle; where its responses go
}
```

`bind_window_bridge` (`runtime/bridge.odin`) heap-allocates one `Window_Bridge` per window (owned by
`app.allocator`, freed with the window record), records it on the window, and hands it to
`webview.bind` as the invoke callback's `arg`. When JS calls `__sleipnir_invoke`, the C-convention
`on_invoke` recovers the bridge from `arg` — so **each invocation knows which window it came from
without any URL parsing** (prompt §10/§23). The originating id is stamped onto the command context
(below), and the response is returned on **that window's own view** (`webview.respond(bridge.view,
…)`), never a shared or wrong view.

Malformed argument lists, bad envelopes and serialization failures all become structured error
responses rejected on that window's promise — the native process never panics on hostile input
(AGENTS.md).

The **main window rides the same path.** `register_bridge` wires the implicit `"main"` window through
`wire_window` — the exact call `create_window` makes for every secondary window (bind the bridge,
intercept the native close). So the 0.3.0 single-window app is simply the one-window case of the
general per-window bridge; there is one code path, not two.

### Command context carries the originating window

`Command_Context` gained a `window_id` field. The bridge stamps it via `dispatch(app, request,
window_id)`; internal and headless callers omit it (it defaults to `""`), so a command dispatched
without a window still runs. Handlers read it through:

```odin
id, ok := command_window_id(ctx)   // ok=false when there is no originating window
```

Only the **stable id string** crosses here — never a native handle (§23/§33).

### `window.current()` — reserved identity command

`sleipnir.window.current()` maps to the reserved command `sleipnir:window:current`. It is registered
in `register_builtins` as a plain `command()`, **not** a capability — it needs no permission, because
it only reflects the caller's own identity. Its handler reads `command_window_id(ctx)` and returns
`{ id }`; an invocation with no originating window (a context that never came through a window's
bridge) is a structured `WINDOW_NOT_FOUND` rather than an empty id. This is how "each WebView knows
its own window id" without URL parsing.

## Per-window frontend loading

A window loads a **route** — a path into the single shared frontend build, never a way to reach
outside it. Routes are validated before a window ever opens:

`validate_route` (`runtime/window.odin`) accepts an empty route (the app's default entry) but rejects
a full URL (`"://"`), a route not beginning with `/`, or one carrying a `..` traversal segment — all
`INVALID_WINDOW_ROUTE`. It is pure and deterministic, so route resolution is headless-testable
without opening a WebView.

`resolve_window_url` validates first, then resolves against the build's fixed `ASSET_MODE`:

| Mode | Resolver | URL |
|---|---|---|
| `dev` | `dev_window_url` | the configured Vite origin with the route appended (one dev server for every window) |
| embedded | `embedded_window_url` | `sleipnir://localhost<route>` (empty route → `/index.html`; non-index routes fall to the SPA fallback) |

The `sleipnir://` asset scheme is registered **once per application**, not per window:
`ensure_embedded_assets` decodes the compiled-in archive and registers the scheme on the shared
default WebKit context a single time (idempotent via `app.assets_ready`; registering twice is an
error). Every window's WebView reaches the same context, so all windows share one embedded build and
one scheme registration. (A windowless app has no `app.view`, so the first later-created window
bootstraps the scheme through its own view — same shared context either way.)

A navigation the platform seam rejects synchronously becomes `WINDOW_OPERATION_FAILED` for a
secondary window; the main window's load failures are startup `Error`s, not wire codes, because they
are create()-time faults.

## Event targeting

The typed event system (see [events.md](events.md)) is extended — **not replaced** — with two
targeting variants beside `emit`. Both reuse the same `event_receive_js` registry enforcement (the
event must be declared and its payload type must match the registered type) and the same
`__sleipnir_receive` channel.

- **`emit_to_window(app, window_id, event, payload)`** — deliver to exactly one window. The target
  is resolved by `resolve_event_target`: it must **exist** (`WINDOW_NOT_FOUND` otherwise) and must
  not be **destroyed** (`WINDOW_DESTROYED`). A **hidden** window is a valid target — hidden windows
  may receive events. Delivery only happens while the app is `Running` and that window has a live
  view; a late event during shutdown is dropped rather than injected into a dying page.

- **`emit_to_all_windows(app, event, payload)`** — the application broadcast. It enforces the
  registry once, then **snapshots the live target views under the window mutex and evals them
  outside the lock** (§29: no lock is held while invoking frontend delivery). Returns true if it
  delivered to at least one window.

Because the window registry is **per-`App`**, a window id from another application instance simply
isn't found, and a broadcast never leaks across instances — **cross-application delivery cannot
happen** (prompt §11).

> **Design decision (this release):** frontend-*initiated* targeted emission (an `emitToWindow` a
> page could call to message another window) is **not exposed**. It would require a new capability and
> permission. The runtime ships the **Odin-side targeting only** — application code emits to windows;
> a page cannot address another window.

## Window & application control from TypeScript

Twenty reserved capabilities back the `sleipnir.window.*` / `sleipnir.application.*` TypeScript
namespaces (the ten below plus the 0.5.0 richer window controls in the following table). They are
registered in `register_builtins` (via
`register_window_application_capabilities`), each **denied by default**, and each funnels through the
**same `dispatch()` → `authorize()` gate** as any other capability. A hand-typed
`sleipnir:window:destroy` reaches the same choke point as the generated wrapper — **raw invoke
cannot bypass** the permission check (prompt §32). The handlers are thin: decode the wire request,
apply defaults, delegate to the tested window/lifecycle ops. No platform logic lives in them.

| Command | Permission | Purpose |
|---|---|---|
| `sleipnir:window:create` | `window.create` | mint a new window |
| `sleipnir:window:get` | `window.read` | read one window's public metadata (`WINDOW_NOT_FOUND` for an unknown id) |
| `sleipnir:window:list` | `window.read` | snapshot every window's metadata |
| `sleipnir:window:show` | `window.manage` | restore a hidden window (idempotent) |
| `sleipnir:window:hide` | `window.manage` | hide, keeping the window registered and alive |
| `sleipnir:window:focus` | `window.manage` | focus a visible window (`WINDOW_NOT_READY` when hidden) |
| `sleipnir:window:close` | `window.manage` | close following the window's configured close behavior |
| `sleipnir:window:destroy` | `window.manage` | destroy regardless of close behavior; then `WINDOW_NOT_FOUND` |
| `sleipnir:application:get-info` | `application.read` | read `ApplicationInfo` (name, version, status, lifetime, startup) |
| `sleipnir:application:exit` | `application.exit` | ask the application to shut down |

The metadata these return, and the status semantics behind show/hide/focus/close/destroy, are the
low-level window model in [windows.md](windows.md); this doc does not restate them.

**Richer window controls (0.5.0)** add ten more operations on the *same* namespace and the *same*
`window.read` / `window.manage` permissions — no new grant. Their coordinate/availability semantics
and events live in [windows.md](windows.md#richer-window-controls-050); in short: `setTitle`,
`getSize`, `setSize`, `minimize`, `maximize`, `restore` and `setResizable` ship on GNOME/Wayland,
while `setPosition`, `getPosition` and `setAlwaysOnTop` return `WINDOW_OPERATION_UNAVAILABLE`
(the compositor owns placement and stacking — honest, never faked).

| Command | Permission | Purpose |
|---|---|---|
| `sleipnir:window:set-title` | `window.manage` | change the native title |
| `sleipnir:window:get-size` | `window.read` | read the current logical size |
| `sleipnir:window:set-size` | `window.manage` | resize (geometry validated → `INVALID_WINDOW_GEOMETRY`) |
| `sleipnir:window:minimize` | `window.manage` | iconify |
| `sleipnir:window:maximize` | `window.manage` | maximize |
| `sleipnir:window:restore` | `window.manage` | un-maximize + un-minimize |
| `sleipnir:window:set-resizable` | `window.manage` | toggle user resizability |
| `sleipnir:window:get-position` | `window.read` | `WINDOW_OPERATION_UNAVAILABLE` on Wayland |
| `sleipnir:window:set-position` | `window.manage` | `WINDOW_OPERATION_UNAVAILABLE` on Wayland |
| `sleipnir:window:set-always-on-top` | `window.manage` | `WINDOW_OPERATION_UNAVAILABLE` on Wayland |

### Permission model

The smallest set that still draws meaningful boundaries (prompt §8/§19):

```text
window.read       get / list / get-size / get-position                                  read window metadata
window.manage     show / hide / focus / close / destroy / set-title / set-size /        drive an existing window
                  minimize / maximize / restore / set-resizable / set-position / set-always-on-top
window.create     create                                                                mint a new window
application.read   get-info                                                             read application info
application.exit   exit                                                                 ask the application to shut down
```

These are declared in `sleipnir.json`'s `window` / `application` capability groups (see
[capabilities.md](capabilities.md)), carried through `Capability_Config`, and validated by the config
loader — **unknown permission fields fail validation** (deny-by-default and strict). Grants are
generated-embedded; the runtime never imports the config package.

### Static vs. frontend creation (prompt §32)

The runtime opens the implicit main window **itself** (`open_main_window`, governed by `App_Config`);
that never passes through this gate. **Only frontend-driven `sleipnir.window.create()` consults
`window.create`.** So an app can start its configured startup window with **no** `window.create`
grant, yet still be denied frontend-initiated creation — the static intent and the dynamic capability
are separate.

`sleipnir:window:create` builds a `Window_Config` from `CreateWindowOptions`, applying documented
defaults (omitted `visible`/`decorations`/`participatesInLifetime` default `true`; omitted size falls
back to 800×600), then delegates to `create_window`, which validates the id/route, opens the native
window, wires its bridge, loads its route and registers it. A duplicate id, an invalid route, or a
shutdown-in-progress fail predictably (`WINDOW_*` / `RUNTIME_SHUTTING_DOWN`), all raised before any
native leak.

### `application.exit` semantics

`sleipnir:application:exit` begins the **normal safe shutdown** sequence with reason
`Explicit_Request` — the same primitive `close()` uses. **No restart and no force-terminate are
exposed to TypeScript.**

- **First-wins.** The call that actually initiates shutdown records the requested process exit code
  (an omitted code is `0`, the clean-shutdown default). Returns `{ status: "stopping", reason,
  alreadyStopping: false }`.
- **Idempotent.** A later call that finds shutdown already underway returns `alreadyStopping: true`
  with the first recorded reason (no code override) — a success, not an error.
- **Pre-`Running`.** An exit asked of an app that has not reached `Running` is
  `APPLICATION_NOT_RUNNING`.

The lifecycle states this drives are in [application-lifecycle.md](application-lifecycle.md).
`application.exit` is a pure request to shut down — it never bypasses the normal
create/run/shutdown/destroy sequence.
