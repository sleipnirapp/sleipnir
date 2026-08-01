package sleipnir

import "core:testing"

// 0.3.0-alpha -> 0.4.0-alpha compatibility regression (0.4.0 ticket 15, prompt §22).
//
// The 0.4.0 lifecycle model must not change how an UNCHANGED 0.3.0 application
// behaves. The individual guarantees are already covered piecewise
// (lifetime_startup_defaults_are_0_3_compatible, main_window_config_maps_0_3_semantics,
// exits_on_last_window_close_reads_policy). This test is the composite lock: it takes the
// EXACT App_Config a real 0.3.0 single-window app hands to create() — the Notes example,
// which sets only the old window fields and none of the 0.4.0 additions — and asserts the
// whole 0.3.0 contract still falls out of it across both the lifetime-policy half (04) and
// the window-mapping half (05). If a future change silently breaks 0.3.0 compatibility (a
// changed default, a new required field, a different implicit-window mapping), this named
// test fails and points at the compatibility boundary rather than at an unrelated subsystem.
@(test)
notes_shaped_app_keeps_0_3_behaviour :: proc(t: ^testing.T) {
	// Byte-for-byte the config examples/notes/main.odin passes to create(): only the
	// pre-0.4 window fields, no lifetime / startup / tray / identifier. This is what
	// "an existing 0.3.0 app, unchanged" concretely means.
	cfg := App_Config {
		title      = "Sleipnir Notes",
		width      = 1000,
		height     = 720,
		resizable  = true,
		dev_url    = "http://localhost:5173",
		entry_path = "/index.html",
	}

	// --- Lifetime-policy half (ticket 04) ---------------------------------
	// The unset enums resolve to the 0.3.0 defaults, and a plain single-window app is a
	// valid configuration (validation only rejects the one genuine contradiction,
	// windowless + exit-on-last).
	testing.expect_value(t, cfg.lifetime, Application_Lifetime.Exit_On_Last_Window_Close)
	testing.expect_value(t, cfg.startup, Startup_Mode.Visible)
	testing.expect_value(t, validate_lifetime_startup(cfg), Error.None)

	// The exit DECISION 06 reads: closing the last window exits the app (the 0.3.0 behaviour).
	app := App{config = cfg}
	testing.expect(t, exits_on_last_window_close(&app))

	// No tray declared -> no resident-tray behaviour is introduced for an old app.
	_, has_tray := cfg.tray.(Tray_Config)
	testing.expect(t, !has_tray)

	// --- Window-mapping half (ticket 05) ----------------------------------
	// The implicit window maps to the 0.3.0 semantics: id "main", born visible and
	// non-iconified, destroyed on close, participating in the lifetime, carrying the
	// app's title / size / route.
	win := main_window_config(cfg)
	testing.expect_value(t, win.id, MAIN_WINDOW_ID)
	testing.expect_value(t, win.title, "Sleipnir Notes")
	testing.expect_value(t, win.width, 1000)
	testing.expect_value(t, win.height, 720)
	testing.expect(t, win.visible)
	testing.expect(t, !win.minimized)
	testing.expect(t, win.resizable)
	testing.expect_value(t, win.close_behavior, Window_Close_Behavior.Destroy)
	testing.expect(t, win.participates_in_lifetime)
	testing.expect_value(t, win.route, "/index.html")
}
