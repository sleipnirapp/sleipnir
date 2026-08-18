# Deterministic shutdown

Related: [application-lifecycle.md](application-lifecycle.md) (the state machine this order runs
inside), [threading-and-lifecycle.md](threading-and-lifecycle.md) (thread ownership across the
loop), [tasks.md](tasks.md) (workers are cancelled + joined here), [error-model.md](error-model.md)
(`RUNTIME_SHUTTING_DOWN`), [filesystem.md](filesystem.md) (temporary authorizations revoked here).

Sleipnir tears an application down in a **fixed, documented order**, never by relying on process
termination (AGENTS.md: "Do not rely on process termination for cleanup"). This doc is the
authoritative reference for that order and the guarantees it buys. The sequence lives in
`runtime/lifecycle.odin` (`shutdown_sequence`); `run()` drives it. Platform state: **Linux tested**;
macOS / Windows planned.

The 0.4.0 order (tasks → windows → tray → menus → filesystem authorizations) is extended in 0.5.0 by
the long-lived-resource capabilities: **filesystem watchers** (step 2b), **global shortcuts** (4b) and
**notifications** (4c). Each capability ticket added its own hook; ticket 19 fixes their relative
order against the 0.4.0 steps and locks the **combined** order with a whole-order test.

Two 0.5.0 capabilities deliberately add **no hook**, because they own no new long-lived native
resource:

- **Drag-and-drop** (ticket 11): its only persistent state is the `fs_auth` grants a drop mints, and
  those are revoked by the existing step 6 (a dropped path is byte-for-byte a dialog-selected one).
  The native drag-dest dies with its window at step 3.
- **Deep links** (ticket 13): they own no thread, session or registry. Reception is refused once the
  state is `>= .Stopping` (the same ordinal guard as step 1), and the stored initial-link string is
  freed by `free_app_memory` in `destroy()`.

The sequence runs while the app is in `Stopping`, **after** the native event loop has returned. It
is idempotent: every hook no-ops on a second run, so re-entering it is safe and every native
resource is released exactly once.

## When it runs

```text
request_exit / OS window close
        │  begin_shutdown: atomic Running → Stopping, freeze exit reason + code
        ▼
   native loop returns          (run(): webview.run / run_windowless)
        │
        ▼
   shutdown_sequence(app)       (steps 2–8 below)
        │
        ▼
   transition → Stopped         (run() returns; caller then calls destroy())
        │
        ▼
   destroy(): free WebView + Odin allocations → Destroyed
```

`begin_shutdown` moves the state to `Stopping` **before** the sequence runs, and it is the single
`Running → Stopping` atomic claim — the first accepted request wins and its reason is frozen
(`request_exit` funnels `close()`, and a future tray/menu/platform Quit, through it). Because the
state is already `Stopping` when the sequence starts, every `>= .Stopping` guard across the runtime
is already refusing new work by the time step 2 begins.

## The order — and why it is this order

### 1. Reject new commands / tasks / windows / tray / menus

Nothing to *do* here — it is already enforced. Every registration, start and dispatch site carries
a `>= .Stopping` ordinal guard on `Application_Status` (the enum members are kept in lifecycle
order precisely so this ordinal check means "shutting down or later"):

- `task_start` returns `RUNTIME_SHUTTING_DOWN` once `state >= .Stopping` (`tasks.odin`);
- application-command `dispatch` returns `RUNTIME_SHUTTING_DOWN` once `state >= .Stopping`
  (`commands.odin`); the reserved capability and task-control paths carry their own shutdown-aware
  semantics ahead of that guard;
- window / tray / menu operations refuse the same way;
- the 0.5.0 capability operations refuse the same way — starting a filesystem watcher, registering a
  global shortcut, showing a notification and accepting a deep link each carry the `>= .Stopping`
  guard, so no new capability resource can be created once cleanup has begun.

Because `begin_shutdown` published `Stopping` before the sequence started, no new work can enter
once cleanup begins. This step exists in the order as the named invariant, not as code.

### 2. Cancel + JOIN task workers — `shutdown_tasks`, FIRST

Task workers are cancelled (cooperative atomic flag) **and joined** before anything below runs, so
the application state provably **outlives every task** (the F3 "state outlives tasks" guarantee):
nothing is freed while a worker is still touching app state.

A worker that finishes *during* the join emits its terminal event (`completed` / `failed` /
`cancelled`), but `emit`'s **Running-only guard drops it** — the state is `Stopping`, so the emit
returns `false` without touching the WebView. No eval reaches a page that is about to be torn down.

