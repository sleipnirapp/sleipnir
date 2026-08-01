package sleipnir

import "base:runtime"
import "core:encoding/json"
import "core:sync"
import "core:testing"

// Window & application TypeScript control surface (window_capabilities.odin, ticket 08, prompt
// §7/§8/§19/§32/§34). These are the headless half of prompt §34 "Window TypeScript API" and
// "Capabilities": command→permission mapping, request decoding + defaults, response shaping,
// structured errors, and — the security core — that every reserved command funnels through the SAME
// dispatch()/authorize() gate, so a raw invoke cannot bypass the permission check. No WebView is
// opened: the handlers delegate to the tested registry/lifecycle ops, whose native calls all guard
// on a nil view; create_window's native happy path is proven by the reference app (ticket 14), its
// pre-native failure paths (denied, duplicate, bad route) here.

// A headless App with the registries + window map allocated through the process heap (matching the
// runtime's real ownership) and the control capabilities registered exactly as register_builtins
// wires them. state defaults to Created so capability() accepts the registrations; tests that need
// a running app set it explicitly.
@(private = "file")
new_caps_app :: proc() -> App {
	app := App {
		commands     = make(map[string]Command_Entry),
		capabilities = make(map[string]Capability_Entry),
		windows      = make(map[string]^Window),
		allocator    = runtime.default_context().allocator,
	}
	app.config.title = "Test App"
	register_window_application_capabilities(&app)
	return app
}

@(private = "file")
free_caps_app :: proc(app: ^App) {
	window_registry_free(app)
	delete(app.commands)
	delete(app.capabilities)
}

@(private = "file")
call :: proc(app: ^App, command, payload: string) -> Response {
	return dispatch(app, Request{id = "1", command = command, payload = payload})
}

@(private = "file")
err_code :: proc(res: Response) -> string {
	if e, is_err := res.error.?; is_err {
		return e.code
	}
	return ""
}

// Every window/application command registers as a capability (not a command) under its reserved
// name, carrying the recommended permission and the Linux-tested platform support.
@(test)
window_app_capabilities_register_with_permissions :: proc(t: ^testing.T) {
	app := new_caps_app()
	defer free_caps_app(&app)

	expect_perm :: proc(t: ^testing.T, app: ^App, name, permission: string) {
		entry, found := app.capabilities[name]
		testing.expectf(t, found, "%s should be a registered capability", name)
		testing.expect_value(t, entry.permission, permission)
		testing.expect_value(t, entry.platforms.linux, Platform_State.Tested)
	}
	expect_perm(t, &app, WINDOW_CREATE_COMMAND, "window.create")
	expect_perm(t, &app, WINDOW_GET_COMMAND, "window.read")
	expect_perm(t, &app, WINDOW_LIST_COMMAND, "window.read")
	expect_perm(t, &app, WINDOW_SHOW_COMMAND, "window.manage")
	expect_perm(t, &app, WINDOW_HIDE_COMMAND, "window.manage")
	expect_perm(t, &app, WINDOW_FOCUS_COMMAND, "window.manage")
	expect_perm(t, &app, WINDOW_CLOSE_COMMAND, "window.manage")
	expect_perm(t, &app, WINDOW_DESTROY_COMMAND, "window.manage")
	expect_perm(t, &app, APPLICATION_GET_INFO_COMMAND, "application.read")
	expect_perm(t, &app, APPLICATION_EXIT_COMMAND, "application.exit")
}

// Deny-by-default: with no grants, EVERY control command — invoked by its raw reserved name through
// dispatch() — is refused with CAPABILITY_DENIED before its handler runs. This is the
// raw-invoke-cannot-bypass proof (prompt §32): the gate is in dispatch, not the TS wrapper.
@(test)
ungranted_control_commands_are_denied :: proc(t: ^testing.T) {
	app := new_caps_app()
	defer free_caps_app(&app)

	commands := []string {
		WINDOW_CREATE_COMMAND,
		WINDOW_GET_COMMAND,
		WINDOW_LIST_COMMAND,
		WINDOW_SHOW_COMMAND,
		WINDOW_HIDE_COMMAND,
		WINDOW_FOCUS_COMMAND,
		WINDOW_CLOSE_COMMAND,
		WINDOW_DESTROY_COMMAND,
		APPLICATION_GET_INFO_COMMAND,
		APPLICATION_EXIT_COMMAND,
	}
	for command in commands {
		res := call(&app, command, `{"id":"main"}`)
		testing.expect(t, !res.ok)
		testing.expectf(t, err_code(res) == "CAPABILITY_DENIED", "%s should be denied without a grant", command)
	}
}

