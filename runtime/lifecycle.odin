package sleipnir

import "core:encoding/json"
import "core:fmt"
import "core:sync"
import webview "../platform/webview"

// The application lifecycle (0.4.0 ticket 03, prompt §1/§20/§30). 0.4.0 separates the
// lifetime of the APPLICATION from the lifetime of any individual window; the
// application is the root runtime object, and its state is one explicit state machine —
// never scattered booleans (prompt §1). This file owns that machine: the states, the
// legal transitions, the exit-reason record, the deterministic shutdown order, and the
// typed lifecycle events. app.odin's create/run/close/destroy drive it.
//
// The state is stored in App.state (app.odin) and read/written atomically because emit
// and a background shutdown request (a future tray "Quit") may observe or advance it
// from another thread while the UI thread transitions the app.

// The explicit application lifecycle states (prompt §1). The zero value is Created, so an
// App value built directly (as the headless tests do) starts sane. Ordinal order is
// meaningful and relied upon: `state >= .Stopping` means "shutting down or later" (see
// tasks.odin's new-work guard), so members must stay in lifecycle order.
//
// These are the application's states. A WINDOW's own close/hide/destroy (prompt §21) is a
// distinct concept with distinct vocabulary — hence Stopping/Stopped here rather than
// Closing/Closed, which would collide with window close once the window registry lands.
Application_Status :: enum {
	Created   = 0, // create() succeeded; registries open; not yet running
	Starting,      // run() entered: pre-loop setup; new registrations already refused
	Running,       // the native event loop is live
	Stopping,      // shutdown in progress: no new tasks/windows/tray/menus/commands accepted
	Stopped,       // the loop returned and owned workers were joined
	Destroyed,     // destroy() released the native WebView and Odin allocations
}

// Why shutdown began (prompt §20). The first accepted shutdown request wins and its reason
// is frozen — cleanup never overwrites it. None is the pre-shutdown sentinel (no request
// yet); it never crosses the wire. The six real reasons match the frontend union in §20;
// exit_reason_string maps each to its kebab-case wire string.
Application_Exit_Reason :: enum {
	None = 0, // no shutdown requested yet (never emitted)
	Explicit_Request,
	Last_Window_Closed,
	Tray_Action,
	Menu_Action,
	Platform_Request,
	Runtime_Failure,
}

// The kebab-case wire string for an exit reason (the ApplicationStoppingEvent.reason values
// in prompt §20). Kept as an explicit switch rather than reflected enum names because the
// wire spelling (last-window-closed) deliberately differs from the Odin member name.
exit_reason_string :: proc(reason: Application_Exit_Reason) -> string {
	switch reason {
	case .None:               return "none"
	case .Explicit_Request:   return "explicit-request"
	case .Last_Window_Closed: return "last-window-closed"
	case .Tray_Action:        return "tray-action"
	case .Menu_Action:        return "menu-action"
	case .Platform_Request:   return "platform-request"
	case .Runtime_Failure:    return "runtime-failure"
	}
	return "none"
}

// The lowercase wire spelling of an application status (the ApplicationInfo.status union in
// prompt §19). An explicit switch — like the exit-reason and window-status spellings — so the
// wire word is chosen deliberately and never allocates. Surfaced by the application get-info
// capability (window_capabilities.odin, ticket 08) and the contract/inspect tickets (12/13).
application_status_string :: proc(status: Application_Status) -> string {
	switch status {
	case .Created:   return "created"
	case .Starting:  return "starting"
	case .Running:   return "running"
	case .Stopping:  return "stopping"
	case .Stopped:   return "stopped"
	case .Destroyed: return "destroyed"
	}
	return "created"
}

// Reserved runtime lifecycle events (prompt §1). Registered in register_builtins like the
// task events, so they appear in the generated contract's runtime scope and emit's registry
// check accepts them. starting/ready carry no data; stopping/stopped carry the exit reason
// and code, so the frontend can react to WHY the app is going away (prompt §20).
EVENT_APP_STARTING :: "sleipnir:application:starting"
EVENT_APP_READY :: "sleipnir:application:ready"
EVENT_APP_STOPPING :: "sleipnir:application:stopping"
EVENT_APP_STOPPED :: "sleipnir:application:stopped"

// Payload for starting/ready: the notification is the whole message, no fields needed.
Application_Lifecycle_Event :: struct {}

