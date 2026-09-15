package sleipnir

// Menu TypeScript control surface (0.4.0 ticket 10, prompt §13/§14/§32).
//
// This file exposes the menu model (menu.odin) to the frontend as permission-gated reserved RPC
// commands, exactly like the window/application control surface (window_capabilities.odin, ticket
// 08). Each maps to one native capability under the reserved `sleipnir:` namespace and is gated by
// authorize() BEFORE any native work — so a hand-typed `sleipnir:menu:set-application` reaches the
// SAME dispatch() choke point as the generated TS wrapper and cannot bypass the permission check
// (prompt §32). The handlers are thin: decode the request, apply the surface, and delegate to the
// tested runtime menu ops (install_menu / set_menu_item) — no menu logic lives here (prompt §33).
//
// Permission model (prompt §14, the smallest that draws a meaningful line):
//
//	menu.read     (reserved for menu inspection: contract/metadata reads, tickets 12/13)
//	menu.manage   set-application / set-window / set-item-enabled / set-item-checked / set-item-label
//
// Every listed operation MUTATES menu state, so all five commands require menu.manage; menu.read is
// declared in the grant model (prompt §14 names both) for the read surface a later ticket exposes.
// Mutation during shutdown fails (RUNTIME_SHUTTING_DOWN) and an invalid id / malformed tree returns
// a structured error, both enforced by the runtime ops (menu.odin).
//
// Threading: these run on the UI thread (the per-window bridge callback), where the menu seam must
// be driven (prompt §29), like the window commands.

// Reserved command names backing the sleipnir.menu TS namespace (prompt §14). Constants so the
// registration, the tests and any future inspection share one spelling.
MENU_SET_APPLICATION_COMMAND :: "sleipnir:menu:set-application"
MENU_SET_WINDOW_COMMAND :: "sleipnir:menu:set-window"
MENU_SET_ITEM_ENABLED_COMMAND :: "sleipnir:menu:set-item-enabled"
MENU_SET_ITEM_CHECKED_COMMAND :: "sleipnir:menu:set-item-checked"
MENU_SET_ITEM_LABEL_COMMAND :: "sleipnir:menu:set-item-label"

// setApplicationMenu targets the implicit main window (MAIN_WINDOW_ID, window_registry.odin): the
// application menu is that window's in-window menubar. A windowless app has no such window and the
// op fails with MENU_OPERATION_FAILED, never a crash.

// The wire request for a menu item in a set-application/set-window call. Mirrors the TS MenuItem
// (prompt §13). `kind` is the wire string ("action"|"separator"|"checkbox"|"submenu"); the runtime
// maps it to Menu_Item_Kind. children nest submenus. json tags are the camelCase contract.
Menu_Item_Request :: struct {
	id:          string              `json:"id"`,
	label:       string              `json:"label"`,
	kind:        string              `json:"kind"`,
	enabled:     bool                `json:"enabled"`,
	checked:     bool                `json:"checked"`,
	accelerator: string              `json:"accelerator"`,
	children:    []Menu_Item_Request `json:"children"`,
}

// The wire request for set-application: the whole menu (prompt §13 setApplicationMenu).
Menu_Set_Application_Request :: struct {
	items: []Menu_Item_Request `json:"items"`,
}

// The wire request for set-window: the target window id plus the menu (prompt §13 setWindowMenu).
Menu_Set_Window_Request :: struct {
	window_id: string              `json:"windowId"`,
	items:     []Menu_Item_Request `json:"items"`,
}

// The wire request for set-item-enabled / set-item-checked: the item id and the new flag.
Menu_Set_Item_Flag_Request :: struct {
	item_id: string `json:"itemId"`,
	value:   bool   `json:"value"`,
}

// The wire request for set-item-label: the item id and the new label.
Menu_Set_Item_Label_Request :: struct {
	item_id: string `json:"itemId"`,
	label:   string `json:"label"`,
}

// Map the wire kind string to the model enum. An unrecognised kind maps to Action so validate_menu
// still runs on a well-shaped tree; the TS union constrains callers to the four supported kinds.
@(private)
menu_kind_from_string :: proc(s: string) -> Menu_Item_Kind {
	switch s {
	case "separator":
		return .Separator
	case "checkbox":
		return .Checkbox
	case "submenu":
		return .Submenu
	}
	return .Action
}

// Build the runtime Menu model from a wire item list, temp-allocated: install_menu deep-clones what
// it keeps into app-owned storage, so this intermediate tree only needs to outlive that call.
@(private)
menu_from_request :: proc(items: []Menu_Item_Request) -> Menu {
	return Menu{items = menu_items_from_request(items)}
}

