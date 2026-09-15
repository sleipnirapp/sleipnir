package sleipnir

import "core:sync"

// Window & application TypeScript control surface (0.4.0 ticket 08, prompt §7/§8/§19/§32).
//
// This file exposes the window operations (window_ops.odin, ticket 06) and the application
// lifecycle (lifecycle.odin, ticket 03 / lifetime.odin, ticket 04) to the frontend as
// permission-gated reserved RPC commands. Each maps to one native capability registered under the
// reserved `sleipnir:` namespace and gated by authorize() BEFORE any native work runs — so a
// hand-typed `sleipnir:window:destroy` reaches the SAME dispatch() choke point as the generated TS
// wrapper and cannot bypass the permission check (AGENTS.md security; prompt §32 "raw invoke cannot
// bypass"). The handlers are thin: they decode the wire request, apply defaults, and delegate to
// the tested runtime ops — no window/application logic lives here (prompt §33: TS wrappers, and
// their runtime shims, contain no platform logic).
//
// Permission model (the smallest that still draws meaningful boundaries, prompt §8/§19):
//
//	window.read       get / list           read window metadata
//	window.manage     show / hide / focus / close / destroy    drive an existing window
//	window.create     create               mint a new window
//	application.read  get-info             read application info
//	application.exit  exit                 ask the application to shut down
//
// Static vs frontend creation (prompt §32): the implicit main window is opened by the runtime
// itself (open_main_window, governed by App_Config) and never passes through this gate; only the
// frontend-driven sleipnir:window:create command consults window.create. So an app can start its
// configured window with no window.create grant, yet still be denied frontend-initiated creation.
//
// Threading: these run on the UI thread (the per-window bridge callback, bridge.odin), which is
// exactly where the window seam and request_exit require to be called (prompt §29).

// Reserved command names backing the sleipnir.window / sleipnir.application TS namespaces
// (prompt §7/§19). Constants so the registration, the tests and any future inspection share one
// spelling.
WINDOW_CREATE_COMMAND :: "sleipnir:window:create"
WINDOW_GET_COMMAND :: "sleipnir:window:get"
WINDOW_LIST_COMMAND :: "sleipnir:window:list"
WINDOW_SHOW_COMMAND :: "sleipnir:window:show"
WINDOW_HIDE_COMMAND :: "sleipnir:window:hide"
WINDOW_FOCUS_COMMAND :: "sleipnir:window:focus"
WINDOW_CLOSE_COMMAND :: "sleipnir:window:close"
WINDOW_DESTROY_COMMAND :: "sleipnir:window:destroy"
// Richer window controls (0.5.0 ticket 14, prompt §9). More operations on the SAME window namespace
// and the SAME window.read (getters) / window.manage (mutators) permissions — not a new capability.
// The dotted TS names derive from these command names (set-title -> setTitle, get-size -> getSize, …).
WINDOW_SET_TITLE_COMMAND :: "sleipnir:window:set-title"
WINDOW_GET_SIZE_COMMAND :: "sleipnir:window:get-size"
WINDOW_SET_SIZE_COMMAND :: "sleipnir:window:set-size"
WINDOW_GET_POSITION_COMMAND :: "sleipnir:window:get-position"
WINDOW_SET_POSITION_COMMAND :: "sleipnir:window:set-position"
WINDOW_MINIMIZE_COMMAND :: "sleipnir:window:minimize"
WINDOW_MAXIMIZE_COMMAND :: "sleipnir:window:maximize"
WINDOW_RESTORE_COMMAND :: "sleipnir:window:restore"
WINDOW_SET_RESIZABLE_COMMAND :: "sleipnir:window:set-resizable"
WINDOW_SET_ALWAYS_ON_TOP_COMMAND :: "sleipnir:window:set-always-on-top"
APPLICATION_GET_INFO_COMMAND :: "sleipnir:application:get-info"
APPLICATION_EXIT_COMMAND :: "sleipnir:application:exit"

// Default geometry for a frontend-created window whose request omits a size. The main window's
// size comes from App_Config; a secondary window gets these so an omitted width/height never opens
// a zero-size window. Kept tiny and explicit (AGENTS.md) — matches the config package's CLI-side
// DEFAULT_WIDTH/HEIGHT so a windows opens at the same size whether configured or created.
DEFAULT_WINDOW_WIDTH :: 800
DEFAULT_WINDOW_HEIGHT :: 600