// Payload for stopping/stopped — the ApplicationStoppingEvent shape of prompt §20.
Application_Exit_Event :: struct {
	reason:    string `json:"reason"`,
	exit_code: int    `json:"exitCode"`,
}

// Register the reserved lifecycle events. Called from register_builtins (handshake.odin)
// while the internal-registration flag is set, so the reserved sleipnir: names pass
// register_event's namespace guard.
@(private)
register_lifecycle_events :: proc(app: ^App) {
	register_event(app, EVENT_APP_STARTING, Application_Lifecycle_Event)
	register_event(app, EVENT_APP_READY, Application_Lifecycle_Event)
	register_event(app, EVENT_APP_STOPPING, Application_Exit_Event)
	register_event(app, EVENT_APP_STOPPED, Application_Exit_Event)
}

// Inspect the current lifecycle state (prompt §1: "lifecycle transitions can be inspected").
// An atomic read, so it is safe from any thread.
application_status :: proc(app: ^App) -> Application_Status {
	return sync.atomic_load(&app.state)
}

// Inspect the recorded exit reason. None until shutdown has been requested.
application_exit_reason :: proc(app: ^App) -> Application_Exit_Reason {
	return sync.atomic_load(&app.exit_reason)
}

// The legal forward transitions of the state machine (prompt §1). Everything not listed is
// invalid and fails clearly. Created->Destroyed is the teardown of an app that was created
// but never run; Stopped->Destroyed is the normal teardown after run(). Running->Stopping is
// begin_shutdown's job (it must be a first-wins atomic claim), but is listed here too so the
// table is the single source of truth for what is legal.
@(private)
is_valid_transition :: proc(from, to: Application_Status) -> bool {
	switch from {
	case .Created:   return to == .Starting || to == .Destroyed
	case .Starting:  return to == .Running
	case .Running:   return to == .Stopping
	case .Stopping:  return to == .Stopped
	case .Stopped:   return to == .Destroyed
	case .Destroyed: return false
	}
	return false
}

// Advance the state machine to `to`, from whatever the current state is. Returns
// .Invalid_State (without changing anything) when the move is not a legal transition, so an
// out-of-order call fails clearly instead of corrupting the machine. UI-thread-only for the
// non-contended edges (Created->Starting->Running, Stopping->Stopped); the one contended
// edge (Running->Stopping) goes through begin_shutdown's atomic claim instead.
@(private)
transition :: proc(app: ^App, to: Application_Status) -> Error {
	from := sync.atomic_load(&app.state)
	if !is_valid_transition(from, to) {
		return .Invalid_State
	}
	sync.atomic_store(&app.state, to)
	return .None
}

// Claim the shutdown (prompt §20 "first accepted shutdown request wins"). Atomically moves
// Running->Stopping exactly once; the winning caller records the exit reason and code, which
// cleanup then never overwrites. Later callers (a repeated close(), a racing tray Quit) get
// false and change nothing — repeated shutdown is safe and idempotent. Safe from any thread.
// Does NOT touch the WebView, so it is fully headless-testable.
begin_shutdown :: proc(app: ^App, reason: Application_Exit_Reason) -> bool {
	_, won := sync.atomic_compare_exchange_strong(&app.state, Application_Status.Running, Application_Status.Stopping)
	if !won {
		return false
	}
	sync.atomic_store(&app.exit_reason, reason)
	sync.atomic_store(&app.exit_code, exit_code_for(reason))
	return true
}

// The process exit code implied by a reason. Only an unrecoverable runtime failure is
// non-zero; every requested/expected shutdown is a clean 0. Kept tiny and explicit — a
// concrete need (a menu item choosing a code) can widen this later.
@(private)
exit_code_for :: proc(reason: Application_Exit_Reason) -> int {
	return reason == .Runtime_Failure ? 1 : 0
}

