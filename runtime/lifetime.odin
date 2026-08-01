package sleipnir

// Application lifetime policy & startup modes (0.4.0 ticket 04, prompt §2/§3). 0.4.0 separates
// the lifetime of the APPLICATION from the lifetime of any individual window; this file owns
// the two POLICY choices that separation exposes at the application level:
//
//   - Application_Lifetime — does closing the last window exit the app, or is exit explicit?
//   - Startup_Mode         — how the application starts its initial window (or starts with none).
//
// Both are declared once in App_Config and copied into the App at create(); nothing mutates
// them afterwards, so they are immutable after startup (prompt §2). This file owns the
// vocabulary, the create-time validation, the exit DECISION the window subsystem consumes, and
// the inspectable application info. It deliberately does NOT own the window-effecting mechanics
// those policies drive — hiding/minimising a window, running the loop with no window, creating
// a window later, exiting on the last participating window. Those live in the window tickets:
// the per-window visible/minimized fields and the main-window mapping in the window model (05),
// and show/hide/create-later plus the last-participating-window exit path (06). 04 gives those
// tickets a tested policy to read; it does not reach into windows itself (AGENTS.md: strict
// subsystem boundaries; smallest implementation that satisfies the requirement).

// Whether closing the last window exits the application (prompt §2). The default preserves
// 0.3.0-alpha behaviour (prompt §22). Under Explicit_Exit closing every window does NOT exit —
// a tray or a background task keeps the app alive — and exit happens only through request_exit
// (an explicit request, a tray/menu Quit, a platform request) or an unrecoverable failure.
// Lifetime is a DECLARED policy: it is never inferred from whether a tray exists (prompt §2).
Application_Lifetime :: enum {
	Exit_On_Last_Window_Close = 0, // default; 0.3.0-alpha compatible
	Explicit_Exit,
}

// How the application starts its initial window (prompt §3). Windowless starts the native event
// loop with NO initial window; a window may be created later. Named Windowless rather than the
// prompt's tentative "Headless" because the app still renders WebView windows — it simply starts
// without one, and "headless" would misread as "no WebView at all" (prompt §3's own caveat).
Startup_Mode :: enum {
	Visible = 0, // default: the initial window is created and shown
	Hidden,      // the initial window is created but not shown (hidden-but-alive)
	Minimized,   // the initial window is created and iconified
	Windowless,  // no initial window; the native loop runs windowless (a window may open later)
}

// The kebab-case wire spelling of a lifetime policy. Kept as an explicit switch, like the exit
// reasons, because the wire spelling deliberately differs from the Odin member name; the
// contract/inspect tickets (12/13) surface these on the wire.
lifetime_string :: proc(lifetime: Application_Lifetime) -> string {
	switch lifetime {
	case .Exit_On_Last_Window_Close: return "exit-on-last-window-close"
	case .Explicit_Exit:             return "explicit-exit"
	}
	return "exit-on-last-window-close"
}

// The kebab-case wire spelling of a startup mode (see lifetime_string).
startup_mode_string :: proc(mode: Startup_Mode) -> string {
	switch mode {
	case .Visible:    return "visible"
	case .Hidden:     return "hidden"
	case .Minimized:  return "minimized"
	case .Windowless: return "windowless"
	}
	return "visible"
}

// Inspect the declared lifetime policy (prompt §2). An immutable read of the config.
application_lifetime :: proc(app: ^App) -> Application_Lifetime {
	return app.config.lifetime
}

// Inspect the declared startup mode (prompt §3). An immutable read of the config.
application_startup_mode :: proc(app: ^App) -> Startup_Mode {
	return app.config.startup
}

// The application-level facts the runtime exposes for inspection (prompt §2/§3: "expose in
// application info"). Field names are the wire contract; values are the kebab-case spellings.
// The contract/inspect tickets (12/13) fold this into the generated contract and `sleipnir
// inspect`; today it is the Odin accessor, kept beside the compile-time Runtime_Info rather
// than merged into it because these are per-app config, not pure build constants.
Application_Info :: struct {
	lifetime: string `json:"lifetime"`,
	startup:  string `json:"startup"`,
}

// The current build's application-level policy facts, read from the immutable config.
application_info :: proc(app: ^App) -> Application_Info {
	return Application_Info {
		lifetime = lifetime_string(app.config.lifetime),
		startup = startup_mode_string(app.config.startup),
	}
}

// Does closing the last participating window exit the application? The single decision the
// window subsystem reads at its last-participating-window path (ticket 06), so the policy is
// consulted in one place rather than switched on inline throughout the window code. True under
// the default policy, false under Explicit_Exit.
exits_on_last_window_close :: proc(app: ^App) -> bool {
	return app.config.lifetime == .Exit_On_Last_Window_Close
}

// Which startup modes THIS build can realise (prompt §3). Ticket 17 landed the deferred
// mechanics — Hidden (open then unmap), Minimized (open then iconify), and Windowless (run the
// bare GTK loop with no initial window, create a window later) — so every mode is now realisable
// on the Linux backend. The predicate is kept (rather than deleted) as the single, greppable
// place a future platform without one of these mechanics would narrow support again, and so the
// create-time contract "unsupported combinations fail clearly" still has one home to consult.
@(private)
runtime_supports_startup_mode :: proc(mode: Startup_Mode) -> bool {
	switch mode {
	case .Visible, .Hidden, .Minimized, .Windowless:
		return true
	}
	return false
}

// Validate the declared lifetime + startup combination at create() (prompt §3). Returns a
// structured Error (never crashes) so an impossible configuration fails clearly before any
// resource is acquired. Combination rules are checked before the build-support guard so the
// more informative policy error wins when both apply:
//
//   1. Windowless startup MUST declare Explicit_Exit. An app that starts with no window under
//      Exit_On_Last_Window_Close has already "closed its last window" and would exit at once;
//      surviving windowless is an explicit opt-in, never inferred (prompt §2).
//   2. The startup mode must be one this build can realise (runtime_supports_startup_mode);
//      otherwise the config asks for behaviour the runtime cannot yet honour.
@(private)
validate_lifetime_startup :: proc(config: App_Config) -> Error {
	if config.startup == .Windowless && config.lifetime == .Exit_On_Last_Window_Close {
		return .Invalid_Lifetime_Config
	}
	if !runtime_supports_startup_mode(config.startup) {
		return .Startup_Mode_Unsupported
	}
	return .None
}
