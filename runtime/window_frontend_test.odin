package sleipnir

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"

// Multi-window frontend runtime & event targeting (window.odin / events.odin / commands.odin,
// 0.4.0 ticket 07). The headless half of prompt §34 "Window TypeScript API" (current-window
// identification) and "Window event targeting" (specific window, hidden target, destroyed-target
// rejection, no cross-application delivery). No native WebView is opened: route resolution, the
// window-scoped command context, and event-target resolution are all pure registry / string logic,
// so they run deterministically without a display. The live delivery happy path (a real page
// receiving an event) is proven by the reference app (ticket 14) and /run, not here.

@(private = "file")
new_fe_app :: proc() -> App {
	return App {
		windows = make(map[string]^Window),
		commands = make(map[string]Command_Entry),
		capabilities = make(map[string]Capability_Entry),
		events = make(map[string]Event_Entry),
		allocator = runtime.default_context().allocator,
	}
}

@(private = "file")
free_fe_app :: proc(app: ^App) {
	window_registry_free(app)
	delete(app.commands)
	delete(app.capabilities)
	delete(app.events)
}

@(private = "file")
reg_win :: proc(app: ^App, id: string, status: Window_Status) -> ^Window {
	win, _ := window_register(app, Window_Config{id = id, title = id}, nil)
	sync.atomic_store(&win.status, status)
	return win
}

@(private = "file")
is_route_error :: proc(m: Maybe(Command_Error)) -> bool {
	err, ok := m.?
	return ok && err.code == error_code_string(.INVALID_WINDOW_ROUTE)
}

// A route into the shared build is accepted; a full URL, a relative (non-"/") route, or a `..`
// traversal segment is rejected with INVALID_WINDOW_ROUTE (prompt §10/§31). Empty = default entry.
@(test)
route_validation :: proc(t: ^testing.T) {
	_, empty_ok := validate_route("").?
	testing.expect(t, !empty_ok, "empty route (default entry) is valid")
	_, abs_ok := validate_route("/settings").?
	testing.expect(t, !abs_ok, "an absolute path route is valid")
	_, nested_ok := validate_route("/a/b/c").?
	testing.expect(t, !nested_ok, "a nested path route is valid")

	testing.expect(t, is_route_error(validate_route("settings")), "a non-absolute route is rejected")
	testing.expect(t, is_route_error(validate_route("http://evil.example/x")), "a full URL route is rejected")
	testing.expect(t, is_route_error(validate_route("/../etc/passwd")), "a `..` traversal route is rejected")
	testing.expect(t, is_route_error(validate_route("/assets/../../secret")), "a nested `..` traversal route is rejected")
}

// Deterministic route resolution (prompt §10): the dev server URL joins the Vite origin and the
// route (collapsing a doubled slash); an empty route is the origin itself (the main window's `/`).
@(test)
dev_url_resolution :: proc(t: ^testing.T) {
	testing.expect_value(t, dev_window_url("http://localhost:5173", ""), "http://localhost:5173")
	testing.expect_value(t, dev_window_url("http://localhost:5173", "/settings"), "http://localhost:5173/settings")
	testing.expect_value(t, dev_window_url("http://localhost:5173/", "/settings"), "http://localhost:5173/settings")
}

// Deterministic route resolution (prompt §10): the embedded URL serves the route under the
// in-process sleipnir:// scheme; an empty route falls back to the app's default entry.
@(test)
embedded_url_resolution :: proc(t: ^testing.T) {
	testing.expect_value(t, embedded_window_url(""), "sleipnir://localhost/index.html")
	testing.expect_value(t, embedded_window_url("/settings"), "sleipnir://localhost/settings")
	testing.expect_value(t, embedded_window_url("/about"), "sleipnir://localhost/about")
}

// command_window_id reports the originating window when one is present and ok=false otherwise, so a
// command invoked with no window (an internal/headless dispatch) stays valid (prompt §23).
@(test)
command_window_id_presence :: proc(t: ^testing.T) {
	with_window := Command_Context{window_id = "settings"}
	id, ok := command_window_id(&with_window)
	testing.expect(t, ok, "a stamped window id is reported present")
	testing.expect_value(t, id, "settings")

	no_window := Command_Context{}
	_, ok2 := command_window_id(&no_window)
	testing.expect(t, !ok2, "an unstamped context reports no window")
}

