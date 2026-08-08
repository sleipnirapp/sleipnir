# Native capabilities

Related: [capabilities.md](capabilities.md) (the config grants `authorize()` reads),
[error-model.md](error-model.md) (codes), [application-contract.md](application-contract.md)
(how capabilities reach the generated contract).

A **native capability** is a trusted Odin operation the frontend may invoke only through a reserved,
permission-gated RPC command. This doc defines the invocation path, the reserved namespace, the
permission seam, the registry, and the first two capability groups (dialog, clipboard).

## The model

```text
TypeScript API  →  typed capability request  →  reserved sleipnir: RPC command
  →  authorize() permission check  →  Odin capability handler
  →  platform adapter  →  operating system
```

Raw Odin procedures are never exposed; unrestricted native access is never exposed; the frontend
never sees platform-specific implementation detail; and applications never write one-off commands
for capabilities Sleipnir already provides.

## Registry — a separate capability registry

Add `app.capabilities: map[string]Capability_Entry` **alongside** the unchanged `app.commands`.
Capabilities are not commands: they carry metadata commands lack and they are gated. Keeping them in
a separate map avoids putting capability-only fields on every app command and avoids making the
generator filter one mixed map.

```odin
Capability_Entry :: struct {
    handler:    rawptr,               // monomorphized capability handler
    adapter:    Capability_Adapter,   // parallel to Command_Adapter, over ^Capability_Context (see S1)
    permission: string,               // e.g. "dialog.open"
    platforms:  Platform_Support,     // linux tested / macos planned / windows planned
    probe:      Capability_Probe,     // runtime availability probe (0.5.0 §2); nil ⇒ compile-time availability only
    req_info:   ^Type_Info,           // captured at registration per F2 (application-contract.md)
    res_info:   ^Type_Info,
}
```

The entry **is** the shared capability descriptor (0.5.0 §1): registration, contract generation,
TypeScript generation and inspection all read it, never a parallel metadata struct. The entry's
identity is its registry key — the reserved `command` — and the stable public capability name (the
dotted TypeScript path, `sleipnir:tray:get` → `tray.get`) is a pure projection of that command
(`capability_public_name`), so the public name is never stored redundantly and cannot drift from the
command or the generated wrapper. `errors`, `events` and `side_effects` from the §1 conceptual
descriptor are added to the entry additively by the first capability that declares them, rather than
sat empty. Registration refuses a command that maps to no valid public name (an unsupported
capability) and two distinct commands that collide on one public name (`DUPLICATE_CAPABILITY_NAME`).

Registration proc, mirroring `command()` (Created-only, duplicate-name refused):

```odin
capability :: proc(app: ^App, name, permission: string, platforms: Platform_Support, handler: $T)
```

Requirements met (prompt §3): one source of truth for registration + contract generation; duplicate
capability names fail (`DUPLICATE_CAPABILITY`); duplicate RPC names fail; handlers registered
explicitly; platform availability is inspectable; capability metadata is **not** duplicated in the
TS SDK (it is generated — see [application-contract.md](application-contract.md)).

## Reserved namespace — colon everywhere, `sleipnir:` reserved

Standard form is `sleipnir:<group>:<op>` — `sleipnir:dialog:open-file`, `sleipnir:fs:read-text`.