This is deliberately step 2, before every free below, because a joined worker is the precondition
for steps 3–6 being safe.

### 2b. Stop filesystem watchers + JOIN the inotify reader — `shutdown_watchers`

Every filesystem watcher (`sleipnir.fs.watch.*`, ticket 12) is stopped and the single background
inotify reader thread is **joined** here, right after the task workers and before any state is freed —
for the same reason: the reader emits change events through the event channel, so it must be joined
before its app state can go away, and a change that races into `Stopping` is dropped by `emit`'s
Running-only guard rather than delivered into a page being torn down. There are **no persistent
watchers** (prompt §8) — nothing survives this step. `watch_registry_free` is idempotent.

### 3. Close / destroy all windows — `shutdown_windows` → `window_close_all`

Secondary windows' native handles are destroyed (their in-window menubars are children and die with
them). The **main window's shared handle is left for `destroy()` to free once** — it is the handle
`webview.destroy` owns. After this step the window registry is empty, so no window can emit or be
targeted.

### 4. Destroy the tray — `shutdown_tray` → `tray_registry_free`

Unlike menus, the tray is **not a child of any window**, so its native indicator would survive
step 3 — it must be destroyed explicitly here. `tray_registry_free` **drops the native handle
first**, so no tray-menu activation can fire after this point, then frees the tray's Odin memory. It
no-ops when there is no tray or on a second call.

### 4b. Unbind global shortcuts + close the session — `shutdown_shortcuts` → `shortcut_registry_free`

Like the tray, global shortcuts (`sleipnir.shortcuts`, ticket 10) are **not children of any window** —
the compositor holds their bindings through the XDG GlobalShortcuts portal. Every binding is released
and the portal session is closed here, **deterministically**, rather than relying on the portal's
client-exit auto-close (AGENTS.md: "Do not rely on process termination for cleanup"). The bindings are
dropped and the session niled first, so no `Activated` callback can fire afterward. Ordered right after
the tray — both are app-owned, non-window native resources. `shortcut_registry_free` is idempotent.

### 4c. Close the notification session — `shutdown_notifications` → `notification_registry_free`

The notification session (`sleipnir.notifications`, ticket 09) is the last app-owned, non-window native
resource: the freedesktop `org.freedesktop.Notifications` D-Bus signals (`ActionInvoked` / `NotificationClosed`)
are unsubscribed and the session-bus connection dropped here, so no activation or closed callback can
race the teardown. Every stable-id mapping and materialised icon temp file is forgotten; the session is
niled. Already-shown notifications belong to the daemon (the user) and are **not** reclaimed. Ordered
right after the shortcuts. `notification_registry_free` is idempotent.

### 5. Destroy native menus — `shutdown_menus` → `menu_registry_free`

The native menubars were children of their windows and were **already freed at step 3**. So this
step frees only Odin memory (cloned models, indices, activation bindings) — no native call, correct
by construction — and no-ops if run again.

### 6. Revoke temporary filesystem authorizations — `fs_auth_revoke_all`

Revoked **after** the workers are joined (step 2), because a task body may hold a temporary grant (a
Notes-import worker reads through one). Revoking earlier could race a live worker; revoking here
cannot, because there are no live workers left. This same step also revokes **drag-drop's
dropped-path grants** (ticket 11) — a dropped path is a dialog-selected path, so it needs no hook of
its own.

### 7. drain / reject queued events — `drain_events`, a deliberate no-op

`drain_events` is intentionally empty, and honestly so: Sleipnir's architecture leaves **nothing to
drain or reject** at this point.

- **There is no native-side event queue.** `emit` is a direct, guarded `eval` (`events.odin`); once
  the state leaves `Running`, every `emit` / `emit_to_window` / `emit_to_all_windows` returns
  `false` without touching the WebView. Nothing is buffered waiting to be flushed.
- **There is no native-side registry of pending frontend promises.** An `invoke` is answered
  **synchronously** inside the `on_invoke` bridge callback (`bridge.odin`): `dispatch` runs and
  `webview.respond` settles the JS promise before the callback returns, so the runtime never holds
  an unresolved request to reject. A frontend command that races into `Stopping` is refused with a
  structured `RUNTIME_SHUTTING_DOWN` by the dispatch guard (step 1) — that **is** the structured
  shutdown error for that request; it never becomes a dangling promise.
- **The frontend's own outstanding promises** are torn down with the WebView at step 8.

Building a queue-and-reject mechanism here would be infrastructure for a shape the runtime does not
have (AGENTS.md: no infrastructure for hypothetical features). The step is kept as the ordered
seam so the invariant has a named home and the order stays complete — if a future async native
primitive ever holds requests across the loop, this is the single place its rejection hooks in.

