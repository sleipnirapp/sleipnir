# Typed application events

Related: [tasks.md](tasks.md) (task lifecycle events), [application-contract.md](application-contract.md)
(payload types + generated wrappers), [typescript-api.md](typescript-api.md) (the consumer surface).

Applications register **typed** events in Odin; TypeScript consumes them through generated, type-safe
wrappers. Today's events are emit-only with no registry, no declared catalog, and no shared type
contract (TS `listen<T>` is just a caller generic). This adds the registry — **without a second event
system** (prompt §12).

## Registration — a third registry (`app.events`)

Alongside `app.commands` and `app.capabilities`:

```odin
Event_Entry :: struct {
    payload_info: ^Type_Info,   // type_info_of(Payload), captured at registration (F2)
}

register_event :: proc(app: ^App, name: string, $Payload: typeid)
// e.g. register_event(app, "notes:changed", Notes_Changed)
```

- `Created`-only + **duplicate-name refused**, like `command()`/`capability()`.
- Events are a **separate per-kind namespace**: a name may exist as *both* a command and an event —
  they travel different channels (invoke request/response vs. receive push) and surface differently in
  the SDK. `register_event` rejects only duplicate *event* names.
- `sleipnir:` stays reserved across all three registries — public `register_event` refuses
  `sleipnir:*` → `RESERVED_NAMESPACE`.
- `Event_Entry` is deliberately thinner than `Command_Entry`/`Capability_Entry` (no request/response,
  only `payload_info`).

## Reserved runtime events

The runtime seeds its reserved `sleipnir:task:started` / `:progress` / `:completed` / `:failed` /
`:cancelled` (see [tasks.md](tasks.md)) into `app.events` at init via an **internal** registration
path that bypasses the public `sleipnir:*` refusal (mirroring how `sleipnir:task:*` are reserved
runtime *commands*). Each reserved name registers its own distinct payload struct (e.g. `completed`
carries `taskId` + the typed result). This makes them appear in the generated contract like any app
event **and** pass the enforced-emit check below.

Runtime lifecycle events beyond the task set are **out of scope** — shutdown is folded into
`run()`/`destroy()` without emitting (see
[threading-and-lifecycle.md](threading-and-lifecycle.md)).

## Enforced `emit` — registered ≡ emitted ≡ generated

`emit` keeps its generic signature but is upgraded from bare-string passthrough to
**registry-enforced**:

```odin
emit :: proc(app: ^App, name: string, payload: $T) -> bool {
    if sync.atomic_load(&app.state) != .Running { return false }   // unchanged post-shutdown guard
    entry, ok := app.events[name]
    if !ok { log("emit of unregistered event"); return false }      // unregistered fails clearly
    if type_info_of(T) != entry.payload_info {                      // pointer compare, cheap
        when ODIN_DEBUG { assert(false, "emit payload type ≠ registered type") }  // loud in dev
        log("emit payload type mismatch"); return false             // release: drop + log
    }
    // ... marshal + serialize_event + webview.eval (unchanged) ...
}
```

- Cost is a map lookup + one pointer compare, off any hot loop (events are infrequent).
- The dev-only `assert` catches the *programmer* bug of emitting an unregistered/mistyped event. It
  does **not** violate "malformed bridge input must never crash" — that rule governs the RPC *input*
  path, not internal API misuse, and the assert is `when ODIN_DEBUG` only; release builds drop + log.
- "Structured serialization errors" for events = this drop-and-log diagnostic, since a fire-and-forget
  emit has no caller to return an error to.
- The registry-enforced type is what makes the generated wrapper's payload type **real rather than
  advisory**.

## Worker→UI dispatch — nothing new

`emit` is already thread-safe (`webview.eval` marshals the injection onto the run-loop thread; drops
when not `.Running`). No new dispatch primitive and no second event system (prompt §12). Worker-emitted
app/task events ride the identical enforced `emit`.

## Generated wrappers & cleanup

The generator emits nested typed wrappers keyed by colon segments, each built **on top of** the
existing string-keyed `listen` and returning its unsubscribe function:

```ts
const unlisten = events.notes.changed(event => { console.log(event.noteId); });
// events.notes.changed(handler: (p: NotesChanged) => void): () => void
```

- `listen` / `once` stay **public** as the transport-level primitive (escape hatch for dynamic event
  names); the typed wrappers are the **canonical** surface — exactly mirroring raw `invoke` staying
  public under typed command wrappers (one pattern across both channels).
- The reserved `sleipnir:task:*` events get generated raw wrappers too; the ergonomic `tasks.*`
  facade that filters them by `taskId` is hand-written SDK ergonomics (see [tasks.md](tasks.md)).

## Errors

No S3-specific wire codes — enforced-emit failures are drop + log (no caller); reserved/duplicate-name
registration reuses `RESERVED_NAMESPACE` / `DUPLICATE_EVENT` (registration tier — see
[error-model.md](error-model.md)).