// Request application exit for a given reason — the primitive every explicit exit source
// funnels through (close() -> Explicit_Request; a future tray/menu Quit -> Tray_Action /
// Menu_Action; the platform -> Platform_Request). Distinct from closing a window (prompt
// §21): closing windows may or may not exit, per the lifetime policy (ticket 04); this asks
// the application itself to stop.
//
// Returns a structured Error rather than crashing: .Invalid_State when the app is not
// Running (nothing to exit yet, or shutdown already claimed). On the first accepted request
// it records the reason, emits sleipnir:application:stopping (best-effort — see
// emit_lifecycle), and unblocks the native loop so run() can run the shutdown sequence. Must
// be called from the UI thread while a loop is live for the terminate to take effect.
request_exit :: proc(app: ^App, reason: Application_Exit_Reason) -> Error {
	if !begin_shutdown(app, reason) {
		return .Invalid_State
	}
	emit_lifecycle(app, EVENT_APP_STOPPING, exit_event(app))
	// Unblock the native run loop so run() returns and drives shutdown_sequence. A windowed app has
	// a main-window loop (terminate via app.view); a windowless app (0.4.0 ticket 17) runs the bare
	// loop instead (app.view is nil) and is stopped with terminate_windowless. The contract-generation
	// build and headless tests have neither loop running — app.view is nil and the mode is not
	// Windowless — so nothing is terminated and the already-claimed shutdown state simply stands.
	if app.view != nil {
		webview.terminate(app.view)
	} else if app.config.startup == .Windowless {
		webview.terminate_windowless()
	}
	return .None
}

// The deterministic shutdown sequence (prompt §30). Runs while the app is Stopping, after the
// native loop has returned, in a fixed, documented order that respects the toolkit constraints.
// Every subsystem is real — the 0.4.0 windows/tray/menus/tasks AND the 0.5.0 long-lived-resource
// capabilities (filesystem watchers, global shortcuts, notifications) — so each step below does its
// actual work; the order is what the guarantees depend on and is what the shutdown tests lock in
// (shutdown_test.odin, prompt §34 "Shutdown"). Idempotent: every hook no-ops on a second run, so
// re-entering the sequence is safe and every native resource is released exactly once.
//
// Ticket 19 (0.5.0) finalises the COMBINED order: each 0.5.0 resource ticket added its own hook
// (2b watchers, 4b shortcuts, 4c notifications); this is where their relative order against the
// 0.4.0 steps is fixed and locked by the whole-order test. Two 0.5.0 capabilities deliberately add
// NO hook: drag-drop's only persistent state is fs_auth grants, revoked by the existing step 6
// (its drag-dest dies with the widget at step 3); deep links own no thread/session/registry — the
// `>= .Stopping` guard refuses new links and `free_app_memory` frees the stored initial link.
//
// Order and why it is this order:
//   1.  reject new commands/tasks/windows/tray/menus/capabilities — already enforced by the
//       `>= .Stopping` state guard at each registration/start/dispatch site (tasks.task_start,
//       window/tray/menu ops, watch/shortcut/notification/deep-link ops, and application command
//       dispatch), so there is nothing to do at this step: no new work can enter once
//       begin_shutdown moved the state to Stopping BEFORE this runs.
//   2.  cancel + join task workers                   — shutdown_tasks. Workers are cancelled and
//       JOINED here, first, so the application state provably OUTLIVES every task (prompt §30 /
//       X6): nothing frees below runs while a worker is still touching app state. A worker that
//       finishes during the join emits its terminal event, but emit's Running-only guard drops it
//       (state is Stopping) — no eval into a page that is about to be torn down.
//   2b. stop filesystem watchers + join the reader   — shutdown_watchers. Ordered right after the
//       task workers and before any state frees, for the SAME reason: the single inotify reader
//       thread emits change events through the event channel, so it must be joined before its app
//       state is freed; a change racing into Stopping is dropped by emit's Running-only guard. No
//       persistent watchers survive (prompt §8).
//   3.  close/destroy all windows                    — shutdown_windows → window_close_all.
//       Secondary windows' native handles are destroyed (their in-window menubars are children and
//       die with them); the main window's shared handle is left for destroy() to free once. After
//       this the registry is empty, so no window can emit or be targeted.
//   3b. free the drag-drop registry                  — webview.dragdrop_teardown. On macOS the drag-dest
//       records are process-lifetime (there is no per-view "destroyed" signal), so they are freed here,
//       after the windows are gone so no drop can fire against a freed dest; a no-op on Linux, where each
//       drag-dest frees itself on its widget's destroy signal.
//   4.  destroy the tray                             — shutdown_tray. The tray is NOT a child of
//       any window, so its native indicator must be destroyed explicitly here; the handle is
//       dropped first so no tray-menu activation can fire after this point.
//   4b. unbind global shortcuts + close the session  — shutdown_shortcuts. Like the tray, an
//       app-owned non-window native resource: the compositor holds the bindings, so they are
//       released explicitly (rather than relying on the portal's client-exit auto-close). The
//       handles are dropped first so no activation can fire afterward.
//   4c. close the notification session               — shutdown_notifications. The last app-owned
//       non-window native resource: the daemon signals are unsubscribed and the session-bus
//       connection dropped, so no activation/closed callback can fire after this point. Shown
//       notifications are the user's and are not reclaimed.
//   4d. remove the deep-link OS adapter               — webview.deeplink_uninstall. The macOS Apple Event
//       (`GURL`) handler is app-owned and unregistered here so no URL delivery can fire after shutdown; a
//       no-op on Linux (argv reception has no handler). Reception already refuses links from .Stopping on.
//   5.  destroy native menus                         — shutdown_menus. The native menubars were
//       already freed with their windows at step 3, so this frees only the Odin menu records — no
//       native call, correct by construction.
//   6.  revoke temporary filesystem authorizations   — fs_auth_revoke_all, after the workers are
//       joined (a task body may hold a temporary grant, so revoking earlier could race it — S5/X6).
//       This also revokes drag-drop's dropped-path grants (a dropped path is a dialog-selected one).
//   7.  drain/reject queued events                   — drain_events. In this architecture there is
//       nothing to drain: see its own note. Kept as the ordered step-7 seam so the invariant has a
//       named home and the order stays complete.
//   8.  release platform resources / stop the loop    — destroy() frees the WebView; the loop has
//       already returned here. emit stopped (best-effort — the loop can no longer pump it).
@(private)
shutdown_sequence :: proc(app: ^App) {
	shutdown_tasks(app) // 2
	shutdown_watchers(app) // 2b
	shutdown_windows(app) // 3
	webview.dragdrop_teardown() // 3b — free the macOS drag-dest registry (no-op on Linux; widgets self-free)
	shutdown_tray(app) // 4
	shutdown_shortcuts(app) // 4b
	shutdown_notifications(app) // 4c
	webview.deeplink_uninstall() // 4d — remove the macOS deep-link OS adapter (no-op on Linux)
	shutdown_menus(app) // 5
	fs_auth_revoke_all(app) // 6
	drain_events(app) // 7
	emit_lifecycle(app, EVENT_APP_STOPPED, exit_event(app)) // 8 (best-effort)
}

