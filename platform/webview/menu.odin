package webview

// Linux / GTK3 native menu backend, behind the platform seam (0.4.0 ticket 10, prompt §12/§29).
//
// The Sleipnir runtime hands us a plain Menu_Node tree — no GTK type crosses the seam in either
// direction (AGENTS.md runtime/platform separation) — and we build a GtkMenuBar packed above the
// window's WebView (research/spike 09: the one dependable menu surface on GTK3 + Wayland). Each
// leaf's GtkMenuItem::activate is wired to the runtime's callback, carrying the item's id; those
// activations already arrive on the GTK UI thread (spike 09 checklist #4), so no marshalling is
// needed here. The same GtkMenu-building machinery (build_menu_shell) is what ticket 11 will hand
// to app_indicator_set_menu for the tray.
//
// Native lifetime is owned entirely by this seam and by GTK's parent-owns-children rule: the
// menubar is a child of the window, so destroying the window frees it; the runtime never destroys a
// native menu. Re-installing a window's menu calls set_window_menu again, which swaps the menubar
// in place (finding its own vbox via GObject data), destroying the previous one — and with it every
// per-leaf binding via its destroy-notify. So there is no cross-boundary free and no double-free.
//
// These ride the same gtk-3 pkg-config link line as the window ops in bindings.odin (WebKit
// transitively pulls in GTK3), so no extra link flag is needed. The GTK/GObject symbols are
// ordinary C calls, mechanically identical to the show/hide/present bindings already there.
//
// Runtime-test status (AGENTS.md platform states): the GtkMenu builder + activate wiring is the
// spike-09-proven machinery and compiles + links here; the in-window menubar reparent below is
// "compiles but not runtime-tested" this release — its first human-confirmed on-screen render comes
// with the tray (ticket 11) and the Tray Monitor reference app (ticket 14).

import "base:runtime"
import "core:c"
import "core:strings"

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

// The GTK3 + GObject libraries this file binds against. `foreign import` names are file-scoped, so
// they are re-imported here even though bindings.odin imports the same libraries; the linker
// resolves the one shared .so. No new link flag — GTK3/GObject already ride the WebKit pkg-config
// line (bindings.odin).
foreign import gtk "system:gtk-3"
foreign import gobject "system:gobject-2.0"

// Additional GTK3 symbols the menu backend needs, alongside the window ops already imported from
// `system:gtk-3` in bindings.odin. Menu widgets are GtkWidget*/GtkMenuShell*/GtkMenuItem* — kept as
// opaque rawptr so no GTK type crosses the seam.
@(default_calling_convention = "c")
foreign gtk {
	gtk_menu_bar_new :: proc() -> rawptr ---
	gtk_menu_new :: proc() -> rawptr ---
	gtk_menu_item_new_with_label :: proc(label: cstring) -> rawptr ---
	gtk_check_menu_item_new_with_label :: proc(label: cstring) -> rawptr ---
	gtk_check_menu_item_set_active :: proc(check_menu_item: rawptr, is_active: c.int) ---
	gtk_separator_menu_item_new :: proc() -> rawptr ---
	gtk_menu_item_set_submenu :: proc(menu_item: rawptr, submenu: rawptr) ---
	gtk_menu_shell_append :: proc(menu_shell: rawptr, child: rawptr) ---
	gtk_widget_set_sensitive :: proc(widget: rawptr, sensitive: c.int) ---
	gtk_widget_show_all :: proc(widget: rawptr) ---
	gtk_widget_destroy :: proc(widget: rawptr) ---
	gtk_container_add :: proc(container: rawptr, widget: rawptr) ---
	gtk_container_remove :: proc(container: rawptr, widget: rawptr) ---
	gtk_bin_get_child :: proc(bin: rawptr) -> rawptr ---
	gtk_box_new :: proc(orientation: c.int, spacing: c.int) -> rawptr ---
	gtk_box_pack_start :: proc(box: rawptr, child: rawptr, expand: c.int, fill: c.int, padding: c.uint) ---
	gtk_box_reorder_child :: proc(box: rawptr, child: rawptr, position: c.int) ---
}

// GObject data/ref helpers, bound against the gobject import from bindings.odin (same package). Used
// to tag our vbox so a rebuild can find it, and to keep the WebView alive across the reparent.
@(default_calling_convention = "c")
foreign gobject {
	g_object_set_data :: proc(obj: rawptr, key: cstring, data: rawptr) ---
	g_object_get_data :: proc(obj: rawptr, key: cstring) -> rawptr ---
	g_object_ref :: proc(obj: rawptr) -> rawptr ---
}

// GObject signal-connect re-aliased with the activate handler's own signature. The gobject binding
// in bindings.odin types its c_handler for the window "delete-event" signal; a menu item's
// "activate" handler has a different shape (no GdkEvent*, no return), so we bind the SAME C symbol
// under a second Odin name with the right callback type rather than cast across signatures.
@(default_calling_convention = "c")
foreign gobject {
	@(link_name = "g_signal_connect_data")
	signal_connect_activate :: proc(instance: rawptr, detailed_signal: cstring, c_handler: Activate_Callback, data: rawptr, destroy_data: Closure_Notify, connect_flags: c.int) -> c.ulong ---
}

// GtkOrientation GTK_ORIENTATION_VERTICAL (1) — the box that stacks the menubar above the WebView.
@(private)
GTK_ORIENTATION_VERTICAL :: c.int(1)

// GObject-data keys: mark the vbox we insert, and remember the menubar currently in it so a rebuild
// removes exactly that widget. Both are set on our own vbox, so they never collide with anything.
@(private)
MENU_HOST_KEY :: cstring("sleipnir-menu-host")
@(private)
MENU_BAR_KEY :: cstring("sleipnir-menu-bar")

