package sleipnir

import "base:runtime"
import "core:testing"
import webview "../platform/webview"

// Desktop-notification registry, validation, gate and events (notifications.odin / notification_events.odin
// / notification_capabilities.odin, ticket 09). The headless half of prompt §27 "Notifications": a valid
// notification, an invalid title, an invalid icon, permission denied, an unavailable backend, a backend
// error, the tag/replace path, the activation event, honest degradation, the permission gate, and cleanup
// during shutdown. No D-Bus session is opened — app.notification_session stays nil and an injected FAKE
// backend records shows and returns synthetic server ids, exactly as the shortcut/tray/menu units drive
// their models without the native seam. The native banner + click activation are HITL-confirmed by the
// Showcase (ticket 20).

// A fake notification backend: records the last replaces_id/payload, hands out incrementing server ids,
// and can be made to fail (backend refusal) or report itself down (unavailable).
@(private = "file")
Fake_Notify :: struct {
	next_id:       u32,
	last_replaces: u32,
	last_payload:  webview.Notification_Payload,
	shows:         int,
	closes:        int,
	fail:          bool, // show() returns ok=false
	down:          bool, // available() returns false
}

@(private = "file")
fake_notify_backend :: proc(state: ^Fake_Notify) -> Notification_Backend {
	return Notification_Backend {
		available = proc(user_data: rawptr) -> bool {
			s := (^Fake_Notify)(user_data)
			return !s.down
		},
		show = proc(user_data: rawptr, payload: webview.Notification_Payload) -> (u32, bool) {
			s := (^Fake_Notify)(user_data)
			s.shows += 1
			s.last_replaces = payload.replaces_id
			s.last_payload = payload
			if s.fail {
				return 0, false
			}
			s.next_id += 1
			return s.next_id, true
		},
		close = proc(user_data: rawptr, server_id: u32) {
			s := (^Fake_Notify)(user_data)
			s.closes += 1
		},
		user_data = state,
	}
}

// A headless App with allocated notification maps and the given backend. state defaults to Created, so
// ops are admitted until a test moves it to .Stopping.
@(private = "file")
new_notification_test_app :: proc(backend: Notification_Backend) -> App {
	app := App{allocator = runtime.default_context().allocator}
	app.notification_by_server = make(map[u32]string, app.allocator)
	app.notification_tags = make(map[string]u32, app.allocator)
	app.notification_icons = make(map[string]string, app.allocator)
	app.notification_backend = backend
	return app
}

@(private = "file")
free_notification_test_app :: proc(app: ^App) {
	notification_registry_free(app)
	delete(app.notification_by_server)
	delete(app.notification_tags)
	delete(app.notification_icons)
}

@(private = "file")
n_is_err :: proc(err: Maybe(Command_Error)) -> bool {
	_, has := err.?
	return has
}

@(private = "file")
n_err_code :: proc(err: Maybe(Command_Error)) -> string {
	if e, has := err.?; has {
		return e.code
	}
	return ""
}

// --- validation ---------------------------------------------------------------

@(test)
notification_validate_rejects_empty_title :: proc(t: ^testing.T) {
	err := validate_notification_request(Notifications_Show_Request{title = ""})
	testing.expect_value(t, n_err_code(err), error_code_string(.INVALID_NOTIFICATION))

	ok := validate_notification_request(Notifications_Show_Request{title = "Hello"})
	testing.expect(t, !n_is_err(ok), "a titled notification with no icon is valid")
}

@(test)
notification_validate_rejects_unsupported_icon :: proc(t: ^testing.T) {
	// A present-but-unsupported icon format fails the pure check, before any I/O.
	bad := validate_notification_request(Notifications_Show_Request{title = "Hi", icon = "alert.txt"})
	testing.expect_value(t, n_err_code(bad), error_code_string(.INVALID_NOTIFICATION_ICON))
	// PNG/SVG asset keys pass the shape check (existence is verified later, at materialisation).
	png := validate_notification_request(Notifications_Show_Request{title = "Hi", icon = "/icons/alert.png"})
	testing.expect(t, !n_is_err(png), "a .png asset key passes validation")
	svg := validate_notification_request(Notifications_Show_Request{title = "Hi", icon = "/icons/alert.svg"})
	testing.expect(t, !n_is_err(svg), "a .svg asset key passes validation")
}