- `command()` **refuses** any `sleipnir:`-prefixed name → `RESERVED_NAMESPACE`. Only `capability()`
  (and internal runtime registration for `sleipnir:task:*`) may mint `sleipnir:*` names. Apps cannot
  register or shadow a runtime capability (prompt §2 "application commands cannot override runtime
  commands").
- App commands keep their own colon names (`notes:list`) unchanged and ungated.
- **Breaking change:** the existing `sleipnir.runtimeInfo` (dot separator) becomes
  `sleipnir:runtime:info`, and its SDK mirror (`frontend/.../runtime.ts`) updates with it. Recorded
  in [CHANGELOG-0.3.0-alpha.md](CHANGELOG-0.3.0-alpha.md).

This reconciles today's split separators (runtime used dot, app commands use colon) onto one colon
convention.

## Permission seam — `authorize()` inside `dispatch()`, before the adapter

`dispatch()` is the **single choke point**: every JS `invoke` funnels through it. Extend it:

```text
dispatch(name, payload):
    if name in app.capabilities:
        entry := app.capabilities[name]
        err := authorize(app, entry, &ctx)      # BEFORE any native work
        if err != nil: return structured_error(err)   # CAPABILITY_DENIED / _UNAVAILABLE
        return entry.adapter(entry.handler, &ctx, payload)
    else:
        return app.commands[name]...             # ungated, unchanged
```

Because a hand-typed `sleipnir:dialog:open-file` reaches the *same* `dispatch()` as the generated
wrapper, **raw `invoke` cannot bypass the gate** (prompt §22). `authorize()` reads:

- the **immutable** capability config (grants) — see [capabilities.md](capabilities.md); and
- the **temporary user-selected auths** — see [filesystem.md](filesystem.md#user-selected-authorization).

and returns:
- `CAPABILITY_DENIED` when the required permission/scope is not granted;
- `CAPABILITY_UNAVAILABLE` when the capability's platform status is not `tested` on the current host;

both **before any native call**. A binary built without generated grants → `authorize()` denies all
(deny-by-default).

## Availability — distinct from permission (0.5.0 §2)

`authorize()` is the binary gate. Alongside it, a **read-only** availability model answers the
frontend's "can I use this right now, and if not, why?" without attempting the call. A capability's
`Capability_Status` is one of four states, in precedence order:

| status | meaning |
|---|---|
| `unsupported` | not implemented on this platform (`platforms` not `tested` here) |
| `unavailable` | implemented and granted, but its runtime backend is not reachable now (the `probe` fails) |
| `permission-denied` | available, but the build did not grant it |
| `available` | implemented, backend reachable, and granted |

Permission is only ever considered once platform support and backend reachability are settled, so
**availability and permission stay distinct**: an enabled grant never implies the backend is present,
and an unsupported capability never silently succeeds. The `probe` (the tray's `tray_available()`
GDBus check is the template) feeds this model only — it is **not** consulted by `authorize()`, so a
capability whose backend is momentarily down still reaches its handler, which returns its own
structured error.

Two reserved, **ungated** introspection commands expose it — routed through `dispatch()` like the
task commands (they need the `^App`), so a hand-typed request still hits the same choke point:

```text
sleipnir:runtime:get-capability    { name }  → CapabilityInfo
sleipnir:runtime:list-capabilities           → CapabilityInfo[]   (sorted by name)
```

`CapabilityInfo` is `{ name, available, enabled, platform, status, reason }` — `available` (status
=== available) and `enabled` (the grant alone) are reported separately so a frontend can tell
"granted but unavailable" apart from "available but not granted". `reason` is a short, user-safe
string for a non-available status; it never carries a machine path, a handle, or internal detail. The
SDK wraps these as `sleipnir.runtime.getCapability(name)` / `sleipnir.runtime.listCapabilities()`.

## Threading

Capability invocation is **synchronous through `dispatch()`**, on the UI thread — exactly like
commands (dialogs are modal, clipboard is quick). Permission denial is immediate and pre-native.
Per-capability threading is each capability's own concern: bulk/blocking filesystem work lives inside
[tasks](tasks.md), not in the synchronous capability call. The capability registry is **frozen after
`Created`** (immutable at runtime — see [threading-and-lifecycle.md](threading-and-lifecycle.md)).

## Dialog & clipboard capabilities (S1)

Today's `dialogs`/`clipboard` Odin packages are tested but have **no wire surface** (they take
`^runtime.App`, return Odin tuples, are called synchronously inside app handlers). They become the
**first capabilities** on the path above — the implementations are kept and refactored, not replaced.

### Privileged `Capability_Context`

Capability handlers are trusted runtime code, so they get a **privileged context** distinct from the
restricted app `Command_Context`:

```odin
Capability_Context :: struct {
    command:    string,
    view:       webview.Instance,  // native window for dialogs/clipboard
    user_state: rawptr,            // from F3 (application-state.md)
    // grows: temporary-auth store (S5), fs scopes (S4), task handle (S2)
}
```

This **refines F1**: `Capability_Entry` uses a parallel `Capability_Adapter` (same per-`(Req,Res)`
monomorphization as commands) over `^Capability_Context` — *not* the reused `Command_Adapter`. The
app-facing `Command_Context` stays restricted (no window, no `^App`). `authorize()`-in-`dispatch()`
is unchanged.

### The dialog & clipboard capabilities (minimal, forward-compatible)

| Command | Permission | Request → Response |
|---|---|---|
| `sleipnir:dialog:open-file` | `dialog.open` | `OpenFileOptions{title?, filters?, initialDirectory?}` → `{cancelled, files: SelectedFile[]}` |
| `sleipnir:dialog:open-directory` | `dialog.open` | `OpenDirectoryOptions{title?, initialDirectory?}` → `{cancelled, directory?: SelectedDirectory}` |
| `sleipnir:dialog:save-file` | `dialog.save` | `SaveFileOptions{title?, suggestedName?, filters?, initialDirectory?}` → `{cancelled, path?}` |
| `sleipnir:dialog:message` | `dialog.message` | `MessageDialogOptions{title?, message, level?, windowId?}` → `void` (0.5.0 ticket 15) |
| `sleipnir:dialog:confirm` | `dialog.confirm` | `ConfirmDialogOptions{title?, message, confirmLabel?, cancelLabel?, windowId?}` → `{confirmed: boolean}` (0.5.0 ticket 15) |
| `sleipnir:clipboard:read-text` | `clipboard.readText` | `{}` → `{text: string}` (empty string when no text — documented) |
| `sleipnir:clipboard:write-text` | `clipboard.writeText` | `{text: string}` → `{}` |
| `sleipnir:clipboard:has-text` | `clipboard.readText` | `{}` → `{hasText: boolean}` — presence only, never reads the contents (0.5.0 ticket 16) |
| `sleipnir:clipboard:clear` | `clipboard.writeText` | `{}` → `{}` — replaces the contents with empty text (0.5.0 ticket 16) |

**Richer dialogs (0.5.0 ticket 15, prompt §10)** extend the 0.3.0 file/save/directory dialogs with
the two common operations only — no dialog explosion. `message` shows an informational alert with a
`level` of `info` (default) / `warning` / `error`; `confirm` asks a yes/no question and resolves to a
boolean. Both accept an optional `windowId` owner: empty parents the dialog to the application's main
window (as the file dialogs do); a non-empty id parents it to that window; an id naming no live
window is `INVALID_DIALOG_OPTIONS`. Platform button models never cross the seam — the wire carries a
level and plain button captions, never a GTK response id.

TypeScript contract shapes (prompt §5/§6, folded verbatim):

```ts
interface OpenFileOptions { title?: string; multiple?: boolean; filters?: FileFilter[]; initialDirectory?: string; }
interface FileFilter { name: string; extensions: string[]; }
interface SelectedFile { path: string; name: string; }
type OpenFileResult =
  | { cancelled: true;  files: [] }
  | { cancelled: false; files: SelectedFile[] };

interface OpenDirectoryOptions { title?: string; initialDirectory?: string; }
interface SelectedDirectory { path: string; name: string; }

interface SaveFileOptions { title?: string; suggestedName?: string; filters?: FileFilter[]; initialDirectory?: string; }
```

**Clipboard extensions (0.5.0 ticket 16, prompt §12)** add `hasText` (does the clipboard hold text,
without reading it) and `clear` (replace the contents with empty text — the portable clear on X11 /
Wayland, where an app can only *set* a selection it owns). Both are cleanly and deterministically
supported on the tested Linux/WebKitGTK backend with **zero new dependencies** (`hasText` is GTK's
`gtk_clipboard_wait_is_text_available`, `clear` is `gtk_clipboard_set_text("")`), so they ship rather
than defer. They deliberately **reuse the existing read/write permissions** — `hasText` reveals
strictly less than `readText` (presence, never the contents) so it rides `clipboard.readText`; `clear`
confers no authority beyond `writeText` (a write of empty text already clears) so it rides
`clipboard.writeText`. No new permission, config key, or error code. Richer clipboard formats (HTML,
images, file lists) remain out of scope this release.

**Deferred without a contract break** (the ROADMAP leans against them this release): **multi-select** —
`open-file`'s `files:[]` holds **0-or-1** entry now, so `multiple=true` can be added later with no
wire change. `initialDirectory` is a small GTK addition (`set_current_folder`); `filters` reuse the
existing bare-ext → `*.ext` mapping. (`dialog:message`/`dialog:confirm` and `clipboard:has-text`/
`clipboard:clear` shipped in 0.5.0 — see above.)

### Behavior

- **Cancellation is not an error** — the file dialogs return an ok response with `cancelled: true`
  (prompt §5); a `confirm` cancel likewise resolves to `{confirmed: false}`, never an error (§10).
- Backend failure / no window → `DIALOG_FAILED`; a malformed request (unknown message `level`, or a
  `windowId` naming no live window) → `INVALID_DIALOG_OPTIONS`, raised before any native call;
  clipboard failures → `CLIPBOARD_READ_FAILED` / `CLIPBOARD_WRITE_FAILED`. `authorize()` raises
  `CAPABILITY_DENIED` before any native call. All codes: [error-model.md](error-model.md).
- **Returned paths become *eligible* for authorization** but do **not** auto-grant filesystem
  access — the app must call `fs.authorizeUserPath` explicitly. See
  [filesystem.md](filesystem.md#user-selected-authorization).
- **Implementation reuse + boundary cleanup:** the `dialogs`/`clipboard` package procs are
  refactored to take the **native window (`rawptr`)** instead of `^runtime.App`, which **removes
  their `import "../runtime"` dependency** entirely. The handler passes
  `webview.native_window(ctx.view)`.

## Authoring a native capability — the 0.5.0 pattern (ticket 07)

`shell.openExternal` is the first capability built on the shared descriptor (ticket 02), and it is
deliberately the lowest-risk one so it proves the whole pipeline end-to-end. Every 0.5.0 capability
(08–16) is a thin, uniform addition that repeats these steps — there is **no per-capability
generator and no parallel metadata**:

1. **Package + wire contract.** A capability lives in its own package (`capabilities/<name>/`), or a
   handler in the shared `capabilities` package when it needs the native window. Declare the
   request/response structs; the `json:"…"` tags are the field names the generated TypeScript sees.
   A field-less response (`Empty`) generates `Promise<void>`.
2. **Register through the descriptor.** `register(app)` calls `runtime.capability(app,
   "sleipnir:<group>:<verb>", "<permission>", <platforms>, <handler>, probe=nil)`. The reserved
   command is the entry's identity; the dotted TypeScript name (`shell.openExternal`) is a pure
   projection of it. Registration enforces the uniqueness invariants (duplicate command / duplicate
   public name / unsupported name all fail clearly).
3. **One permission, gated once.** Add the permission's `case` to `permission_granted` (runtime) and
   its grant to `Capability_Config`; wire the config key into the loader (`load_<group>_caps`, where
   **unknown groups/fields fail**) and the generator (`emit_capabilities_file`) so
   `generated/capabilities.odin` carries it. `authorize()` inside `dispatch()` is the single gate —
   a raw `invoke` of the reserved command hits the exact same check, so it cannot bypass it.
4. **Validate before you act.** The handler validates its input **before** any platform call and
   returns a structured error on any breach. Put the security-critical logic in a **pure function**
   (`validate_open_external`) and the environment-touching step behind an **injectable seam**
   (`Url_Opener`, default `default_open_url`) so tests exercise every rejection path and the
   backend-failure path without touching the real OS.
5. **Additive errors.** Add the capability's codes to the single `Error_Code` enum
   (`INVALID_URL` / `URL_SCHEME_DENIED` / `OPEN_EXTERNAL_FAILED` here); the TypeScript
   `SleipnirErrorCode` union and the contract's `errors` list are derived from it — never edited by
   hand.
6. **Contract, TS, docs, tests.** Regenerate the universal SDK slice from the contract reference
   (`make runtime-slice`) so the `sleipnir.<group>` namespace and any new error codes land in the
   committed slice; export the namespace from the SDK `index.ts`. Configured policy the app declares
   (allowed URL schemes here) is recorded in the contract JSON as a top-level policy list, beside
   `filesystemScopes`. Add focused Odin unit tests (validation + gate + seam) and a frontend test
   (command mapping + error propagation).

### Safe external URLs (`shell.openExternal`, ticket 07)

- **One method, never generic shell access.** `sleipnir.shell.openExternal(url)` opens a validated
  external URL with the OS default handler. There is no command execution, shell script, executable
  path, argument or environment injection (prompt §6). The opener (`xdg-open`) receives the URL as a
  **separate `argv` element**, so no shell ever interprets the input — the URL is never assembled
  into a shell command.
- **Deny-by-default + strict validation.** `authorize()` refuses the call unless the build granted
  `shell.openExternal`. Then the capability parses the URL, normalizes the scheme, and rejects: an
  empty URL, a missing/malformed scheme, any character no valid URI may carry unencoded (which is
  how shell-metacharacter payloads are refused), and any scheme outside the effective allowlist.
- **Scheme allowlist.** The always-allowed defaults are `https`, `http`, `mailto`. An app may **add**
  schemes through `capabilities.shell.openExternal.schemes` (a malformed scheme fails config
  validation); the effective allowlist is `defaults ∪ configured` and can never be narrowed below
  the defaults. It is recorded in the contract's `urlSchemes` policy list.
- **Errors:** `INVALID_URL`, `URL_SCHEME_DENIED`, `OPEN_EXTERNAL_FAILED`, plus the gate's
  `CAPABILITY_DENIED` — catalogued in [error-model.md](error-model.md).

### Application directories (`paths.getApplicationDirectories`, ticket 08)

The second capability through the shared descriptor — a thin, uniform repeat of the ticket-07 steps,
so it needs no new mechanism (one package, one permission, one reserved command, one injectable
seam).

- **One method, directory strings only.** `sleipnir.paths.getApplicationDirectories()` returns
  `ApplicationDirectories { data, config, cache, resources }` — the app's logical directories as
  absolute paths (prompt §11). It takes no input, so the generated method is no-argument (like
  `application.getInfo()`).
- **Obtaining a path is NOT filesystem access.** `paths.read` grants the *strings* only; reading or
  writing any of them still requires the scoped filesystem capability and its own declared scopes.
  This separation is the capability's keystone invariant — a path handed out here is inert until an
  `fs.*` grant covers it (a unit test asserts an `fs` op on the returned `data` path is still denied).
- **No environment exposure, no home-directory dump.** `data`/`config`/`cache` are the same
  identifier-scoped `$APP_DATA` / `$APP_CONFIG` / `$APP_CACHE` roots the filesystem capability derives
  from the XDG base directories (**reused, not re-implemented** — `filesystem.resolve_app_root`);
  `resources` is the running executable's own directory (the read-only bundled-resource root), behind
  an injectable `Resources_Locator` seam so the whole path is headless-testable. No raw environment
  variable is ever returned.
- **Honest failure.** An app with no configured identifier cannot derive the `$APP_*` roots and
  surfaces `CAPABILITY_UNAVAILABLE` — the same honest degradation the filesystem `$APP_*` paths give,
  never a silent `$HOME` fallback. This capability adds **no new error code** (it reuses the gate's
  `CAPABILITY_DENIED` and `CAPABILITY_UNAVAILABLE`).

### Desktop notifications (`notifications.show` / `notifications.isAvailable`, ticket 09)

A capability through the shared descriptor with a runtime backend and a typed event — the same uniform
repeat of the ticket-07 steps, plus the first capability to wire an availability **probe** and to
materialise an embedded icon like the tray.

- **One method, plus an availability query.** `sleipnir.notifications.show({ title, body?, icon?, tag?,
  silent? })` shows a desktop notification and returns `{ id }` — a **stable application-scoped id that is
  never reused** for the runtime's lifetime, so a later activation event can never be misattributed.
  `sleipnir.notifications.isAvailable()` returns `{ available }` — whether a notification daemon is
  running right now, distinct from the permission grant (§2). Both are gated by the single
  `notifications.show` permission.
- **Backend = the freedesktop `org.freedesktop.Notifications` D-Bus interface**, chosen over libnotify
  because it needs **zero new dependencies** (gio/glib are already linked, per ticket 01) and its
  `ActionInvoked` signal gives real activation. Isolated behind an injectable `Notification_Backend` seam
  so the registry — validation, tag/replace, the id mapping, activation and closure — is fully
  headless-testable; production wires the daemon.
- **Icons are embedded asset keys only.** `icon` names a key into the compiled-in archive (`.png`/`.svg`);
  it is materialised to a temp file exactly like the tray icon. A host path is **never** accepted across
  the bridge (§18/§3), so a page cannot point a notification at an arbitrary file.
- **Activation is a typed event, never a callback.** When the daemon reports the user acting on a
  notification it emits `sleipnir:notifications:activated { id }` (the stable id) through the shared event
  system, broadcast to every window; the application decides what to do (§3/§18 — no arbitrary native
  hop). Activation is armed **only when the daemon advertises the `actions` capability**; where it does
  not, no action is attached and no activation can falsely fire (honest omission, §3).
- **Tags collapse repeats.** A `tag` already seen updates the daemon's existing notification in place (via
  the freedesktop `replaces_id`) instead of stacking a new banner; a fresh tag (or none) is a new
  notification. `silent` suppresses the daemon's sound.
- **Honest failure.** No daemon → availability `unavailable` and `NOTIFICATIONS_UNAVAILABLE` (never a fake
  notification, §3); a daemon that refuses the call → `NOTIFICATION_FAILED`. The notification session is a
  long-lived resource released deterministically by a shutdown hook (unsubscribe the daemon signals, drop
  the bus connection); shown notifications are the user's and are not reclaimed.
- **Errors:** `INVALID_NOTIFICATION`, `INVALID_NOTIFICATION_ICON`, `NOTIFICATIONS_UNAVAILABLE`,
  `NOTIFICATION_FAILED`, plus the gate's `CAPABILITY_DENIED` — catalogued in
  [error-model.md](error-model.md).

### File drag-and-drop (`sleipnir:drag-drop:*`, ticket 11)

The one **event-driven** native capability — the OS initiates it, so there is **no reserved RPC command and
no TypeScript wrapper**. The frontend listens for typed events; a dropped path is authorized like a
dialog-selected one. The mechanism (a native GTK drag-dest on the WebView widget) was proven on real
hardware by spike 05.

- **Three reserved events, no command.** A drag entering, leaving without dropping, and a completed drop
  are `sleipnir:drag-drop:entered`, `:left` and `:dropped`, delivered to the **originating window** on its
  UI thread through the shared event system (§24). `entered`/`left` carry `{ windowId }`; `dropped` carries
  `FilesDroppedEvent { windowId, files: DragDropFile[], x?, y? }` with `DragDropFile { path, name }`. No
  native handle ever crosses the seam (§18). Because there is no invoke, drag-drop is the one capability
  **not** on the `authorize()` path — see below for how it is gated.
- **`dragDrop.files`, checked once at mount.** The grant is deny-by-default like every other; a build that
  does not declare `capabilities.dragDrop.files` never has the native drop target installed, so **no drop
  event fires and no path is authorized**. The check is at `dragdrop_mount` (called from `wire_window` for
  every window), not on a dispatch path — the only sensible place for a gate on an OS-initiated event.
- **A dropped path is a dialog-selected path (§5/§16).** Each dropped path is canonicalized (symlink-
  resolved) and registered into the temporary-authorization store (`fs_auth`) as a **`.Read`** grant — a
  dropped **file** file-scoped, a dropped **directory** directory-scoped. A drop conveys intent to *read*;
  write stays deny-by-default. The grant is therefore application-scoped, revocable, and revoked at
  shutdown for free, exactly like a dialog selection. Dropped paths never silently become unrestricted
  filesystem paths.
- **No new shutdown hook (spike 05).** Drag-drop adds no long-lived resource: its only persistent state is
  the `fs_auth` grants (already cleared by the existing step-6 `fs_auth_revoke_all`), and the native drag-
  dest dies with its window's widget. So unlike shortcuts/notifications, there is no drag-drop shutdown
  step — the existing filesystem-auth revoke covers it.
- **Only file drops; `dragDrop.text` deferred.** Only `text/uri-list` is a registered drop target and only
  `file://` URIs become paths, so any non-file drag (plain text, a bare URL) is rejected **structurally**
  before any data transfer — a fabricated path never crosses the seam (§5). Text-drop support is documented-
  deferred this release (not a dead grant), so `files` is the only `dragDrop` permission field.
- **Injectable `Drag_Backend` seam.** The mount-gating and the drop-processing core (`process_drop`:
  target resolution → per-path authorization → payload) are headless-tested with a fake backend; the native
  GTK drag-dest + on-screen drop are HITL-confirmed by the Native Capability Showcase (ticket 20).
- **Errors:** `DRAG_DROP_UNAVAILABLE` (the drop target could not be installed on the WebView) and
  `INVALID_DROPPED_PATH` (a dropped path could not be resolved — skipped, never authorized) — the
  capability's honest-failure catalogue, surfaced in logs rather than a command response (there is none).
  Catalogued in [error-model.md](error-model.md).

### Filesystem watchers (`sleipnir.fs.watch.*`, ticket 12)

The first capability with a genuine **background worker thread** and the first with a **nested**
TypeScript namespace. Watching is command-driven (`start`/`get`/`list`/`stop`) but its change
notifications arrive asynchronously and are delivered as a reserved typed event.

- **A nested `fs.watch.*` namespace.** The four reserved commands `sleipnir:fs:watch:start|get|list|stop`
  project to `fs.watch.start(...)` / `.get(id)` / `.list()` / `.stop(id)` — the first capability to use a
  deeper-than-two-segment name, fulfilling the descriptor mapping's "each remaining segment nests"
  (names.odin). `start(path, { recursive?, events? })` returns a `FileWatcher { id, path, recursive }`;
  `list` returns `FileWatcher[]`; `stop` returns void. All four are gated by the single
  `filesystem.watch` permission through the same `authorize()` choke point.
- **Scoped like the filesystem, watched like inotify.** The watched path is authorized on the UI thread
  **before** any native watch, against the configured `capabilities.filesystem.watch` scopes with the
  *same* realpath + component-prefix containment as read/write — so a watcher can never escape its scope,
  and a symlink out of the tree is `SYMLINK_ESCAPE`. A path outside the scopes is `WATCH_PATH_NOT_ALLOWED`.
  Watching is independent of read/write (a watch scope grants change observation, never contents) and
  temporary dialog/drop grants never extend to it. The Linux backend is **inotify** — stdlib-only
  (`core:sys/linux`), **zero new dependencies** — one instance and one reader thread for the whole app;
  a recursive watch adds a watch per real subdirectory (symlinked dirs are not followed) and picks up new
  subdirectories as they are created.
- **Worker-to-UI only through the event channel (§24).** The reader thread never touches the WebView,
  a window, or any UI resource — it decodes inotify records and emits one typed
  `sleipnir:fs:watch:event` (`FileWatchEvent { watcherId, kind, path, oldPath? }`, `kind` one of
  `created`/`modified`/`removed`/`renamed`) through `emit_to_all_windows`, which marshals onto the UI
  thread. Moves are correlated by cookie into a `renamed` (with `oldPath`); a move out of the tree reads
  as `removed`, a move in as `created`. Consecutive identical `modified` events are coalesced; ordering is
  best-effort where inotify semantics require. Only strings cross the seam — never a descriptor.
- **Injectable `Watch_Backend` seam.** The registry (id lifecycle, limit, get/list/stop), the inotify
  buffer decode and the create/modify/remove/rename translation are headless-tested with a fake backend;
  the on-screen reader thread + delivery are HITL-confirmed by the Native Capability Showcase (ticket 20).
- **Application-owned, no persistent watchers.** Watchers belong to the application (not a window). The
  reader thread and every inotify watch are stopped and joined during the deterministic shutdown sequence
  (right after the task workers), before any app state is freed — there are no cross-restart watchers
  (prompt §8). `WATCH_LIMIT_REACHED` caps the number of active watchers; a repeated stop of an
  already-stopped watcher is `WATCHER_ALREADY_STOPPED`, an unknown id `WATCHER_NOT_FOUND`, a native
  create failure `WATCHER_CREATION_FAILED`.
- **Errors:** `WATCHER_NOT_FOUND`, `WATCHER_ALREADY_STOPPED`, `WATCHER_CREATION_FAILED`,
  `WATCH_PATH_NOT_ALLOWED`, `WATCH_LIMIT_REACHED`, plus the gate's `CAPABILITY_DENIED` — catalogued in
  [error-model.md](error-model.md).

### Deep links (`sleipnir.deepLinks.*`, ticket 13)

Half command-driven (the launch link), half event-driven (later links). The capability does everything
**after** the runtime holds a deep-link URL string — parse, validate, expose, emit — but deliberately does
**not** perform OS scheme registration this release; that boundary is drawn and justified in
[deep-links.md](deep-links.md). **Do not read this as "Sleipnir registers itself as a `myapp://` handler"** —
it does not; wiring the desktop to hand Sleipnir those links is a packaging step (0.7.0).

- **`getInitial()` + `onOpen(cb)`.** `sleipnir.deepLinks.getInitial()` (reserved command
  `sleipnir:deep-links:get-initial`, permission `deepLinks.read`) resolves to the deep link the app was
  launched with, or `null`. `sleipnir.deepLinks.onOpen(handler)` subscribes to the reserved
  `sleipnir:deep-links:opened` event (`DeepLink { url, scheme }`) for links that arrive while running, and
  returns an unsubscribe function. Both come through the SDK's `deepLinks` namespace, which composes the
  generated `getInitial` wrapper (unwrapped from its `{ link? }` envelope) with the hand-written `onOpen`.
- **Configured schemes are the grant.** Schemes come only from `capabilities.deepLinks.schemes`; a link
  whose scheme is not declared is `DEEP_LINK_SCHEME_DENIED`, and a malformed link (empty, no scheme, not
  `scheme://…`, or carrying a character no valid URI may) is `INVALID_DEEP_LINK`. Validation — pure and
  headless, mirroring `shell.openExternal` — runs on **every** entry point, including the `argv`-captured
  launch link, so an unconfigured scheme is never silently surfaced. Declaring at least one scheme grants
  `deepLinks.read` (the list *is* the grant, like the filesystem scope lists); a build that declares none
  has no deep-link capability. `authorize()` is unchanged — holding a link is not a capability escalation.
- **The string seam is the sole adapter.** One internal path, `accept_deep_link(app, raw_url, initial)`,
  runs the exact validate → store/emit chain for any raw URL string. The only OS adapter this release
  reads the launch link from `argv` at startup (`<binary> <url>`); a future 0.7.0 `GApplication` `open`
  handler would call the same seam. Tests and the Showcase call it directly — "a URL in, as if from the
  OS" — so the whole capability is exercised with no display, no `.desktop`, no compositor.
- **Invariants (§7).** No implicit navigation — the runtime never loads a link into a WebView; it only
  stores it (`getInitial`) or emits the typed event, and the **frontend** decides how to interpret the
  route. No implicit window creation — a link arriving with no window just stores/emits. Application-scoped
  — a link broadcasts to every window, never a privileged one. A link handed in during shutdown is
  `DEEP_LINK_UNAVAILABLE` (the existing `>= .Stopping` guard) — deep links own no thread/session/registry,
  so they add **no** shutdown step (like drag-drop).
- **Errors:** `INVALID_DEEP_LINK`, `DEEP_LINK_SCHEME_DENIED`, `DEEP_LINK_UNAVAILABLE`, plus the gate's
  `CAPABILITY_DENIED` — catalogued in [error-model.md](error-model.md).

## Handed to implementation

- The dialog/clipboard TS surface is documented for consumers in
  [typescript-api.md](typescript-api.md).
- Filesystem capabilities follow the same path — [filesystem.md](filesystem.md).
- Task control commands (`sleipnir:task:*`) are reserved runtime commands but are **not** permission-
  gated (they aren't in the capability config) — [tasks.md](tasks.md).
- New error codes introduced here: `RESERVED_NAMESPACE`, `CAPABILITY_DENIED`,
  `CAPABILITY_UNAVAILABLE`, `UNKNOWN_CAPABILITY`, `DIALOG_FAILED`, `CLIPBOARD_READ_FAILED`,
  `CLIPBOARD_WRITE_FAILED` — catalogued in [error-model.md](error-model.md).
