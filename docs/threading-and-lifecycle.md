# Threading & lifecycle

Related: [tasks.md](tasks.md), [application-state.md](application-state.md),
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
`create → run → destroy` with **no new required step** — but the runtime now owns its task-thread
teardown (a shift from today's caller-joins-everything contract).

```text
run() returns ─▶ state = .Closing        # new capability ops + task starts → RUNTIME_SHUTTING_DOWN
             ─▶ cancel + join runtime-owned task threads      (tasks.md / S2)
             ─▶ revoke all temporary auths                    (filesystem.md / S5)
             ─▶ drain / ignore late events safely
             ─▶ state = .Closed
destroy() ─▶ release native handles + free   (idempotent, unchanged)
```

- **Lifecycle state** gains **`.Closing`** between `.Running` and `.Closed`. The new-op rejection
  extends `emit`'s existing not-`.Running` guard.
- **Pending TS promises** for in-flight ops receive a structured `RUNTIME_SHUTTING_DOWN` error.
- **Repeated shutdown is safe** (idempotent).
- **App state outlives workers**: the runtime joins task threads *before* `run()` returns, so the
  caller safely frees state at `destroy` time (the F3 guarantee).

*(Rejected: an explicit `shutdown()` step — a mandatory new phase every app must remember; forgetting
it would leak runtime threads and skip revocation.)*

## Implementation notes

- `app.odin`: add `.Closing`; `run()` gains the teardown sequence; update the ownership-contract
  comment (`app.odin:21-38`) — the runtime now joins its task threads.
- The **ownership-contract change (runtime joins task threads)** is a documented behavior change from
  `0.1.0` — recorded in [CHANGELOG-0.3.0-alpha.md](CHANGELOG-0.3.0-alpha.md).
