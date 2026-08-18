# Filesystem watchers

`fs.watch.*` observes a directory or file subtree and delivers change notifications as a typed
event. It is the first capability with a genuine background worker thread and the first with a
nested TypeScript namespace. Watching grants **observation only** — a watch scope reports that
something changed, never the file's contents.

Watching reuses the filesystem scope and containment model but on a **third, independent** scope
list. For the shared scope model and path resolution see [filesystem.md](filesystem.md); for how
capabilities are registered, gated and made available see
[native-capabilities.md](native-capabilities.md) and
[capability-availability.md](capability-availability.md). This page is the usage reference for
one capability.

## API

```ts
import { fs, listen } from "@sleipnir/runtime";

const watcher = await fs.watch.start({ path: "$APP_DATA/inbox", recursive: true });

const unlisten = await listen("sleipnir:fs:watch:event", (event) => {
  const { watcherId, kind, path, oldPath } = event.payload;
  console.log(kind, path, oldPath ?? "");
});

// later
await fs.watch.stop({ id: watcher.id });
unlisten();
```

- `fs.watch.start(request: { path: string; recursive?: boolean }): Promise<File_Watcher>` —
  reserved command `sleipnir:fs:watch:start`. The wire request is `Watch_Start_Request`
  (`{ path: string; recursive: boolean; events: string[] }`); the SDK defaults `recursive` to
  `false` and `events` to the full set. Resolves to a `File_Watcher`
  (`{ id: string; path: string; recursive: boolean }`).
- `fs.watch.stop(request: { id: string }): Promise<void>` — reserved command
  `sleipnir:fs:watch:stop`. Wire request `Watch_Id_Request` (`{ id: string }`).
- `fs.watch.list(): Promise<Watch_List_Result>` — reserved command `sleipnir:fs:watch:list`.
  Resolves to `Watch_List_Result` (`{ watchers: File_Watcher[] }`).
- `fs.watch.get(request: { id: string }): Promise<File_Watcher>` — reserved command
  `sleipnir:fs:watch:get`. Wire request `Watch_Id_Request`.

All four are gated by the single `filesystem.watch` permission and reject with a typed
[`SleipnirError`](error-model.md) on failure.

## Events

Change notifications arrive asynchronously as the reserved event `sleipnir:fs:watch:event`,
consumed through `listen(...)`. The payload is `File_Watch_Event`:

```ts
interface File_Watch_Event {
  watcherId: string;
  kind: string;      // "created" | "modified" | "removed" | "renamed"
  path: string;
  oldPath?: string;  // set only on "renamed"
}
```

- `kind` is one of `created`, `modified`, `removed`, `renamed`. `oldPath` carries the previous
  path on a `renamed` event.
- Watchers are **application-scoped**, so the event is broadcast to **all** windows — filter on
  `watcherId` if a window cares about one watch. See [events.md](events.md) for the event
  envelope and `listen` lifecycle.

## Permission & configuration

Deny-by-default: watching is inert until a `filesystem.watch` scope is declared. It is a
**separate list** from `filesystem.read` / `filesystem.write` — granting read or write never
grants watching, and temporary user-selected or drag-drop grants never extend to it.

```jsonc
"capabilities": {
  "filesystem": { "watch": ["$APP_DATA", "$APP_CACHE/incoming"] }
}
```

- A `start` path must resolve **within** a declared watch scope, checked through the *same*
  realpath + component-prefix containment as read/write (see [filesystem.md](filesystem.md)), so
  a watcher can never escape its scope and a symlink out of the tree is rejected.
- Declaring at least one watch scope grants `filesystem.watch`; a build that declares none has no
  watch capability at all.

## Errors

| Code | When |
| --- | --- |
| `WATCH_PATH_NOT_ALLOWED` | The requested path is outside every declared `filesystem.watch` scope. |
| `SYMLINK_ESCAPE` | The path resolves through a symlink to a target outside its watch scope. |
| `WATCHER_NOT_FOUND` | `stop`/`get` referenced an unknown watcher id. |
| `WATCHER_ALREADY_STOPPED` | `stop` referenced a watcher that was already stopped. |
| `WATCHER_CREATION_FAILED` | The native watch could not be installed. |
| `WATCH_LIMIT_REACHED` | The cap on active watchers was reached. |
| `CAPABILITY_DENIED` | The `filesystem.watch` permission is not granted. |

See [error-model.md](error-model.md) for the shared error envelope and the `code` discriminant.

## Linux backend & availability

The Linux backend is **inotify** via `core:sys/linux` — stdlib-only, **zero new dependencies**.
One inotify instance and one reader thread serve the whole app; the reader thread decodes inotify
records and emits `sleipnir:fs:watch:event` through the thread-safe event channel, never touching
the WebView or a window directly.

- A recursive watch descends **real** directories only — symlinked directories are skipped, so a
  watch cannot leave its subtree — and picks up new subdirectories as they are created.
- Consecutive identical `modified` events are coalesced; renames are cookie-correlated into a
  single `renamed` (a move out of the tree reads as `removed`, a move in as `created`).

Watchers are a **long-lived resource** owned by the application. Every inotify watch is stopped
and the reader thread joined during the deterministic shutdown sequence, before app state is
freed — there are **no persistent or cross-restart watchers**.

The capability is `available` on the tested Linux target; see
[platform-support.md](platform-support.md) for the honest per-capability matrix. macOS and
Windows are planned, not implemented.
