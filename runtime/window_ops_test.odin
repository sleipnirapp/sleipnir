package sleipnir

import "base:runtime"
import "core:sync"
import "core:testing"

// Public window operations (window_ops.odin, ticket 06). The headless half of prompt §34 "Window
// lifecycle": show / hide / focus, close-with-hide, close-with-destroy, explicit destroy,
// operation-after-destroy, the last-participating-window exit rule, the non-participating utility
// window, and transition ordering — plus the window-event registry and close-behavior wire
// spelling. No native WebView is opened: records carry a nil view (the ops guard native calls on
// win.view != nil) and emits self-silence when app.view is nil, so the state-machine + registry +
// policy logic runs deterministically. The native-opening happy path of create_window is proven
// by the reference app (ticket 14), not here; its error paths (which never reach the seam) are.

// A headless App whose registry + config allocate through the process heap, matching the
// runtime's real ownership. state defaults to Created; the exit-rule tests set it to Running so
// request_exit's Running->Stopping claim can fire.
@(private = "file")
new_ops_app :: proc() -> App {
	return App{windows = make(map[string]^Window), allocator = runtime.default_context().allocator}
}

// Register a nil-view record directly through the registry (the create_window native step is
// skipped headlessly). Mirrors how a created window is born: Visible when shown, else Ready.
@(private = "file")
reg :: proc(app: ^App, id: string, visible: bool, behavior: Window_Close_Behavior, participates: bool) -> ^Window {
	cfg := Window_Config {
		id                       = id,
		title                    = id,
		visible                  = visible,
		close_behavior           = behavior,
		participates_in_lifetime = participates,
	}
	win, _ := window_register(app, cfg, nil)
	return win
}

@(private = "file")
status_of :: proc(app: ^App, id: string) -> Window_Status {
	win, found := window_lookup(app, id)
	if !found {
		return .Destroyed
	}
	return sync.atomic_load(&win.status)
}

// show restores a hidden window and hide unmaps it; both are idempotent, and the reported status
// tracks the operation (Ready -> Visible <-> Hidden).
@(test)
window_show_hide_cycle :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)
	reg(&app, "main", true, .Destroy, true) // born Visible

	testing.expect(t, hide_window(&app, "main") == nil)
	testing.expect_value(t, status_of(&app, "main"), Window_Status.Hidden)

	testing.expect(t, show_window(&app, "main") == nil)
	testing.expect_value(t, status_of(&app, "main"), Window_Status.Visible)

	// Already visible -> idempotent success, still Visible.
	testing.expect(t, show_window(&app, "main") == nil)
	testing.expect_value(t, status_of(&app, "main"), Window_Status.Visible)

	// hide preserves registration (hidden-but-alive): the record is still there.
	hide_window(&app, "main")
	testing.expect_value(t, window_count(&app), 1)
	testing.expect(t, hide_window(&app, "main") == nil) // idempotent
}

// focus requires the window to be visible: a not-yet-shown (Ready) window is refused with
// WINDOW_NOT_READY, and succeeds once shown.
@(test)
window_focus_requires_visible :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)
	reg(&app, "aux", false, .Destroy, true) // born Ready (not shown)

	err := focus_window(&app, "aux")
	testing.expect(t, err != nil)
	testing.expect_value(t, err.?.code, error_code_string(.WINDOW_NOT_READY))

	testing.expect(t, show_window(&app, "aux") == nil)
	testing.expect(t, focus_window(&app, "aux") == nil)
}

// close with .Hide behavior hides the window but keeps it registered — a close request that does
// not destroy (prompt §21).
@(test)
window_close_hide_behavior_keeps_registration :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)
	reg(&app, "aux", true, .Hide, false)

	testing.expect(t, close_window(&app, "aux") == nil)
	testing.expect_value(t, status_of(&app, "aux"), Window_Status.Hidden)
	testing.expect_value(t, window_count(&app), 1)
}

// close with .Destroy behavior tears the window down and removes it from the registry.
@(test)
window_close_destroy_behavior_removes :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)
	reg(&app, "aux", true, .Destroy, false)

	testing.expect(t, close_window(&app, "aux") == nil)
	testing.expect_value(t, window_count(&app), 0)
	_, found := window_lookup(&app, "aux")
	testing.expect(t, !found)
}

