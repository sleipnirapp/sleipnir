# Background task runtime

Related: [events.md](events.md) (task lifecycle rides the event channel),
[application-state.md](application-state.md) (task context reaches app state),
[threading-and-lifecycle.md](threading-and-lifecycle.md) (shutdown cancels + joins tasks),
[error-model.md](error-model.md) (task codes).

A minimal native task runtime for **blocking work off the UI thread**. Tasks are implemented in
Odin, registered by name, and controlled from TypeScript. This is deliberately *not* a general-
purpose async runtime (prompt §11).

## Worker model — thread-per-task, unbounded, no queue

Each `sleipnir:task:start` spawns one `core:thread`, joined on completion / cancel / shutdown. No
pool, no scheduler, no queue — the smallest thing that runs blocking work off the UI thread. Only
Odin-registered tasks are startable and the app controls starts, so unbounded is safe.

*(Rejected: a bounded pool + queue — introduces the scheduler/backpressure machinery §11 rules out,
for a release whose only task is one Notes import.)*

**Explicitly not built:** cron, delayed jobs, retries, priorities, persistence, task graphs,
distributed workers, a generic async runtime.

## Registration (Odin)

```odin
register_task(app, "notes:import", handler)
// handler: proc(ctx: ^Task_Context, req: $Req) -> ($Res, Task_Error)
```

F2 captures the request / progress / result `type_info` into a `Task_Entry` for the contract (see
[application-contract.md](application-contract.md)). Registration is `Created`-only + duplicate-name
refused, like `command()`/`capability()`. Only registered tasks may be started (prompt §11 — no
arbitrary task creation from TypeScript).

## Control surface — reserved runtime commands

`sleipnir:task:start` / `:get` / `:list` / `:cancel`. Startable **only by registered name**. These
are runtime-internal commands with task-registry access and are **not permission-gated** (tasks
aren't in the capability config).

## Task state & context

```odin
Task :: struct { id, name: string, status: Task_Status }
// status: pending → running → (completed | failed | cancelled)

Task_Context :: struct {
    id:         string,
    user_state: rawptr,     // from F3 — recover with sleipnir.state(ctx, $T)
    // cancelled() -> bool           : polls the atomic cancel flag
    // progress(current, total?, message?) : emits sleipnir:task:progress
}
```

- **IDs** are a monotonic counter (`task-<n>`).
- **Cancellation is cooperative** — an atomic flag the handler polls via `ctx.cancelled()`. `cancel`
  after completion → `TASK_ALREADY_FINISHED`; repeated cancel is safe.
- The **registry is synchronized** (mutex). Terminal task states are retained for the session (small;
  no persistence).
- The worker **never touches the WebView directly** — only via `emit`
  ([events.md](events.md)).

## Delivery — reuse the thread-safe `emit` channel

Task lifecycle = reserved runtime **events** `sleipnir:task:started` / `:progress` / `:completed` /
`:failed` / `:cancelled`, each carrying `taskId`, emitted via the existing thread-safe `emit`. There
is **no new dispatch primitive** (the general `ui_dispatch` question is settled as "not built" in
[threading-and-lifecycle.md](threading-and-lifecycle.md)); this honors prompt §12 "no separate
frontend event system."

- The **typed result rides the `completed` event payload** and is also retrievable via `tasks.get`.
- These reserved events **self-register** into the event registry so they appear in the contract and
  pass enforced-`emit` — see [events.md](events.md#reserved-runtime-events).

## TypeScript control surface

Built-in API (prompt §11, folded verbatim):

```ts
interface Task { id: string; name: string;
  status: "pending" | "running" | "completed" | "failed" | "cancelled"; }
interface TaskProgress { taskId: string; current: number; total?: number; message?: string; }

sleipnir.tasks.start(name, request);   // → Task
sleipnir.tasks.get(taskId);
sleipnir.tasks.list();
sleipnir.tasks.cancel(taskId);
sleipnir.tasks.onStarted(handler);
sleipnir.tasks.onProgress(taskId, handler);
sleipnir.tasks.onCompleted(taskId, handler);
sleipnir.tasks.onFailed(taskId, handler);
sleipnir.tasks.onCancelled(taskId, handler);
```

The `tasks.*` object is a **hand-written SDK facade** (not generated): `tasks.onProgress(id, h)`
filters the single `sleipnir:task:progress` event stream by `taskId` in TS. It is built on the typed
raw event wrappers the generator emits for `sleipnir:task:*` (see
[events.md](events.md) and [typescript-api.md](typescript-api.md)). Application-specific generated
wrappers may also provide `commands.notes.import({ path })`.

## Shutdown

Shutdown **cancels active tasks and joins their worker threads before app state is freed** — the
"state outlives tasks" guarantee (F3). Folded into `run()`/`destroy()` — see
[threading-and-lifecycle.md](threading-and-lifecycle.md).

## Errors

`TASK_NOT_FOUND`, `TASK_ALREADY_FINISHED`, `TASK_CANCELLED`, `TASK_FAILED`, `INVALID_TASK_REQUEST` —
catalogued in [error-model.md](error-model.md).