// The permission boundaries are distinct: a window.read grant permits get/list but NOT manage or
// create. Managing a window with only the read grant is still denied.
@(test)
window_read_grant_does_not_permit_manage :: proc(t: ^testing.T) {
	app := new_caps_app()
	defer free_caps_app(&app)
	app.capability_config = Capability_Config{window_read = true}

	// read: list is allowed (an empty registry lists to an empty set).
	res := call(&app, WINDOW_LIST_COMMAND, "")
	testing.expect(t, res.ok)

	// manage: show is denied under a read-only grant.
	res = call(&app, WINDOW_SHOW_COMMAND, `{"id":"main"}`)
	testing.expect(t, !res.ok)
	testing.expect_value(t, err_code(res), "CAPABILITY_DENIED")
}

// With window.read granted, get returns a registered window's public metadata and list includes it;
// an unknown id is a structured WINDOW_NOT_FOUND (not a crash, not an empty success).
@(test)
window_read_returns_metadata :: proc(t: ^testing.T) {
	app := new_caps_app()
	defer free_caps_app(&app)
	app.capability_config = Capability_Config{window_read = true}
	window_register(&app, Window_Config{id = "main", title = "Main", visible = true, participates_in_lifetime = true}, nil)

	res := call(&app, WINDOW_GET_COMMAND, `{"id":"main"}`)
	testing.expect(t, res.ok)
	info: Window_Info
	testing.expect(t, json.unmarshal_string(res.payload, &info) == nil)
	testing.expect_value(t, info.id, "main")
	testing.expect_value(t, info.status, "visible")

	res = call(&app, WINDOW_GET_COMMAND, `{"id":"ghost"}`)
	testing.expect(t, !res.ok)
	testing.expect_value(t, err_code(res), "WINDOW_NOT_FOUND")

	res = call(&app, WINDOW_LIST_COMMAND, "")
	testing.expect(t, res.ok)
	listed: Window_List_Response
	testing.expect(t, json.unmarshal_string(res.payload, &listed) == nil)
	testing.expect_value(t, len(listed.windows), 1)
}

// With window.manage granted, hide/show drive an existing (headless) window through its state
// machine, and the reported status tracks the operation.
@(test)
window_manage_drives_the_window :: proc(t: ^testing.T) {
	app := new_caps_app()
	defer free_caps_app(&app)
	app.capability_config = Capability_Config{window_manage = true}
	window_register(&app, Window_Config{id = "main", title = "Main", visible = true, participates_in_lifetime = true}, nil)

	res := call(&app, WINDOW_HIDE_COMMAND, `{"id":"main"}`)
	testing.expect(t, res.ok)
	testing.expect_value(t, status_of_win(&app, "main"), Window_Status.Hidden)

	res = call(&app, WINDOW_SHOW_COMMAND, `{"id":"main"}`)
	testing.expect(t, res.ok)
	testing.expect_value(t, status_of_win(&app, "main"), Window_Status.Visible)
}

@(private = "file")
status_of_win :: proc(app: ^App, id: string) -> Window_Status {
	win, found := window_lookup(app, id)
	if !found {
		return .Destroyed
	}
	return sync.atomic_load(&win.status)
}

// Frontend create is denied without window.create — yet the runtime's OWN static path
// (window_register, how open_main_window admits the main window) needs no grant. So an app can run
// its configured window while denying frontend-initiated creation (prompt §32 static vs frontend).
@(test)
static_creation_bypasses_the_gate_frontend_does_not :: proc(t: ^testing.T) {
	app := new_caps_app()
	defer free_caps_app(&app)
	app.capability_config = Capability_Config{window_read = true} // read, but NOT create

	// The runtime's static admission (no capability involved) succeeds.
	_, rerr := window_register(&app, Window_Config{id = "main", title = "Main", visible = true, participates_in_lifetime = true}, nil)
	testing.expect(t, rerr == nil)

	// The frontend-driven create command is denied — creation needs an explicit window.create grant.
	res := call(&app, WINDOW_CREATE_COMMAND, `{"id":"settings","title":"Settings"}`)
	testing.expect(t, !res.ok)
	testing.expect_value(t, err_code(res), "CAPABILITY_DENIED")

	// The statically-admitted window is still readable (the app runs its configured window).
	res = call(&app, WINDOW_GET_COMMAND, `{"id":"main"}`)
	testing.expect(t, res.ok)
}

// A granted create whose route is invalid fails predictably with INVALID_WINDOW_ROUTE — raised
// before any native window is opened (the pre-native failure path is headless-testable).
@(test)
granted_create_rejects_a_bad_route :: proc(t: ^testing.T) {
	app := new_caps_app()
	defer free_caps_app(&app)
	app.capability_config = Capability_Config{window_create = true}

	res := call(&app, WINDOW_CREATE_COMMAND, `{"id":"settings","title":"Settings","route":"../etc"}`)
	testing.expect(t, !res.ok)
	testing.expect_value(t, err_code(res), "INVALID_WINDOW_ROUTE")
}