### 8. Release platform resources / stop the loop

The loop has already returned by the time the sequence runs. `destroy()` frees the native WebView
(the main window's shared handle from step 3) and every App-owned allocation. The sequence's last
act is to emit `sleipnir:application:stopped` **best-effort** — the loop can no longer pump it, so
in today's architecture the eval reaches a returned loop as a safe no-op (`emit_lifecycle`, which
still refuses once the view is `nil` or the state is `Destroyed`).

## Guarantees

| Guarantee | How the order delivers it |
|---|---|
| **Application state outlives tasks** | Step 2 joins every worker before any free (3–6) runs, so no worker touches app state after it is torn down. |
| **No WebView eval after destroy** | Post-`Running` emits return `false` (Running-only guard); `emit_lifecycle` additionally refuses once the view is `nil` or `Destroyed`. |
| **No tray callback after destroy** | Step 4 drops the tray's native handle *before* freeing, so no tray-menu activation can fire afterward. |
| **No shortcut / notification callback after teardown** | Steps 4b/4c close the portal shortcut session and unsubscribe the notification D-Bus signals, dropping each handle before freeing, so no `Activated` / `ActionInvoked` callback can fire afterward. |
| **No watch event after teardown** | Step 2b joins the single inotify reader thread before any state frees, and a change racing into `Stopping` is dropped by `emit`'s Running-only guard. |
| **No new capability resource once stopping** | Every 0.5.0 capability op (watch / shortcut / notification / deep-link) carries the `>= .Stopping` guard (step 1), so none can be created after cleanup begins. |
| **Windows can't emit after removal** | Step 3 empties the window registry, so no window can be emitted to or targeted. |
| **Pending frontend commands get a structured error** | A command racing into `Stopping` is refused with `RUNTIME_SHUTTING_DOWN` by the dispatch guard — the invoke is answered synchronously, never left dangling (step 7). |
| **Repeated shutdown is safe** | `begin_shutdown`'s atomic `Running → Stopping` claim is first-wins; later callers get `false` and change nothing, and the exit reason is frozen by the winner. |
| **Resources destroyed exactly once** | Every hook is idempotent (handle dropped + niled, registries emptied), so the whole sequence can run twice safely. |

## Tests that lock these guarantees

Headless, no WebView opened — the app is kept out of `Running` so worker emits are dropped and no
`webview.eval` is reached (`runtime/shutdown_test.odin`):

- `shutdown_sequence_joins_active_task` — an active task is cancelled and joined; its record is
  still readable (state outlives it), the worker handle is nil'd, and the sequence does not itself
  transition state.
- `shutdown_sequence_is_idempotent` — running the sequence twice frees nothing twice; the window,
  menu and tray registries all reflect that everything is gone.
- `emit_refused_after_stopping` — an event emitted after the state leaves `Running` returns `false`,
  never touching the WebView.
- `app_command_refused_during_stopping` — the same command runs before shutdown and is refused with
  `RUNTIME_SHUTTING_DOWN` during `Stopping`, proving the guard is scoped to the shutting-down state.
- `shutdown_sequence_releases_every_capability_resource_once` — the **whole-order** assertion: with an
  active task, a filesystem watcher, a global shortcut, a shown notification and a dropped-path grant
  all live at once, one sequence pass releases every one of them (watcher stopped, shortcut unbound,
  notification mappings cleared, dropped grant revoked, worker joined) each **exactly once** — a second
  pass releases nothing again — and the exit reason/code the shutdown was claimed with is preserved
  through the whole teardown.

Each capability also has its **own** shutdown unit (per-hook, in isolation), which the whole-order test
above complements rather than replaces: `watch_registry_free_stops_and_clears` +
`watch_ops_refused_during_shutdown` (`watch_test.odin`); `shortcut_registry_free_unbinds_and_clears` +
`shortcut_ops_refused_during_shutdown` (`shortcuts_test.odin`);
`notification_registry_free_clears_and_is_idempotent` + `notification_show_refused_during_shutdown`
(`notifications_test.odin`); `dragdrop_shutdown_revokes_dropped_grants` (`dragdrop_test.odin`);
`deep_link_refused_during_shutdown` (`deeplinks_test.odin`).

The first-wins / reason-freezing claim is covered separately by the state-machine tests
(`runtime/state_machine_test.odin`): `begin_shutdown_claims_and_records_reason`,
`first_shutdown_reason_wins`, `begin_shutdown_only_from_running`, and `request_exit_initiates_once`.
