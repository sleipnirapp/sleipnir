package sleipnir

import "base:runtime"
import "core:strings"

// Typed menu activation event (0.4.0 ticket 10, prompt §13/§14). A menu action never invokes an
// arbitrary Odin procedure (prompt §14/§32): activating an item emits a single typed event that
// carries only the item's identity, and the application decides what to do. The event rides the
// same __sleipnir_receive channel and typed registry as the window and task events (events.odin) —
// no second event system (prompt §14 "events flow through the existing typed event system").

// Reserved menu event name (prompt §13).
EVENT_MENU_ACTIVATED :: "sleipnir:menu:activated"

// Payload of sleipnir:menu:activated (prompt §13 MenuActivatedEvent). menu_id names the surface the
// activation came from (the hosting window id for a window/application menu); item_id is the
// activated item; window_id is the same hosting window (present for the in-window menubar surfaces
// this ticket ships); source is the wire spelling of the Menu_Source. camelCase json tags are the
// wire contract the TS/contract tickets surface.
Menu_Activated_Event :: struct {
	menu_id:   string `json:"menuId"`,
	item_id:   string `json:"itemId"`,
	window_id: string `json:"windowId"`,
	source:    string `json:"source"`,
}

// The app-owned binding the native menu hands back to the runtime on every item click. Built by
// mount_native (menu.odin) and freed with its native menu — it lives entirely on the Odin heap, so
// the C activate handler only ever reads it and never allocates or frees it. It identifies which
// application + surface + window an activation belongs to; the item id arrives separately as the
// clicked widget's own id.
Menu_Activation :: struct {
	app:       ^App,
	source:    Menu_Source,
	window_id: string, // aliases the Installed_Menu's window_id; both are freed together, binding first
}

// Register the reserved menu event. Called from register_builtins (handshake.odin) while the
// internal-registration flag is set, so the reserved sleipnir: name passes register_event's
// namespace guard, exactly like the window and task events.
@(private)
register_menu_events :: proc(app: ^App) {
	register_event(app, EVENT_MENU_ACTIVATED, Menu_Activated_Event)
}

// The C activate handler the webview seam invokes (on the UI thread) when a menu item is clicked.
// `user_data` is the Menu_Activation the runtime handed to set_window_menu; `item_id` is the
// clicked item's id. It re-establishes an Odin context (the GTK caller has none) and emits the
// typed activation event — the only thing a menu action does inside the runtime (prompt §14: a menu
// action cannot invoke arbitrary Odin). Threading: menu activations already land on the UI thread
// (spike 09 checklist #4), so no marshalling is needed here.
menu_activate_trampoline :: proc "c" (item_id: cstring, user_data: rawptr) {
	context = runtime.default_context()
	binding := (^Menu_Activation)(user_data)
	if binding == nil || binding.app == nil {
		return
	}
	id := string(item_id)
	emit_window_event(
		binding.app,
		EVENT_MENU_ACTIVATED,
		Menu_Activated_Event {
			menu_id = binding.window_id,
			item_id = strings.clone(id, context.temp_allocator),
			window_id = binding.window_id,
			source = menu_source_string(binding.source),
		},
	)
}
