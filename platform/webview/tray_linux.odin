package webview

// Linux / GTK3 system-tray backend, behind the platform seam (0.4.0 ticket 11, prompt §15/§27).
//
// The backend is StatusNotifierItem via libayatana-appindicator3 — the spike-09-LOCKED choice. The
// Sleipnir runtime hands us plain values (an id, an icon name/path, a tooltip, and a Menu_Node tree);
// no GTK or AppIndicator type crosses the seam (AGENTS.md runtime/platform separation). A tray is an
// AppIndicator*; its menu is an ordinary GtkMenu built by the SAME build_menu_shell machinery as the
// in-window menubar (menu.odin) — the spike proved app_indicator_set_menu serialises that GtkMenu
// over com.canonical.dbusmenu with no hand-written D-Bus, and that item activations arrive on the
// GTK UI thread with no marshalling (spike 09 checklist #3/#4).
//
// Availability (spike 09 checklist #6, the part the spike could NOT test because a host was present):
// a tray icon only shows where a StatusNotifier host runs. tray_available() asks the session bus
// whether org.kde.StatusNotifierWatcher has an owner; the runtime uses it to surface TRAY_UNAVAILABLE
// and show no fake tray, rather than creating an indicator nothing will render (prompt §15 "unsupported
// DEs fail clearly / degrade honestly"). The positive path is exercised on any host-present desktop;
// the negative branch is "compiles but not runtime-tested" this release (no host-less machine here).
//
// Deprecation (spike 09 caveat): the GTK3 Ayatana variant emits a deprecation warning steering new
// code to libayatana-appindicator-glib, which drops the "hand it a GtkMenu" convenience. The whole
// GTK3 stack Sleipnir targets is in maintenance mode, so staying on this variant for 0.4.0-alpha is
// consistent, not a new risk.
//
// These symbols ride a new pkg-config link line (ayatana-appindicator3-0.1) added to the Makefile
// alongside WebKit/GTK; gtk-3/gobject/glib/gio are already linked (WebKit transitively). The GObject
// symbols are ordinary C calls, mechanically identical to the GTK bindings already in bindings.odin.

import "core:c"

// The tray backend libraries. libayatana-appindicator3 provides the AppIndicator; gio/glib provide
// the session-bus availability probe. `foreign import` names are file-scoped, so gio/glib are
// re-imported here to declare the symbols this file needs (the linker resolves the one shared .so).
foreign import appindicator "system:ayatana-appindicator3"
foreign import tray_gio "system:gio-2.0"
foreign import tray_glib "system:glib-2.0"

// AppIndicatorCategory / AppIndicatorStatus enum values (app-indicator.h). A tray icon is an
// application-status indicator; ACTIVE shows it, PASSIVE hides it.
@(private)
APP_INDICATOR_CATEGORY_APPLICATION_STATUS :: c.int(0)
@(private)
APP_INDICATOR_STATUS_PASSIVE :: c.int(0)
@(private)
APP_INDICATOR_STATUS_ACTIVE :: c.int(1)

// GBusType G_BUS_TYPE_SESSION and GDBusCallFlags G_DBUS_CALL_FLAGS_NONE, for the availability probe.
@(private)
G_BUS_TYPE_SESSION :: c.int(2)
@(private)
G_DBUS_CALL_FLAGS_NONE :: c.int(0)

// The AppIndicator C API this backend uses (spike 09 §5 — the exact set the spike proved). Opaque
// AppIndicator*/GtkMenu* stay rawptr so no library type leaks across the seam.
@(default_calling_convention = "c")
foreign appindicator {
	app_indicator_new :: proc(id: cstring, icon_name: cstring, category: c.int) -> rawptr ---
	app_indicator_set_status :: proc(self: rawptr, status: c.int) ---
	app_indicator_set_menu :: proc(self: rawptr, menu: rawptr) ---
	app_indicator_set_icon_full :: proc(self: rawptr, icon_name: cstring, icon_desc: cstring) ---
	app_indicator_set_title :: proc(self: rawptr, title: cstring) ---
}

// The GDBus session-bus probe used by tray_available. Non-variadic throughout: the (s) parameter for
// GetNameOwner is built with g_variant_new_string + g_variant_new_tuple rather than a format string.
@(default_calling_convention = "c")
foreign tray_gio {
	g_bus_get_sync :: proc(bus_type: c.int, cancellable: rawptr, error: ^rawptr) -> rawptr ---
	g_dbus_connection_call_sync :: proc(connection: rawptr, bus_name: cstring, object_path: cstring, interface_name: cstring, method_name: cstring, parameters: rawptr, reply_type: rawptr, flags: c.int, timeout_msec: c.int, cancellable: rawptr, error: ^rawptr) -> rawptr ---
}

@(default_calling_convention = "c")
foreign tray_glib {
	g_variant_new_string :: proc(str: cstring) -> rawptr ---
	g_variant_new_tuple :: proc(children: ^rawptr, n_children: c.size_t) -> rawptr ---
	g_variant_unref :: proc(value: rawptr) ---
}

