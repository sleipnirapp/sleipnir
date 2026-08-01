# Threading & lifecycle

Related: [application-lifecycle.md](application-lifecycle.md) (the state machine),
[shutdown.md](shutdown.md) (the deterministic shutdown order), [tasks.md](tasks.md),
[application-state.md](application-state.md),
[filesystem.md](filesystem.md#user-selected-authorization) (auth revocation at shutdown),
[error-model.md](error-model.md) (`RUNTIME_SHUTTING_DOWN`).

Minimal, explicit threading; shutdown folded into the existing lifecycle. No general-purpose async
runtime (prompt §19).

## No public `ui_dispatch`

Worker→UI needs are fully covered without one:

- task events + progress ride the thread-safe [`emit`](events.md);
- capability RPC runs **synchronously on the UI thread**;
- bulk/blocking work lives inside [tasks](tasks.md) that call thread-safe Odin APIs directly on their
  worker thread.

`webview_dispatch` / `eval` stay `@private` (internal to `emit`). Build a general dispatch primitive
only when a concrete capability needs it. *(Rejected: exposing `ui_dispatch(app, proc)` now — a
general async primitive §19 forbids, with no caller.)*

## Thread map (prompt §19)

```text
WebView / native window ........ UI thread only
Capability RPC (dialog/clipboard/fs) ... synchronous on the UI thread
Background task ................ worker thread (thread-per-task)
Bulk / blocking filesystem ..... inside a task (worker thread), thread-safe Odin APIs
Worker-generated event ......... queued to the UI thread via emit
Capability / task / event registries ... immutable after startup
Temporary authorization store .. synchronized
Task registry .................. synchronized
Application state .............. application-owned; runtime never locks
```

This resolves the F1-sync vs. §19-worker tension: **direct `fs.*` RPC is synchronous on the UI
thread; bulk fs runs inside a task**.

## Shutdown — folded into `run()`/`destroy()`

The runtime **auto-tears-down** as `run()` unwinds (the native loop returns). The app lifecycle stays
`create → run → destroy` with **no new required step** — the runtime owns its task-thread teardown.
The full lifecycle state machine (`Created → Starting → Running → Stopping → Stopped → Destroyed`)
and the exact deterministic shutdown order live in their own docs:

- **[application-lifecycle.md](application-lifecycle.md)** — the states, transitions, exit reasons
  and lifetime policy.
- **[shutdown.md](shutdown.md)** — the authoritative eight-step shutdown order and its guarantees.

The threading-relevant facts that motivate that order:

- Once `begin_shutdown` claims `Running → Stopping`, every new-work site (`emit`, task start, window /
  menu / tray ops, and application command `dispatch`) refuses with a structured
  `RUNTIME_SHUTTING_DOWN` (or, for `emit`, a silent drop) — this is the same not-`.Running` guard the
  event channel already used, generalized across the ordinal `>= .Stopping` check.
- **App state outlives workers**: the runtime cancels and JOINS task threads *first* in the shutdown
  order, before any state is freed, so the caller safely frees state at `destroy` time (the F3
  guarantee). No UI/WebView work runs on a worker; a worker that finishes mid-shutdown only emits, and
  that emit is dropped.
- **Repeated shutdown is safe** — the first accepted reason wins and is frozen; every teardown hook is
  idempotent, so the sequence releases each resource exactly once.

*(Rejected: an explicit `shutdown()` step — a mandatory new phase every app must remember; forgetting
it would leak runtime threads and skip revocation.)*
