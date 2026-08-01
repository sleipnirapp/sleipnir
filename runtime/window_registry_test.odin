package sleipnir

import "base:runtime"
import "core:testing"

// Window model & synchronized registry (window_registry.odin, ticket 05). The pure, headless half
// of prompt §34 "Window registry": register / duplicate-rejection / lookup / list / hide-preserves
// -registration / destroy-removes / instance isolation / no-registration-during-shutdown, plus the
// model itself (status wire strings, the transition contract, and the App_Config -> main window
// mapping of §22). No native WebView is opened — records carry a nil view (the registry never
// touches the handle), so everything runs deterministically.

// A headless App whose registry allocates through the process heap, matching the runtime's real
// ownership (window_registry_free deletes with the same allocator). state defaults to Created (the
// enum zero value), so registration is admitted until a test moves it to .Stopping.
@(private = "file")
new_window_test_app :: proc() -> App {
	return App {
		windows = make(map[string]^Window),
		allocator = runtime.default_context().allocator,
	}
}

// A minimal config for id `id`; visible so the record is born Visible (mirrors the shown main
// window). Callers override individual fields as a test needs.
@(private = "file")
win_cfg :: proc(id: string) -> Window_Config {
	return Window_Config{id = id, title = id, visible = true, participates_in_lifetime = true}
}

// register mints a record, lookup finds it, and the native handle never surfaces in the public
// metadata (list carries no view field at all — that is enforced by the Window_Info type).
@(test)
window_register_and_lookup :: proc(t: ^testing.T) {
	app := new_window_test_app()
	defer window_registry_free(&app)

	win, err := window_register(&app, win_cfg("main"), nil)
	testing.expect(t, err == nil)
	testing.expect(t, win != nil)
	testing.expect_value(t, window_count(&app), 1)
	// Born Visible because the config asked to be shown.
	testing.expect_value(t, win.status, Window_Status.Visible)

	got, found := window_lookup(&app, "main")
	testing.expect(t, found)
	testing.expect_value(t, got.id, "main")

	_, missing := window_lookup(&app, "nope")
	testing.expect(t, !missing)
}

// A duplicate id is rejected with WINDOW_ALREADY_EXISTS and does not disturb the existing record;
// an empty id is rejected with INVALID_WINDOW_CONFIG before anything is stored.
@(test)
window_register_rejects_duplicate_and_empty_id :: proc(t: ^testing.T) {
	app := new_window_test_app()
	defer window_registry_free(&app)

	_, err := window_register(&app, win_cfg("main"), nil)
	testing.expect(t, err == nil)

	_, dup := window_register(&app, win_cfg("main"), nil)
	testing.expect(t, dup != nil)
	testing.expect_value(t, dup.?.code, error_code_string(.WINDOW_ALREADY_EXISTS))
	testing.expect_value(t, window_count(&app), 1)

	_, empty := window_register(&app, win_cfg(""), nil)
	testing.expect(t, empty != nil)
	testing.expect_value(t, empty.?.code, error_code_string(.INVALID_WINDOW_CONFIG))
	testing.expect_value(t, window_count(&app), 1)
}

// list returns one public-metadata entry per registered window; the wire status reflects the
// record's atomic status.
@(test)
window_list_returns_public_metadata :: proc(t: ^testing.T) {
	app := new_window_test_app()
	defer window_registry_free(&app)

	window_register(&app, win_cfg("main"), nil)
	hidden := win_cfg("aux")
	hidden.visible = false // born Ready
	window_register(&app, hidden, nil)

	infos := window_list(&app, context.temp_allocator)
	testing.expect_value(t, len(infos), 2)
	seen_main, seen_aux := false, false
	for info in infos {
		switch info.id {
		case "main":
			seen_main = true
			testing.expect_value(t, info.status, "visible")
			testing.expect(t, info.visible)
		case "aux":
			seen_aux = true
			testing.expect_value(t, info.status, "ready")
			testing.expect(t, !info.visible)
		}
	}
	testing.expect(t, seen_main && seen_aux)
}

