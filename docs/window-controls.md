# Window controls

0.5.0 adds the common per-window controls a desktop app expects — retitle, resize, minimize,
maximize, restore, toggle resizability — as **more operations on the existing `window` namespace**.
They reuse the existing **`window.read`** (getters) / **`window.manage`** (mutators) permissions:
there is **no new permission and no new config key**.

This page is the usage reference for those controls. The window lifecycle, the status machine, the
application-owned registry and cross-window event targeting are **not** restated here — see
[windows.md](windows.md) and [multiple-windows.md](multiple-windows.md). Each control is
UI-thread-only and shares the 0.4.0 addressing contract: an unknown id rejects with
`WINDOW_NOT_FOUND`, a terminal record with `WINDOW_DESTROYED`.

## Permission & configuration

The controls ride the permissions the window namespace already declares — nothing to add:

```jsonc
"capabilities": {
  "window": { "read": true, "manage": true }
}
```

- `window.read` gates the getters (`getSize`, `getPosition`).
- `window.manage` gates the mutators (`setTitle`, `setSize`, `minimize`, `maximize`, `restore`,
  `setResizable`, `setPosition`, `setAlwaysOnTop`).
- A missing grant rejects with [`CAPABILITY_DENIED`](error-model.md); a raw hand-typed invoke reaches
  the same `authorize()` gate as the generated wrapper — it cannot bypass the check.

## Available controls (GNOME/Wayland)

These are implemented for real on the tested backend. Each addresses the window by its stable `id`.

```ts
import { window } from "@sleipnir/runtime";

// Change the native title — Window_Set_Title_Request { id, title }
await window.setTitle({ id: "main", title: "Report — draft" });

// Read the live toolkit size — Window_Id_Request { id } → Window_Size { width, height }
const { width, height } = await window.getSize({ id: "main" });

// Resize (geometry validated) — Window_Set_Size_Request { id, width, height }
await window.setSize({ id: "main", width: 1024, height: 768 });

// Iconify / maximize / un-maximize + un-minimize — all Window_Id_Request { id }
await window.minimize({ id: "main" });
await window.maximize({ id: "main" });
await window.restore({ id: "main" });

// Toggle user resizability — Window_Set_Resizable_Request { id, resizable }
await window.setResizable({ id: "main", resizable: false });
```

`getSize` returns the **live toolkit size** (`Window_Size = { width, height }`) for a mapped window —
authoritative after a user drag-resize, not the value last requested.

## Present but unavailable on Wayland

`setPosition`, `getPosition` and `setAlwaysOnTop` exist in the API and are portable and
forward-compatible, but on the tested GNOME/Wayland target the **compositor owns window placement and
stacking** — a client cannot position a window, read its global coordinates, or force it above
others. Rather than a silent no-op or a phantom `(0, 0)`, they reject with
**`WINDOW_OPERATION_UNAVAILABLE`** — honest per-operation degradation:

```ts
// Each rejects with WINDOW_OPERATION_UNAVAILABLE on Wayland
await window.setPosition({ id: "main", x: 100, y: 100 });   // Window_Set_Position_Request
await window.getPosition({ id: "main" });                   // → Window_Position { x, y }
await window.setAlwaysOnTop({ id: "main", alwaysOnTop: true }); // Window_Set_Always_On_Top_Request
```

They ship present-but-unavailable, not omitted, so the typed surface stays complete and a future
X11 / macOS / Windows backend can implement them. When a backend does, positions are top-left screen
coordinates in logical pixels.

## Events

Controls that change observable state emit a typed runtime event, consumed with `listen`:

```ts
import { listen } from "@sleipnir/runtime";

// Window_Resized_Event { windowId, width, height }
const stop = listen("sleipnir:window:resized", (e) => {
  console.log(`${e.windowId} is now ${e.width}×${e.height}`);
});
// later: stop();
```

| Event | Payload | Emitted by |
| --- | --- | --- |
| `sleipnir:window:resized` | `Window_Resized_Event { windowId, width, height }` | `setSize` |
| `sleipnir:window:minimized` | `Window_Event { windowId }` | `minimize` |
| `sleipnir:window:maximized` | `Window_Event { windowId }` | `maximize` |
| `sleipnir:window:restored` | `Window_Event { windowId }` | `restore` |

`setTitle` and `setResizable` emit no event (there is no observable state change to report).
`moved` and `blurred` are **intentionally omitted**: `setPosition` is unavailable and a
compositor-driven move or spontaneous focus loss cannot be observed honestly on Wayland, so they are
not faked. See [events.md](events.md) for the event channel and listener lifecycle.

## Geometry validation

`setSize` validates before any native call — a pure, headless-testable check:

- a non-positive width or height → `INVALID_WINDOW_GEOMETRY`;
- a dimension beyond `MAX_WINDOW_DIMENSION` (32767) → `INVALID_WINDOW_GEOMETRY`.

The absurd size never reaches the toolkit.

## Errors

| Code | When |
| --- | --- |
| `INVALID_WINDOW_GEOMETRY` | A `setSize` dimension is non-positive or exceeds 32767 (rejected before any native call). |
| `WINDOW_OPERATION_UNAVAILABLE` | A Wayland-restricted op (`setPosition` / `getPosition` / `setAlwaysOnTop`). |
| `WINDOW_NOT_FOUND` | No window with this id is registered. |
| `WINDOW_DESTROYED` | The target window has been destroyed. |
| `WINDOW_OPERATION_FAILED` | The native call failed on an otherwise-valid, mapped window. |
| `CAPABILITY_DENIED` | The required `window.read` / `window.manage` permission is not granted. |

See [error-model.md](error-model.md) for the shared error envelope and the `code` discriminant.

## Platform availability

The available controls are `available` on the tested GNOME/Wayland target; the three coordinate and
stacking ops are present-but-unavailable there. macOS and Windows are planned, not implemented — see
[platform-support.md](platform-support.md) for the honest per-capability matrix.