// Tray_Handle — the opaque native tray handle the runtime holds — is defined platform-neutrally in
// tray.odin (an AppIndicator* here; an NSStatusItem* under the Darwin backend). g_object_unref
// (bindings_linux.odin) tears this backend's handle down.

// Whether a StatusNotifier host is present on this desktop, so a tray icon would actually be shown
// (spike 09 checklist #6). Asks the session bus whether org.kde.StatusNotifierWatcher has an owner —
// the watcher an AppIndicator registers with; no owner means no host (stock GNOME without the
// appindicator extension, a plain X session without a tray, etc.). Any failure to reach the bus is
// treated as "unavailable" so the runtime degrades honestly rather than showing a tray nothing
// renders. Returns true on any host-present desktop (the tested path); the false branch is
// "compiles but not runtime-tested" (no host-less machine this release).
tray_available :: proc() -> bool {
	err: rawptr
	conn := g_bus_get_sync(G_BUS_TYPE_SESSION, nil, &err)
	if conn == nil {
		if err != nil {
			g_error_free(err)
		}
		return false
	}
	defer g_object_unref(conn)

	name := g_variant_new_string("org.kde.StatusNotifierWatcher")
	children := [1]rawptr{name}
	params := g_variant_new_tuple(&children[0], 1)
	call_err: rawptr
	result := g_dbus_connection_call_sync(
		conn,
		"org.freedesktop.DBus",
		"/org/freedesktop/DBus",
		"org.freedesktop.DBus",
		"GetNameOwner",
		params, // consumes the floating (s) tuple ref
		nil,
		G_DBUS_CALL_FLAGS_NONE,
		-1,
		nil,
		&call_err,
	)
	if result == nil {
		// GetNameOwner returns a D-Bus error when the name is unowned: no host.
		if call_err != nil {
			g_error_free(call_err)
		}
		return false
	}
	g_variant_unref(result)
	return true
}

// Create the native tray indicator with an initial icon and tooltip (the SNI a11y title). Returns
// nil when the indicator cannot be created. Starts PASSIVE (hidden); the runtime applies the
// configured visibility via tray_set_visible after mounting the menu. UI-thread-only, like every
// window/menu op.
tray_create :: proc(id: string, icon: string, tooltip: string) -> Tray_Handle {
	ind := app_indicator_new(temp_cstring(id), temp_cstring(icon), APP_INDICATOR_CATEGORY_APPLICATION_STATUS)
	if ind == nil {
		return nil
	}
	app_indicator_set_status(ind, APP_INDICATOR_STATUS_PASSIVE)
	app_indicator_set_title(ind, temp_cstring(tooltip))
	return Tray_Handle(ind)
}

// Replace the tray icon (an icon-theme name or an absolute file path). No-op on a nil handle.
tray_set_icon :: proc(handle: Tray_Handle, icon: string) {
	if handle == nil {
		return
	}
	app_indicator_set_icon_full(rawptr(handle), temp_cstring(icon), temp_cstring(""))
}

// Replace the tray tooltip (the SNI accessible title — the closest dependable equivalent of a hover
// tooltip on StatusNotifierItem). No-op on a nil handle.
tray_set_tooltip :: proc(handle: Tray_Handle, tooltip: string) {
	if handle == nil {
		return
	}
	app_indicator_set_title(rawptr(handle), temp_cstring(tooltip))
}

// Show or hide the tray by flipping the SNI status (ACTIVE / PASSIVE). No-op on a nil handle.
tray_set_visible :: proc(handle: Tray_Handle, visible: bool) {
	if handle == nil {
		return
	}
	app_indicator_set_status(rawptr(handle), visible ? APP_INDICATOR_STATUS_ACTIVE : APP_INDICATOR_STATUS_PASSIVE)
}

// (Re)build the tray's GtkMenu from `nodes` and attach it, wiring every leaf's activate to
// `cb(item_id, user_data)` — the same build_menu_shell used for the in-window menubar (menu.odin),
// so a tray action behaves exactly like a menu action (it emits the typed event, source "tray-menu").
// app_indicator_set_menu takes ownership of the GtkMenu and releases any previous one, so a rebuild
// is a plain re-attach. No-op on a nil handle.
tray_set_menu :: proc(handle: Tray_Handle, nodes: []Menu_Node, cb: Menu_Activate_Callback, user_data: rawptr) {
	if handle == nil {
		return
	}
	menu := gtk_menu_new()
	build_menu_shell(menu, nodes, cb, user_data)
	gtk_widget_show_all(menu)
	app_indicator_set_menu(rawptr(handle), menu)
}

// Destroy the native tray: drop our reference to the AppIndicator, which removes the icon and, in its
// dispose, releases the attached GtkMenu (whose per-leaf activation bindings free themselves via
// their destroy-notify). No-op on a nil handle. After this the runtime frees its own tray-menu
// activation binding — the indicator (and thus the menu) is already gone, so no late activation can
// dereference it.
tray_destroy :: proc(handle: Tray_Handle) {
	if handle == nil {
		return
	}
	g_object_unref(rawptr(handle))
}