// explicit destroy removes the window regardless of a .Hide close behavior; afterwards every
// operation on it fails with WINDOW_NOT_FOUND (the record is gone, no future event may target it).
@(test)
window_destroy_then_operation_fails :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)
	reg(&app, "aux", true, .Hide, false) // .Hide close behavior — destroy overrides it

	testing.expect(t, destroy_window(&app, "aux") == nil)
	testing.expect_value(t, window_count(&app), 0)

	for err in ([]Maybe(Command_Error){
		show_window(&app, "aux"),
		hide_window(&app, "aux"),
		focus_window(&app, "aux"),
		close_window(&app, "aux"),
		destroy_window(&app, "aux"),
	}) {
		testing.expect(t, err != nil)
		testing.expect_value(t, err.?.code, error_code_string(.WINDOW_NOT_FOUND))
	}
	_, found := get_window(&app, "aux")
	testing.expect(t, !found)
}

// Every operation on an unregistered id fails with WINDOW_NOT_FOUND rather than crashing.
@(test)
window_ops_unknown_id :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)

	testing.expect_value(t, show_window(&app, "ghost").?.code, error_code_string(.WINDOW_NOT_FOUND))
	testing.expect_value(t, hide_window(&app, "ghost").?.code, error_code_string(.WINDOW_NOT_FOUND))
	testing.expect_value(t, focus_window(&app, "ghost").?.code, error_code_string(.WINDOW_NOT_FOUND))
	testing.expect_value(t, close_window(&app, "ghost").?.code, error_code_string(.WINDOW_NOT_FOUND))
	testing.expect_value(t, destroy_window(&app, "ghost").?.code, error_code_string(.WINDOW_NOT_FOUND))
}

// create_window rejects an invalid request BEFORE opening a native window (window_precheck), so
// the error paths are headless: empty id, duplicate id, and registration during shutdown.
@(test)
window_create_rejects_before_opening :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)

	_, empty := create_window(&app, Window_Config{id = ""})
	testing.expect_value(t, empty.?.code, error_code_string(.INVALID_WINDOW_CONFIG))

	reg(&app, "main", true, .Destroy, true)
	_, dup := create_window(&app, Window_Config{id = "main"})
	testing.expect_value(t, dup.?.code, error_code_string(.WINDOW_ALREADY_EXISTS))

	app.state = .Stopping
	_, shutting := create_window(&app, Window_Config{id = "late"})
	testing.expect_value(t, shutting.?.code, error_code_string(.RUNTIME_SHUTTING_DOWN))
}

// Destroying the last participating window begins application exit under the default lifetime
// policy: the app moves Running -> Stopping with the Last_Window_Closed reason (prompt §2/§9/§14).
@(test)
window_last_participating_triggers_exit :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)
	app.state = .Running
	app.config.lifetime = .Exit_On_Last_Window_Close
	reg(&app, "main", true, .Destroy, true)

	testing.expect(t, destroy_window(&app, "main") == nil)
	testing.expect_value(t, application_status(&app), Application_Status.Stopping)
	testing.expect_value(t, application_exit_reason(&app), Application_Exit_Reason.Last_Window_Closed)
}

// Under Explicit_Exit, closing the last window does NOT exit — the app stays Running with no exit
// reason (prompt §2: a tray/background task keeps it alive; exit is explicit only).
@(test)
window_last_participating_no_exit_when_explicit :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)
	app.state = .Running
	app.config.lifetime = .Explicit_Exit
	reg(&app, "main", true, .Destroy, true)

	testing.expect(t, destroy_window(&app, "main") == nil)
	testing.expect_value(t, application_status(&app), Application_Status.Running)
	testing.expect_value(t, application_exit_reason(&app), Application_Exit_Reason.None)
}

// A non-participating utility window closing never exits the app, even when it is the most
// recently closed window, because a participating window still remains (prompt §14).
@(test)
window_non_participating_does_not_exit :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)
	app.state = .Running
	app.config.lifetime = .Exit_On_Last_Window_Close
	reg(&app, "main", true, .Destroy, true)  // participates
	reg(&app, "tool", true, .Destroy, false) // utility, opted out

	testing.expect(t, destroy_window(&app, "tool") == nil)
	testing.expect_value(t, application_status(&app), Application_Status.Running)

	// Now the last PARTICIPATING window closing does exit.
	testing.expect(t, destroy_window(&app, "main") == nil)
	testing.expect_value(t, application_status(&app), Application_Status.Stopping)
}

