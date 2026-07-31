# Application-owned state

Related: [threading-and-lifecycle.md](threading-and-lifecycle.md) (state outlives tasks),
[tasks.md](tasks.md) (task context reaches state).

Applications attach **explicitly owned** state to the runtime. No DI container, no service locator,
no hidden mutable global. Today handlers deliberately receive **no `^App`** and no state slot; F3
relaxes that invariant *only* enough to expose state.

## Storage — a caller-owned `rawptr`

`App_Config` gains a public `state: rawptr` (any `^T` converts implicitly). `create` copies the
pointer into `app.user_state: rawptr` (named to avoid colliding with the existing `App.state`
`Lifecycle` field). The runtime stores the **pointer only** — it never copies, serializes, or frees
the pointee. The caller owns it, consistent with the existing ownership contract; `destroy` leaves
user state alone.

```odin
App_State :: struct {
    notes:       Notes_Service,
    preferences: Preferences,
}

state := App_State{ notes = notes_service }

app, err := sleipnir.create(.{
    title = "Sleipnir Notes",
    state = &state,          // just works — ^App_State converts to rawptr
})
```

- State is an ordinary Odin value/pointer; never serialized automatically; never synchronized to the
  frontend.

## Access — a polymorphic accessor

Handlers and tasks recover state with a plain cast — the **single explicit place the type is named**:

```odin
sleipnir.state(ctx, $T) -> ^T     // e.g. s := sleipnir.state(ctx, App_State)
```

- **No generics on `App`.** The command registry, `dispatch`, the adapter, events, and the bridge are
  all **untouched**. *(Rejected: a parametric `App($State)` — it would ripple `$State` through the
  entire runtime to thread one pointer the internals don't care about.)*
- **No runtime typeid check.** A safety net would force either `any`-storage (footgun: `any = &tmp`
  captures a temporary) or generics; the `$T` at the call site is the explicit contract, and the app
  owns correctness like any cast.

## Context — state pointer only, not `^App`

`Command_Context` gains `user_state: rawptr` (alongside whatever the capability path needs) — **not**
`^App`. The [task context](tasks.md) carries the same handle. This **preserves the deliberate
"handlers don't receive `^App`" rule**: a handler can reach its state but still cannot touch the
registry, call `run`/`close`, or see the WebView. (Capability handlers get the state pointer through
the privileged `Capability_Context` — see [native-capabilities.md](native-capabilities.md).)

## Thread-safety — explicit, runtime never locks

Commands run on the UI thread, tasks on workers; both receive the same `user_state` pointer. If the
app shares mutable state across them, **the app synchronizes it** (documented, per prompt §19). The
runtime provides no implicit locking and no automatic frontend sync.

## Lifetime — state outlives tasks

The caller owns the pointee. The lifecycle `create → run → destroy` already frees state after workers
stop, **provided** shutdown cancels/joins active tasks before control returns to the caller for
`destroy`. That ordering is guaranteed by the runtime — see
[threading-and-lifecycle.md](threading-and-lifecycle.md). Per-`App` pointer, no hidden globals;
instances are isolated by construction.
