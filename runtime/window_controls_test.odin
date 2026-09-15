package sleipnir

import "base:runtime"
import "core:sync"
import "core:testing"

// Richer window controls (window_controls.odin, ticket 14). The headless half of prompt §27 "Window
// controls": set title, size validation, set size, get size, position validation, minimize, maximize,
// restore, destroyed window, and the unsupported (Wayland-restricted) operations. No native WebView
// is opened — records carry a nil view, so the ops guard the native seam on win.view != nil and the
// validation + registry + addressing + honest-unavailable logic runs deterministically. The on-screen
// native effect (a window that actually resizes / maximises) is HITL-confirmed by the Showcase
// (ticket 20), exactly as the 0.4.0 window ops' native happy path is proven by the reference app.

@(private = "file")
new_controls_app :: proc() -> App {
	return App{windows = make(map[string]^Window), allocator = runtime.default_context().allocator}
}

// Register a nil-view window record with a known size, the way create_window would (minus the native
// step). Born Visible so the control ops address a normal, live window.
@(private = "file")
reg_sized :: proc(app: ^App, id: string, width, height: int) -> ^Window {
	cfg := Window_Config {
		id       = id,
		title    = id,
		width    = width,
		height   = height,
		visible  = true,
	}
	win, _ := window_register(app, cfg, nil)
	return win
}

// set title succeeds on a live window (headless: the native set_title is skipped for a nil view, the
// addressing + registry path runs).
@(test)
window_set_title_ok :: proc(t: ^testing.T) {
	app := new_controls_app()
	defer window_registry_free(&app)
	reg_sized(&app, "main", 800, 600)

	testing.expect(t, set_window_title(&app, "main", "Renamed") == nil)
}

// setSize geometry validation is pure and rejects a non-positive or out-of-range dimension with
// INVALID_WINDOW_GEOMETRY BEFORE any registry lookup or native call (prompt §9 "geometry validated").
@(test)
window_size_validation :: proc(t: ^testing.T) {
	// The pure validator: zero, negative, and over-ceiling all fail; a sane size passes.
	testing.expect(t, validate_window_geometry(800, 600) == nil)
	testing.expect_value(t, validate_window_geometry(0, 600).?.code, error_code_string(.INVALID_WINDOW_GEOMETRY))
	testing.expect_value(t, validate_window_geometry(800, 0).?.code, error_code_string(.INVALID_WINDOW_GEOMETRY))
	testing.expect_value(t, validate_window_geometry(-1, 600).?.code, error_code_string(.INVALID_WINDOW_GEOMETRY))
	testing.expect_value(t, validate_window_geometry(800, -1).?.code, error_code_string(.INVALID_WINDOW_GEOMETRY))
	testing.expect_value(
		t,
		validate_window_geometry(MAX_WINDOW_DIMENSION + 1, 600).?.code,
		error_code_string(.INVALID_WINDOW_GEOMETRY),
	)

	// Through set_window_size: an invalid geometry is refused even before the window is looked up (so an
	// unregistered id + bad geometry still reports the geometry error, not WINDOW_NOT_FOUND).
	app := new_controls_app()
	defer window_registry_free(&app)
	testing.expect_value(t, set_window_size(&app, "ghost", 0, 0).?.code, error_code_string(.INVALID_WINDOW_GEOMETRY))
}

// set size accepts a valid geometry on a live window (headless: the native resize is skipped).
@(test)
window_set_size_ok :: proc(t: ^testing.T) {
	app := new_controls_app()
	defer window_registry_free(&app)
	reg_sized(&app, "main", 800, 600)

	testing.expect(t, set_window_size(&app, "main", 1024, 768) == nil)
}

// get size returns the window's size. For a headless (nil-view) window it reports the configured
// size, so the read is deterministic without a native window.
@(test)
window_get_size_returns_configured :: proc(t: ^testing.T) {
	app := new_controls_app()
	defer window_registry_free(&app)
	reg_sized(&app, "main", 1280, 720)

	size, err := get_window_size(&app, "main")
	testing.expect(t, err == nil)
	testing.expect_value(t, size.width, 1280)
	testing.expect_value(t, size.height, 720)
}

// minimize / maximize / restore all succeed on a live window (headless: native iconify/maximize/…
// skipped) — the state-driving ops run and emit their events without a native window.
@(test)
window_state_ops_ok :: proc(t: ^testing.T) {
	app := new_controls_app()
	defer window_registry_free(&app)
	reg_sized(&app, "main", 800, 600)

	testing.expect(t, minimize_window(&app, "main") == nil)
	testing.expect(t, maximize_window(&app, "main") == nil)
	testing.expect(t, restore_window(&app, "main") == nil)
	testing.expect(t, set_window_resizable(&app, "main", false) == nil)
}