// The GtkMenuItem::activate handler signature: void(GtkMenuItem*, gpointer).
@(private)
Activate_Callback :: #type proc "c" (item: rawptr, user_data: rawptr)

// Per-leaf activation binding, heap-owned (default context, like Close_Binding in bindings.odin)
// and freed by leaf_binding_free when the menu item is destroyed. Bundles the runtime callback, its
// user_data, and the item's own id cstring across the C signal boundary.
@(private)
Leaf_Binding :: struct {
	callback:  Menu_Activate_Callback,
	user_data: rawptr,
	item_id:   cstring,
}

// Build (or rebuild) an in-window GtkMenuBar from `nodes` and pack it above the WebView of `inst`,
// wiring every leaf's activate to `cb(item_id, user_data)`. Idempotent per window: the first call
// reparents the WebView under a fresh vbox with the menubar on top; a later call finds that vbox
// (tagged with MENU_HOST_KEY), destroys the previous menubar (freeing its per-leaf bindings via
// their destroy-notify) and installs the new one. Returns false when the window handle is
// unavailable. UI-thread-only, like every other window operation.
set_window_menu :: proc(inst: Instance, nodes: []Menu_Node, cb: Menu_Activate_Callback, user_data: rawptr) -> bool {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return false
	}
	menubar := gtk_menu_bar_new()
	build_menu_shell(menubar, nodes, cb, user_data)

	child := gtk_bin_get_child(win)
	if child != nil && g_object_get_data(child, MENU_HOST_KEY) != nil {
		// Rebuild: `child` is our vbox. Destroy the old menubar (its leaf bindings free themselves)
		// and pack the new one at the top.
		vbox := child
		if old := g_object_get_data(vbox, MENU_BAR_KEY); old != nil {
			gtk_widget_destroy(old)
		}
		gtk_box_pack_start(vbox, menubar, 0, 0, 0)
		gtk_box_reorder_child(vbox, menubar, 0)
		g_object_set_data(vbox, MENU_BAR_KEY, menubar)
	} else {
		// First mount: wrap the WebView under a new vbox with the menubar above it.
		vbox := gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)
		g_object_set_data(vbox, MENU_HOST_KEY, vbox) // non-null marker: "this vbox is ours"
		gtk_box_pack_start(vbox, menubar, 0, 0, 0)
		if child != nil {
			g_object_ref(child) // keep the WebView alive across the container swap
			gtk_container_remove(win, child)
			gtk_box_pack_start(vbox, child, 1, 1, 0) // WebView expands to fill below the bar
			g_object_unref(child)
		}
		g_object_set_data(vbox, MENU_BAR_KEY, menubar)
		gtk_container_add(win, vbox)
	}
	gtk_widget_show_all(win)
	return true
}

// Populate a GtkMenuShell (a menubar or a submenu) from `nodes`. Recursive: a Submenu builds a
// child GtkMenu and attaches it; an Action/Checkbox becomes a (check) menu item wired to `cb`; a
// Separator becomes a divider. Shared by set_window_menu and (later) the tray menu — the only
// difference between the two surfaces is the root shell type.
@(private)
build_menu_shell :: proc(shell: rawptr, nodes: []Menu_Node, cb: Menu_Activate_Callback, user_data: rawptr) {
	for node in nodes {
		switch node.kind {
		case .Separator:
			gtk_menu_shell_append(shell, gtk_separator_menu_item_new())
		case .Submenu:
			item := gtk_menu_item_new_with_label(temp_cstring(node.label))
			submenu := gtk_menu_new()
			build_menu_shell(submenu, node.children, cb, user_data)
			gtk_menu_item_set_submenu(item, submenu)
			gtk_widget_set_sensitive(item, node.enabled ? 1 : 0)
			gtk_menu_shell_append(shell, item)
		case .Checkbox:
			item := gtk_check_menu_item_new_with_label(temp_cstring(node.label))
			gtk_check_menu_item_set_active(item, node.checked ? 1 : 0)
			gtk_widget_set_sensitive(item, node.enabled ? 1 : 0)
			connect_activate(item, node.id, cb, user_data)
			gtk_menu_shell_append(shell, item)
		case .Action:
			item := gtk_menu_item_new_with_label(temp_cstring(node.label))
			gtk_widget_set_sensitive(item, node.enabled ? 1 : 0)
			connect_activate(item, node.id, cb, user_data)
			gtk_menu_shell_append(shell, item)
		}
	}
}

// Connect a leaf item's activate signal to the runtime callback, bundling the callback, its
// user_data, and the item id in a heap Leaf_Binding freed when the item is destroyed. Mirrors the
// on_close_request binding pattern (bindings.odin).
@(private)
connect_activate :: proc(item: rawptr, id: string, cb: Menu_Activate_Callback, user_data: rawptr) {
	b := new(Leaf_Binding)
	b.callback = cb
	b.user_data = user_data
	b.item_id = strings.clone_to_cstring(id)
	signal_connect_activate(item, "activate", activate_handler, b, leaf_binding_free, 0)
}

// Runs on the run-loop thread when a menu item is activated. Forwards to the runtime callback with
// the item id; the runtime re-establishes its own context and emits the typed event. No allocation.
@(private)
activate_handler :: proc "c" (item: rawptr, user_data: rawptr) {
	b := (^Leaf_Binding)(user_data)
	b.callback(b.item_id, b.user_data)
}

// Free a Leaf_Binding when GLib disconnects the handler (menu item destroyed). Re-establishes an
// Odin context with the default heap allocator connect_activate allocated against, mirroring
// close_binding_free.
@(private)
leaf_binding_free :: proc "c" (data: rawptr, closure: rawptr) {
	context = runtime.default_context()
	b := (^Leaf_Binding)(data)
	delete(b.item_id)
	free(b)
}
