package webview

// Darwin native-menu backend (0.5.0 macOS port, ticket 11). Implements set_window_menu against a global
// NSMenu main menu bar, replacing the in-window GtkMenuBar path.
//
// Global-menu UX model (the decision this ticket makes, documented in docs/platform-support.md): unlike
// Linux, where a GtkMenuBar is packed inside each window, macOS shows ONE menu bar owned by the application
// (NSApp.mainMenu). So set_window_menu installs the app's global main menu from the window's menu model;
// the window association is nominal (macOS renders the active app's single bar). For the typical
// single-window Sleipnir app this is exactly right; a multi-window app's bar reflects the last window that
// set it. The runtime's menu model and its activation contract are otherwise unchanged — the same
// Menu_Node tree and the same activation callback route, so a click emits sleipnir:menu:activated exactly
// as on Linux.
//
// Binding approach (ticket 03 pattern): Odin's Foundation binds NSMenu/NSMenuItem/NSApplication richly;
// activation uses Odin's MenuItem_registerActionCallback (one selector added to NSObject) with the clicked
// item recovered via its representedObject (the Sleipnir item id as an NSString), so no per-item target
// object or map is needed. Menus set autoenablesItems=NO so the node's own enabled flag is honoured.
// UI-thread-only, like every other window/menu op.

import NS "core:sys/darwin/Foundation"
import "base:runtime"
import "base:intrinsics"
import "core:strings"

// The action selector shared by every activatable item (registered once on NSObject), and whether it has
// been registered yet. The active menu's runtime callback + user_data — macOS has ONE global menu bar, so a
// single current binding is exact (UI-thread-only, like the window registries).
@(private)
menu_action_sel: NS.SEL
@(private)
menu_action_ready: bool
@(private)
current_menu_cb: Menu_Activate_Callback
@(private)
current_menu_ud: rawptr

// NSControlStateValue: on = 1, off = 0 (a checked item shows its checkmark).
@(private)
NS_CONTROL_STATE_ON :: NS.Integer(1)
@(private)
NS_CONTROL_STATE_OFF :: NS.Integer(0)

// Install (or replace) the application's global main menu from `nodes`. The `inst` window handle is not
// used (the menu is app-global on macOS); it is accepted to keep the seam signature identical to GTK.
// Returns true once the main menu is set. UI-thread-only.
set_window_menu :: proc(inst: Instance, nodes: []Menu_Node, cb: Menu_Activate_Callback, user_data: rawptr) -> bool {
	ensure_menu_action()
	current_menu_cb = cb
	current_menu_ud = user_data

	root := NS.Menu_init(NS.Menu_alloc())
	// Honour each node's enabled flag ourselves rather than AppKit's automatic enabling.
	intrinsics.objc_send(nil, root, "setAutoenablesItems:", NS.BOOL(false))
	build_menu_into(root, nodes, menu_action_sel)

	app := NS.Application_sharedApplication()
	NS.Application_setMainMenu(app, root) // retains root (and releases the previous main menu)
	intrinsics.objc_send(nil, root, "release") // drop our +1 from alloc; NSApp now owns it
	return true
}

// Build `nodes` into `menu`, recursing into submenus. Mirrors the GTK build_menu_shell: separators,
// submenus (a titled item carrying a child NSMenu), and activatable leaves (action/checkbox) whose
// activation is wired to `action_sel` and whose id rides in representedObject. `action_sel` is a parameter
// so the SAME builder serves both the global main menu (menu_action_sel → the window menu callback) and the
// tray menu (tray_action_sel → the tray callback), rather than duplicating the tree walk (tray_darwin.odin).
@(private)
build_menu_into :: proc(menu: ^NS.Menu, nodes: []Menu_Node, action_sel: NS.SEL) {
	for node in nodes {
		switch node.kind {
		case .Separator:
			// separatorItem is an autoreleased class-method item — addItem retains it; we own no +1.
			NS.Menu_addItem(menu, NS.MenuItem_separatorItem())
		case .Submenu:
			item := make_menu_item(node, false, action_sel)
			subtitle := ns_menu_string(node.label)
			sub := NS.Menu_initWithTitle(NS.Menu_alloc(), subtitle)
			intrinsics.objc_send(nil, subtitle, "release") // initWithTitle: copies it
			intrinsics.objc_send(nil, sub, "setAutoenablesItems:", NS.BOOL(false))
			build_menu_into(sub, node.children, action_sel)
			NS.MenuItem_setSubmenu(item, sub)
			intrinsics.objc_send(nil, sub, "release") // the item now owns the submenu
			NS.Menu_addItem(menu, item)
			intrinsics.objc_send(nil, item, "release") // the menu now owns the item
		case .Action, .Checkbox:
			item := make_menu_item(node, true, action_sel)
			NS.Menu_addItem(menu, item)
			intrinsics.objc_send(nil, item, "release") // the menu now owns the item
		}
	}
}

// Create an NSMenuItem for a node. Activatable items (with_action) carry `action_sel` and their Sleipnir id
// in representedObject (an owned NSString the item retains); a checkbox also gets its on/off state. Submenu
// parents pass with_action=false (their submenu, not an action, does the work).
@(private)
make_menu_item :: proc(node: Menu_Node, with_action: bool, action_sel: NS.SEL) -> ^NS.MenuItem {
	title := ns_menu_string(node.label)
	defer intrinsics.objc_send(nil, title, "release") // initWithTitle: copies it
	empty := NS.AT("")
	item := NS.MenuItem_alloc()
	if with_action {
		item = NS.MenuItem_initWithTitle(item, title, action_sel, empty)
		rep := ns_menu_string(node.id)
		NS.MenuItem_setRepresentedObject(item, rep)
		intrinsics.objc_send(nil, rep, "release") // the item retains it
	} else {
		item = NS.MenuItem_initWithTitle(item, title, nil, empty)
	}
	NS.MenuItem_setEnabled(item, node.enabled)
	if node.kind == .Checkbox {
		intrinsics.objc_send(nil, item, "setState:", node.checked ? NS_CONTROL_STATE_ON : NS_CONTROL_STATE_OFF)
	}
	return item
}

// Register the shared menu-activation selector once (added to NSObject, so a nil-target item's action
// resolves up the responder chain to NSApp).
@(private)
ensure_menu_action :: proc() {
	if menu_action_ready {
		return
	}
	menu_action_sel = NS.MenuItem_registerActionCallback("sleipnirMenuActivate", on_menu_action)
	menu_action_ready = true
}

// Runs on the UI thread when a menu item is clicked. Recovers the Sleipnir item id from the sender's
// representedObject and forwards it to the active menu callback (which emits sleipnir:menu:activated). Only
// strings cross the seam — no native handle (prompt §18/§33).
@(private)
on_menu_action :: proc "c" (unused: rawptr, name: NS.SEL, sender: ^NS.Object) {
	context = runtime.default_context()
	if current_menu_cb == nil || sender == nil {
		return
	}
	rep := NS.MenuItem_representedObject((^NS.MenuItem)(sender))
	if rep == nil {
		return
	}
	id := NS.String_odinString((^NS.String)(rep))
	current_menu_cb(strings.clone_to_cstring(id, context.temp_allocator), current_menu_ud)
}

// An owned NSString from Odin bytes for a menu title/id. Titles are consumed by initWithTitle: (which
// copies), and the id is retained by representedObject; each caller releases its +1 after handing it over.
@(private)
ns_menu_string :: proc(s: string) -> ^NS.String {
	return NS.String_initWithOdinString(NS.String_alloc(), s)
}
