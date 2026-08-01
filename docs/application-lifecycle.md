# Application lifecycle

Related: [shutdown.md](shutdown.md) (owns the deterministic shutdown-order guarantees),
[windows.md](windows.md) (a window's own close/hide/destroy — a distinct concept),
[threading-and-lifecycle.md](threading-and-lifecycle.md) (thread ownership across the loop),
[events.md](events.md) (the lifecycle events ride the emit channel),
[typescript-api.md](typescript-api.md) (the frontend view of exit reasons and status).

0.4.0-alpha separates the lifetime of the **application** from the lifetime of any individual
**window**. The application is the root runtime object; its state is one explicit state machine
(never scattered booleans). This doc owns that machine — states, transitions, exit reasons, and
lifecycle events. Platform state: **Linux tested**; macOS / Windows planned.

## States — `Application_Status`

```text
Created → Starting → Running → Stopping → Stopped → Destroyed
```

| State | Meaning |
| --- | --- |
| `Created` | `create()` succeeded; registries open; not yet running. **Zero value**, so an `App` built directly (headless tests) starts sane. |
| `Starting` | `run()` entered: pre-loop setup; new registrations already refused. |
| `Running` | the native event loop is live. |
| `Stopping` | shutdown in progress: no new tasks / windows / tray / menus / commands accepted. |
| `Stopped` | the loop returned and owned workers were joined. |
| `Destroyed` | `destroy()` released the native WebView and Odin allocations. |

**Ordinal order is meaningful and relied upon.** Members must stay in lifecycle order because
`state >= .Stopping` is the single "shutting down or later" guard read at every registration / start /
dispatch site (tasks, windows, tray, menus, command dispatch).

### Why Stopping/Stopped, not Closing/Closed

The word **"close" belongs to windows** — a window's own close / hide / destroy is a distinct concept
with distinct vocabulary (see [windows.md](windows.md)). Naming the app states Closing/Closed would
collide with window close. So the application *stops*; windows *close*.

### Legal transitions

`is_valid_transition` is the single source of truth; everything not listed is illegal and fails with
`.Invalid_State` **without changing the machine** (an out-of-order call fails clearly instead of
corrupting state).

| From | Legal `to` |
| --- | --- |
| `Created` | `Starting`, `Destroyed` |
| `Starting` | `Running` |
| `Running` | `Stopping` |
| `Stopping` | `Stopped` |
| `Stopped` | `Destroyed` |
| `Destroyed` | — (terminal) |

`Created → Destroyed` is the teardown of an app created but never run. `Stopped → Destroyed` is the
normal teardown after `run()`. `Running → Stopping` is the one contended edge — claimed atomically by
`begin_shutdown`, not the plain `transition` path (see [Exit reasons](#exit-reasons)).

`application_status(app)` reads the state atomically and is safe from any thread.

## API shape — `create → run → destroy`

```text
create            -> allocate ^App, init the WebView, bind the bridge   (state: Created)
command* / register* -> register handlers, events, tasks               (Created-only)
run               -> enter the loop; Created→Starting→Running, block,
                     then run the shutdown sequence and land in Stopped
close (optional)  -> ask the running loop to exit, from the UI thread
destroy           -> release the WebView and every App-owned allocation (state: Destroyed)
```

- The **caller owns** the `^App` and MUST call `destroy`. Cleanup is deterministic; **nothing relies
  on process termination** (AGENTS.md forbids it).
- `run()` **does not release resources** — splitting `run` from `destroy` is what lets emitting threads
  (e.g. a task timer) be stopped and joined *before* the WebView is torn down. `run()` returns
  `.Invalid_State` if called anywhere but `Created`.
- `close()` is fire-and-forget: it asks a running loop to exit and swallows `.Invalid_State` when the
  app is not `Running`.
- `create`, `command`, `run`, `close`, `destroy` are **UI-thread-only** (they touch the non-thread-safe
  WebView). The one exception is `emit`, safe from any thread ([events.md](events.md)).
- `destroy` is **idempotent** — a second call is ignored (guarded on `Destroyed`).

The transition into `Stopping` triggers the deterministic shutdown sequence; its ordering guarantees
are owned by [shutdown.md](shutdown.md) and not restated here.

## Exit reasons — `Application_Exit_Reason`

Why shutdown began. `None` is the pre-shutdown sentinel (no request yet) and **never crosses the
wire**. Each real reason maps to a **kebab-case wire string** via `exit_reason_string`:

| Reason | Wire string | Source |
| --- | --- | --- |
| `None` | `none` | no shutdown requested yet (never emitted) |
| `Explicit_Request` | `explicit-request` | `close()` |
| `Last_Window_Closed` | `last-window-closed` | the user closed the last OS window |
| `Tray_Action` | `tray-action` | a tray Quit |
| `Menu_Action` | `menu-action` | a menu Quit |
| `Platform_Request` | `platform-request` | the platform asked the app to quit |
| `Runtime_Failure` | `runtime-failure` | an unrecoverable runtime failure |

- **First-accepted-request-wins.** `begin_shutdown` performs an atomic `Running → Stopping`
  compare-exchange; exactly one caller wins. The winner records the reason and exit code; **cleanup
  never overwrites the reason**. Later callers (a repeated `close()`, a racing tray Quit) get `false`
  and change nothing — repeated shutdown is safe and idempotent. `begin_shutdown` does not touch the
  WebView, so it is fully headless-testable.
- **`request_exit` is the primitive** every explicit exit source funnels through: `close()` →
  `Explicit_Request`, tray/menu Quit → `Tray_Action` / `Menu_Action`, the platform →
  `Platform_Request`. It returns `.Invalid_State` when the app is not `Running` (rather than crashing),
  and on the first accepted request emits `sleipnir:application:stopping` and unblocks the native loop.
  It must be called from the UI thread while a loop is live for the terminate to take effect.
- `Last_Window_Closed` is claimed as a **first-wins fallback** in `run()` after the loop returns: if a
  prior `close()` / tray Quit already claimed shutdown, its reason stands.
- **Only `Runtime_Failure` implies a non-zero exit code** (`1`); every requested / expected shutdown is
  a clean `0` (`exit_code_for`).

## Lifecycle events

Reserved runtime events registered alongside the task events, so they appear in the generated contract
and pass `emit`'s registry check:

| Event | Payload |
| --- | --- |
| `sleipnir:application:starting` | none |
| `sleipnir:application:ready` | none |
| `sleipnir:application:stopping` | `{ reason, exitCode }` |
| `sleipnir:application:stopped` | `{ reason, exitCode }` |

`starting` / `ready` are emitted as the loop is about to run and deliver normally. `stopping` /
`stopped` carry the exit reason (kebab-case) and code so the frontend can react to **why** the app is
going away. Lifecycle events bypass `emit`'s Running-only guard (they are produced *by* the
transitions) but are refused once the WebView is gone — delivery is best-effort by nature; see
[events.md](events.md) and [shutdown.md](shutdown.md).

## Lifetime policy & startup mode

Two policy choices the application/window separation exposes. Both live in `App_Config`, are **copied
at `create()`**, and are **immutable after startup**. Their **zero values reproduce 0.3.0-alpha
behaviour**, so an existing app that leaves them unset keeps its old behaviour.

### `Application_Lifetime` — does closing the last window exit?

| Value | Wire string | Meaning |
| --- | --- | --- |
| `Exit_On_Last_Window_Close` (`= 0`, default) | `exit-on-last-window-close` | 0.3.0-alpha compatible: closing the last window exits. |
| `Explicit_Exit` | `explicit-exit` | closing every window does **not** exit — a tray or background task keeps the app alive; exit is only via `request_exit` or an unrecoverable failure. |

Lifetime is a **declared** policy — never inferred from whether a tray exists. The window subsystem
reads the decision in one place via `exits_on_last_window_close(app)`.

### `Startup_Mode` — how the initial window starts

| Value | Wire string | Meaning |
| --- | --- | --- |
| `Visible` (`= 0`, default) | `visible` | the initial window is created and shown. |
| `Hidden` | `hidden` | the initial window is created but not shown (hidden-but-alive). |
| `Minimized` | `minimized` | the initial window is created and iconified. |
| `Windowless` | `windowless` | no initial window; the native loop runs windowless (a window may open later). |

Named `Windowless` (not "headless") because the app still renders WebView windows — it simply starts
without one.

### Validation

`validate_lifetime_startup` runs at `create()` **before any resource is acquired**, returning a
structured `Error` (never a crash):

- **`Windowless` + `Exit_On_Last_Window_Close` is rejected** as `.Invalid_Lifetime_Config`: an app that
  starts with no window under the exit-on-last-window policy has already "closed its last window" and
  would exit at once. Surviving windowless is an explicit opt-in (`Explicit_Exit`), never inferred.
- A startup mode this build cannot realise fails with `.Startup_Mode_Unsupported` (the policy error
  wins when both apply). All four modes are realisable on the Linux backend today.

Both policies are surfaced for inspection via `application_info(app)` (`{ lifetime, startup }`).