// The wire request for sleipnir:window:create — CreateWindowOptions (prompt §7). The optional
// booleans are Maybe(bool) so an omitted field takes its documented default rather than JSON's
// zero (false); id/title are required (an empty id is rejected downstream by window_precheck).
// json tags are the camelCase contract the TS CreateWindowOptions surfaces.
Window_Create_Request :: struct {
	id:                       string       `json:"id"`,
	title:                    string       `json:"title"`,
	width:                    int          `json:"width"`,
	height:                   int          `json:"height"`,
	visible:                  Maybe(bool)  `json:"visible"`,
	minimized:                Maybe(bool)  `json:"minimized"`,
	resizable:                Maybe(bool)  `json:"resizable"`,
	decorations:              Maybe(bool)  `json:"decorations"`,
	close_behavior:           string       `json:"closeBehavior"`,
	participates_in_lifetime: Maybe(bool)  `json:"participatesInLifetime"`,
	route:                    string       `json:"route"`,
}

// The wire request for the id-addressed window commands (get/show/hide/focus/close/destroy, and the
// no-argument controls minimize/maximize/restore/get-size/get-position). Its json tag matches the TS
// wrappers, which send { id }.
Window_Id_Request :: struct {
	id: string `json:"id"`,
}

// Wire requests for the richer window controls that carry arguments (0.5.0 ticket 14). Each json tag
// is the camelCase contract the generated TypeScript surfaces. The id-only controls reuse
// Window_Id_Request above; getSize/getPosition return Window_Size / Window_Position (window_controls.odin).
Window_Set_Title_Request :: struct {
	id:    string `json:"id"`,
	title: string `json:"title"`,
}

Window_Set_Size_Request :: struct {
	id:     string `json:"id"`,
	width:  int    `json:"width"`,
	height: int    `json:"height"`,
}

Window_Set_Position_Request :: struct {
	id: string `json:"id"`,
	x:  int    `json:"x"`,
	y:  int    `json:"y"`,
}

Window_Set_Resizable_Request :: struct {
	id:        string `json:"id"`,
	resizable: bool   `json:"resizable"`,
}

Window_Set_Always_On_Top_Request :: struct {
	id:            string `json:"id"`,
	always_on_top: bool   `json:"alwaysOnTop"`,
}

// The wire response for sleipnir:window:list — the public metadata of every window. Wrapped in an
// object (rather than a bare array) so the payload can grow additively, matching the task API's
// { tasks } shape. Window_Info's own json tags (window_registry.odin) are the element contract.
Window_List_Response :: struct {
	windows: []Window_Info `json:"windows"`,
}

// The wire request for sleipnir:application:exit — the optional process exit code (prompt §19).
// A plain int: an omitted code is 0, which is exactly the clean-shutdown default, so it needs no
// Maybe. The winning exit call records it as the process exit code (application_exit_command).
Application_Exit_Request :: struct {
	code: int `json:"code"`,
}

// The wire response of sleipnir:application:get-info — ApplicationInfo (prompt §19). name/version
// are the application's configured title and the runtime version; status/lifetime/startup are the
// live lifecycle state and the declared policy, as their wire spellings.
Application_Info_Response :: struct {
	name:     string `json:"name"`,
	version:  string `json:"version"`,
	status:   string `json:"status"`,
	lifetime: string `json:"lifetime"`,
	startup:  string `json:"startup"`,
}

// The wire result of sleipnir:application:exit. status is always "stopping" on success; reason is
// the first-wins recorded exit reason (lifecycle.odin); already_stopping is true when this call
// found shutdown already underway — an idempotent success rather than an error (prompt §19: "later
// exit calls return a structured already-stopping/idempotent result").
Application_Exit_Result :: struct {
	status:           string `json:"status"`,
	reason:           string `json:"reason"`,
	already_stopping: bool   `json:"alreadyStopping"`,
}

// Read a Maybe(bool) or fall back to a default when the field was omitted from the request. Lets
// CreateWindowOptions distinguish an explicit `false` from an absent field so the documented
// defaults (visible/decorations/participatesInLifetime default true) survive omission.
@(private)
bool_or :: proc(m: Maybe(bool), default: bool) -> bool {
	if v, ok := m.?; ok {
		return v
	}
	return default
}

// Map the wire closeBehavior string to the model enum. Only "hide" selects Hide; anything else
// (including an omitted, empty string) is the default Destroy — the inverse of close_behavior_string
// (window_ops.odin), so the wire word round-trips.
@(private)
close_behavior_from_string :: proc(s: string) -> Window_Close_Behavior {
	return s == "hide" ? .Hide : .Destroy
}