// Hiding a window (config.visible = false) keeps it REGISTERED — hidden-but-alive (prompt §5): it
// still appears in lookup/list/count. Only unregister removes a record.
@(test)
window_hidden_stays_registered :: proc(t: ^testing.T) {
	app := new_window_test_app()
	defer window_registry_free(&app)

	cfg := win_cfg("aux")
	cfg.visible = false
	win, _ := window_register(&app, cfg, nil)
	testing.expect_value(t, win.status, Window_Status.Ready)

	_, found := window_lookup(&app, "aux")
	testing.expect(t, found)
	testing.expect_value(t, window_count(&app), 1)
}

// A destroyed window is removed deterministically: unregister drops exactly its record, returns
// true once, and is a safe no-op (false) on a second call or an unknown id.
@(test)
window_unregister_removes_deterministically :: proc(t: ^testing.T) {
	app := new_window_test_app()
	defer window_registry_free(&app)

	window_register(&app, win_cfg("main"), nil)
	window_register(&app, win_cfg("aux"), nil)
	testing.expect_value(t, window_count(&app), 2)

	testing.expect(t, window_unregister(&app, "aux"))
	testing.expect_value(t, window_count(&app), 1)
	_, found := window_lookup(&app, "aux")
	testing.expect(t, !found)
	// main is untouched.
	_, still := window_lookup(&app, "main")
	testing.expect(t, still)

	// Repeated / unknown removes are safe no-ops.
	testing.expect(t, !window_unregister(&app, "aux"))
	testing.expect(t, !window_unregister(&app, "ghost"))
}

// Two App instances never share a registry (prompt §5: no mutable global collection). Registering
// in one leaves the other empty.
@(test)
window_registries_are_instance_isolated :: proc(t: ^testing.T) {
	a := new_window_test_app()
	defer window_registry_free(&a)
	b := new_window_test_app()
	defer window_registry_free(&b)

	window_register(&a, win_cfg("main"), nil)
	testing.expect_value(t, window_count(&a), 1)
	testing.expect_value(t, window_count(&b), 0)
	_, found := window_lookup(&b, "main")
	testing.expect(t, !found)
}

// Once shutdown has begun (state >= .Stopping) no new window may register — the same ordinal guard
// tasks.start uses (prompt §5: shutdown prevents new registrations). It is refused with the
// RUNTIME_SHUTTING_DOWN wire code and nothing is stored.
@(test)
window_register_refused_during_shutdown :: proc(t: ^testing.T) {
	app := new_window_test_app()
	defer window_registry_free(&app)

	app.state = .Stopping
	_, err := window_register(&app, win_cfg("main"), nil)
	testing.expect(t, err != nil)
	testing.expect_value(t, err.?.code, error_code_string(.RUNTIME_SHUTTING_DOWN))
	testing.expect_value(t, window_count(&app), 0)

	// Also refused from the later shutdown states.
	app.state = .Stopped
	_, e2 := window_register(&app, win_cfg("main"), nil)
	testing.expect(t, e2 != nil)
	app.state = .Destroyed
	_, e3 := window_register(&app, win_cfg("main"), nil)
	testing.expect(t, e3 != nil)
}

// window_close_all empties the registry (the shutdown_windows hook) yet leaves the map usable, so a
// subsequent teardown is a clean no-op — mirrors fs_auth_revoke_all's contract.
@(test)
window_close_all_empties_registry :: proc(t: ^testing.T) {
	app := new_window_test_app()
	defer window_registry_free(&app)

	window_register(&app, win_cfg("main"), nil)
	window_register(&app, win_cfg("aux"), nil)
	testing.expect_value(t, window_count(&app), 2)

	window_close_all(&app)
	testing.expect_value(t, window_count(&app), 0)
	// Still usable afterwards (Created again would be a fresh run; here we just prove the map lives).
	app.state = .Created
	window_register(&app, win_cfg("main"), nil)
	testing.expect_value(t, window_count(&app), 1)
}

// The App_Config -> main window mapping (prompt §22): the implicit window gets id "main", is shown
// and non-iconified under the default Visible startup, close_behavior Destroy, participates in the
// lifetime, and carries the app's title / size / route.
@(test)
main_window_config_maps_0_3_semantics :: proc(t: ^testing.T) {
	cfg := main_window_config(App_Config{title = "Notes", width = 900, height = 600, resizable = true, entry_path = "/index.html"})
	testing.expect_value(t, cfg.id, MAIN_WINDOW_ID)
	testing.expect_value(t, cfg.id, "main")
	testing.expect_value(t, cfg.title, "Notes")
	testing.expect_value(t, cfg.width, 900)
	testing.expect_value(t, cfg.height, 600)
	testing.expect(t, cfg.visible)
	testing.expect(t, !cfg.minimized)
	testing.expect(t, cfg.resizable)
	testing.expect_value(t, cfg.close_behavior, Window_Close_Behavior.Destroy)
	testing.expect(t, cfg.participates_in_lifetime)
	testing.expect_value(t, cfg.route, "/index.html")
}

