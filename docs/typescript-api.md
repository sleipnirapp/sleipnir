# TypeScript API

Consumer views of: [S1 dialog/clipboard](native-capabilities.md), [S4/S5/S6 filesystem](filesystem.md),
[S2 tasks](tasks.md), [S3 events](events.md), [X5 errors](error-model.md). Generation:
[application-contract.md](application-contract.md).

The official frontend API for controlling native capabilities. It is framework-agnostic (no React /
Vue / Svelte / Solid dependency), fully typed, promise-based, tree-shakeable where practical,
Vite-compatible, and backed by the existing RPC protocol and capability gate.

## Package identity — `@sleipnir/runtime`

- **Rename** `@sleipnir/api` → **`@sleipnir/runtime`** (folder too: `packages/api` →
  `packages/runtime`), matching the prompt's examples verbatim so docs/codegen carry no divergence
  caveat. Churn is ~11 mechanical sites (package `name`, 2 Vite aliases, 2 tsconfig `paths`, 1
  workspace script, 5 imports + header/README), zero logic. This rename must land **before/with**
  codegen — per-app generated files bake `@sleipnir/runtime` into their import lines.
- **Consumption stays a Vite source alias** — no built/published npm package this release (out of
  scope). The alias already delivers framework-agnostic ESM with no build/runtime server.

## Canonical export style — named exports

```ts
import { invoke, listen, dialog, clipboard, fs, tasks, events, commands } from "@sleipnir/runtime";
```

This is **exactly** what the generator emits (`export const dialog` / `fs` / `commands`), so generated
and hand-written code stay cleanly separated with **no aggregation barrel** bridging them;
tree-shakeable; smallest surface. The hand-written SDK keeps exporting the primitives
(`invoke`/`listen`/`once`/`isSleipnir`/`SleipnirError`); generated files add `dialog`/`fs`/`commands`
as **sibling named exports**.

