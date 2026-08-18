# Global shortcuts

`shortcuts` registers application-scoped global keyboard shortcuts that fire while the
application is unfocused. A shortcut belongs to the application, not a window, and never
invokes an arbitrary native procedure: activating one emits a single typed
`sleipnir:shortcuts:activated` event and the application decides what to do. The compositor,
not Sleipnir, owns the actual key grab, so the trigger that fires may differ from the one you
requested.

For how capabilities are registered, gated and made available in general, see
[native-capabilities.md](native-capabilities.md) and
[capability-availability.md](capability-availability.md). This page is the usage reference for
one capability.

## API

```ts
import { shortcuts, listen } from "@sleipnir/runtime";

const info = await shortcuts.register({ id: "toggle", accelerator: "Ctrl+Shift+Space" });
// info.accelerator is the EFFECTIVE trigger the compositor bound — e.g. "Super+Shift+Space".

const unlisten = listen("sleipnir:shortcuts:activated", (payload) => {
  // payload: { id: string; accelerator: string } — accelerator is the effective trigger.
  console.log(payload.id, "fired via", payload.accelerator);
});

const { shortcuts: registered } = await shortcuts.list();
await shortcuts.unregister({ id: "toggle" });
unlisten();
```

- **Methods**
  - `shortcuts.register(request: { id: string; accelerator: string }): Promise<Shortcut_Info>`
  - `shortcuts.unregister(request: { id: string }): Promise<void>`
  - `shortcuts.list(): Promise<Shortcuts_List_Response>`
- **Reserved commands** — `sleipnir:shortcuts:register`, `sleipnir:shortcuts:unregister`,
  `sleipnir:shortcuts:list`
- **Permissions** — `shortcuts.manage` (register + unregister), `shortcuts.read` (list)
- **Contract types** — `Shortcut_Info` is `{ id: string; accelerator: string }`, where
  `accelerator` is the compositor's **effective** trigger, not the requested one.
  `Shortcuts_List_Response` is `{ shortcuts: Shortcut_Info[] }`.

The `accelerator` field carried by the `sleipnir:shortcuts:activated` event and returned in
`Shortcut_Info` is always the **effective** trigger the compositor actually bound — never the
accelerator you requested. On GNOME 50 a request for `Ctrl+Shift+Space` may be rebound to
`Super+Shift+Space`; read the effective trigger back from `register()`, `list()` or the event.

## Permission & configuration

Deny-by-default: each method is inert until its grant is present. Declare the grants in
`sleipnir.json` under `capabilities`:

```jsonc
"capabilities": {
  "shortcuts": { "manage": true, "read": true }
}
```

- `manage` gates `register` and `unregister`; `read` gates `list`. A missing grant rejects the
  call with `CAPABILITY_DENIED`.
- An unknown group or field in `capabilities` fails config loading — grants are explicit.

## Accelerators & identity

Accelerators are normalised before they are compared: modifier aliases are folded and sorted
and the key is upper-cased, so `Shift+Ctrl+Space` and `Ctrl+Shift+Space` are the same
shortcut. Ids are unique across the application and two accelerators cannot resolve to the same
binding. Registering a duplicate id or a colliding accelerator is refused (see below) rather
than silently overwriting an existing shortcut.

## Errors

| Code | When |
| --- | --- |
| `SHORTCUT_ALREADY_REGISTERED` | The `id` is already registered. |
| `SHORTCUT_NOT_FOUND` | `unregister` was given an `id` that is not registered. |
| `SHORTCUT_CONFLICT` | The normalised accelerator collides with an existing shortcut. |
| `INVALID_ACCELERATOR` | The accelerator string cannot be parsed. |
| `SHORTCUT_UNAVAILABLE` | No portal backend, no matching `.desktop`, no `app_id` match, or the compositor bound no effective trigger — no fake grab is ever reported. |
| `SHORTCUT_REGISTRATION_FAILED` | The compositor rejected the bind outright. |
| `CAPABILITY_DENIED` | The required `shortcuts.manage` or `shortcuts.read` grant is not present. |

See [error-model.md](error-model.md) for the shared error envelope and the `code` discriminant,
and [events.md](events.md) for the `sleipnir:shortcuts:activated` event and `listen(...)`.

## Linux backend & availability

The Linux backend is the XDG `org.freedesktop.portal.GlobalShortcuts` portal over GDBus, with
zero new dependencies (gio/glib are already linked). Every registered shortcut is unbound and
the portal session is closed during the deterministic shutdown sequence.

Availability is honest: a shortcut is `available` **only** when the portal returns a non-empty
effective trigger. Where there is no portal backend, no matching installed `.desktop`, no
`app_id` match, or the compositor declines, registration fails with `SHORTCUT_UNAVAILABLE` — the
runtime never reports a fake grab.

**Known limitation (GNOME/Wayland).** The runtime does not yet export a Wayland parent-window
handle at bind time and ships no matching installed `.desktop`, so on GNOME/Wayland the
compositor commonly binds the shortcut **inactive** (no trigger) and the capability reports
`SHORTCUT_UNAVAILABLE`. Firing a shortcut while the app is unfocused and on-screen is a
documented follow-up — a Wayland parent-window handle export plus a matching installed
`.desktop` — and is **not** validated in 0.5.0-alpha. See
[platform-support.md](platform-support.md) for the honest per-capability platform matrix.
