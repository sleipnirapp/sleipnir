package sleipnir

import "base:runtime"
import "core:strings"
import "core:sync"

// Typed desktop-notification activation event (0.5.0 ticket 09, prompt §3/§18/§24). A notification
// activation NEVER invokes an arbitrary Odin procedure (prompt §3/§18): the daemon reporting a click
// emits a single typed event carrying only the notification's stable id, and the application decides
// what to do. The event rides the same __sleipnir_receive channel and typed registry as the shortcut,
// menu, window and task events (events.odin) — no second event system. It is application-scoped (a
// notification is not tied to a window), so it broadcasts to every live window.

// Reserved notification event name (prompt §3).
EVENT_NOTIFICATION_ACTIVATED :: "sleipnir:notifications:activated"

// Payload of sleipnir:notifications:activated. `id` is the activated notification's stable
// application-scoped id (the one show() returned). Handle-free (prompt §18).
Notification_Activated_Event :: struct {
	id: string `json:"id"`,
}

// Register the reserved notification event. Called from register_builtins (handshake.odin) while the
// internal-registration flag is set, so the reserved sleipnir: name passes register_event's namespace
// guard, exactly like the shortcut, menu, window and task events.
@(private)
register_notification_events :: proc(app: ^App) {
	register_event(app, EVENT_NOTIFICATION_ACTIVATED, Notification_Activated_Event)
}

// The C activation handler the webview D-Bus seam invokes (on the UI thread) when the daemon reports the
// user acting on a notification. `user_data` is the ^App the runtime handed to notification_session_open;
// `server_id` is the daemon's id for the notification. It re-establishes an Odin context (the GDBus
// caller has none), maps the server id back to the stable id, and emits the typed activation event — the
// only thing a notification activation does inside the runtime (prompt §3: it cannot invoke arbitrary
// Odin). The daemon delivers the signal on the UI thread, so no marshalling is needed. The stable id is
// snapshotted UNDER the notification mutex and the emit runs OUTSIDE it (no lock is held while delivering
// an event). An activation for an unknown server id (already closed/forgotten) is dropped.
notification_activate_trampoline :: proc "c" (server_id: u32, user_data: rawptr) {
	context = runtime.default_context()
	app := (^App)(user_data)
	if app == nil {
		return
	}

	sync.mutex_lock(&app.notification_mutex)
	id, found := app.notification_by_server[server_id]
	id_copy := ""
	if found {
		id_copy = strings.clone(id, context.temp_allocator)
	}
	sync.mutex_unlock(&app.notification_mutex)
	if !found {
		return
	}

	emit_to_all_windows(app, EVENT_NOTIFICATION_ACTIVATED, Notification_Activated_Event{id = id_copy})
}

// The C closed handler the webview D-Bus seam invokes (on the UI thread) when a notification is dismissed
// or expires. It forgets the server id so the registry's maps stay bounded over a long-running app (a
// notification the daemon has closed can no longer be activated). No event is emitted — closure is not an
// application-facing signal this release (prompt §3 lists only activation). UI thread; takes the mutex.
notification_closed_trampoline :: proc "c" (server_id: u32, user_data: rawptr) {
	context = runtime.default_context()
	app := (^App)(user_data)
	if app == nil {
		return
	}
	sync.mutex_lock(&app.notification_mutex)
	notification_forget_server(app, server_id)
	sync.mutex_unlock(&app.notification_mutex)
}