> The prompt's headline `sleipnir.dialog.openFile` namespace-object form is documented only as an
> **optional, non-canonical convenience** — *not* maintained as a second surface (prompt §1: "pick
> one, don't duplicate").

## Generated vs. hand-written (clear separation)

| Layer | Home | Source |
|---|---|---|
| Primitives (`invoke`, `listen`, `once`, `SleipnirError`, `isSleipnir`) | hand-written SDK `src/` | authored |
| `tasks.*` facade (filters `sleipnir:task:*` by `taskId`) | hand-written SDK `src/` | authored ([tasks.md](tasks.md)) |
| `dialog` / `clipboard` / `fs` / `events` / task raw wrappers for `sleipnir:*` | `packages/runtime/src/generated/` (committed) | generated ([application-contract.md](application-contract.md)) |
| `commands.<group>.<name>` + app event/task wrappers | `<app>/frontend/src/generated/` | generated per-app |

Generated wrappers call the existing low-level `invoke`/`listen`. **Raw `invoke` remains public as an
escape hatch** for application commands — but it **cannot bypass capability enforcement** (the gate is
in `dispatch()`, [native-capabilities.md](native-capabilities.md)); a hand-typed
`sleipnir:dialog:open-file` hits the same `authorize()` as the wrapper.

## Capability surfaces (consumer view)

### Dialog & clipboard ([native-capabilities.md](native-capabilities.md))

```ts
const result = await sleipnir.dialog.openFile({
  title: "Import notes", multiple: false,
  filters: [{ name: "Notes", extensions: ["json", "md"] }],
});
if (!result.cancelled) { /* result.files[0].path */ }

const dir  = await sleipnir.dialog.openDirectory({ title: "Select Markdown directory" });
const save = await sleipnir.dialog.saveFile({ title: "Export notes", suggestedName: "notes.json" });

// Richer dialogs (0.5.0): message alert + yes/no confirm. `windowId` is optional (empty = main window).
await sleipnir.dialog.message({ title: "Import complete", message: "42 notes imported.", level: "info" });
const { confirmed } = await sleipnir.dialog.confirm({
  title: "Delete note", message: "This cannot be undone.", confirmLabel: "Delete", cancelLabel: "Keep",
});
if (confirmed) { /* ... */ }   // a cancel resolves to { confirmed: false }, never throws

const { text } = await sleipnir.clipboard.readText();  // text is "" when empty (documented)
await sleipnir.clipboard.writeText({ text: "Copied from Sleipnir" });
const { hasText } = await sleipnir.clipboard.hasText(); // presence only — never reads the contents
await sleipnir.clipboard.clear();                       // replaces the contents with empty text
```

Cancellation is **not** an error (`{ cancelled: true }`). `hasText`/`clear` (0.5.0) reuse the
`readText`/`writeText` permissions. Full shapes + the deferred `multiple` in
[native-capabilities.md](native-capabilities.md).

### Filesystem ([filesystem.md](filesystem.md))

```ts
const content = await sleipnir.fs.readText("$APP_DATA/notes.json");
await sleipnir.fs.writeText("$APP_DATA/notes.json", serialized);
const exists  = await sleipnir.fs.exists("$APP_CONFIG/settings.json");
const entries = await sleipnir.fs.listDirectory(selected.path);   // DirectoryEntry[]
const bytes   = await sleipnir.fs.readBytes(path);                // Uint8Array (base64 on the wire)

// user-selected paths are authorized explicitly and temporarily:
const auth = await sleipnir.fs.authorizeUserPath({ path: file.path, access: "read" });
try   { await sleipnir.fs.readText(file.path); }
finally { await auth.revoke(); }

// filesystem watchers — a nested fs.watch.* namespace (permission filesystem.watch):
const w = await sleipnir.fs.watch.start({ path: "$APP_DATA/projects", recursive: true, events: [] });
listen<{ watcherId: string; kind: string; path: string; oldPath?: string }>(
  "sleipnir:fs:watch:event",
  (e) => { /* e.kind is "created" | "modified" | "removed" | "renamed" */ },
);
const all = await sleipnir.fs.watch.list();   // FileWatcher[]
await sleipnir.fs.watch.stop({ id: w.id });
```

The watched path must fall within a declared `capabilities.filesystem.watch` scope (independent of
read/write, and symlink-escape-checked the same way). `events` optionally narrows the reported kinds
(empty = all). Change events arrive on the reserved `sleipnir:fs:watch:event` channel — watchers are
application-scoped, so every window receives them. There are no persistent watchers; all are stopped at
shutdown.

### Tasks ([tasks.md](tasks.md))

```ts
const task = await sleipnir.tasks.start("notes:import", { source: "Json_File", path, authId: auth.id });
const stop = sleipnir.tasks.onProgress(task.id, p => updateProgress(p));   // filters by taskId
sleipnir.tasks.onCompleted(task.id, report => { /* ... */ });
await sleipnir.tasks.cancel(task.id);
```

### Notifications ([native-capabilities.md](native-capabilities.md))

```ts
if ((await sleipnir.notifications.isAvailable()).available) {
  const { id } = await sleipnir.notifications.show({
    title: "Build finished", body: "All tests passed", icon: "/icons/ok.png", tag: "build", silent: false,
  });
  // `id` is a stable, never-reused application-scoped id.
}

// A click on the notification broadcasts a typed activation event (armed only where the daemon
// supports actions — otherwise it simply never fires; no fake activation).
listen<{ id: string }>("sleipnir:notifications:activated", ({ id }) => { /* focus the relevant view */ });
```

`icon` is an **embedded asset key** (`.png`/`.svg`), never a host path. A repeated `tag` updates the
existing notification in place. No daemon → `NOTIFICATIONS_UNAVAILABLE` (never a fake notification).

### File drag-and-drop ([native-capabilities.md](native-capabilities.md))

Drag-and-drop is **event-driven** — there is no `sleipnir.dragDrop` namespace to call. Grant
`capabilities.dragDrop.files`, then `listen` for the typed events; the payload types
(`FilesDroppedEvent`, `DragDropFile`) come from the generated contract.

```ts
import { listen } from "@sleipnir/runtime";
import type { Files_Dropped_Event } from "@sleipnir/runtime";

listen("sleipnir:drag-drop:entered", () => highlightDropZone(true));
listen("sleipnir:drag-drop:left", () => highlightDropZone(false));
listen<Files_Dropped_Event>("sleipnir:drag-drop:dropped", ({ files }) => {
  highlightDropZone(false);
  // Each dropped path is already authorized (temporary READ; a directory is subtree-scoped), so it can
  // be passed straight to the filesystem capability — no separate authorize step.
  for (const f of files) console.log(f.name, f.path);
});
```

Without the `dragDrop.files` grant no drop event ever fires. Only file drops are surfaced (non-file drags
are rejected structurally); text-drop support is deferred this release.

### Deep links ([deep-links.md](deep-links.md))

`sleipnir.deepLinks` receives custom-scheme URLs. `getInitial()` (permission `deepLinks.read`) resolves to
the deep link the app was launched with or `null`; `onOpen(handler)` subscribes to links that arrive while
running and returns an unsubscribe function. Grant `capabilities.deepLinks.schemes`; the runtime validates
every link against that allow-list and never navigates on your behalf. **Sleipnir does not register itself
as an OS scheme handler this release — that is a packaging step; see [deep-links.md](deep-links.md).**

```ts
import { deepLinks } from "@sleipnir/runtime";

const initial = await deepLinks.getInitial(); // DeepLink | null
if (initial) navigateTo(initial.url);

const off = deepLinks.onOpen((link) => navigateTo(link.url)); // off() to unsubscribe
```

### Events ([events.md](events.md))

```ts
const unlisten = events.notes.changed(event => { console.log(event.noteId); });
// listen/once stay public for dynamic event names (escape hatch); typed wrappers are canonical.
```

### Errors ([error-model.md](error-model.md))

```ts
try { await sleipnir.clipboard.readText(); }
catch (error) {
  if (error instanceof SleipnirError && error.code === "CAPABILITY_DENIED") showPermissionMessage();
}
```

`SleipnirError` exposes `code` (narrowed by the generated `SleipnirErrorCode` union), `message`,
`operation?`, `details?`. There is **no** `kind` (removed — `code` is the sole discriminant).

## Notes validation workflow


The extended Notes example is the release's **validation vehicle** — an import pipeline chaining every
new subsystem through **public APIs only** (no low-level RPC for dialog/clipboard/fs anywhere in the
frontend).

```text
[Import JSON] / [Import Markdown directory]
  → sleipnir.dialog.openFile / openDirectory                 (S1)
  → fs.authorizeUserPath({ path, access:"read" })            (S5; JSON file→exact, dir→recursive-root)
  → sleipnir.tasks.start("notes:import", …)                  (S2)
       ├─ sleipnir.fs.readBytes → parse (JSON array | per-.md file)   (S4/S6)
       ├─ store.create per valid note      (INCREMENTAL, ADDITIVE — never mutates/deletes existing)
       ├─ ctx.progress() → Import_Progress{ done, total }
       └─ ctx.cancelled() per item + between file reads       (cooperative)
  → task completed → Import_Report{ added, skipped, warnings[], cancelled }
  → notes:changed{ reason: Imported } fires ONCE at terminal  (S3; UI does one list refetch)
  → frontend revoke() the grant                               (X6 shutdown-revoke-all = backstop)

Export = the write-side mirror:
  [Export] → notes:export command → JSON string → dialog.saveFile
    → fs.authorizeUserPath({ access:"write" }) → TextEncoder → fs.writeFile → revoke()
```

### Design decisions

1. **Transactionality — incremental & additive.** Each valid note is committed via `store.create` as
   it is parsed. A cancel or a mid-stream invalid item leaves every note parsed-so-far committed and
   **never mutates or deletes pre-existing notes** ("must not corrupt existing notes" = per-note atomic
   commits; a consistent prefix, never a torn write). **No new store transaction machinery.** Document
   this: *import is additive and incremental.*
2. **One `notes:import` task, discriminated request.** `Import_Request{ source: Import_Source, path:
   string, authId: string }`, `Import_Source = enum { Json_File, Markdown_Directory }` (→ TS
   string-literal union). Dialog + `authorizeUserPath` run in the frontend **before**
   `tasks.start`; the task body is pure read + parse + store. JSON vs. Markdown differ only in the
   parser after the bytes are read.
3. **Grant lifecycle — frontend revokes on the task's terminal event.** The UI holds the `{id, revoke}`
   handle and calls `revoke()` on `completed`/`cancelled`/`failed` (or a `finally`). Read-only for
   import (file→exact-path, dir→recursive-root). Shutdown revoke-all is the catch-all.
4. **Events.** Progress + the import result travel as `sleipnir:task:*` events. `notes:changed` (a
   registered typed event, `Notes_Changed{ reason: enum { Created, Updated, Deleted, Imported } }`)
   fires **once at the task's terminal state**. The rich report lives **only** on the task's
   `completed` result (one source of truth). Existing single-mutation emits upgrade from bare
   `Changed{}` to the typed reason.
5. **Validation taxonomy — three tiers.** *Skip* (unsupported entries — non-`.md`, non-file: counted
   `skipped`, no noise) / *Warning* (a supported item that can't import — unreadable `.md`, JSON entry
   missing/mistyped `title`/`content`, empty note: item skipped, structured warning, **import
   continues**) / *Fatal* (JSON root not an array / unparseable, authorized path unreadable: **task
   fails** with a structured code; already-committed notes remain). Report: `Import_Report{ added:int,
   skipped:int, warnings:[]Import_Warning, cancelled:bool }`, `Import_Warning{ source, code:
   Import_Warning_Code, message }`. Fatal errors use the task-failed channel, never the report.
6. **S1 purity migration.** `cmd_copy` **deleted** — copy becomes pure frontend `notes:get →
   sleipnir.clipboard.writeText` (the "clipboard where useful" use). `cmd_export` **thinned** to a
   data-only `notes:export` returning a JSON string; the frontend drives
   `dialog.saveFile → authorizeUserPath(write) → TextEncoder → fs.writeFile → revoke()`.
7. **Trimmed `sleipnir.json` block** — see [capabilities.md](capabilities.md#example-the-notes-apps-declaration).
8. **Progress + cancellation.** `Import_Progress{ done:int, total:int }` (`total` known after a quick
   enumeration pass); no `phase` enum. Cancellation is a cooperative early-return yielding a
   `completed` `Import_Report{ cancelled:true, … }` with partial counts — one report type, one channel.

The full **Definition-of-done checklist** for implementation sessions is in
[implementation-running-order.md](implementation-running-order.md#definition-of-done). `Import_Warning_Code`
enum members are an implementation detail, not a design decision.

## Testable seams (prompt §24)

The SDK layer is unit-testable without a GUI: dialog/clipboard/fs **command mapping**, request
serialization, response parsing, structured errors, cancellation-result handling, namespace
generation, listener unsubscribe, generated-output type-checking, and **"raw invoke cannot bypass
permissions."**
