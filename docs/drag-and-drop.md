# File drag-and-drop

Dropping files from the OS onto a Sleipnir window is the framework's one **event-only**
capability. The operating system initiates it, so there is **no reserved RPC command and no
TypeScript method namespace** — you consume it purely by subscribing to typed events with
`listen()` from `@sleipnir/runtime`.

For how capabilities are registered, gated and made available in general, see
[native-capabilities.md](native-capabilities.md) and
[capability-availability.md](capability-availability.md). This page is the usage reference for
one capability.

## API

There is nothing to call. Subscribe to the reserved events; the dropped payload arrives on the
window that received the drop.

```ts
import { listen } from "@sleipnir/runtime";

const stop = listen("sleipnir:drag-drop:dropped", (e) => {
  for (const file of e.files) {
    console.log(file.name, "→", file.path);
  }
});

// later
stop();
```

- **Reserved events** — `sleipnir:drag-drop:entered`, `sleipnir:drag-drop:left`,
  `sleipnir:drag-drop:dropped`.
- **Permission** — `dragDrop.files`.
- Each event is delivered to the **originating window** on its UI thread; no handle ever crosses
  the seam. `listen()` returns an unsubscribe function — call it to stop.

The payload types are generated interfaces in
[`sleipnir-runtime-contract.ts`](../frontend/packages/runtime/src/generated/sleipnir-runtime-contract.ts):

| Event | Payload | Shape |
| --- | --- | --- |
| `sleipnir:drag-drop:entered` | `Drag_Drop_Event` | `{ windowId: string }` |
| `sleipnir:drag-drop:left` | `Drag_Drop_Event` | `{ windowId: string }` |
| `sleipnir:drag-drop:dropped` | `Files_Dropped_Event` | `{ windowId: string; files: Drag_Drop_File[]; x?: number; y?: number }` |

where `Drag_Drop_File` is `{ path: string; name: string }`. See [events.md](events.md) for the
shared subscription model.

## Permission & configuration

Deny-by-default: the capability is inert until the grant is present. Declare it in
`sleipnir.json` under `capabilities`:

```jsonc
"capabilities": {
  "dragDrop": { "files": true }
}
```

- With no grant, **no native drop target is installed** on the window's WebView and **no event
  ever fires** — there is nothing to opt out of at runtime.
- The grant is checked once when the window is wired, not on a dispatch path, since the event is
  OS-initiated.
- `files` is the only `dragDrop` field this release (see Scope below). An unknown group or field
  in `capabilities` fails config loading — grants are explicit.

## Temporary authorization

Each dropped path is granted **temporary filesystem `Read` authorization exactly as if the user
had picked it in an open-file dialog**. The grant is application-scoped, revocable, and revoked
during shutdown.

So after a drop you may read a dropped path immediately, even without a static `filesystem.read`
scope covering it:

```ts
import { listen, fs } from "@sleipnir/runtime";

listen("sleipnir:drag-drop:dropped", async (e) => {
  for (const file of e.files) {
    const text = await fs.readText({ path: file.path });
    // ...
  }
});
```

A drop conveys intent to *read*; write stays deny-by-default. Dropped paths never silently become
unrestricted filesystem paths. See [filesystem.md](filesystem.md) for the read/write model and
how temporary grants relate to static scopes.

## Scope

Only **file** drops ship in this release. Text and URL drops are deliberately deferred — a
non-file drag (plain text, a bare URL) is rejected **structurally** at the native seam before any
data transfer, so a fabricated path never crosses into the runtime. This is documented
not-yet-implemented, not faked, and `files` is consequently the only `dragDrop` permission field.

## Errors

Drag-drop has no command response, so these surface in logs rather than a rejected call:

| Code | When |
| --- | --- |
| `DRAG_DROP_UNAVAILABLE` | The native drop target could not be installed on the window's WebView. |
| `INVALID_DROPPED_PATH` | A dropped path could not be canonicalized — it is skipped, never authorized. |
| `CAPABILITY_DENIED` | The `dragDrop.files` permission is not granted. |

See [error-model.md](error-model.md) for the shared error envelope and the `code` discriminant.

## Platform backends & availability

The **Linux** backend installs a native GTK drop target on the WebView widget on the tested
GTK/WebKitGTK target, with **zero new dependencies**.

The **macOS** backend (0.5.0 ticket 10) makes the WKWebView a Cocoa dragging destination: it re-points
the view instance at a runtime subclass (`object_setClass`, the per-instance technique KVO uses — Apple's
WKWebView class is never mutated globally) that overrides `draggingEntered:` / `draggingUpdated:` /
`draggingExited:` / `performDragOperation:`, and registers the instance for the file-URL dragged type only.
This deliberately replaces WKWebView's own HTML5 drop site (§5: drop-into-native only, no page cooperation),
and the file-URL-only registration is the structural gate that keeps non-file drags out. Unlike GTK — which
fires a spurious `drag-leave` before every drop — Cocoa delivers either `draggingExited:` or
`performDragOperation:`, never both, so the enter→dropped / enter→left sequence needs no coalescing.

The capability is `available` on either platform whenever the `dragDrop.files` grant is present; see
[platform-support.md](platform-support.md) for the honest per-capability platform matrix. The Windows seam
is planned, not implemented.