// A .Hide close of the last participating window keeps the app alive: the window is hidden, not
// destroyed, so it still counts and no exit follows (prompt §21 Close request vs Application exit).
@(test)
window_close_hide_keeps_last_window_alive :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)
	app.state = .Running
	app.config.lifetime = .Exit_On_Last_Window_Close
	reg(&app, "main", true, .Hide, true)

	testing.expect(t, close_window(&app, "main") == nil)
	testing.expect_value(t, application_status(&app), Application_Status.Running)
	testing.expect_value(t, status_of(&app, "main"), Window_Status.Hidden)
	testing.expect_value(t, window_count(&app), 1)
}

// The resident round-trip (0.4.0 ticket 18, unblocks 14): a main window built from an App_Config
// that opts into hide-on-close, under Explicit_Exit + Hidden startup, hides — not destroys — when
// closed. It stays registered and keeps the app alive (so its frontend and its tray-menu event
// receiver survive), and can be shown again from the tray. This is the runtime affordance the
// resident Tray Monitor needs. The window is registered exactly as create() would, via
// main_window_config, so the whole App_Config -> main_window_config -> close path is exercised.
@(test)
main_window_hide_on_close_resident_roundtrip :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)
	app.state = .Running
	app.config = App_Config {
		lifetime                   = .Explicit_Exit,
		startup                    = .Hidden,
		main_window_close_behavior = .Hide,
	}
	window_register(&app, main_window_config(app.config), nil) // born Ready (Hidden startup)

	// Closing hides, not destroys: app stays alive, no exit is requested, window still registered.
	testing.expect(t, close_window(&app, MAIN_WINDOW_ID) == nil)
	testing.expect_value(t, application_status(&app), Application_Status.Running)
	testing.expect_value(t, application_exit_reason(&app), Application_Exit_Reason.None)
	testing.expect_value(t, status_of(&app, MAIN_WINDOW_ID), Window_Status.Hidden)
	testing.expect_value(t, window_count(&app), 1)

	// Show-after-close round-trip: the resident window comes back on a tray "Show".
	testing.expect(t, show_window(&app, MAIN_WINDOW_ID) == nil)
	testing.expect_value(t, status_of(&app, MAIN_WINDOW_ID), Window_Status.Visible)
}

// Transition ordering is predictable per window: Ready -> Visible -> Hidden -> Visible, each step
// observable through the reported status (the event ordering §34 asks for, at the state level the
// headless tests can see).
@(test)
window_transition_ordering :: proc(t: ^testing.T) {
	app := new_ops_app()
	defer window_registry_free(&app)
	reg(&app, "aux", false, .Destroy, true) // Ready

	testing.expect_value(t, status_of(&app, "aux"), Window_Status.Ready)
	show_window(&app, "aux")
	testing.expect_value(t, status_of(&app, "aux"), Window_Status.Visible)
	hide_window(&app, "aux")
	testing.expect_value(t, status_of(&app, "aux"), Window_Status.Hidden)
	show_window(&app, "aux")
	testing.expect_value(t, status_of(&app, "aux"), Window_Status.Visible)
}

// The reserved window events are registered (so their emits pass the enforced-emit check and they
// reach the contract), and the deliberately-omitted `blurred` is NOT registered — the runtime
// does not pretend to observe a window-manager focus loss it cannot reliably detect (prompt §11).
@(test)
window_events_registered :: proc(t: ^testing.T) {
	app := App{events = make(map[string]Event_Entry)}
	defer delete(app.events)
	app.internal_registration = true
	register_window_events(&app)

	for name in ([]string{
		EVENT_WINDOW_CREATED,
		EVENT_WINDOW_READY,
		EVENT_WINDOW_SHOWN,
		EVENT_WINDOW_HIDDEN,
		EVENT_WINDOW_FOCUSED,
		EVENT_WINDOW_CLOSE_REQUESTED,
		EVENT_WINDOW_CLOSED,
		EVENT_WINDOW_DESTROYED,
	}) {
		_, ok := app.events[name]
		testing.expectf(t, ok, "expected window event %q to be registered", name)
	}

	_, blurred := app.events["sleipnir:window:blurred"]
	testing.expect(t, !blurred)
}

// The close-behavior wire spellings surfaced in the contract, events and TS union.
@(test)
window_close_behavior_wire_strings :: proc(t: ^testing.T) {
	testing.expect_value(t, close_behavior_string(.Destroy), "destroy")
	testing.expect_value(t, close_behavior_string(.Hide), "hide")
}
