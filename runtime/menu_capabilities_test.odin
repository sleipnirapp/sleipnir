package sleipnir

import "base:runtime"
import "core:testing"

// Menu TypeScript control surface (menu_capabilities.odin, ticket 10, prompt §13/§14/§32/§34). The
// headless half of prompt §34 "Menus" that concerns the capability path: command→permission
// mapping, the activated event registration, deny-by-default with raw-invoke-cannot-bypass, and the
// end-to-end set-application → set-item → structured-error flow through dispatch()/authorize(). No
// WebView is opened: the handlers delegate to the tested menu ops, whose native calls all guard on a
// nil view.

// A headless App with the registries, window map and menu map allocated through the process heap,
// and the menu + window capabilities registered exactly as register_builtins wires them.
@(private = "file")
new_menu_caps_app :: proc() -> App {
	app := App {
		commands     = make(map[string]Command_Entry),
		capabilities = make(map[string]Capability_Entry),
		events       = make(map[string]Event_Entry),
		windows      = make(map[string]^Window),
		menus        = make(map[string]^Installed_Menu),
		allocator    = runtime.default_context().allocator,
	}
	app.internal_registration = true
	register_menu_events(&app)
	register_menu_capabilities(&app)
	app.internal_registration = false
	return app
}

@(private = "file")
free_menu_caps_app :: proc(app: ^App) {
	menu_registry_free(app)
	window_registry_free(app)
	delete(app.commands)
	delete(app.capabilities)
	delete(app.events)
}

@(private = "file")
mcall :: proc(app: ^App, command, payload: string) -> Response {
	return dispatch(app, Request{id = "1", command = command, payload = payload})
}

@(private = "file")
merr :: proc(res: Response) -> string {
	if e, is_err := res.error.?; is_err {
		return e.code
	}
	return ""
}

@(private = "file")
register_headless_win :: proc(app: ^App, id: string) {
	window_register(app, Window_Config{id = id, title = id, visible = true}, nil)
}

// Every menu command registers as a capability under its reserved name, gated by menu.manage and
// Linux-tested; the activated event is registered too.
@(test)
menu_capabilities_register_with_permissions :: proc(t: ^testing.T) {
	app := new_menu_caps_app()
	defer free_menu_caps_app(&app)

	names := []string {
		MENU_SET_APPLICATION_COMMAND,
		MENU_SET_WINDOW_COMMAND,
		MENU_SET_ITEM_ENABLED_COMMAND,
		MENU_SET_ITEM_CHECKED_COMMAND,
		MENU_SET_ITEM_LABEL_COMMAND,
	}
	for name in names {
		entry, found := app.capabilities[name]
		testing.expectf(t, found, "%s should be a registered capability", name)
		testing.expect_value(t, entry.permission, "menu.manage")
		testing.expect_value(t, entry.platforms.linux, Platform_State.Tested)
	}

	_, has_event := app.events[EVENT_MENU_ACTIVATED]
	testing.expect(t, has_event)
}

// Deny-by-default: with no grants, every menu command invoked by its raw reserved name through
// dispatch() is refused with CAPABILITY_DENIED before its handler runs (prompt §32 raw-invoke-
// cannot-bypass).
@(test)
menu_commands_denied_without_grant :: proc(t: ^testing.T) {
	app := new_menu_caps_app()
	defer free_menu_caps_app(&app)

	commands := []string {
		MENU_SET_APPLICATION_COMMAND,
		MENU_SET_WINDOW_COMMAND,
		MENU_SET_ITEM_ENABLED_COMMAND,
		MENU_SET_ITEM_CHECKED_COMMAND,
		MENU_SET_ITEM_LABEL_COMMAND,
	}
	for command in commands {
		res := mcall(&app, command, `{"items":[],"itemId":"x"}`)
		testing.expect(t, !res.ok)
		testing.expectf(t, merr(res) == "CAPABILITY_DENIED", "%s should be denied without a grant", command)
	}
}

// With menu.manage, set-application installs a menu on the main window and set-item-enabled updates
// it; an unknown item id is a structured MENU_ITEM_NOT_FOUND (not a crash).
@(test)
menu_manage_installs_and_mutates :: proc(t: ^testing.T) {
	app := new_menu_caps_app()
	defer free_menu_caps_app(&app)
	app.capability_config = Capability_Config{menu_manage = true}
	register_headless_win(&app, "main")

	menu := `{"items":[{"id":"file","label":"File","kind":"submenu","children":[{"id":"file:quit","label":"Quit","kind":"action"}]}]}`
	res := mcall(&app, MENU_SET_APPLICATION_COMMAND, menu)
	testing.expect(t, res.ok)
	installed, had := app.menus["main"]
	testing.expect(t, had)
	testing.expect_value(t, installed.source, Menu_Source.Application_Menu)

	res = mcall(&app, MENU_SET_ITEM_ENABLED_COMMAND, `{"itemId":"file:quit","value":false}`)
	testing.expect(t, res.ok)
	testing.expect_value(t, app.menus["main"].index["file:quit"].enabled, false)

	res = mcall(&app, MENU_SET_ITEM_ENABLED_COMMAND, `{"itemId":"nope","value":false}`)
	testing.expect(t, !res.ok)
	testing.expect_value(t, merr(res), "MENU_ITEM_NOT_FOUND")
}

// set-window targets a specific window with source "window-menu"; a malformed tree is a structured
// INVALID_MENU raised before any state is stored.
@(test)
menu_set_window_and_validation :: proc(t: ^testing.T) {
	app := new_menu_caps_app()
	defer free_menu_caps_app(&app)
	app.capability_config = Capability_Config{menu_manage = true}
	register_headless_win(&app, "settings")

	res := mcall(&app, MENU_SET_WINDOW_COMMAND, `{"windowId":"settings","items":[{"id":"a","label":"A","kind":"action"}]}`)
	testing.expect(t, res.ok)
	testing.expect_value(t, app.menus["settings"].source, Menu_Source.Window_Menu)

	// A duplicate id fails validation through the command path.
	res = mcall(&app, MENU_SET_WINDOW_COMMAND, `{"windowId":"settings","items":[{"id":"a","label":"A","kind":"action"},{"id":"a","label":"B","kind":"action"}]}`)
	testing.expect(t, !res.ok)
	testing.expect_value(t, merr(res), "DUPLICATE_MENU_ITEM")

	// set-window onto an unknown window is MENU_OPERATION_FAILED.
	res = mcall(&app, MENU_SET_WINDOW_COMMAND, `{"windowId":"ghost","items":[{"id":"a","label":"A","kind":"action"}]}`)
	testing.expect(t, !res.ok)
	testing.expect_value(t, merr(res), "MENU_OPERATION_FAILED")
}
