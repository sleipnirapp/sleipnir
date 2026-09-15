package webview

// Darwin native-menu backend — honest-unavailable stub (0.5.0 macOS port, ticket 01 prefactor).
// Satisfies the set_window_menu seam that menu_linux.odin implements against GtkMenuBar, so the runtime
// compiles and links on macOS while the native-menus capability degrades honestly (its
// Platform_Support.macos stays below .Tested). Ticket 11 replaces this with a global NSMenu main-menu-bar
// builder and flips the capability to tested.

// Install (or replace) the window's menu. No-op stub on macOS: returns false so the runtime records that
// no native menu was installed. macOS menus live in a single global NSMenu main menu bar rather than
// packed inside the window (the UX model ticket 11 reconciles), so the eventual Darwin implementation
// will not be a per-window reparent like GTK's.
set_window_menu :: proc(inst: Instance, nodes: []Menu_Node, cb: Menu_Activate_Callback, user_data: rawptr) -> bool {
	return false
}
