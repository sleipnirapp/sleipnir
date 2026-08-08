package webview

// Linux desktop-notification backend, behind the platform seam (0.5.0 ticket 09, prompt §3/§18/§24).
//
// The backend is the freedesktop `org.freedesktop.Notifications` D-Bus interface over GDBus — chosen
// over libnotify because it needs ZERO new dependencies (gio/glib are already linked; the tray probe
// and the global-shortcut portal already use exactly this GDBus machinery) and because it exposes the
// activation signal (`ActionInvoked`) directly, which libnotify would only surface through the same
// bus anyway (ticket 09: "prefer the one with fewest new deps per 01"). The interface is a de-facto
// standard implemented by every mainstream Linux notification daemon; on the tested GNOME 50 / Wayland
// target it is served by `gnome-shell`.
//
// No D-Bus or GVariant type crosses the seam — the Sleipnir runtime hands us plain values (a summary,
// a body, a resolved icon path, a replaces-id, a silent flag) and gets back a plain server-assigned
// id; the bus connection and subscriptions stay private behind Notification_Session. Activations and
// closures arrive as C callbacks carrying only the server id (prompt §18: no arbitrary native hop —
// the runtime trampoline merely emits a typed event / forgets the id).
//
// The recipe:
//
//   g_bus_get_sync(SESSION)                     connect to the session bus (nil ⇒ unavailable)
//   GetCapabilities()                           probe the daemon is present + whether it supports
//                                               "actions" (no daemon ⇒ the call errors ⇒ unavailable)
//   subscribe ActionInvoked / NotificationClosed  both fire on the UI thread (the session-bus
//                                               GMainContext owner — no marshalling; same rule as the
//                                               tray probe and the shortcut portal)
//   Notify(...)                                 → server-assigned id (synchronous, returns promptly)
//   CloseNotification(id)                       best-effort
//
// Availability is HONEST (prompt §3 "unavailable service fails clearly", never fake success): a session
// opens ONLY when GetCapabilities succeeds against a live daemon. No daemon, no session bus, or a
// refused Notify all degrade to the runtime's NOTIFICATIONS_UNAVAILABLE / NOTIFICATION_FAILED — never a
// pretend notification.
//
// The GDBus calls are mechanically identical to the tray availability probe and the shortcut portal in
// this package: the same g_bus_get_sync / g_dbus_connection_call_sync and value-based GVariant
// construction/parsing (never the variadic format-string API), so a malformed reply is handled, never
// aborts. The a{sv}/array helpers (asv_array, empty_asv) are shared with shortcuts.odin (package-scoped).
//
// Platform state: `tested` for the runtime path (headless units drive the runtime registry through a
// fake backend); the on-screen banner + click activation are HITL-confirmed by the Native Capability
// Showcase (ticket 20), exactly as the tray render was first confirmed by the Tray Monitor.

import "core:c"
import "core:strings"

// The notification daemon's D-Bus address (freedesktop Desktop Notifications spec). Constants so the
// recipe reads at a glance.
@(private)
NOTIFY_BUS :: "org.freedesktop.Notifications"
@(private)
NOTIFY_PATH :: "/org/freedesktop/Notifications"
@(private)
NOTIFY_IFACE :: "org.freedesktop.Notifications"

// GBusType/GDBusCallFlags/GDBusSignalFlags spellings (foreign symbols are package-scoped and already
// declared with these values by shortcuts.odin/tray.odin, but the integer constants are re-declared
// here because plain constants are file-scoped).
@(private)
NOTIFY_BUS_TYPE_SESSION :: c.int(2)
@(private)
NOTIFY_CALL_FLAGS_NONE :: c.int(0)
@(private)
NOTIFY_SIGNAL_FLAGS_NONE :: c.int(0)

// The runtime-facing callbacks fired (on the UI thread) when the daemon reports an activation or a
// closure. Each receives only the server id and the user_data the runtime handed to
// notification_session_open, mirroring the shortcut activation trampoline (prompt §18 — no arbitrary
// native hop). `action_key` is deliberately NOT forwarded: any invoked action (including the implicit
// "default" body click) is a single "the user acted on this notification" activation.
Notification_Action_Callback :: proc "c" (server_id: u32, user_data: rawptr)
Notification_Closed_Callback :: proc "c" (server_id: u32, user_data: rawptr)

