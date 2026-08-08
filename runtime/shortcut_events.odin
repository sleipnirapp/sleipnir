package sleipnir

import "base:runtime"
import "core:strings"
import "core:sync"

// Typed global-shortcut activation event (0.5.0 ticket 10, prompt §4/§18/§24). A shortcut activation
// NEVER invokes an arbitrary Odin procedure (prompt §4/§18): the compositor firing a bound shortcut emits
// a single typed event carrying only the shortcut's identity and effective trigger, and the application
// decides what to do. The event rides the same __sleipnir_receive channel and typed registry as the menu,
// window and task events (events.odin) — no second event system (prompt §24 "events flow through the
// existing typed event system"). It is application-scoped (a global shortcut is not tied to a window), so
// it broadcasts to every live window.

// Reserved shortcut event name (prompt §4).
EVENT_SHORTCUT_ACTIVATED :: "sleipnir:shortcuts:activated"

// Payload of sleipnir:shortcuts:activated (prompt §4 ShortcutActivatedEvent). `id` is the activated
// shortcut's stable application-scoped id; `accelerator` is the EFFECTIVE trigger the compositor bound —
// never the requested accelerator, which the compositor may not have honoured (spike 04). camelCase-free
// here because both field names are already single words; the json tags are the wire contract.
Shortcut_Activated_Event :: struct {
	id:          string `json:"id"`,
	accelerator: string `json:"accelerator"`,
}

// Register the reserved shortcut event. Called from register_builtins (handshake.odin) while the
// internal-registration flag is set, so the reserved sleipnir: name passes register_event's namespace
// guard, exactly like the menu, window and task events.
@(private)
register_shortcut_events :: proc(app: ^App) {
	register_event(app, EVENT_SHORTCUT_ACTIVATED, Shortcut_Activated_Event)
}

// The C activate handler the webview portal seam invokes (on the UI thread) when a bound global shortcut
// fires. `user_data` is the ^App the runtime handed to shortcut_session_open; `shortcut_id` is the fired
// shortcut's id. It re-establishes an Odin context (the GDBus caller has none), looks up the shortcut's
// effective trigger, and emits the typed activation event — the only thing a shortcut activation does
// inside the runtime (prompt §4: a shortcut cannot invoke arbitrary Odin). Threading: the portal delivers
// Activated on the UI thread (spike 04 checklist #5 — the session-bus GMainContext owner), so no
// marshalling is needed. The effective trigger is snapshotted UNDER the shortcut mutex and the emit runs
// OUTSIDE it (§29: no lock is held while delivering an event). An activation for an unknown id (raced with
// unregister) is dropped.
shortcut_activate_trampoline :: proc "c" (shortcut_id: cstring, user_data: rawptr) {
	context = runtime.default_context()
	app := (^App)(user_data)
	if app == nil {
		return
	}
	id := string(shortcut_id)

	sync.mutex_lock(&app.shortcut_mutex)
	sc, found := app.shortcuts[id]
	effective := ""
	if found {
		effective = strings.clone(sc.effective, context.temp_allocator)
	}
	sync.mutex_unlock(&app.shortcut_mutex)
	if !found {
		return
	}

	emit_to_all_windows(
		app,
		EVENT_SHORTCUT_ACTIVATED,
		Shortcut_Activated_Event{id = strings.clone(id, context.temp_allocator), accelerator = effective},
	)
}