// sleipnir:window:create (window.create). Builds a Window_Config from the wire request, applying
// the CreateWindowOptions defaults, and delegates to create_window — which validates the id/route,
// opens the native window, wires its bridge, loads its route and registers it (ticket 06/07). A
// duplicate id, an invalid route or a shutdown-in-progress fail predictably as their WINDOW_* /
// RUNTIME_SHUTTING_DOWN codes, all raised before or without any native leak.
@(private)
window_create_command :: proc(ctx: ^Capability_Context, req: Window_Create_Request) -> (Window_Info, Command_Error) {
	cfg := Window_Config {
		id                       = req.id,
		title                    = req.title,
		width                    = req.width > 0 ? req.width : DEFAULT_WINDOW_WIDTH,
		height                   = req.height > 0 ? req.height : DEFAULT_WINDOW_HEIGHT,
		visible                  = bool_or(req.visible, true),
		minimized                = bool_or(req.minimized, false),
		resizable                = bool_or(req.resizable, false),
		decorations              = bool_or(req.decorations, true),
		close_behavior           = close_behavior_from_string(req.close_behavior),
		participates_in_lifetime = bool_or(req.participates_in_lifetime, true),
		route                    = req.route,
	}
	info, err := create_window(ctx.app, cfg)
	if e, is_err := err.?; is_err {
		return {}, e
	}
	return info, {}
}

// sleipnir:window:get (window.read). Returns a window's public metadata, or WINDOW_NOT_FOUND for an
// unknown id — never the native handle (§5).
@(private)
window_get_command :: proc(ctx: ^Capability_Context, req: Window_Id_Request) -> (Window_Info, Command_Error) {
	info, found := get_window(ctx.app, req.id)
	if !found {
		return {}, runtime_error(.WINDOW_NOT_FOUND, "no window with this id is registered")
	}
	return info, {}
}

// sleipnir:window:list (window.read). Snapshots the public metadata of every registered window.
@(private)
window_list_command :: proc(ctx: ^Capability_Context, req: struct {}) -> (Window_List_Response, Command_Error) {
	return Window_List_Response{windows = list_windows(ctx.app)}, {}
}

