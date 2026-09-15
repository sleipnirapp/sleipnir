package sleipnir

// System tray TypeScript control surface (0.4.0 ticket 11, prompt §17/§32).
//
// This file exposes the application tray (tray.odin) to the frontend as permission-gated reserved
// RPC commands, exactly like the menu and window control surfaces (menu_capabilities.odin /
// window_capabilities.odin). Each maps to one native capability under the reserved `sleipnir:`
// namespace and is gated by authorize() BEFORE any native work — so a hand-typed
// `sleipnir:tray:set-icon` reaches the SAME dispatch()→authorize() choke point as the generated TS
// wrapper and cannot bypass the permission check (prompt §32). The handlers are thin: decode, apply
// the surface, delegate to the tested runtime tray ops (get_tray / set_tray_* / destroy_tray) — no
// tray logic lives here (prompt §33).
//
// Permission model (prompt §17, the smallest that draws a meaningful line):
//
//	tray.read     get
//	tray.manage   set-tooltip / set-icon / set-visible / set-menu / destroy
//
// The tray is created by the runtime from static app config (like the main window opens without a
// window.create grant, §32); there is no tray.create command, so the frontend never mints a tray —
// it only inspects and mutates the one the application declared. set-icon takes an ASSET KEY, never a
// host path: a page can never point the tray at an arbitrary filesystem path and thereby bypass
// filesystem permissions (prompt §16/§32). Mutation during shutdown fails (RUNTIME_SHUTTING_DOWN) and
// a missing tray / malformed icon / malformed menu returns a structured error, all enforced by the
// runtime ops (tray.odin).
//
// Threading: these run on the UI thread (the per-window bridge callback), where the tray/menu seam
// must be driven (prompt §29), like the window and menu commands.

// Reserved command names backing the sleipnir.tray TS namespace (prompt §17). Constants so the
// registration, the tests and any future inspection share one spelling.
TRAY_GET_COMMAND :: "sleipnir:tray:get"
TRAY_SET_TOOLTIP_COMMAND :: "sleipnir:tray:set-tooltip"
TRAY_SET_ICON_COMMAND :: "sleipnir:tray:set-icon"
TRAY_SET_VISIBLE_COMMAND :: "sleipnir:tray:set-visible"
TRAY_SET_MENU_COMMAND :: "sleipnir:tray:set-menu"
TRAY_DESTROY_COMMAND :: "sleipnir:tray:destroy"

// The wire request for set-tooltip: the new tooltip text.
Tray_Set_Tooltip_Request :: struct {
	tooltip: string `json:"tooltip"`,
}

// The wire request for set-icon: an embedded asset key (prompt §16). Only the asset form is exposed
// to the frontend; the host-path icon form is static-config only (tray.odin), so no host path ever
// crosses the bridge.
Tray_Set_Icon_Request :: struct {
	asset: string `json:"asset"`,
}

// The wire request for set-visible: the new visibility.
Tray_Set_Visible_Request :: struct {
	visible: bool `json:"visible"`,
}

// The wire request for set-menu: the tray menu items (prompt §17). Reuses the menu wire item shape
// (menu_capabilities.odin) so the tray menu and window menus share one contract.
Tray_Set_Menu_Request :: struct {
	items: []Menu_Item_Request `json:"items"`,
}

// sleipnir:tray:get (tray.read). Returns the current tray facts. TRAY_NOT_FOUND when there is no
// tray (never configured, or destroyed).
@(private)
tray_get_command :: proc(ctx: ^Capability_Context, req: struct {}) -> (Tray_Info, Command_Error) {
	info, err := get_tray(ctx.app)
	if e, is_err := err.?; is_err {
		return {}, e
	}
	return info, {}
}

// sleipnir:tray:set-tooltip (tray.manage). Replaces the tooltip; TRAY_NOT_FOUND with no tray,
// RUNTIME_SHUTTING_DOWN during shutdown.
@(private)
tray_set_tooltip_command :: proc(ctx: ^Capability_Context, req: Tray_Set_Tooltip_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_tray_tooltip(ctx.app, req.tooltip).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:tray:set-icon (tray.manage). Replaces the icon from an embedded asset key; INVALID_TRAY_ICON
// for a bad key, TRAY_NOT_FOUND with no tray, RUNTIME_SHUTTING_DOWN during shutdown.
@(private)
tray_set_icon_command :: proc(ctx: ^Capability_Context, req: Tray_Set_Icon_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_tray_icon(ctx.app, Tray_Asset_Icon{asset = req.asset}).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:tray:set-visible (tray.manage). Shows or hides the tray; TRAY_NOT_FOUND with no tray,
// RUNTIME_SHUTTING_DOWN during shutdown.
@(private)
tray_set_visible_command :: proc(ctx: ^Capability_Context, req: Tray_Set_Visible_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_tray_visible(ctx.app, req.visible).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:tray:set-menu (tray.manage). Replaces the tray menu; the menu's own MENU_* code for a
// malformed tree, TRAY_NOT_FOUND with no tray, RUNTIME_SHUTTING_DOWN during shutdown.
@(private)
tray_set_menu_command :: proc(ctx: ^Capability_Context, req: Tray_Set_Menu_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_tray_menu(ctx.app, menu_from_request(req.items)).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:tray:destroy (tray.manage). Destroys the tray; TRAY_NOT_FOUND with no tray,
// RUNTIME_SHUTTING_DOWN during shutdown (the shutdown sequence destroys the tray itself).
@(private)
tray_destroy_command :: proc(ctx: ^Capability_Context, req: struct {}) -> (struct {}, Command_Error) {
	if e, is_err := destroy_tray(ctx.app).?; is_err {
		return {}, e
	}
	return {}, {}
}

// Register the tray control capabilities on `app`. Called from register_builtins (handshake.odin)
// while internal registration is enabled, so their reserved `sleipnir:` names are claimed before any
// application command. Every capability is registered unconditionally but deny-by-default: authorize()
// refuses it unless the build declared the tray.read / tray.manage grant (§32). Runtime-tested on
// Linux for the model/gate/state path (headless units); the native tray render is first
// human-confirmed by the Tray Monitor reference app (ticket 14).
@(private)
register_tray_capabilities :: proc(app: ^App) {
	// macOS backend (ticket 12): NSStatusItem/NSStatusBar + the windowless NSApplication/CFRunLoop loop.
	desktop_tested := Platform_Support{linux = .Tested, macos = .Tested}
	capability(app, TRAY_GET_COMMAND, "tray.read", desktop_tested, tray_get_command)
	capability(app, TRAY_SET_TOOLTIP_COMMAND, "tray.manage", desktop_tested, tray_set_tooltip_command)
	capability(app, TRAY_SET_ICON_COMMAND, "tray.manage", desktop_tested, tray_set_icon_command)
	capability(app, TRAY_SET_VISIBLE_COMMAND, "tray.manage", desktop_tested, tray_set_visible_command)
	capability(app, TRAY_SET_MENU_COMMAND, "tray.manage", desktop_tested, tray_set_menu_command)
	capability(app, TRAY_DESTROY_COMMAND, "tray.manage", desktop_tested, tray_destroy_command)
}