// The plain values that cross the seam for one Notify (prompt §18: no native handle, no D-Bus type).
// `icon` is a resolved absolute file path (an embedded asset already materialised to a temp file by the
// runtime) or "" for none; `replaces_id` is 0 for a fresh notification or a prior server id to update
// in place (the `tag` mechanism); `silent` suppresses the daemon's sound.
Notification_Payload :: struct {
	summary:     string,
	body:        string,
	icon:        string,
	replaces_id: u32,
	silent:      bool,
}

// The opaque native notification session the runtime holds. nil means "no session" (headless, no
// session bus, or no running daemon — the honest-unavailable case). Owns the bus connection reference,
// the two signal subscriptions, and the runtime callbacks.
Notification_Session :: ^Notify_Session

@(private)
Notify_Session :: struct {
	conn:             rawptr, // GDBusConnection* (session bus)
	app_name:         string, // the app_name Notify() reports (the application identifier)
	supports_actions: bool,   // the daemon advertised the "actions" capability (else activation cannot fire)
	action_cb:        Notification_Action_Callback,
	closed_cb:        Notification_Closed_Callback,
	cb_ud:            rawptr,
	action_sub:       c.uint, // g_dbus_connection_signal_subscribe id for ActionInvoked
	closed_sub:       c.uint, // g_dbus_connection_signal_subscribe id for NotificationClosed
}

// GVariant constructors this file needs that no other file in the package declares yet. (The g_variant
// getters/array/tuple/type/unref procs and the GDBus/g_bus/g_object/g_error procs are declared
// package-wide by shortcuts.odin / tray.odin / bindings.odin and reused directly — re-declaring a
// foreign proc is a redefinition error.)
foreign import notify_glib "system:glib-2.0"

@(default_calling_convention = "c")
foreign notify_glib {
	g_variant_new_uint32 :: proc(value: u32) -> rawptr ---
	g_variant_new_int32 :: proc(value: i32) -> rawptr ---
	g_variant_new_boolean :: proc(value: c.int) -> rawptr ---
}

// Open the notification session for `app_name` (the reporting application identity). Connects to the
// session bus, probes the daemon with GetCapabilities (recording whether it supports actions), and — on
// success — subscribes ActionInvoked/NotificationClosed to the runtime callbacks. Returns nil — the
// honest-unavailable outcome — on ANY failure (no bus, no daemon), so the runtime never shows a fake
// notification. UI-thread-only.
notification_session_open :: proc(
	app_name: string,
	action_cb: Notification_Action_Callback,
	closed_cb: Notification_Closed_Callback,
	user_data: rawptr,
) -> Notification_Session {
	err: rawptr
	conn := g_bus_get_sync(NOTIFY_BUS_TYPE_SESSION, nil, &err)
	if conn == nil {
		if err != nil {g_error_free(err)}
		return nil
	}
	present, supports_actions := notification_probe_daemon(conn)
	if !present {
		g_object_unref(conn)
		return nil
	}
	s := new(Notify_Session)
	s.conn = conn
	s.app_name = strings.clone(app_name)
	s.supports_actions = supports_actions
	s.action_cb = action_cb
	s.closed_cb = closed_cb
	s.cb_ud = user_data
	s.action_sub = g_dbus_connection_signal_subscribe(
		conn, NOTIFY_BUS, NOTIFY_IFACE, "ActionInvoked", NOTIFY_PATH, nil,
		NOTIFY_SIGNAL_FLAGS_NONE, rawptr(on_action_invoked), s, nil,
	)
	s.closed_sub = g_dbus_connection_signal_subscribe(
		conn, NOTIFY_BUS, NOTIFY_IFACE, "NotificationClosed", NOTIFY_PATH, nil,
		NOTIFY_SIGNAL_FLAGS_NONE, rawptr(on_notification_closed), s, nil,
	)
	return s
}

