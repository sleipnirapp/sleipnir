package sleipnir

// Global-shortcut TypeScript control surface (0.5.0 ticket 10, prompt §4/§32).
//
// This file exposes the application shortcut registry (shortcuts.odin) to the frontend as permission-
// gated reserved RPC commands, exactly like the tray, menu and window control surfaces. Each maps to one
// native capability under the reserved `sleipnir:` namespace and is gated by authorize() BEFORE any native
// work — so a hand-typed `sleipnir:shortcuts:register` reaches the SAME dispatch()→authorize() choke point
// as the generated TS wrapper and cannot bypass the permission check (prompt §18/§32). The handlers are
// thin: decode, delegate to the tested runtime ops (register_shortcut / unregister_shortcut /
// list_shortcuts) — no shortcut logic lives here (prompt §33).
//
// Permission model (prompt §4, the smallest that draws a meaningful line):
//
//	shortcuts.manage  register / unregister
//	shortcuts.read    list
//
// Threading: these run on the UI thread (the per-window bridge callback), where the portal session must be
// driven (prompt §24), like the window/menu/tray commands.

// Reserved command names backing the sleipnir.shortcuts TS namespace (prompt §4). Constants so the
// registration and the tests share one spelling.
SHORTCUTS_REGISTER_COMMAND :: "sleipnir:shortcuts:register"
SHORTCUTS_UNREGISTER_COMMAND :: "sleipnir:shortcuts:unregister"
SHORTCUTS_LIST_COMMAND :: "sleipnir:shortcuts:list"

// The wire request for register: a stable application-scoped id and the requested accelerator (e.g.
// "Ctrl+Shift+Space"). The response is the Shortcut_Info (id + the EFFECTIVE trigger the compositor bound).
Shortcuts_Register_Request :: struct {
	id:          string `json:"id"`,
	accelerator: string `json:"accelerator"`,
}

// The wire request for unregister: the id to release.
Shortcuts_Unregister_Request :: struct {
	id: string `json:"id"`,
}

// The wire response for list: the registered shortcuts (id + effective trigger each).
Shortcuts_List_Response :: struct {
	shortcuts: []Shortcut_Info `json:"shortcuts"`,
}

// sleipnir:shortcuts:register (shortcuts.manage). Registers a global shortcut; returns its id + effective
// trigger. INVALID_ACCELERATOR / SHORTCUT_ALREADY_REGISTERED / SHORTCUT_CONFLICT / SHORTCUT_UNAVAILABLE /
// SHORTCUT_REGISTRATION_FAILED per the runtime op; RUNTIME_SHUTTING_DOWN during shutdown.
@(private)
shortcuts_register_command :: proc(ctx: ^Capability_Context, req: Shortcuts_Register_Request) -> (Shortcut_Info, Command_Error) {
	info, err := register_shortcut(ctx.app, req.id, req.accelerator)
	if e, is_err := err.?; is_err {
		return {}, e
	}
	return info, {}
}

// sleipnir:shortcuts:unregister (shortcuts.manage). Releases a global shortcut; SHORTCUT_NOT_FOUND when no
// shortcut has that id, RUNTIME_SHUTTING_DOWN during shutdown.
@(private)
shortcuts_unregister_command :: proc(ctx: ^Capability_Context, req: Shortcuts_Unregister_Request) -> (struct {}, Command_Error) {
	if e, is_err := unregister_shortcut(ctx.app, req.id).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:shortcuts:list (shortcuts.read). Returns every registered shortcut (id + effective trigger),
// sorted by id.
@(private)
shortcuts_list_command :: proc(ctx: ^Capability_Context, req: struct {}) -> (Shortcuts_List_Response, Command_Error) {
	return Shortcuts_List_Response{shortcuts = list_shortcuts(ctx.app, context.temp_allocator)}, {}
}

// Register the shortcut control capabilities on `app`. Called from register_builtins (handshake.odin)
// while internal registration is enabled, so their reserved `sleipnir:` names are claimed before any
// application command. Every capability is registered unconditionally but deny-by-default: authorize()
// refuses it unless the build declared the shortcuts.manage / shortcuts.read grant (§32). Runtime-tested on
// Linux for the model/gate/registry/activation path (headless units); the native portal bind + on-screen
// activation are HITL-confirmed by the Native Capability Showcase (ticket 20), like the tray render — the
// backend recipe itself was runtime-proven by spike 04.
@(private)
register_shortcut_capabilities :: proc(app: ^App) {
	// macOS backend (ticket 13) is Carbon RegisterEventHotKey — application-scoped, fires while unfocused,
	// needs no accessibility permission.
	desktop_tested := Platform_Support{linux = .Tested, macos = .Tested}
	capability(app, SHORTCUTS_REGISTER_COMMAND, "shortcuts.manage", desktop_tested, shortcuts_register_command)
	capability(app, SHORTCUTS_UNREGISTER_COMMAND, "shortcuts.manage", desktop_tested, shortcuts_unregister_command)
	capability(app, SHORTCUTS_LIST_COMMAND, "shortcuts.read", desktop_tested, shortcuts_list_command)
}