@(private)
menu_items_from_request :: proc(items: []Menu_Item_Request) -> []Menu_Item {
	out := make([]Menu_Item, len(items), context.temp_allocator)
	for item, i in items {
		out[i] = Menu_Item {
			id          = item.id,
			label       = item.label,
			kind        = menu_kind_from_string(item.kind),
			enabled     = item.enabled,
			checked     = item.checked,
			accelerator = item.accelerator,
			children    = menu_items_from_request(item.children),
		}
	}
	return out
}

// sleipnir:menu:set-application (menu.manage). Installs the menu on the main window's menubar with
// source "application-menu" (menu.odin decides the surface). A malformed tree, a shutdown in
// progress, or the absence of a main window fail predictably as their MENU_* / RUNTIME_SHUTTING_DOWN
// codes, all before any state is replaced.
@(private)
menu_set_application_command :: proc(ctx: ^Capability_Context, req: Menu_Set_Application_Request) -> (struct {}, Command_Error) {
	if e, is_err := install_menu(ctx.app, MAIN_WINDOW_ID, .Application_Menu, menu_from_request(req.items)).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:menu:set-window (menu.manage). Installs the menu on window `windowId`'s menubar with
// source "window-menu". An unknown/empty window id fails with MENU_OPERATION_FAILED.
@(private)
menu_set_window_command :: proc(ctx: ^Capability_Context, req: Menu_Set_Window_Request) -> (struct {}, Command_Error) {
	if e, is_err := install_menu(ctx.app, req.window_id, .Window_Menu, menu_from_request(req.items)).?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:menu:set-item-enabled (menu.manage). Enables/disables the item wherever it is installed;
// an unknown id is MENU_ITEM_NOT_FOUND.
@(private)
menu_set_item_enabled_command :: proc(ctx: ^Capability_Context, req: Menu_Set_Item_Flag_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_menu_item(ctx.app, req.item_id, .Enabled, req.value, "").?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:menu:set-item-checked (menu.manage). Sets the checkbox state of the item wherever it is
// installed; an unknown id is MENU_ITEM_NOT_FOUND.
@(private)
menu_set_item_checked_command :: proc(ctx: ^Capability_Context, req: Menu_Set_Item_Flag_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_menu_item(ctx.app, req.item_id, .Checked, req.value, "").?; is_err {
		return {}, e
	}
	return {}, {}
}

// sleipnir:menu:set-item-label (menu.manage). Replaces the label of the item wherever it is
// installed; an unknown id is MENU_ITEM_NOT_FOUND.
@(private)
menu_set_item_label_command :: proc(ctx: ^Capability_Context, req: Menu_Set_Item_Label_Request) -> (struct {}, Command_Error) {
	if e, is_err := set_menu_item(ctx.app, req.item_id, .Label, false, req.label).?; is_err {
		return {}, e
	}
	return {}, {}
}

// Register the menu control capabilities on `app`. Called from register_builtins (handshake.odin)
// while internal registration is enabled, so their reserved `sleipnir:` names are claimed before
// any application command. Every capability is registered unconditionally but deny-by-default:
// authorize() refuses it unless the build declared the menu.manage grant (§32). Runtime-tested on
// Linux for the model/gate/state path (headless units); the native in-window menubar render is
// exercised by the tray reference app (ticket 14) via the shared builder.
@(private)
register_menu_capabilities :: proc(app: ^App) {
	// Runtime-tested on Linux (in-window GtkMenuBar) and macOS (global NSMenu main menu bar, 0.5.0 port
	// ticket 11): the menu model, gate and state path are headless-tested on both, and each has a real
	// native builder behind the same set_window_menu seam. The on-screen render is HITL on both platforms.
	desktop_tested := Platform_Support{linux = .Tested, macos = .Tested}
	capability(app, MENU_SET_APPLICATION_COMMAND, "menu.manage", desktop_tested, menu_set_application_command)
	capability(app, MENU_SET_WINDOW_COMMAND, "menu.manage", desktop_tested, menu_set_window_command)
	capability(app, MENU_SET_ITEM_ENABLED_COMMAND, "menu.manage", desktop_tested, menu_set_item_enabled_command)
	capability(app, MENU_SET_ITEM_CHECKED_COMMAND, "menu.manage", desktop_tested, menu_set_item_checked_command)
	capability(app, MENU_SET_ITEM_LABEL_COMMAND, "menu.manage", desktop_tested, menu_set_item_label_command)
}