// Window placement is platform-specific (prompt §9). On the GNOME/Wayland backend it is honest-
// unavailable — on a LIVE window setPosition/getPosition/setAlwaysOnTop report WINDOW_OPERATION_UNAVAILABLE
// rather than faking success, because the compositor owns placement. On macOS (0.5.0 port ticket 03) the
// same operations are supported (NSWindow frame origin / level), so on a headless test window they resolve
// without error. Asserted per-platform so each backend's real contract is pinned.
@(test)
window_placement_platform_contract :: proc(t: ^testing.T) {
	app := new_controls_app()
	defer window_registry_free(&app)
	reg_sized(&app, "main", 800, 600)

	when ODIN_OS == .Darwin {
		// Supported on macOS: the ops succeed (a headless nil-view window resolves deterministically,
		// with no native call).
		_, gp := get_window_position(&app, "main")
		testing.expect(t, gp == nil, "getPosition is supported on macOS")
		testing.expect(t, set_window_position(&app, "main", 10, 20) == nil, "setPosition is supported on macOS")
		testing.expect(t, set_window_always_on_top(&app, "main", true) == nil, "setAlwaysOnTop is supported on macOS")
	} else {
		// Honest-unavailable on Wayland: never a phantom (0,0) or a faked success.
		_, gp := get_window_position(&app, "main")
		testing.expect_value(t, gp.?.code, error_code_string(.WINDOW_OPERATION_UNAVAILABLE))
		testing.expect_value(t, set_window_position(&app, "main", 10, 20).?.code, error_code_string(.WINDOW_OPERATION_UNAVAILABLE))
		testing.expect_value(t, set_window_always_on_top(&app, "main", true).?.code, error_code_string(.WINDOW_OPERATION_UNAVAILABLE))
	}
}

// Every control op on an unknown id fails with WINDOW_NOT_FOUND rather than crashing — the same
// addressing contract as the 0.4.0 window ops (an unsupported op still resolves the target first, so a
// ghost id reports NOT_FOUND, not UNAVAILABLE).
@(test)
window_controls_unknown_id :: proc(t: ^testing.T) {
	app := new_controls_app()
	defer window_registry_free(&app)

	testing.expect_value(t, set_window_title(&app, "ghost", "x").?.code, error_code_string(.WINDOW_NOT_FOUND))
	testing.expect_value(t, set_window_size(&app, "ghost", 800, 600).?.code, error_code_string(.WINDOW_NOT_FOUND))
	testing.expect_value(t, minimize_window(&app, "ghost").?.code, error_code_string(.WINDOW_NOT_FOUND))
	testing.expect_value(t, maximize_window(&app, "ghost").?.code, error_code_string(.WINDOW_NOT_FOUND))
	testing.expect_value(t, restore_window(&app, "ghost").?.code, error_code_string(.WINDOW_NOT_FOUND))
	testing.expect_value(t, set_window_resizable(&app, "ghost", true).?.code, error_code_string(.WINDOW_NOT_FOUND))
	testing.expect_value(t, set_window_position(&app, "ghost", 0, 0).?.code, error_code_string(.WINDOW_NOT_FOUND))
	testing.expect_value(t, set_window_always_on_top(&app, "ghost", true).?.code, error_code_string(.WINDOW_NOT_FOUND))

	_, gs := get_window_size(&app, "ghost")
	testing.expect_value(t, gs.?.code, error_code_string(.WINDOW_NOT_FOUND))
	_, gp := get_window_position(&app, "ghost")
	testing.expect_value(t, gp.?.code, error_code_string(.WINDOW_NOT_FOUND))
}

// A window whose record is present but marked Destroyed fails every control op with WINDOW_DESTROYED
// (prompt §9 "operations on destroyed windows fail"). In the live runtime a destroy removes the
// record (so real callers get WINDOW_NOT_FOUND), but the defensive Destroyed guard is exercised here
// by forcing the terminal status, mirroring the 0.4.0 ops' own Destroyed guard.
@(test)
window_controls_destroyed_window :: proc(t: ^testing.T) {
	app := new_controls_app()
	defer window_registry_free(&app)
	win := reg_sized(&app, "main", 800, 600)
	sync.atomic_store(&win.status, Window_Status.Destroyed)

	testing.expect_value(t, set_window_title(&app, "main", "x").?.code, error_code_string(.WINDOW_DESTROYED))
	testing.expect_value(t, set_window_size(&app, "main", 800, 600).?.code, error_code_string(.WINDOW_DESTROYED))
	testing.expect_value(t, minimize_window(&app, "main").?.code, error_code_string(.WINDOW_DESTROYED))
	testing.expect_value(t, maximize_window(&app, "main").?.code, error_code_string(.WINDOW_DESTROYED))
	testing.expect_value(t, restore_window(&app, "main").?.code, error_code_string(.WINDOW_DESTROYED))
	testing.expect_value(t, set_window_resizable(&app, "main", true).?.code, error_code_string(.WINDOW_DESTROYED))
	testing.expect_value(t, set_window_position(&app, "main", 0, 0).?.code, error_code_string(.WINDOW_DESTROYED))
	testing.expect_value(t, set_window_always_on_top(&app, "main", true).?.code, error_code_string(.WINDOW_DESTROYED))

	_, gs := get_window_size(&app, "main")
	testing.expect_value(t, gs.?.code, error_code_string(.WINDOW_DESTROYED))
	_, gp := get_window_position(&app, "main")
	testing.expect_value(t, gp.?.code, error_code_string(.WINDOW_DESTROYED))
}

// The richer-control events are registered (so their emits pass the enforced-emit check and reach the
// contract), and the deliberately-omitted `moved` is NOT registered — the runtime does not pretend to
// observe a compositor-driven move it cannot detect honestly on Wayland (prompt §11).
@(test)
window_control_events_registered :: proc(t: ^testing.T) {
	app := App{events = make(map[string]Event_Entry)}
	defer delete(app.events)
	app.internal_registration = true
	register_window_events(&app)

	for name in ([]string{
		EVENT_WINDOW_RESIZED,
		EVENT_WINDOW_MINIMIZED,
		EVENT_WINDOW_MAXIMIZED,
		EVENT_WINDOW_RESTORED,
	}) {
		_, ok := app.events[name]
		testing.expectf(t, ok, "expected window control event %q to be registered", name)
	}

	_, moved := app.events["sleipnir:window:moved"]
	testing.expect(t, !moved)
}