// sleipnir:window:show (window.manage). Restores a hidden window; the op is idempotent and enforces
// the window state machine, so an illegal show returns a structured error.
@(private)
window_show_command :: proc(ctx: ^Capability_Context, req: Window_Id_Request) -> (struct {}, Command_Error) {
	if e, is_err := show_window(ctx.app, req.id).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:window:hide (window.manage). Hides a window, keeping it registered and alive.
@(private)
window_hide_command :: proc(ctx: ^Capability_Context, req: Window_Id_Request) -> (struct {}, Command_Error) {
	if e, is_err := hide_window(ctx.app, req.id).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:window:focus (window.manage). Focuses a visible window; a hidden window is WINDOW_NOT_READY.
@(private)
window_focus_command :: proc(ctx: ^Capability_Context, req: Window_Id_Request) -> (struct {}, Command_Error) {
	if e, is_err := focus_window(ctx.app, req.id).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:window:close (window.manage). Requests a normal close, following the window's configured
// close_behavior (hide or destroy) — never a frontend veto (prompt §9).
@(private)
window_close_command :: proc(ctx: ^Capability_Context, req: Window_Id_Request) -> (struct {}, Command_Error) {
	if e, is_err := close_window(ctx.app, req.id).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:window:destroy (window.manage). Destroys a window regardless of its close behavior;
// operations on a destroyed window then return WINDOW_NOT_FOUND (it is removed deterministically).
@(private)
window_destroy_command :: proc(ctx: ^Capability_Context, req: Window_Id_Request) -> (struct {}, Command_Error) {
	if e, is_err := destroy_window(ctx.app, req.id).?; is_err {
		return {}, e
	}
	return {}, {}
}

// --- richer window controls (0.5.0 ticket 14, prompt §9) ----------------------
//
// Thin handlers over the tested window-control ops (window_controls.odin), exactly like the 0.4.0
// window handlers above: decode the wire request, delegate, map a Maybe(Command_Error) to the wire.
// Getters use window.read, mutators window.manage (registered below). setPosition/getPosition/
// setAlwaysOnTop delegate to ops that return WINDOW_OPERATION_UNAVAILABLE on this backend — the
// handler is identical; the honesty lives in the op.

// sleipnir:window:set-title (window.manage).
@(private)
window_set_title_command :: proc(ctx: ^Capability_Context, req: Window_Set_Title_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_window_title(ctx.app, req.id, req.title).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:window:get-size (window.read). Returns the window's current logical size.
@(private)
window_get_size_command :: proc(ctx: ^Capability_Context, req: Window_Id_Request) -> (Window_Size, Command_Error) {
	size, err := get_window_size(ctx.app, req.id)
	if e, is_err := err.?; is_err {
		return {}, e
	}
	return size, {}
}

// sleipnir:window:set-size (window.manage). Validates the geometry, resizes, emits window:resized.
@(private)
window_set_size_command :: proc(ctx: ^Capability_Context, req: Window_Set_Size_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_window_size(ctx.app, req.id, req.width, req.height).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:window:get-position (window.read). WINDOW_OPERATION_UNAVAILABLE on Wayland (window_controls.odin).
@(private)
window_get_position_command :: proc(ctx: ^Capability_Context, req: Window_Id_Request) -> (Window_Position, Command_Error) {
	pos, err := get_window_position(ctx.app, req.id)
	if e, is_err := err.?; is_err {
		return {}, e
	}
	return pos, {}
}

// sleipnir:window:set-position (window.manage). WINDOW_OPERATION_UNAVAILABLE on Wayland.
@(private)
window_set_position_command :: proc(ctx: ^Capability_Context, req: Window_Set_Position_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_window_position(ctx.app, req.id, req.x, req.y).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:window:minimize (window.manage). Iconifies, emits window:minimized.
@(private)
window_minimize_command :: proc(ctx: ^Capability_Context, req: Window_Id_Request) -> (struct {}, Command_Error) {
	if e, is_err := minimize_window(ctx.app, req.id).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:window:maximize (window.manage). Maximises, emits window:maximized.
@(private)
window_maximize_command :: proc(ctx: ^Capability_Context, req: Window_Id_Request) -> (struct {}, Command_Error) {
	if e, is_err := maximize_window(ctx.app, req.id).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:window:restore (window.manage). Un-maximises + un-minimises, emits window:restored.
@(private)
window_restore_command :: proc(ctx: ^Capability_Context, req: Window_Id_Request) -> (struct {}, Command_Error) {
	if e, is_err := restore_window(ctx.app, req.id).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:window:set-resizable (window.manage).
@(private)
window_set_resizable_command :: proc(ctx: ^Capability_Context, req: Window_Set_Resizable_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_window_resizable(ctx.app, req.id, req.resizable).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:window:set-always-on-top (window.manage). WINDOW_OPERATION_UNAVAILABLE on Wayland.
@(private)
window_set_always_on_top_command :: proc(ctx: ^Capability_Context, req: Window_Set_Always_On_Top_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_window_always_on_top(ctx.app, req.id, req.always_on_top).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:application:get-info (application.read). Composes ApplicationInfo (prompt §19) from the
// runtime facts: the configured title as the name, the runtime version, the live lifecycle status,
// and the declared lifetime/startup policy (application_info, lifetime.odin). Pure read; no exit,
// no restart, no force-terminate is exposed to TypeScript.
@(private)
application_get_info_command :: proc(ctx: ^Capability_Context, req: struct {}) -> (Application_Info_Response, Command_Error) {
	app := ctx.app
	policy := application_info(app)
	return Application_Info_Response {
			name = app.config.title,
			version = RUNTIME_VERSION,
			status = application_status_string(sync.atomic_load(&app.state)),
			lifetime = policy.lifetime,
			startup = policy.startup,
		},
		{}
}

// sleipnir:application:exit (application.exit). Begins the normal safe shutdown sequence with reason
// Explicit_Request (prompt §19) — the same primitive close() uses; NO restart and NO force-terminate
// are exposed. First-wins (lifecycle.odin): the winning call records the requested process exit code;
// a later call that finds shutdown already underway resolves as an idempotent already-stopping
// result rather than an error. An exit asked of an app that is not yet Running is APPLICATION_NOT_RUNNING.
@(private)
application_exit_command :: proc(ctx: ^Capability_Context, req: Application_Exit_Request) -> (Application_Exit_Result, Command_Error) {
	app := ctx.app
	if request_exit(app, .Explicit_Request) == .None {
		// This call initiated shutdown. Record the requested process exit code (first-wins: only the
		// winning caller sets it). An omitted code is 0 — the clean-shutdown default begin_shutdown
		// already stored for Explicit_Request — so storing it is a harmless no-op.
		sync.atomic_store(&app.exit_code, req.code)
		return {status = "stopping", reason = exit_reason_string(sync.atomic_load(&app.exit_reason)), already_stopping = false}, {}
	}
	// request_exit refused: either shutdown is already underway (idempotent success, first reason
	// wins — no code override) or the app has not reached Running (nothing to exit).
	if sync.atomic_load(&app.state) >= .Stopping {
		return {status = "stopping", reason = exit_reason_string(sync.atomic_load(&app.exit_reason)), already_stopping = true}, {}
	}
	return {}, runtime_error(.APPLICATION_NOT_RUNNING, "the application is not running")
}

// Register the window & application control capabilities on `app`. Called from register_builtins
// (handshake.odin) while internal registration is enabled, so their reserved `sleipnir:` names are
// claimed before any application command. Every capability is registered unconditionally but
// deny-by-default: authorize() refuses it unless the build declared the matching grant (§32).
// Runtime-tested on Linux this release (AGENTS.md platform states); the macOS/Windows arms are
// seam-ready, so authorize() reports CAPABILITY_UNAVAILABLE there rather than a fake success.
@(private)
register_window_application_capabilities :: proc(app: ^App) {
	// The window and application-lifecycle capabilities are runtime-tested on BOTH Linux (GTK3/Wayland)
	// and macOS (Cocoa/WKWebView, 0.5.0 port ticket 03): the window-control seam (show/hide/focus/
	// minimise/maximise/restore/size/resizable), native close interception and window placement all have
	// a real Darwin backend (platform/webview/bindings_darwin.odin), and the app lifecycle runs on the
	// Cocoa loop. So authorize() offers them on macOS too, not just Linux. (Windows stays .Planned.)
	desktop_tested := Platform_Support{linux = .Tested, macos = .Tested}
	capability(app, WINDOW_CREATE_COMMAND, "window.create", desktop_tested, window_create_command)
	capability(app, WINDOW_GET_COMMAND, "window.read", desktop_tested, window_get_command)
	capability(app, WINDOW_LIST_COMMAND, "window.read", desktop_tested, window_list_command)
	capability(app, WINDOW_SHOW_COMMAND, "window.manage", desktop_tested, window_show_command)
	capability(app, WINDOW_HIDE_COMMAND, "window.manage", desktop_tested, window_hide_command)
	capability(app, WINDOW_FOCUS_COMMAND, "window.manage", desktop_tested, window_focus_command)
	capability(app, WINDOW_CLOSE_COMMAND, "window.manage", desktop_tested, window_close_command)
	capability(app, WINDOW_DESTROY_COMMAND, "window.manage", desktop_tested, window_destroy_command)
	// Richer window controls (0.5.0 ticket 14): getters on window.read, mutators on window.manage —
	// reusing the existing grants, no new permission. setPosition/getPosition/setAlwaysOnTop are
	// registered like the rest; their ops work on macOS and return WINDOW_OPERATION_UNAVAILABLE on
	// Wayland (the honest per-operation, per-platform degradation — window_controls.odin).
	capability(app, WINDOW_SET_TITLE_COMMAND, "window.manage", desktop_tested, window_set_title_command)
	capability(app, WINDOW_GET_SIZE_COMMAND, "window.read", desktop_tested, window_get_size_command)
	capability(app, WINDOW_SET_SIZE_COMMAND, "window.manage", desktop_tested, window_set_size_command)
	capability(app, WINDOW_GET_POSITION_COMMAND, "window.read", desktop_tested, window_get_position_command)
	capability(app, WINDOW_SET_POSITION_COMMAND, "window.manage", desktop_tested, window_set_position_command)
	capability(app, WINDOW_MINIMIZE_COMMAND, "window.manage", desktop_tested, window_minimize_command)
	capability(app, WINDOW_MAXIMIZE_COMMAND, "window.manage", desktop_tested, window_maximize_command)
	capability(app, WINDOW_RESTORE_COMMAND, "window.manage", desktop_tested, window_restore_command)
	capability(app, WINDOW_SET_RESIZABLE_COMMAND, "window.manage", desktop_tested, window_set_resizable_command)
	capability(app, WINDOW_SET_ALWAYS_ON_TOP_COMMAND, "window.manage", desktop_tested, window_set_always_on_top_command)
	capability(app, APPLICATION_GET_INFO_COMMAND, "application.read", desktop_tested, application_get_info_command)
	capability(app, APPLICATION_EXIT_COMMAND, "application.exit", desktop_tested, application_exit_command)
}
