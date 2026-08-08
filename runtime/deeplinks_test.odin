package sleipnir

import "base:runtime"
import "core:testing"

// Deep-link reception: parsing, scheme validation, launch capture, later-link emission, the invariants,
// the permission gate and shutdown behaviour (deeplinks.odin / deeplink_events.odin /
// deeplink_capabilities.odin, ticket 13). This is the whole of prompt §27 "Deep links": a configured
// scheme, a denied scheme, a malformed link, the initial link, the later-link event, no implicit window
// creation, and shutdown behaviour. Everything runs headless — no display, no `.desktop`, no compositor —
// because the runtime never talks to the OS to obtain a link (research 06): accept_deep_link is fed a raw
// string directly, exactly as the argv adapter and a future GApplication handler feed it. On-screen
// OS-routed launch is documented but NOT validated this release (docs/deep-links.md).

@(private = "file")
new_deep_link_test_app :: proc(schemes: []string) -> App {
	app := App{allocator = runtime.default_context().allocator}
	app.capability_config.deep_link_schemes = schemes
	app.windows = make(map[string]^Window, app.allocator)
	app.events = make(map[string]Event_Entry, app.allocator)
	app.internal_registration = true
	register_deep_link_events(&app)
	return app
}

@(private = "file")
free_deep_link_test_app :: proc(app: ^App) {
	if link, has := app.initial_deep_link.?; has {
		delete(link.url, app.allocator)
		delete(link.scheme, app.allocator)
		app.initial_deep_link = nil
	}
	delete(app.events)
	delete(app.windows)
}

@(private = "file")
dl_is_err :: proc(err: Maybe(Command_Error)) -> bool {
	_, has := err.?
	return has
}

@(private = "file")
dl_err_code :: proc(err: Maybe(Command_Error)) -> string {
	if e, has := err.?; has {
		return e.code
	}
	return ""
}

// --- validation: configured scheme --------------------------------------------

@(test)
deep_link_validate_accepts_configured_scheme :: proc(t: ^testing.T) {
	// A configured scheme passes; the scheme is lower-cased on the way out (URI rules), the url preserved.
	link, err := validate_deep_link("MyApp://open/note/42?ref=x", []string{"myapp"})
	testing.expect(t, !dl_is_err(err), "a configured scheme is accepted")
	testing.expect_value(t, link.scheme, "myapp")
	testing.expect_value(t, link.url, "MyApp://open/note/42?ref=x")
}

// --- validation: denied scheme ------------------------------------------------

@(test)
deep_link_validate_denies_unconfigured_scheme :: proc(t: ^testing.T) {
	// A well-formed link whose scheme is not declared is DENIED, never silently surfaced.
	_, err := validate_deep_link("other://x", []string{"myapp"})
	testing.expect_value(t, dl_err_code(err), error_code_string(.DEEP_LINK_SCHEME_DENIED))

	// The empty allow-list (a build that declared no schemes) denies every scheme.
	_, none := validate_deep_link("myapp://x", nil)
	testing.expect_value(t, dl_err_code(none), error_code_string(.DEEP_LINK_SCHEME_DENIED))
}

// --- validation: malformed link -----------------------------------------------

@(test)
deep_link_validate_rejects_malformed :: proc(t: ^testing.T) {
	schemes := []string{"myapp"}
	cases := []string {
		"",                 // empty
		"noscheme",         // no ':'
		"://x",             // empty scheme
		"1bad://x",         // scheme must start with a letter
		"myapp:opaque",     // not the scheme://… form
		"myapp://has space", // a character no valid URI may carry unencoded
		"myapp://back`tick", // a shell metacharacter
	}
	for c in cases {
		_, err := validate_deep_link(c, schemes)
		testing.expectf(t, dl_err_code(err) == error_code_string(.INVALID_DEEP_LINK), "expected INVALID_DEEP_LINK for %q, got %q", c, dl_err_code(err))
	}
}

// --- initial link -------------------------------------------------------------

@(test)
deep_link_accept_initial_feeds_get_initial :: proc(t: ^testing.T) {
	app := new_deep_link_test_app([]string{"myapp"})
	defer free_deep_link_test_app(&app)

	// getInitial is none before any link is captured.
	before := deep_link_get_initial(&app)
	_, has_before := before.link.?
	testing.expect(t, !has_before, "getInitial is none before capture")

	err := accept_deep_link(&app, "myapp://open/x", true)
	testing.expect(t, !dl_is_err(err), "a valid configured initial link is accepted")

	got := deep_link_get_initial(&app)
	link, has := got.link.?
	testing.expect(t, has, "getInitial returns the captured launch link")
	testing.expect_value(t, link.url, "myapp://open/x")
	testing.expect_value(t, link.scheme, "myapp")
}