// CreateWindowOptions defaults survive an omitted field: a request that sends only id+title decodes
// so that visible/decorations/participatesInLifetime default TRUE and closeBehavior default Destroy
// (an explicit false is still respected). This proves the Maybe(bool) wire decoding + bool_or path.
@(test)
create_request_applies_option_defaults :: proc(t: ^testing.T) {
	req: Window_Create_Request
	testing.expect(t, json.unmarshal_string(`{"id":"x","title":"X"}`, &req) == nil)
	testing.expect_value(t, bool_or(req.visible, true), true)
	testing.expect_value(t, bool_or(req.decorations, true), true)
	testing.expect_value(t, bool_or(req.participates_in_lifetime, true), true)
	testing.expect_value(t, bool_or(req.resizable, false), false)
	testing.expect_value(t, close_behavior_from_string(req.close_behavior), Window_Close_Behavior.Destroy)

	explicit: Window_Create_Request
	testing.expect(t, json.unmarshal_string(`{"id":"x","title":"X","visible":false,"closeBehavior":"hide"}`, &explicit) == nil)
	testing.expect_value(t, bool_or(explicit.visible, true), false)
	testing.expect_value(t, close_behavior_from_string(explicit.close_behavior), Window_Close_Behavior.Hide)
}

// application.read returns ApplicationInfo composed from the runtime facts: the configured title as
// name, the runtime version, the live status, and the declared policy (default exit-on-last +
// visible for a zero-config app).
@(test)
application_get_info_reports_facts :: proc(t: ^testing.T) {
	app := new_caps_app()
	defer free_caps_app(&app)
	app.capability_config = Capability_Config{application_read = true}
	sync.atomic_store(&app.state, Application_Status.Running)

	res := call(&app, APPLICATION_GET_INFO_COMMAND, "")
	testing.expect(t, res.ok)
	info: Application_Info_Response
	testing.expect(t, json.unmarshal_string(res.payload, &info) == nil)
	testing.expect_value(t, info.name, "Test App")
	testing.expect_value(t, info.version, RUNTIME_VERSION)
	testing.expect_value(t, info.status, "running")
	testing.expect_value(t, info.lifetime, "exit-on-last-window-close")
	testing.expect_value(t, info.startup, "visible")
}

// application.exit begins the safe shutdown of a running app: reason Explicit_Request, state moves
// to Stopping, and the requested exit code is recorded. A second exit finds shutdown underway and
// resolves as an idempotent already-stopping result (not an error).
@(test)
application_exit_begins_shutdown_then_is_idempotent :: proc(t: ^testing.T) {
	app := new_caps_app()
	defer free_caps_app(&app)
	app.capability_config = Capability_Config{application_exit = true}
	sync.atomic_store(&app.state, Application_Status.Running)

	res := call(&app, APPLICATION_EXIT_COMMAND, `{"code":3}`)
	testing.expect(t, res.ok)
	first: Application_Exit_Result
	testing.expect(t, json.unmarshal_string(res.payload, &first) == nil)
	testing.expect_value(t, first.status, "stopping")
	testing.expect_value(t, first.reason, "explicit-request")
	testing.expect_value(t, first.already_stopping, false)
	testing.expect_value(t, sync.atomic_load(&app.state), Application_Status.Stopping)
	testing.expect_value(t, sync.atomic_load(&app.exit_code), 3)

	res = call(&app, APPLICATION_EXIT_COMMAND, `{"code":0}`)
	testing.expect(t, res.ok)
	second: Application_Exit_Result
	testing.expect(t, json.unmarshal_string(res.payload, &second) == nil)
	testing.expect_value(t, second.already_stopping, true)
	testing.expect_value(t, second.reason, "explicit-request") // first reason wins
	testing.expect_value(t, sync.atomic_load(&app.exit_code), 3) // first code wins
}

// Exit asked of an app that has not reached Running is a structured APPLICATION_NOT_RUNNING —
// there is nothing to exit yet, and the runtime never crashes on the request.
@(test)
application_exit_before_running_is_not_running :: proc(t: ^testing.T) {
	app := new_caps_app()
	defer free_caps_app(&app)
	app.capability_config = Capability_Config{application_exit = true}
	// state stays Created (never ran).

	res := call(&app, APPLICATION_EXIT_COMMAND, `{"code":0}`)
	testing.expect(t, !res.ok)
	testing.expect_value(t, err_code(res), "APPLICATION_NOT_RUNNING")
}
