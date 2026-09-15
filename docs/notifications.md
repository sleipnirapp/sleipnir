# Desktop notifications

`sleipnir.notifications.show(request)` posts a single desktop notification through the
operating system's notification daemon and returns a stable id for it. It is not a general
messaging channel: no daemon is spawned, no host file is read, and the notification carries
only the fields you pass. A companion `sleipnir.notifications.isAvailable()` reports whether a
daemon is actually running right now.

For how capabilities are registered, gated and made available in general, see
[native-capabilities.md](native-capabilities.md) and
[capability-availability.md](capability-availability.md). This page is the usage reference for
one capability.

## API

```ts
import { notifications, listen } from "@sleipnir/runtime";

if ((await notifications.isAvailable()).available) {
  const { id } = await notifications.show({
    title: "Export finished",
    body: "report.pdf is ready.",
    icon: "done.png",
    tag: "export",
    silent: false,
  });
}
```

- **Methods** — `notifications.show(request: { title: string; body?: string; icon?: string; tag?: string; silent?: boolean }): Promise<{ id: string }>`
  and `notifications.isAvailable(): Promise<{ available: boolean }>`
- **Reserved commands** — `sleipnir:notifications:show`, `sleipnir:notifications:is-available`
- **Permission** — `notifications.show` gates **both** commands
- The returned `id` is monotonic and **never reused** for the runtime's lifetime, so a later
  activation event can never be misattributed.
- `tag` collapses repeats: a tag already seen replaces the prior notification in place instead
  of stacking a new banner; a fresh tag (or none) is a new notification. `silent` suppresses
  the daemon's sound.
- `icon` is an **embedded asset key** — the name of a `.png`/`.svg` bundled with the app. A host
  filesystem path is never accepted across the bridge.

## Activation event

When the daemon reports the user acting on a notification, the runtime emits
`sleipnir:notifications:activated` with payload `{ id: string }` (the stable id), broadcast to
every window through the shared [event system](events.md):

```ts
const stop = await listen("sleipnir:notifications:activated", ({ id }) => {
  console.log("notification activated:", id);
});
```

Activation is armed **only when the daemon advertises the `actions` capability**. Where it does
not, no action is attached and no activation can falsely fire — the event is honestly omitted
rather than faked.

## Permission & configuration

Deny-by-default: the capability is inert until the grant is present. Declare it in
`sleipnir.json` under `capabilities`:

```jsonc
"capabilities": {
  "notifications": { "show": true }
}
```

- The single `notifications.show` grant enables both `show` and `isAvailable`.
- An unknown group or field in `capabilities` fails config loading — grants are explicit.

## Validation

Validation runs **before** the daemon is ever reached, so a raw RPC cannot bypass it:

- an empty `title` → `INVALID_NOTIFICATION`;
- an `icon` that is missing or cannot be resolved from the embedded assets →
  `INVALID_NOTIFICATION_ICON`.

Call `notifications.isAvailable()` first: the runtime probes the daemon, and on a daemon-less
desktop the capability is honestly `unavailable` rather than returning a fake notification.

## Errors

| Code | When |
| --- | --- |
| `INVALID_NOTIFICATION` | The `title` is empty. |
| `INVALID_NOTIFICATION_ICON` | The `icon` is missing or unresolvable from the embedded assets. |
| `NOTIFICATIONS_UNAVAILABLE` | No notification daemon is running. |
| `NOTIFICATION_FAILED` | The daemon refused an otherwise-valid notification. |
| `CAPABILITY_DENIED` | The `notifications.show` permission is not granted. |

See [error-model.md](error-model.md) for the shared error envelope and the `code` discriminant.

## Platform backends & availability

The **Linux** backend is the freedesktop `org.freedesktop.Notifications` D-Bus interface, driven
over GDBus (not libnotify), so no new dependency is linked. The bus subscription and session are
released during the deterministic shutdown sequence; already-shown notifications belong to the
user and are not reclaimed. The capability is `available` on the tested Linux target whenever a
daemon is present.

The **macOS** backend (0.5.0 ticket 14) is `UNUserNotificationCenter` (UserNotifications.framework).
Availability is gated honestly on two conditions, either of which yields `NOTIFICATIONS_UNAVAILABLE`
rather than a silently-dropped notification:

1. **Bundle** — `UNUserNotificationCenter.currentNotificationCenter` raises in a process with no bundle
   identifier, so the session opens only from a `.app` bundle with a bundle id (what `sleipnir build`
   produces — ticket 04). This is why notifications depend on bundling.
2. **Authorization** — the session requests authorization at startup; `show` refuses until the user has
   granted it, so a notification requested before the permission prompt is answered (or after a denial)
   fails clearly.

A notification's id is a string on macOS, so the backend mints a `u32` and uses its decimal form as the
`UNNotificationRequest` identifier; a `tag` (replaces-id) reuses it, updating the notification in place.
Action taps and dismissals both arrive through the one `UNUserNotificationCenterDelegate` response callback
and route to the same activation/closed callbacks as Linux. The delegate is detached and released during the
deterministic shutdown sequence; shown notifications belong to the user and are not reclaimed. The icon
field is best-effort — macOS shows the app's bundle icon rather than a per-notification image this release.

See [platform-support.md](platform-support.md) for the honest per-capability platform matrix. The Windows
seam is planned, not implemented.
