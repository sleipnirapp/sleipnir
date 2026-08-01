package sleipnir

import "base:runtime"
import "core:testing"

// Native menu model, validation and per-window menu state (menu.odin, ticket 10). The pure,
// headless half of prompt §34 "Menus": a valid tree, a nested submenu, a duplicate id, separator
// validation, an invalid accelerator, enabled/checked/label updates, and mutation refused during
// shutdown / on unknown ids. No native window is opened — the target window records carry a nil
// view, so install_menu stores + indexes the model and skips the GTK mount, exactly like the
// window-registry units.

// A headless App with an empty menu + window registry, allocating through the process heap (the
// same allocator install_menu clones against and menu_registry_free frees with). state defaults to
// Created, so menu ops are admitted until a test moves it to .Stopping.
@(private = "file")
new_menu_test_app :: proc() -> App {
	return App {
		menus = make(map[string]^Installed_Menu),
		windows = make(map[string]^Window),
		events = make(map[string]Event_Entry),
		allocator = runtime.default_context().allocator,
	}
}

// Register a headless window record (nil view) so a menu can target it — the menu is stored and
// indexed but not natively mounted, the testable path.
@(private = "file")
register_headless_window :: proc(app: ^App, id: string) {
	window_register(app, Window_Config{id = id, title = id, visible = true}, nil)
}

// A small, well-formed menu with a File submenu holding two actions, a separator, and a checkbox.
// Built in the temp allocator so the slices survive the return (install_menu/validate_menu clone or
// only read them); a plain compound literal would be stack memory Odin refuses to return.
@(private = "file")
sample_menu :: proc() -> Menu {
	children := make([]Menu_Item, 3, context.temp_allocator)
	children[0] = {id = "file:open", label = "Open", kind = .Action, enabled = true, accelerator = "Ctrl+O"}
	children[1] = {id = "sep", kind = .Separator}
	children[2] = {id = "file:quit", label = "Quit", kind = .Action, enabled = true, accelerator = "Ctrl+Q"}
	items := make([]Menu_Item, 2, context.temp_allocator)
	items[0] = {id = "file", label = "File", kind = .Submenu, enabled = true, children = children}
	items[1] = {id = "view:sidebar", label = "Sidebar", kind = .Checkbox, enabled = true, checked = true}
	return Menu{items = items}
}

// A valid tree (including a nested submenu and an anonymous separator) passes validation.
@(test)
menu_validate_accepts_valid_tree :: proc(t: ^testing.T) {
	testing.expect(t, validate_menu(sample_menu()) == nil)

	// An anonymous separator (no id) is allowed.
	anon := Menu{items = {{kind = .Separator}, {id = "a", label = "A", kind = .Action}}}
	testing.expect(t, validate_menu(anon) == nil)
}

// A repeated id anywhere in the tree fails with DUPLICATE_MENU_ITEM.
@(test)
menu_validate_rejects_duplicate_id :: proc(t: ^testing.T) {
	dup := Menu {
		items = {
			{id = "x", label = "X", kind = .Submenu, children = {{id = "x", label = "inner", kind = .Action}}},
		},
	}
	err, is_err := validate_menu(dup).?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "DUPLICATE_MENU_ITEM")
}

// A non-separator item with an empty id, a submenu with no children, and a non-submenu carrying
// children each fail with INVALID_MENU.
@(test)
menu_validate_rejects_malformed_trees :: proc(t: ^testing.T) {
	no_id := Menu{items = {{label = "no id", kind = .Action}}}
	e1, is1 := validate_menu(no_id).?
	testing.expect(t, is1)
	testing.expect_value(t, e1.code, "INVALID_MENU")

	empty_submenu := Menu{items = {{id = "m", label = "M", kind = .Submenu}}}
	e2, is2 := validate_menu(empty_submenu).?
	testing.expect(t, is2)
	testing.expect_value(t, e2.code, "INVALID_MENU")

	action_with_children := Menu{items = {{id = "a", label = "A", kind = .Action, children = {{id = "b", label = "B", kind = .Action}}}}}
	e3, is3 := validate_menu(action_with_children).?
	testing.expect(t, is3)
	testing.expect_value(t, e3.code, "INVALID_MENU")

	// A separator may be anonymous but must not nest.
	sep_children := Menu{items = {{kind = .Separator, children = {{id = "b", label = "B", kind = .Action}}}}}
	e4, is4 := validate_menu(sep_children).?
	testing.expect(t, is4)
	testing.expect_value(t, e4.code, "INVALID_MENU")
}

// A malformed accelerator fails clearly with UNSUPPORTED_ACCELERATOR; supported forms pass.
@(test)
menu_validate_accelerators :: proc(t: ^testing.T) {
	bad := Menu{items = {{id = "a", label = "A", kind = .Action, accelerator = "Ctrl+"}}}
	e1, is1 := validate_menu(bad).?
	testing.expect(t, is1)
	testing.expect_value(t, e1.code, "UNSUPPORTED_ACCELERATOR")

	unknown_mod := Menu{items = {{id = "a", label = "A", kind = .Action, accelerator = "Hyper+K"}}}
	e2, is2 := validate_menu(unknown_mod).?
	testing.expect(t, is2)
	testing.expect_value(t, e2.code, "UNSUPPORTED_ACCELERATOR")

	good := Menu{items = {{id = "a", label = "A", kind = .Action, accelerator = "Ctrl+Shift+Q"}, {id = "b", label = "B", kind = .Action, accelerator = "F5"}}}
	testing.expect(t, validate_menu(good) == nil)
}