// dispatch stamps the originating window onto the context, so sleipnir:window:current answers with
// the calling window's id (prompt §7/§10/§23). Requests from different windows get different ids;
// a request with no window is a structured WINDOW_NOT_FOUND rather than an empty id.
@(test)
current_window_command_reports_source :: proc(t: ^testing.T) {
	app := new_fe_app()
	defer free_fe_app(&app)
	app.internal_registration = true
	command(&app, WINDOW_CURRENT_COMMAND, current_window_command)
	app.internal_registration = false

	req := Request{id = "1", command = WINDOW_CURRENT_COMMAND}

	from_main := dispatch(&app, req, "main")
	testing.expect(t, from_main.ok, "current window command succeeds for a window request")
	testing.expect(t, strings.contains(from_main.payload, `"main"`), "reports the main window as the source")

	from_settings := dispatch(&app, req, "settings")
	testing.expect(t, strings.contains(from_settings.payload, `"settings"`), "reports the settings window as the source")

	no_window := dispatch(&app, req)
	testing.expect(t, !no_window.ok, "a window-less invocation is rejected")
	if err, has := no_window.error.?; has {
		testing.expect_value(t, err.code, error_code_string(.WINDOW_NOT_FOUND))
	} else {
		testing.expect(t, false, "expected a structured error")
	}
}

// Event target resolution (prompt §11): a registered window (visible OR hidden) resolves; an
// unknown id is WINDOW_NOT_FOUND; a destroyed window is WINDOW_DESTROYED.
@(test)
event_target_resolution :: proc(t: ^testing.T) {
	app := new_fe_app()
	defer free_fe_app(&app)
	reg_win(&app, "visible", .Visible)
	reg_win(&app, "hidden", .Hidden)
	destroyed := reg_win(&app, "gone", .Destroyed)
	_ = destroyed

	if _, err := resolve_event_target(&app, "visible"); err != nil {
		testing.expect(t, false, "a visible window should resolve")
	}
	// Hidden windows may receive events (prompt §11).
	if _, err := resolve_event_target(&app, "hidden"); err != nil {
		testing.expect(t, false, "a hidden window should resolve")
	}
	if _, err := resolve_event_target(&app, "missing"); err != nil {
		e, _ := err.?
		testing.expect_value(t, e.code, error_code_string(.WINDOW_NOT_FOUND))
	} else {
		testing.expect(t, false, "an unknown window should not resolve")
	}
	if _, err := resolve_event_target(&app, "gone"); err != nil {
		e, _ := err.?
		testing.expect_value(t, e.code, error_code_string(.WINDOW_DESTROYED))
	} else {
		testing.expect(t, false, "a destroyed window should not resolve")
	}
}

// Instance isolation (prompt §11): a broadcast never leaks across application instances because the
// registry is per-App — a window id registered in one app is unknown to another.
@(test)
event_targeting_no_cross_app :: proc(t: ^testing.T) {
	app_a := new_fe_app()
	defer free_fe_app(&app_a)
	app_b := new_fe_app()
	defer free_fe_app(&app_b)
	reg_win(&app_a, "settings", .Visible)

	if _, err := resolve_event_target(&app_b, "settings"); err != nil {
		e, _ := err.?
		testing.expect_value(t, e.code, error_code_string(.WINDOW_NOT_FOUND))
	} else {
		testing.expect(t, false, "app B must not see app A's window")
	}
}

// emit_to_window rejects (returns false) for an unknown target and for an unregistered event, so a
// bad target or an undeclared event is dropped rather than delivered (prompt §11). A nil-view
// headless target also declines delivery, which is why these are the negative assertions the
// happy path (a live page) is validated separately.
@(test)
emit_to_window_rejects_bad_target_and_event :: proc(t: ^testing.T) {
	app := new_fe_app()
	defer free_fe_app(&app)
	reg_win(&app, "settings", .Visible)
	register_event(&app, "app:refresh", Fe_Refresh)

	testing.expect(t, !emit_to_window(&app, "missing", "app:refresh", Fe_Refresh{n = 1}), "unknown target is rejected")
	testing.expect(t, !emit_to_window(&app, "settings", "app:not-registered", Fe_Refresh{n = 1}), "unregistered event is rejected")
	testing.expect(t, !emit_to_all_windows(&app, "app:not-registered", Fe_Refresh{n = 1}), "broadcast of an unregistered event is rejected")
}

@(private = "file")
Fe_Refresh :: struct {
	n: int `json:"n"`,
}