// --- show ---------------------------------------------------------------------

@(test)
notification_show_returns_stable_id :: proc(t: ^testing.T) {
	state := Fake_Notify{}
	app := new_notification_test_app(fake_notify_backend(&state))
	defer free_notification_test_app(&app)

	res, err := show_notification(&app, Notifications_Show_Request{title = "Build done", body = "ok"})
	testing.expect(t, !n_is_err(err), "a valid show succeeds")
	testing.expect_value(t, res.id, "1")
	testing.expect_value(t, state.shows, 1)
	testing.expect_value(t, state.last_payload.summary, "Build done")
	testing.expect_value(t, state.last_payload.body, "ok")
	// The server id (1) is mapped back to the stable id for later activation.
	mapped, has := app.notification_by_server[1]
	testing.expect(t, has, "the server id is indexed")
	testing.expect_value(t, mapped, "1")

	// A second show mints a fresh, never-reused stable id.
	res2, _ := show_notification(&app, Notifications_Show_Request{title = "Again"})
	testing.expect_value(t, res2.id, "2")
}

@(test)
notification_show_silent_sets_flag :: proc(t: ^testing.T) {
	state := Fake_Notify{}
	app := new_notification_test_app(fake_notify_backend(&state))
	defer free_notification_test_app(&app)

	_, _ = show_notification(&app, Notifications_Show_Request{title = "Quiet", silent = true})
	testing.expect(t, state.last_payload.silent, "silent is threaded to the payload")
}

@(test)
notification_show_unavailable_without_backend :: proc(t: ^testing.T) {
	// A zero backend (available == nil) is the honest no-daemon case.
	app := new_notification_test_app(Notification_Backend{})
	defer free_notification_test_app(&app)

	_, err := show_notification(&app, Notifications_Show_Request{title = "Hi"})
	testing.expect_value(t, n_err_code(err), error_code_string(.NOTIFICATIONS_UNAVAILABLE))
	testing.expect_value(t, len(app.notification_by_server), 0)
}

@(test)
notification_show_unavailable_when_backend_down :: proc(t: ^testing.T) {
	state := Fake_Notify{down = true}
	app := new_notification_test_app(fake_notify_backend(&state))
	defer free_notification_test_app(&app)

	_, err := show_notification(&app, Notifications_Show_Request{title = "Hi"})
	testing.expect_value(t, n_err_code(err), error_code_string(.NOTIFICATIONS_UNAVAILABLE))
	testing.expect_value(t, state.shows, 0)
}

@(test)
notification_show_failed_on_backend_refusal :: proc(t: ^testing.T) {
	state := Fake_Notify{fail = true}
	app := new_notification_test_app(fake_notify_backend(&state))
	defer free_notification_test_app(&app)

	_, err := show_notification(&app, Notifications_Show_Request{title = "Hi"})
	testing.expect_value(t, n_err_code(err), error_code_string(.NOTIFICATION_FAILED))
	testing.expect_value(t, len(app.notification_by_server), 0)
}

// --- tag / replace ------------------------------------------------------------

@(test)
notification_tag_replaces_in_place :: proc(t: ^testing.T) {
	state := Fake_Notify{}
	app := new_notification_test_app(fake_notify_backend(&state))
	defer free_notification_test_app(&app)

	r1, _ := show_notification(&app, Notifications_Show_Request{title = "Progress 10%", tag = "progress"})
	testing.expect_value(t, r1.id, "1")
	testing.expect_value(t, state.last_replaces, 0) // a fresh tag is a new notification

	// The second show with the same tag updates the daemon's existing notification (server id 1).
	r2, _ := show_notification(&app, Notifications_Show_Request{title = "Progress 50%", tag = "progress"})
	testing.expect_value(t, r2.id, "2") // still a fresh stable id per show
	testing.expect_value(t, state.last_replaces, 1) // replaces the prior server id
}

