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
    req_info:   ^Type_Info,           // captured at registration per F2 (application-contract.md)
    res_info:   ^Type_Info,
}
```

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

### The five capabilities (minimal, forward-compatible)

| Command | Permission | Request → Response |
|---|---|---|
| `sleipnir:dialog:open-file` | `dialog.open` | `OpenFileOptions{title?, filters?, initialDirectory?}` → `{cancelled, files: SelectedFile[]}` |
| `sleipnir:dialog:open-directory` | `dialog.open` | `OpenDirectoryOptions{title?, initialDirectory?}` → `{cancelled, directory?: SelectedDirectory}` |
| `sleipnir:dialog:save-file` | `dialog.save` | `SaveFileOptions{title?, suggestedName?, filters?, initialDirectory?}` → `{cancelled, path?}` |
| `sleipnir:clipboard:read-text` | `clipboard.readText` | `{}` → `{text: string}` (empty string when no text — documented) |
| `sleipnir:clipboard:write-text` | `clipboard.writeText` | `{text: string}` → `{}` |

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

**Deferred without a contract break** (the ROADMAP leans against them this release):
`dialog:message` (→ 0.5.0 "richer dialogs"), `clipboard:clear` (unused by the Notes workflow), and
**multi-select** — `open-file`'s `files:[]` holds **0-or-1** entry now, so `multiple=true` can be
added later with no wire change. `initialDirectory` is a small GTK addition
(`set_current_folder`); `filters` reuse the existing bare-ext → `*.ext` mapping.

### Behavior

- **Cancellation is not an error** — returns an ok response with `cancelled: true` (prompt §5).
- Backend failure / no window → `DIALOG_FAILED`; clipboard failures →
  `CLIPBOARD_READ_FAILED` / `CLIPBOARD_WRITE_FAILED`. `authorize()` raises `CAPABILITY_DENIED`
  before any native call. All codes: [error-model.md](error-model.md).
- **Returned paths become *eligible* for authorization** but do **not** auto-grant filesystem
  access — the app must call `fs.authorizeUserPath` explicitly. See
  [filesystem.md](filesystem.md#user-selected-authorization).
- **Implementation reuse + boundary cleanup:** the `dialogs`/`clipboard` package procs are
  refactored to take the **native window (`rawptr`)** instead of `^runtime.App`, which **removes
  their `import "../runtime"` dependency** entirely. The handler passes
  `webview.native_window(ctx.view)`.

## Handed to implementation

- The dialog/clipboard TS surface is documented for consumers in
  [typescript-api.md](typescript-api.md).
- Filesystem capabilities follow the same path — [filesystem.md](filesystem.md).
- Task control commands (`sleipnir:task:*`) are reserved runtime commands but are **not** permission-
  gated (they aren't in the capability config) — [tasks.md](tasks.md).
- New error codes introduced here: `RESERVED_NAMESPACE`, `CAPABILITY_DENIED`,
  `CAPABILITY_UNAVAILABLE`, `UNKNOWN_CAPABILITY`, `DIALOG_FAILED`, `CLIPBOARD_READ_FAILED`,
  `CLIPBOARD_WRITE_FAILED` — catalogued in [error-model.md](error-model.md).