@(test)
deep_link_initial_is_set_once :: proc(t: ^testing.T) {
	app := new_deep_link_test_app([]string{"myapp"})
	defer free_deep_link_test_app(&app)

	_ = accept_deep_link(&app, "myapp://first", true)
	// A second launch-time link never overwrites the one the app was launched with.
	_ = accept_deep_link(&app, "myapp://second", true)

	link, _ := deep_link_get_initial(&app).link.?
	testing.expect_value(t, link.url, "myapp://first")
}

@(test)
deep_link_capture_from_argv :: proc(t: ^testing.T) {
	app := new_deep_link_test_app([]string{"myapp"})
	defer free_deep_link_test_app(&app)

	// The OS passes `<binary-already-stripped> <arg>...`: a leading non-URL argument is skipped and the
	// first valid, configured link is captured.
	deeplink_capture_initial(&app, []string{"--flag", "myapp://open/y"})
	link, has := deep_link_get_initial(&app).link.?
	testing.expect(t, has, "a configured deep-link argument is captured")
	testing.expect_value(t, link.url, "myapp://open/y")
}

@(test)
deep_link_capture_from_argv_none_for_plain_launch :: proc(t: ^testing.T) {
	app := new_deep_link_test_app([]string{"myapp"})
	defer free_deep_link_test_app(&app)

	// A normal launch carries no deep-link argument: getInitial stays none (not an error), and an
	// unconfigured-scheme argument is likewise ignored.
	deeplink_capture_initial(&app, []string{"--verbose", "other://x"})
	_, has := deep_link_get_initial(&app).link.?
	testing.expect(t, !has, "a launch with no configured deep-link argument captures nothing")
}

// --- later-link event ---------------------------------------------------------

@(test)
deep_link_later_link_does_not_touch_initial :: proc(t: ^testing.T) {
	app := new_deep_link_test_app([]string{"myapp"})
	defer free_deep_link_test_app(&app)
	app.state = .Running // so the emit path marshals the payload (no window ⇒ delivered nowhere, but exercised)

	err := accept_deep_link(&app, "myapp://later/z", false)
	testing.expect(t, !dl_is_err(err), "a valid later link is accepted")

	// A later link is emitted, never stored: getInitial stays none.
	_, has := deep_link_get_initial(&app).link.?
	testing.expect(t, !has, "a later link does not feed getInitial")
}

@(test)
deep_link_opened_event_is_registered :: proc(t: ^testing.T) {
	app := new_deep_link_test_app(nil)
	defer free_deep_link_test_app(&app)

	entry, ok := app.events[EVENT_DEEP_LINK_OPENED]
	testing.expect(t, ok, "the deep-link opened event is registered")
	testing.expect(t, entry.payload_info == type_info_of(Deep_Link), "registered with the typed Deep_Link payload")
}

// --- invariant: no implicit window creation -----------------------------------

@(test)
deep_link_creates_no_window :: proc(t: ^testing.T) {
	app := new_deep_link_test_app([]string{"myapp"})
	defer free_deep_link_test_app(&app)
	app.state = .Running

	testing.expect_value(t, len(app.windows), 0)
	_ = accept_deep_link(&app, "myapp://open", true)
	_ = accept_deep_link(&app, "myapp://later", false)
	// Receiving links — initial or later — never mints a window (research 06 §4); the frontend decides.
	testing.expect_value(t, len(app.windows), 0)
}

// --- shutdown behaviour -------------------------------------------------------

@(test)
deep_link_refused_during_shutdown :: proc(t: ^testing.T) {
	app := new_deep_link_test_app([]string{"myapp"})
	defer free_deep_link_test_app(&app)
	app.state = .Stopping

	// Reception stops once shutdown has begun — a valid link is refused with the honest code, not stored.
	err := accept_deep_link(&app, "myapp://open", false)
	testing.expect_value(t, dl_err_code(err), error_code_string(.DEEP_LINK_UNAVAILABLE))

	initial := accept_deep_link(&app, "myapp://open", true)
	testing.expect_value(t, dl_err_code(initial), error_code_string(.DEEP_LINK_UNAVAILABLE))
	_, has := deep_link_get_initial(&app).link.?
	testing.expect(t, !has, "no link is captured during shutdown")
}

// --- permission gate ----------------------------------------------------------

@(test)
deep_link_permission_gate :: proc(t: ^testing.T) {
	// Deny-by-default: no declared scheme ⇒ no grant.
	testing.expect(t, !permission_granted(Capability_Config{}, "deepLinks.read"), "denied when no scheme is declared")
	// The scheme list IS the grant: at least one declared scheme grants deepLinks.read.
	granted := Capability_Config{deep_link_schemes = []string{"myapp"}}
	testing.expect(t, permission_granted(granted, "deepLinks.read"), "granted when a scheme is declared")
}