// --- shutdown -----------------------------------------------------------------

@(test)
notification_show_refused_during_shutdown :: proc(t: ^testing.T) {
	state := Fake_Notify{}
	app := new_notification_test_app(fake_notify_backend(&state))
	defer free_notification_test_app(&app)
	app.state = .Stopping

	_, err := show_notification(&app, Notifications_Show_Request{title = "Hi"})
	testing.expect_value(t, n_err_code(err), error_code_string(.RUNTIME_SHUTTING_DOWN))
}

@(test)
notification_registry_free_clears_and_is_idempotent :: proc(t: ^testing.T) {
	state := Fake_Notify{}
	app := new_notification_test_app(fake_notify_backend(&state))
	defer free_notification_test_app(&app)

	_, _ = show_notification(&app, Notifications_Show_Request{title = "A", tag = "x"})
	_, _ = show_notification(&app, Notifications_Show_Request{title = "B"})
	testing.expect(t, len(app.notification_by_server) > 0)

	notification_registry_free(&app)
	testing.expect_value(t, len(app.notification_by_server), 0)
	testing.expect_value(t, len(app.notification_tags), 0)
	// Idempotent: a second call is a clean no-op.
	notification_registry_free(&app)
	testing.expect_value(t, len(app.notification_by_server), 0)
}

// --- availability query -------------------------------------------------------

@(test)
notification_available_reflects_backend :: proc(t: ^testing.T) {
	empty := App{allocator = runtime.default_context().allocator}
	testing.expect(t, !notification_available(&empty), "no backend ⇒ unavailable")

	up := Fake_Notify{}
	app_up := new_notification_test_app(fake_notify_backend(&up))
	defer free_notification_test_app(&app_up)
	testing.expect(t, notification_available(&app_up), "a live backend ⇒ available")

	down := Fake_Notify{down = true}
	app_down := new_notification_test_app(fake_notify_backend(&down))
	defer free_notification_test_app(&app_down)
	testing.expect(t, !notification_available(&app_down), "a down backend ⇒ unavailable")
}

// --- events -------------------------------------------------------------------

@(test)
notification_activated_event_is_registered :: proc(t: ^testing.T) {
	app := App{allocator = runtime.default_context().allocator}
	app.events = make(map[string]Event_Entry, app.allocator)
	defer delete(app.events)
	app.internal_registration = true
	register_notification_events(&app)

	entry, ok := app.events[EVENT_NOTIFICATION_ACTIVATED]
	testing.expect(t, ok, "the notification activation event is registered")
	testing.expect(t, entry.payload_info == type_info_of(Notification_Activated_Event), "registered with the typed payload")
}

@(test)
notification_trampolines_are_safe :: proc(t: ^testing.T) {
	state := Fake_Notify{}
	app := new_notification_test_app(fake_notify_backend(&state))
	defer free_notification_test_app(&app)
	app.events = make(map[string]Event_Entry, app.allocator)
	defer delete(app.events)
	app.internal_registration = true
	register_notification_events(&app)

	_, _ = show_notification(&app, Notifications_Show_Request{title = "Hi", tag = "t"})
	// A known server id: the activation trampoline resolves the stable id and emits (a headless no-op
	// with no live window — but it must not crash and must find the notification).
	notification_activate_trampoline(1, &app)
	// An unknown server id (already closed/forgotten): dropped cleanly, no crash.
	notification_activate_trampoline(999, &app)

	// The closed trampoline forgets the server id (and its tag), keeping the maps bounded.
	notification_closed_trampoline(1, &app)
	_, still := app.notification_by_server[1]
	testing.expect(t, !still, "a closed server id is forgotten")
	testing.expect_value(t, len(app.notification_tags), 0)
}

// --- permission gate ----------------------------------------------------------

@(test)
notification_permission_gate :: proc(t: ^testing.T) {
	testing.expect(t, !permission_granted(Capability_Config{}, "notifications.show"), "denied by default")
	testing.expect(t, permission_granted(Capability_Config{notifications_show = true}, "notifications.show"), "granted when declared")
}