// The individual shutdown hooks. Each is a named seam so the ordered sequence above reads as the
// order and each subsystem owns its own teardown; every hook is idempotent (handle dropped + niled,
// registry emptied) so the whole sequence is safe to run twice. All are UI-thread-only.
// ticket 05: unregister and free every window record so the registry reflects that all windows are
// gone. The single main window's native handle is still destroyed by destroy() (webview.destroy);
// ticket 06 folds per-window native destroy into window_close_all once there can be more than one.
@(private)
shutdown_windows :: proc(app: ^App) { window_close_all(app) }

// ticket 11: destroy the application tray. Unlike the menus (children of their windows, freed with
// them at step 3), the tray is NOT a child of any window — its native indicator must be explicitly
// destroyed here. tray_registry_free drops the native handle first, so no menu activation can fire
// after this, then frees the tray's Odin memory; it no-ops when there is no tray or on a second call.
@(private)
shutdown_tray :: proc(app: ^App) { tray_registry_free(app) }

// ticket 10: unbind every registered global shortcut and close the native portal session. Like the
// tray, shortcuts are NOT children of any window — the compositor holds their bindings, so they must
// be released explicitly here (the portal also auto-closes the session when the client leaves the
// bus, but we release deterministically rather than relying on process exit — AGENTS.md). Ordered
// right after the tray (both are app-owned, non-window native resources); the whole-order finalisation
// is ticket 19's. shortcut_registry_free unbinds all, closes the session, and frees the Odin records;
// it no-ops on a second call. UI-thread-only, where the portal session must be driven.
// ticket 12: stop every filesystem watcher and join the inotify reader thread. Ordered right after the
// tasks (step 2b, before the windows): watchers are application-owned background resources that emit
// through the event channel, so — exactly like a task worker — the reader thread must be joined before
// app state is freed (§30/X6), and joining it early guarantees no watch event is delivered into a page
// that is being torn down (emit's Running-only guard drops any that races). It is placed BEFORE
// fs_auth_revoke_all (step 6) for the same reason the task join is. watch_registry_free stops the
// backend, closes the inotify session, joins the thread and frees the records; it no-ops on a second
// call. There are NO persistent watchers (prompt §8) — nothing survives this. UI-thread-only.
@(private)
shutdown_watchers :: proc(app: ^App) { watch_registry_free(app) }