// The startup mode drives the main window's visible / minimized mapping (0.4.0 ticket 17, prompt
// §3). Visible -> shown, not iconified; Minimized -> mapped-but-iconified (visible with the
// minimized flag, since the model has no distinct minimized status); Hidden -> not mapped
// (visible=false, so the record is born Ready and apply_main_window_startup_mode moves it to
// Hidden). The window always participates in the lifetime regardless of mode — a hidden window
// still counts while alive (prompt line 362). Windowless never calls main_window_config.
@(test)
main_window_config_maps_startup_mode :: proc(t: ^testing.T) {
	Case :: struct {
		startup:   Startup_Mode,
		visible:   bool,
		minimized: bool,
	}
	cases := []Case{
		{.Visible, true, false},
		{.Minimized, true, true},
		{.Hidden, false, false},
	}
	for c in cases {
		cfg := main_window_config(App_Config{startup = c.startup})
		testing.expectf(t, cfg.visible == c.visible, "startup %v: visible = %v, want %v", c.startup, cfg.visible, c.visible)
		testing.expectf(t, cfg.minimized == c.minimized, "startup %v: minimized = %v, want %v", c.startup, cfg.minimized, c.minimized)
		testing.expect(t, cfg.participates_in_lifetime)
	}
}

// The main window's close behavior comes from App_Config.main_window_close_behavior (0.4.0 ticket
// 18, prompt §9/§21). The zero value stays .Destroy — 0.3.0-compatible (closing destroys, and under
// the default exit-on-last policy exits the app); an app opts into .Hide for the resident pattern
// (hide-but-stay-registered on close). Nothing else about the mapping changes.
@(test)
main_window_config_maps_close_behavior :: proc(t: ^testing.T) {
	def := main_window_config(App_Config{})
	testing.expect_value(t, def.close_behavior, Window_Close_Behavior.Destroy)

	hide := main_window_config(App_Config{main_window_close_behavior = .Hide})
	testing.expect_value(t, hide.close_behavior, Window_Close_Behavior.Hide)
	// Opting into hide-on-close does not disturb the rest of the 0.3.0 mapping.
	testing.expect_value(t, hide.id, MAIN_WINDOW_ID)
	testing.expect(t, hide.participates_in_lifetime)
}

// The window status wire spellings surfaced through Window_Info (deliberately lowercase, chosen not
// reflected).
@(test)
window_status_wire_strings :: proc(t: ^testing.T) {
	testing.expect_value(t, window_status_string(.Creating), "creating")
	testing.expect_value(t, window_status_string(.Ready), "ready")
	testing.expect_value(t, window_status_string(.Visible), "visible")
	testing.expect_value(t, window_status_string(.Hidden), "hidden")
	testing.expect_value(t, window_status_string(.Closing), "closing")
	testing.expect_value(t, window_status_string(.Destroyed), "destroyed")
}

// The documented window transition contract (the executable spec ticket 06 enforces). Each state
// and the set of targets legal from it; every other target is rejected.
@(test)
window_transition_table :: proc(t: ^testing.T) {
	all := []Window_Status{.Creating, .Ready, .Visible, .Hidden, .Closing, .Destroyed}

	allowed :: proc(from, to: Window_Status) -> bool {
		#partial switch from {
		case .Creating: return to == .Ready
		case .Ready:    return to == .Visible || to == .Hidden || to == .Closing
		case .Visible:  return to == .Hidden || to == .Closing
		case .Hidden:   return to == .Visible || to == .Closing
		case .Closing:  return to == .Destroyed
		}
		return false
	}

	for from in all {
		for to in all {
			testing.expectf(
				t,
				is_valid_window_transition(from, to) == allowed(from, to),
				"is_valid_window_transition(%v, %v) should be %v",
				from,
				to,
				allowed(from, to),
			)
		}
	}
}