// install_menu stores and indexes a valid menu on a (headless) window; a malformed tree is rejected
// before any state is stored.
@(test)
menu_install_stores_and_indexes :: proc(t: ^testing.T) {
	app := new_menu_test_app()
	defer window_registry_free(&app)
	defer menu_registry_free(&app)
	register_headless_window(&app, "main")

	testing.expect(t, install_menu(&app, "main", .Application_Menu, sample_menu()) == nil)
	installed, had := app.menus["main"]
	testing.expect(t, had)
	testing.expect_value(t, installed.source, Menu_Source.Application_Menu)
	// Every non-separator item is indexed (file, file:open, file:quit, view:sidebar); the anonymous
	// separator is not.
	testing.expect_value(t, len(installed.index), 4)
	_, has_open := installed.index["file:open"]
	testing.expect(t, has_open)
	_, has_sep := installed.index["sep"]
	testing.expect(t, !has_sep)

	// A malformed tree leaves the stored menu untouched.
	bad := install_menu(&app, "main", .Application_Menu, Menu{items = {{label = "x", kind = .Action}}})
	_, is_err := bad.?
	testing.expect(t, is_err)
	still, _ := app.menus["main"]
	testing.expect_value(t, len(still.index), 4)
}

// install_menu on a window that does not exist fails with MENU_OPERATION_FAILED (nothing to host
// the menu), and stores nothing.
@(test)
menu_install_rejects_unknown_window :: proc(t: ^testing.T) {
	app := new_menu_test_app()
	defer window_registry_free(&app)
	defer menu_registry_free(&app)

	err, is_err := install_menu(&app, "ghost", .Window_Menu, sample_menu()).?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "MENU_OPERATION_FAILED")
	testing.expect_value(t, len(app.menus), 0)
}

// Re-installing a window's menu replaces the previous one (exactly one menu per window).
@(test)
menu_install_replaces :: proc(t: ^testing.T) {
	app := new_menu_test_app()
	defer window_registry_free(&app)
	defer menu_registry_free(&app)
	register_headless_window(&app, "main")

	install_menu(&app, "main", .Application_Menu, sample_menu())
	install_menu(&app, "main", .Window_Menu, Menu{items = {{id = "only", label = "Only", kind = .Action}}})

	testing.expect_value(t, len(app.menus), 1)
	installed := app.menus["main"]
	testing.expect_value(t, installed.source, Menu_Source.Window_Menu)
	testing.expect_value(t, len(installed.index), 1)
}

// setItemEnabled / setItemChecked / setItemLabel update the stored model in place.
@(test)
menu_set_item_updates_state :: proc(t: ^testing.T) {
	app := new_menu_test_app()
	defer window_registry_free(&app)
	defer menu_registry_free(&app)
	register_headless_window(&app, "main")
	install_menu(&app, "main", .Application_Menu, sample_menu())

	testing.expect(t, set_menu_item(&app, "file:open", .Enabled, false, "") == nil)
	testing.expect(t, set_menu_item(&app, "view:sidebar", .Checked, false, "") == nil)
	testing.expect(t, set_menu_item(&app, "file:quit", .Label, false, "Exit") == nil)

	idx := app.menus["main"].index
	testing.expect_value(t, idx["file:open"].enabled, false)
	testing.expect_value(t, idx["view:sidebar"].checked, false)
	testing.expect_value(t, idx["file:quit"].label, "Exit")
}

// An unknown item id is MENU_ITEM_NOT_FOUND; mutating with no menu installed at all is
// MENU_NOT_FOUND.
@(test)
menu_set_item_unknown_id :: proc(t: ^testing.T) {
	app := new_menu_test_app()
	defer window_registry_free(&app)
	defer menu_registry_free(&app)

	e0, is0 := set_menu_item(&app, "whatever", .Enabled, true, "").?
	testing.expect(t, is0)
	testing.expect_value(t, e0.code, "MENU_NOT_FOUND")

	register_headless_window(&app, "main")
	install_menu(&app, "main", .Application_Menu, sample_menu())
	e1, is1 := set_menu_item(&app, "nope", .Enabled, true, "").?
	testing.expect(t, is1)
	testing.expect_value(t, e1.code, "MENU_ITEM_NOT_FOUND")
}

// Menu mutation during shutdown fails (prompt §14): once the app is >= Stopping, install and
// setItem* both return RUNTIME_SHUTTING_DOWN.
@(test)
menu_mutation_denied_during_shutdown :: proc(t: ^testing.T) {
	app := new_menu_test_app()
	defer window_registry_free(&app)
	defer menu_registry_free(&app)
	register_headless_window(&app, "main")
	install_menu(&app, "main", .Application_Menu, sample_menu())

	app.state = .Stopping
	ei, is_i := install_menu(&app, "main", .Window_Menu, sample_menu()).?
	testing.expect(t, is_i)
	testing.expect_value(t, ei.code, "RUNTIME_SHUTTING_DOWN")

	es, is_s := set_menu_item(&app, "file:open", .Enabled, false, "").?
	testing.expect(t, is_s)
	testing.expect_value(t, es.code, "RUNTIME_SHUTTING_DOWN")
}

// The menu source and kind wire strings match the TS contract (prompt §13).
@(test)
menu_wire_strings :: proc(t: ^testing.T) {
	testing.expect_value(t, menu_source_string(.Application_Menu), "application-menu")
	testing.expect_value(t, menu_source_string(.Window_Menu), "window-menu")
	testing.expect_value(t, menu_source_string(.Tray_Menu), "tray-menu")
	testing.expect_value(t, menu_kind_string(.Action), "action")
	testing.expect_value(t, menu_kind_string(.Separator), "separator")
	testing.expect_value(t, menu_kind_string(.Checkbox), "checkbox")
	testing.expect_value(t, menu_kind_string(.Submenu), "submenu")
}