@(private)
shutdown_shortcuts :: proc(app: ^App) { shortcut_registry_free(app) }

// ticket 09: close the notification session (unsubscribe the daemon's activation/closed signals and drop
// the session-bus connection reference). Like the tray and shortcuts, the notification session is an
// app-owned, non-window native resource, so it is released explicitly here rather than left to process
// exit (AGENTS.md). Shown notifications are the daemon's (the user's) and are not reclaimed. Ordered right
// after the shortcuts (all three are app-owned native resources); the whole-order finalisation is ticket
// 19's. notification_registry_free forgets every mapping, removes materialised icon temp files, and closes
// the session; it no-ops on a second call. UI-thread-only.
@(private)
shutdown_notifications :: proc(app: ^App) { notification_registry_free(app) }

// ticket 10: free the installed-menu records. The native menubars are children of their windows and
// were already destroyed by shutdown_windows (step 3), so nothing native is touched here — this
// frees only Odin memory (cloned models, indices, activation bindings) and no-ops if run again.
@(private)
shutdown_menus :: proc(app: ^App) { menu_registry_free(app) }

// Step 7 of the shutdown order (prompt §30 "drain/reject queued events; pending frontend promises
// get structured shutdown errors"). This is a DELIBERATE no-op, and honestly so: Sleipnir's design
// leaves nothing to drain or reject at this point.
//   - There is no native-side event queue. emit is a direct, guarded eval (events.odin); once the
//     state leaves Running every emit / emit_to_window / emit_to_all_windows returns false without
//     touching the WebView, so no event is buffered waiting to be flushed.
//   - There is no native-side registry of pending frontend promises. An invoke is answered
//     SYNCHRONOUSLY inside the on_invoke bridge callback (bridge.odin) — dispatch runs and
//     webview.respond settles the JS promise before the callback returns — so the runtime never
//     holds an unresolved request to reject. A frontend command that races into .Stopping is
//     refused with a structured RUNTIME_SHUTTING_DOWN by the dispatch guard (commands.odin), which
//     IS the "structured shutdown error" for that request; it never becomes a dangling promise.
//   - The frontend's own outstanding promises are torn down with the WebView at step 8.
// Building a queue-and-reject mechanism here would be infrastructure for a shape the runtime does
// not have (AGENTS.md: no infrastructure for hypothetical features). If a future async native
// primitive ever holds requests across the loop, THIS is the single place its rejection hooks in.
@(private)
drain_events :: proc(app: ^App) {}

// Build the exit-event payload from the recorded reason and code.
@(private)
exit_event :: proc(app: ^App) -> Application_Exit_Event {
	reason := sync.atomic_load(&app.exit_reason)
	return Application_Exit_Event{reason = exit_reason_string(reason), exit_code = sync.atomic_load(&app.exit_code)}
}

// Emit a lifecycle event on the same __sleipnir_receive channel as emit(), but WITHOUT
// emit()'s Running-only guard: lifecycle events are produced BY the transitions into
// Starting/Stopping/Stopped, from the UI thread, while the WebView still exists. The one
// hard bar is prompt §1's "do not emit after event delivery has already been destroyed" —
// so we refuse once the WebView is gone (nil view, or Destroyed).
//
// This is best-effort by nature: in today's architecture shutdown runs AFTER the native loop
// has returned, so a stopping/stopped eval reaches a loop that can no longer pump it (the
// platform eval is a safe no-op there). Once an in-loop exit source exists (a tray "Quit"
// calling request_exit while the loop is live, ticket 11), stopping delivers for real; the
// hardening ticket finalises delivery guarantees. starting/ready are emitted while the loop
// is about to run and deliver normally.
@(private)
emit_lifecycle :: proc(app: ^App, event: string, payload: $T) {
	if app.view == nil || sync.atomic_load(&app.state) == .Destroyed {
		return
	}
	data, marshal_err := json.marshal(payload, allocator = context.temp_allocator)
	if marshal_err != nil {
		return
	}
	message, ok := serialize_event(event, string(data))
	if !ok {
		return
	}
	webview.eval(app.view, fmt.tprintf("window.__sleipnir_receive(%s)", message))
}
