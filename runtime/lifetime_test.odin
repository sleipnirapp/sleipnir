package sleipnir

import "core:testing"

// Application lifetime policy & startup modes (lifetime.odin, ticket 04, prompt §2/§3). These
// are the pure, headless half of prompt §34 "Application lifecycle" (explicit-exit,
// last-window-exit, zero-window startup) and "Startup modes" (visible/hidden/minimized/
// windowless, invalid combos): the POLICY layer only — no native WebView is opened. The
// window-effecting mechanics these policies drive live in the window tickets (05/06/07); here
// we test the vocabulary, the create-time validation matrix, the exit DECISION 06 consumes,
// and the inspectable application info.

// The zero value of App_Config yields the 0.3.0-alpha-compatible defaults (prompt §22): a
// window that exits the app when it closes, started visible. An existing app that never sets
// the new fields keeps its old behaviour for free.
@(test)
lifetime_startup_defaults_are_0_3_compatible :: proc(t: ^testing.T) {
	cfg := App_Config{}
	testing.expect_value(t, cfg.lifetime, Application_Lifetime.Exit_On_Last_Window_Close)
	testing.expect_value(t, cfg.startup, Startup_Mode.Visible)
}

// The default policy exits when the last window closes; Explicit_Exit does not. This is the
// single decision the window subsystem (06) reads at the last-participating-window path — a
// choke point, not an inline enum switch scattered through the window code.
@(test)
exits_on_last_window_close_reads_policy :: proc(t: ^testing.T) {
	def := App{config = App_Config{lifetime = .Exit_On_Last_Window_Close}}
	testing.expect(t, exits_on_last_window_close(&def))

	explicit := App{config = App_Config{lifetime = .Explicit_Exit}}
	testing.expect(t, !exits_on_last_window_close(&explicit))
}

// The full create-time validation matrix (prompt §3 "unsupported combinations fail clearly").
// Ticket 17 landed every startup mechanic, so the only surviving create-time rejection is the one
// genuine policy contradiction; the build-support guard now accepts every mode:
//   - Windowless startup MUST declare Explicit_Exit (a windowless app under exit-on-last-window
//     -close has already lost its last window and would exit at once) -> .Invalid_Lifetime_Config.
//   - Every other combination is valid vocabulary AND realisable -> .None.
@(test)
validate_lifetime_startup_matrix :: proc(t: ^testing.T) {
	Case :: struct {
		startup:  Startup_Mode,
		lifetime: Application_Lifetime,
		want:     Error,
	}
	cases := []Case{
		// Visible is realisable under either lifetime (the 0.3.0 default).
		{.Visible, .Exit_On_Last_Window_Close, .None},
		{.Visible, .Explicit_Exit, .None},
		// Hidden / Minimized are now realisable under either lifetime (ticket 17 mechanics).
		{.Hidden, .Explicit_Exit, .None},
		{.Hidden, .Exit_On_Last_Window_Close, .None},
		{.Minimized, .Explicit_Exit, .None},
		{.Minimized, .Exit_On_Last_Window_Close, .None},
		// Windowless + exit-on-last-window-close is a policy contradiction (it would exit at once).
		{.Windowless, .Exit_On_Last_Window_Close, .Invalid_Lifetime_Config},
		// Windowless + explicit-exit is the legal, now-realisable resident configuration.
		{.Windowless, .Explicit_Exit, .None},
	}
	for c in cases {
		got := validate_lifetime_startup(App_Config{startup = c.startup, lifetime = c.lifetime})
		testing.expectf(
			t,
			got == c.want,
			"validate_lifetime_startup(startup=%v, lifetime=%v) = %v, want %v",
			c.startup,
			c.lifetime,
			got,
			c.want,
		)
	}
}

// Every startup mode is realisable on this build after ticket 17 (the predicate a future
// window-less platform would narrow again). Kept as a direct test of the guard because the
// validation matrix above no longer exercises a .Startup_Mode_Unsupported path.
@(test)
runtime_supports_every_startup_mode :: proc(t: ^testing.T) {
	for mode in Startup_Mode {
		testing.expectf(t, runtime_supports_startup_mode(mode), "startup mode %v should be supported", mode)
	}
}

// create() rejects the one impossible configuration before acquiring any resource, returning the
// structured validation error rather than opening a loop that would exit instantly. This is the
// only combination that still fails validation (ticket 17), and it fails BEFORE open_main_window /
// any WebView, so the test is display-independent. The now-valid modes (Hidden/Minimized/Windowless
// +Explicit) open a real window or event loop and are confirmed live by the Tray Monitor (14), not
// here, since this box's test runner has no reliable display contract.
@(test)
create_rejects_windowless_exit_on_last :: proc(t: ^testing.T) {
	app, err := create(App_Config{startup = .Windowless, lifetime = .Exit_On_Last_Window_Close})
	testing.expect_value(t, err, Error.Invalid_Lifetime_Config)
	testing.expect(t, app == nil)
}

// The lifetime and startup wire spellings are the kebab-case strings the contract/inspect
// tickets (12/13) surface, deliberately distinct from the Odin member names.
@(test)
lifetime_startup_wire_strings :: proc(t: ^testing.T) {
	testing.expect_value(t, lifetime_string(.Exit_On_Last_Window_Close), "exit-on-last-window-close")
	testing.expect_value(t, lifetime_string(.Explicit_Exit), "explicit-exit")
	testing.expect_value(t, startup_mode_string(.Visible), "visible")
	testing.expect_value(t, startup_mode_string(.Hidden), "hidden")
	testing.expect_value(t, startup_mode_string(.Minimized), "minimized")
	testing.expect_value(t, startup_mode_string(.Windowless), "windowless")
}

// application_info exposes the declared policy as inspectable wire-string facts (prompt §2/§3
// "expose in application info"). The accessors read the immutable config directly.
@(test)
application_info_exposes_policy :: proc(t: ^testing.T) {
	app := App{config = App_Config{lifetime = .Explicit_Exit, startup = .Windowless}}
	info := application_info(&app)
	testing.expect_value(t, info.lifetime, "explicit-exit")
	testing.expect_value(t, info.startup, "windowless")
	testing.expect_value(t, application_lifetime(&app), Application_Lifetime.Explicit_Exit)
	testing.expect_value(t, application_startup_mode(&app), Startup_Mode.Windowless)
}