// Show (or update) one notification and return the daemon's server-assigned id. ok=false when the call
// was refused or the session is nil — the runtime maps that to NOTIFICATION_FAILED. When the daemon
// supports actions, a single implicit "default" action is attached so a body click fires ActionInvoked;
// where it does not, no action is attached and no activation can (falsely) fire (prompt §3 "omit
// activation honestly"). UI-thread-only.
notification_notify :: proc(session: Notification_Session, payload: Notification_Payload) -> (server_id: u32, ok: bool) {
	if session == nil {
		return 0, false
	}

	// actions `as`: ["default", "Open"] when the daemon supports actions (key then human label), else
	// empty. "default" is the freedesktop key a plain body click invokes.
	act_type := g_variant_type_new("s")
	actions: rawptr
	if session.supports_actions {
		act_children := [2]rawptr{g_variant_new_string(temp_cstring("default")), g_variant_new_string(temp_cstring("Open"))}
		actions = g_variant_new_array(act_type, &act_children[0], 2)
	} else {
		actions = g_variant_new_array(act_type, nil, 0)
	}
	g_variant_type_free(act_type)

	// hints `a{sv}`: only "suppress-sound" when silent; otherwise an empty dict.
	hints: rawptr
	if payload.silent {
		entries := [1]rawptr{asv_bool_entry("suppress-sound", true)}
		hints = asv_array(entries[:])
	} else {
		hints = empty_asv()
	}

	// Notify(app_name s, replaces_id u, app_icon s, summary s, body s, actions as, hints a{sv}, timeout i)
	children := [8]rawptr {
		g_variant_new_string(temp_cstring(session.app_name)),
		g_variant_new_uint32(payload.replaces_id),
		g_variant_new_string(temp_cstring(payload.icon)),
		g_variant_new_string(temp_cstring(payload.summary)),
		g_variant_new_string(temp_cstring(payload.body)),
		actions,
		hints,
		g_variant_new_int32(i32(-1)), // expire_timeout = -1 → the daemon's default
	}
	params := g_variant_new_tuple(&children[0], 8)

	err: rawptr
	reply := g_dbus_connection_call_sync(
		session.conn, NOTIFY_BUS, NOTIFY_PATH, NOTIFY_IFACE, "Notify",
		params, nil, NOTIFY_CALL_FLAGS_NONE, -1, nil, &err,
	)
	if err != nil {
		g_error_free(err)
		return 0, false
	}
	if reply == nil {
		return 0, false
	}
	// The reply is (u): the server id.
	id: u32 = 0
	if g_variant_n_children(reply) >= 1 {
		v := g_variant_get_child_value(reply, 0)
		if v != nil {
			id = g_variant_get_uint32(v)
			g_variant_unref(v)
		}
	}
	g_variant_unref(reply)
	return id, true
}

// Close a shown notification by its server id (best-effort). No-op on a nil session. UI-thread-only.
notification_close :: proc(session: Notification_Session, server_id: u32) {
	if session == nil {
		return
	}
	children := [1]rawptr{g_variant_new_uint32(server_id)}
	params := g_variant_new_tuple(&children[0], 1)
	err: rawptr
	r := g_dbus_connection_call_sync(
		session.conn, NOTIFY_BUS, NOTIFY_PATH, NOTIFY_IFACE, "CloseNotification",
		params, nil, NOTIFY_CALL_FLAGS_NONE, -1, nil, &err,
	)
	if err != nil {
		g_error_free(err)
	} else if r != nil {
		g_variant_unref(r)
	}
}

// Close the session: unsubscribe both signals, drop the bus connection reference, free the Odin memory.
// The daemon needs no explicit teardown (a shown notification lives until dismissed/expired; those are
// the user's, not ours to reclaim). No-op on a nil session. UI-thread-only.
notification_session_close :: proc(session: Notification_Session) {
	if session == nil {
		return
	}
	if session.action_sub != 0 {
		g_dbus_connection_signal_unsubscribe(session.conn, session.action_sub)
	}
	if session.closed_sub != 0 {
		g_dbus_connection_signal_unsubscribe(session.conn, session.closed_sub)
	}
	if session.conn != nil {
		g_object_unref(session.conn)
	}
	delete(session.app_name)
	free(session)
}

