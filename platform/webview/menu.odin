package webview

// Shared native-menu seam types (0.4.0 ticket 10; macOS port ticket 01). The runtime hands the platform
// backend a plain Menu_Node tree and a C activation callback — no runtime or toolkit type crosses the
// seam in either direction (AGENTS.md). These types are platform-neutral so the runtime builds ONE menu
// model that either backend consumes: the GTK GtkMenuBar builder (menu_linux.odin) or the Cocoa NSMenu
// builder (menu_darwin.odin, ticket 11).

import "core:c"

// The seam's plain menu node — the runtime's Menu_Item projected across the boundary with no
// runtime type. kind is the same ordinal as the runtime's Menu_Item_Kind (Action/Separator/
// Checkbox/Submenu), passed as an int so the platform-private detail never leaks back.
Menu_Kind :: enum c.int {
	Action    = 0,
	Separator = 1,
	Checkbox  = 2,
	Submenu   = 3,
}

Menu_Node :: struct {
	id:       string,
	label:    string,
	kind:     Menu_Kind,
	enabled:  bool,
	checked:  bool,
	children: []Menu_Node,
}

// The runtime callback fired (on the UI/loop thread) when a menu item is activated. `item_id` is
// the clicked item's id; `user_data` is the pointer the runtime handed to set_window_menu. The
// runtime re-establishes its own Odin context and emits the typed activation event.
Menu_Activate_Callback :: #type proc "c" (item_id: cstring, user_data: rawptr)