// --- daemon probe -------------------------------------------------------------

// GetCapabilities: returns (present, supports_actions). `present` is false when the call errors (no
// daemon owns the name) — the honest-unavailable signal. `supports_actions` is true when the returned
// `as` contains "actions" (required for a body click to fire ActionInvoked). Synchronous, value-based.
@(private)
notification_probe_daemon :: proc(conn: rawptr) -> (present: bool, supports_actions: bool) {
	err: rawptr
	reply := g_dbus_connection_call_sync(
		conn, NOTIFY_BUS, NOTIFY_PATH, NOTIFY_IFACE, "GetCapabilities",
		nil, nil, NOTIFY_CALL_FLAGS_NONE, -1, nil, &err,
	)
	if err != nil {
		g_error_free(err)
		return false, false
	}
	if reply == nil {
		return false, false
	}
	defer g_variant_unref(reply)
	// reply is (as); child 0 is the capability array.
	if g_variant_n_children(reply) < 1 {
		return true, false // a live daemon that reported no capabilities is still present
	}
	caps := g_variant_get_child_value(reply, 0)
	if caps == nil {
		return true, false
	}
	defer g_variant_unref(caps)
	n := g_variant_n_children(caps)
	for i in 0 ..< int(n) {
		item := g_variant_get_child_value(caps, c.size_t(i))
		if item == nil {
			continue
		}
		cs := g_variant_get_string(item, nil)
		if cs != nil && string(cs) == "actions" {
			supports_actions = true
		}
		g_variant_unref(item)
		if supports_actions {
			break
		}
	}
	return true, supports_actions
}

// --- C signal callbacks -------------------------------------------------------

// ActionInvoked handler: params are (u s) = (id, action_key). Forwards the id to the runtime callback
// (which maps it to a stable id and emits the typed activation event). On the UI thread, so no
// marshalling. The action_key is ignored — any action is an activation.
@(private)
on_action_invoked :: proc "c" (connection: rawptr, sender: cstring, path: cstring, iface: cstring, signal: cstring, params: rawptr, user_data: rawptr) {
	s := (^Notify_Session)(user_data)
	if s == nil || params == nil || s.action_cb == nil {
		return
	}
	if g_variant_n_children(params) < 1 {
		return
	}
	id_v := g_variant_get_child_value(params, 0)
	if id_v == nil {
		return
	}
	id := g_variant_get_uint32(id_v)
	g_variant_unref(id_v)
	s.action_cb(id, s.cb_ud)
}

// NotificationClosed handler: params are (u u) = (id, reason). Forwards the id to the runtime callback
// (which forgets the id so its maps stay bounded). On the UI thread.
@(private)
on_notification_closed :: proc "c" (connection: rawptr, sender: cstring, path: cstring, iface: cstring, signal: cstring, params: rawptr, user_data: rawptr) {
	s := (^Notify_Session)(user_data)
	if s == nil || params == nil || s.closed_cb == nil {
		return
	}
	if g_variant_n_children(params) < 1 {
		return
	}
	id_v := g_variant_get_child_value(params, 0)
	if id_v == nil {
		return
	}
	id := g_variant_get_uint32(id_v)
	g_variant_unref(id_v)
	s.closed_cb(id, s.cb_ud)
}

// --- GVariant helper ----------------------------------------------------------

// Build one {sv} dict entry with a BOOLEAN value: string key → variant(boolean). Complements
// shortcuts.odin's asv_entry (string value); the floating children are consumed by the constructors.
@(private)
asv_bool_entry :: proc(key: string, value: bool) -> rawptr {
	return g_variant_new_dict_entry(
		g_variant_new_string(temp_cstring(key)),
		g_variant_new_variant(g_variant_new_boolean(value ? 1 : 0)),
	)
}
