package webview

// Linux global-shortcut backend, behind the platform seam (0.5.0 ticket 10, prompt §4/§16/§24).
//
// The backend is the XDG `org.freedesktop.portal.GlobalShortcuts` portal over GDBus — the
// spike-03-RESEARCHED / spike-04-LOCKED choice. It is really implemented by xdg-desktop-portal-gnome on
// the tested GNOME 50 / Wayland target. ZERO new dependencies: gio/glib are already linked (WebKit pulls
// them transitively and the tray probe already uses them). No portal or GTK type crosses the seam — the
// Sleipnir runtime hands us plain values (an app_id, a shortcut id, an accelerator) and gets back a plain
// effective-trigger string; the portal session stays private behind Shortcut_Session.
//
// The recipe (proven end-to-end by spike 04 on GNOME 50.1 / Wayland / xdg-desktop-portal 1.21.1):
//
//   g_set_prgname(app_id)                       set the Wayland app_id so GNOME can match the .desktop
//   Registry.Register(app_id)                   the mandatory gate (skipping it → NotAllowed "an app id
//                                               is required"); needs an installed .desktop whose basename
//                                               equals app_id (spike 04 REFUTED reverse-DNS strictness —
//                                               a matching basename is the real gate)
//   CreateSession                               → session_handle (async Request/Response)
//   BindShortcuts(session, shortcut, parent)    → each shortcut's trigger_description (async)
//   subscribe Activated                         fires on the UI thread (the session-bus GMainContext
//                                               owner — no marshalling; spike 04 checklist #5)
//   Session.Close()                             released deterministically at shutdown (spike 04 #8)
//
// Availability is HONEST (spike 04 rule, prompt §4 "unsupported DEs fail clearly / degrade honestly"): a
// shortcut is available ONLY when BindShortcuts returns a NON-EMPTY trigger_description. A missing portal,
// a failed Register (no/!matching .desktop), a refused bind, or an empty trigger all yield "no effective
// trigger" — the runtime maps that to SHORTCUT_UNAVAILABLE and shows NO fake grab. Every reported trigger
// is the EFFECTIVE one read back from the portal, never the requested accelerator (the compositor may
// rebind it — Ctrl+Shift+Space → Super+Shift+Space on GNOME 50).
//
// The GDBus calls are mechanically identical to the tray availability probe already in this package: the
// same g_bus_get_sync / g_dbus_connection_call_sync, and value-based GVariant construction/parsing
// (g_variant_new_tuple/array/dict_entry, g_variant_lookup_value, g_variant_get_string) rather than the
// variadic g_variant_new/g_variant_get format-string API, so a malformed reply is handled, never aborts.
//
// Platform state: the backend RECIPE was runtime-proven by the throwaway spike (spike-04). This in-repo
// integration's on-screen bind + activation is HITL-confirmed by the Native Capability Showcase (ticket
// 20), exactly as the tray's on-screen render was first confirmed by the Tray Monitor — the runtime path
// (registry / gate / event / shutdown) is covered by the headless units in runtime/shortcuts_test.odin.
// The one refinement carried forward from spike 04's caveat is the Wayland PARENT-WINDOW handle export
// (GNOME anchors its consent dialog to it); until the seam exports it, a bind with an empty parent may be
// registered inactive by GNOME, which the honest contract already surfaces as `unavailable` (never a
// crash, never a fake grab).

import "core:c"
import "core:strings"

// The portal D-Bus addresses (spike 04). Constants so the recipe reads like the spike.
@(private)
GS_PORTAL_BUS :: "org.freedesktop.portal.Desktop"
@(private)
GS_PORTAL_PATH :: "/org/freedesktop/portal/desktop"
@(private)
GS_IFACE :: "org.freedesktop.portal.GlobalShortcuts"
@(private)
GS_REGISTRY_IFACE :: "org.freedesktop.host.portal.Registry"
@(private)
GS_REQUEST_IFACE :: "org.freedesktop.portal.Request"
@(private)
GS_SESSION_IFACE :: "org.freedesktop.portal.Session"

// The runtime-facing callback fired (on the UI thread) when a bound shortcut activates. Matches the menu
// activation trampoline's shape: it receives the shortcut id and the user_data the runtime handed to
// shortcut_session_open, and only emits the typed event (prompt §4 — no arbitrary native hop).
Shortcut_Activate_Callback :: proc "c" (shortcut_id: cstring, user_data: rawptr)

// The opaque native global-shortcut session the runtime holds. nil means "no session" (headless, no
// portal backend, or a failed Register/CreateSession — the honest-unavailable case). Owns the bus
// connection reference, the session handle path, the Activated subscription, and the runtime callback.
Shortcut_Session :: ^Portal_Session

@(private)
Portal_Session :: struct {
	conn:           rawptr, // GDBusConnection* (session bus)
	session_handle: string, // portal session object path (from CreateSession Response)
	sender_token:   string, // this connection's unique name, sanitized for Request handle paths
	activate_cb:    Shortcut_Activate_Callback,
	activate_ud:    rawptr,
	activated_sub:  c.uint, // g_dbus_connection_signal_subscribe id for Activated
	seq:            int,    // monotonic token counter so each Request path is unique
}

// A one-shot wait context for an async portal Request/Response (CreateSession, BindShortcuts). The
// Response signal callback fills it and flips `done`; the caller iterates the main context until then,
// bounded by a timeout so a silent portal can never hang the loop.
@(private)
Portal_Wait :: struct {
	done:      bool,
	response:  u32,    // portal response code (0 = success)
	result:    rawptr, // the GVariant a{sv} results dict (owned; freed by the caller)
	timed_out: bool,
}

// GBusType G_BUS_TYPE_SESSION and GDBusCallFlags G_DBUS_CALL_FLAGS_NONE (shared spellings with tray.odin;
// re-declared here as foreign-import names are file-scoped).
@(private)
GS_BUS_TYPE_SESSION :: c.int(2)
@(private)
GS_DBUS_CALL_FLAGS_NONE :: c.int(0)
@(private)
GS_DBUS_SIGNAL_FLAGS_NONE :: c.int(0)

// New foreign symbols this file needs. The GDBus connection / GVariant construction / session-bus
// primitives that tray.odin and bindings.odin already declare package-wide (g_bus_get_sync,
// g_dbus_connection_call_sync, g_variant_new_string, g_variant_new_tuple, g_variant_unref,
// g_main_context_iteration, g_object_unref, g_error_free) are reused directly — foreign procs are
// package-scoped in Odin, so re-declaring them would be a redefinition. Only the symbols NOT yet declared
// anywhere in the package appear below.
foreign import shortcut_gio "system:gio-2.0"
foreign import shortcut_glib "system:glib-2.0"

@(default_calling_convention = "c")
foreign shortcut_gio {
	g_dbus_connection_get_unique_name :: proc(connection: rawptr) -> cstring ---
	g_dbus_connection_signal_subscribe :: proc(connection: rawptr, sender: cstring, interface_name: cstring, member: cstring, object_path: cstring, arg0: cstring, flags: c.int, callback: rawptr, user_data: rawptr, user_data_free_func: rawptr) -> c.uint ---
	g_dbus_connection_signal_unsubscribe :: proc(connection: rawptr, subscription_id: c.uint) ---
}

@(default_calling_convention = "c")
foreign shortcut_glib {
	g_variant_new_object_path :: proc(path: cstring) -> rawptr ---
	g_variant_new_variant :: proc(value: rawptr) -> rawptr ---
	g_variant_new_dict_entry :: proc(key: rawptr, value: rawptr) -> rawptr ---
	g_variant_new_array :: proc(element_type: rawptr, children: ^rawptr, n_children: c.size_t) -> rawptr ---
	g_variant_type_new :: proc(type_string: cstring) -> rawptr ---
	g_variant_type_free :: proc(type: rawptr) ---
	g_variant_lookup_value :: proc(dictionary: rawptr, key: cstring, expected_type: rawptr) -> rawptr ---
	g_variant_get_child_value :: proc(value: rawptr, index: c.size_t) -> rawptr ---
	g_variant_n_children :: proc(value: rawptr) -> c.size_t ---
	g_variant_get_string :: proc(value: rawptr, length: ^c.size_t) -> cstring ---
	g_variant_get_uint32 :: proc(value: rawptr) -> u32 ---
	g_timeout_add :: proc(interval_ms: c.uint, function: rawptr, data: rawptr) -> c.uint ---
	g_source_remove :: proc(tag: c.uint) -> c.int ---
	// GTK3 derives the Wayland xdg-shell app_id from the program name; set it to the app_id so GNOME can
	// associate the GlobalShortcuts consent dialog with this window (spike 04: must match the .desktop).
	g_set_prgname :: proc(name: cstring) ---
}

// Open the portal global-shortcut session for `app_id` (spike 04). Sets the Wayland app_id, connects to
// the session bus, subscribes Activated to `cb`, runs the Registry.Register gate, and creates the portal
// session. Returns nil — the honest-unavailable outcome — on ANY failure (no bus, Register refused because
// no/!matching .desktop, no session_handle), so the runtime never shows a fake grab. UI-thread-only.
shortcut_session_open :: proc(app_id: string, cb: Shortcut_Activate_Callback, user_data: rawptr) -> Shortcut_Session {
	if app_id != "" {
		g_set_prgname(temp_cstring(app_id))
	}
	err: rawptr
	conn := g_bus_get_sync(GS_BUS_TYPE_SESSION, nil, &err)
	if conn == nil {
		if err != nil {g_error_free(err)}
		return nil
	}
	unique := g_dbus_connection_get_unique_name(conn)
	if unique == nil {
		g_object_unref(conn)
		return nil
	}
	s := new(Portal_Session)
	s.conn = conn
	s.sender_token = sanitize_sender(string(unique))
	s.activate_cb = cb
	s.activate_ud = user_data

	// Subscribe Activated up front (spike 04), scoped to the GlobalShortcuts interface/path.
	s.activated_sub = g_dbus_connection_signal_subscribe(
		conn, GS_PORTAL_BUS, GS_IFACE, "Activated", GS_PORTAL_PATH, nil,
		GS_DBUS_SIGNAL_FLAGS_NONE, rawptr(on_activated), s, nil,
	)

	// The Registry gate. A non-sandboxed app MUST Register first with a matching .desktop, else
	// CreateSession fails NotAllowed (spike 04 checklist #2). A refused Register is honest unavailability.
	if !portal_register(conn, app_id) {
		shortcut_session_free(s)
		return nil
	}
	handle, ok := portal_create_session(s)
	if !ok || handle == "" {
		shortcut_session_free(s)
		return nil
	}
	s.session_handle = handle
	return s
}

// Bind ONE shortcut on the session and return the compositor's EFFECTIVE trigger (spike 04). ok=false ⇒
// the bind was refused (the runtime maps that to SHORTCUT_REGISTRATION_FAILED); ok=true with an empty
// effective ⇒ registered with no trigger, the honest-unavailable state (never a fake grab). No-op → ("",
// false) on a nil session. UI-thread-only.
shortcut_bind :: proc(session: Shortcut_Session, id: string, accelerator: string) -> (effective: string, ok: bool) {
	if session == nil {
		return "", false
	}
	return portal_bind_shortcut(session, id, accelerator)
}

// Release a shortcut's binding. The portal has no per-shortcut Unbind (BindShortcuts is the only bind
// verb); the compositor drops all bindings when the session closes at shutdown, and the runtime registry
// forgets the id. Kept as the seam's unbind so the runtime's per-id release has a single home; a no-op
// today beyond the runtime forgetting it. No-op on a nil session.
shortcut_unbind :: proc(session: Shortcut_Session, id: string) {
	// Intentionally empty: see the doc comment. The XDG GlobalShortcuts portal exposes no per-shortcut
	// unbind; releasing happens at Session.Close (shortcut_session_close). Present so the runtime backend
	// seam has a symmetric unbind and a future portal Unbind hooks in here without touching the runtime.
}

// Close the portal session (spike 04 #8): Session.Close() releases every binding, then the subscription
// and the Odin session memory are freed. The portal also auto-closes when the client leaves the bus, but
// we release deterministically rather than relying on process exit (AGENTS.md). No-op on a nil session.
// UI-thread-only.
shortcut_session_close :: proc(session: Shortcut_Session) {
	if session == nil {
		return
	}
	if session.session_handle != "" {
		err: rawptr
		r := g_dbus_connection_call_sync(
			session.conn, GS_PORTAL_BUS, temp_cstring(session.session_handle), GS_SESSION_IFACE, "Close",
			nil, nil, GS_DBUS_CALL_FLAGS_NONE, -1, nil, &err,
		)
		if err != nil {
			g_error_free(err)
		} else if r != nil {
			g_variant_unref(r)
		}
	}
	shortcut_session_free(session)
}

// --- portal internals ---------------------------------------------------------

// Free the subscription and the Odin session memory (NOT the shared bus connection reference held by the
// process). Shared by the open-failure and close paths.
@(private)
shortcut_session_free :: proc(s: ^Portal_Session) {
	if s.activated_sub != 0 {
		g_dbus_connection_signal_unsubscribe(s.conn, s.activated_sub)
	}
	if s.conn != nil {
		g_object_unref(s.conn)
	}
	delete(s.session_handle)
	delete(s.sender_token)
	free(s)
}

// Registry.Register(app_id, {}) — the mandatory gate (spike 04). Returns true only when the portal accepts
// the app_id, which requires a matching installed .desktop. Synchronous (proven with call_sync in the
// spike). Any error (missing portal, no .desktop, NotAllowed) is honest unavailability.
@(private)
portal_register :: proc(conn: rawptr, app_id: string) -> bool {
	// (s a{sv}) with an EMPTY options dict.
	empty_opts := empty_asv()
	children := [2]rawptr{g_variant_new_string(temp_cstring(app_id)), empty_opts}
	params := g_variant_new_tuple(&children[0], 2)
	err: rawptr
	r := g_dbus_connection_call_sync(
		conn, GS_PORTAL_BUS, GS_PORTAL_PATH, GS_REGISTRY_IFACE, "Register",
		params, nil, GS_DBUS_CALL_FLAGS_NONE, -1, nil, &err,
	)
	if err != nil {
		g_error_free(err)
		return false
	}
	if r != nil {
		g_variant_unref(r)
	}
	return true
}

// CreateSession (spike 04): subscribe to the predicted Request Response path, call CreateSession, then
// pump the main context until the Response arrives (bounded by a timeout). Returns the session_handle from
// the Response results, or ("", false) on failure/timeout.
@(private)
portal_create_session :: proc(s: ^Portal_Session) -> (string, bool) {
	s.seq += 1
	token := request_token(s, "cs")
	sess_token := request_token(s, "ss")
	rpath := request_path(s.sender_token, token)

	wait := new(Portal_Wait)
	defer free(wait)
	sub := g_dbus_connection_signal_subscribe(
		s.conn, GS_PORTAL_BUS, GS_REQUEST_IFACE, "Response", temp_cstring(rpath), nil,
		GS_DBUS_SIGNAL_FLAGS_NONE, rawptr(on_response), wait, nil,
	)
	defer g_dbus_connection_signal_unsubscribe(s.conn, sub)

	// options a{sv}: handle_token + session_handle_token.
	entries := [2]rawptr {
		asv_entry("handle_token", token),
		asv_entry("session_handle_token", sess_token),
	}
	opts := asv_array(entries[:])
	call_children := [1]rawptr{opts}
	params := g_variant_new_tuple(&call_children[0], 1)

	err: rawptr
	reply := g_dbus_connection_call_sync(
		s.conn, GS_PORTAL_BUS, GS_PORTAL_PATH, GS_IFACE, "CreateSession",
		params, nil, GS_DBUS_CALL_FLAGS_NONE, -1, nil, &err,
	)
	if err != nil {
		g_error_free(err)
		return "", false
	}
	if reply != nil {
		g_variant_unref(reply)
	}

	if !portal_wait(wait) || wait.response != 0 || wait.result == nil {
		if wait.result != nil {g_variant_unref(wait.result)}
		return "", false
	}
	handle := lookup_string(wait.result, "session_handle")
	g_variant_unref(wait.result)
	if handle == "" {
		return "", false
	}
	return strings.clone(handle), true
}

// BindShortcuts for a single shortcut (spike 04): subscribe Response, call BindShortcuts, pump until the
// Response, then read back the shortcut's trigger_description. parent_window is passed empty for now (the
// Wayland parent-handle export is the documented HITL refinement — see the file header); GNOME may then
// register the shortcut inactive, which surfaces as an empty trigger ⇒ honest unavailable.
@(private)
portal_bind_shortcut :: proc(s: ^Portal_Session, id: string, accelerator: string) -> (string, bool) {
	s.seq += 1
	token := request_token(s, "bs")
	rpath := request_path(s.sender_token, token)

	wait := new(Portal_Wait)
	defer free(wait)
	sub := g_dbus_connection_signal_subscribe(
		s.conn, GS_PORTAL_BUS, GS_REQUEST_IFACE, "Response", temp_cstring(rpath), nil,
		GS_DBUS_SIGNAL_FLAGS_NONE, rawptr(on_response), wait, nil,
	)
	defer g_dbus_connection_signal_unsubscribe(s.conn, sub)

	// props a{sv}: description + preferred_trigger.
	prop_entries := [2]rawptr {
		asv_entry("description", id),
		asv_entry("preferred_trigger", accelerator),
	}
	props := asv_array(prop_entries[:])
	// one (sa{sv}) shortcut tuple, then the a(sa{sv}) array.
	sc_children := [2]rawptr{g_variant_new_string(temp_cstring(id)), props}
	sc_tuple := g_variant_new_tuple(&sc_children[0], 2)
	sc_arr_children := [1]rawptr{sc_tuple}
	sc_type := g_variant_type_new("(sa{sv})")
	shortcuts := g_variant_new_array(sc_type, &sc_arr_children[0], 1)
	g_variant_type_free(sc_type)
	// options a{sv}: handle_token.
	opt_entries := [1]rawptr{asv_entry("handle_token", token)}
	opts := asv_array(opt_entries[:])
	// (o a(sa{sv}) s a{sv})
	call_children := [4]rawptr {
		g_variant_new_object_path(temp_cstring(s.session_handle)),
		shortcuts,
		g_variant_new_string(temp_cstring("")), // parent_window (HITL: export a real Wayland handle)
		opts,
	}
	params := g_variant_new_tuple(&call_children[0], 4)

	err: rawptr
	reply := g_dbus_connection_call_sync(
		s.conn, GS_PORTAL_BUS, GS_PORTAL_PATH, GS_IFACE, "BindShortcuts",
		params, nil, GS_DBUS_CALL_FLAGS_NONE, -1, nil, &err,
	)
	if err != nil {
		g_error_free(err)
		return "", false
	}
	if reply != nil {
		g_variant_unref(reply)
	}

	if !portal_wait(wait) || wait.response != 0 || wait.result == nil {
		if wait.result != nil {g_variant_unref(wait.result)}
		// A non-zero response is a user cancel / portal refusal, not "no backend": report as a failed
		// registration, so the runtime returns SHORTCUT_REGISTRATION_FAILED rather than a fake grab.
		return "", false
	}
	effective := extract_effective_trigger(wait.result, id)
	g_variant_unref(wait.result)
	// ok=true even when effective is "": that is the honest "registered but no trigger" (unavailable)
	// state the runtime distinguishes from a hard failure (spike 04 caveat).
	return effective, true
}

// Pump the main context until the Response callback flips wait.done, bounded by a timeout so a silent
// portal can never hang the loop. Returns false on timeout.
@(private)
portal_wait :: proc(wait: ^Portal_Wait) -> bool {
	timeout_id := g_timeout_add(c.uint(15000), rawptr(on_wait_timeout), wait)
	for !wait.done {
		g_main_context_iteration(nil, 1) // TRUE: block until the next event
	}
	if !wait.timed_out {
		g_source_remove(timeout_id)
	}
	return !wait.timed_out
}

// --- C signal callbacks -------------------------------------------------------

// Request.Response handler: params are (u a{sv}) = (response_code, results). Records both into the wait
// context and flips done. Uses value-based GVariant access (never the format-string g_variant_get) so a
// malformed reply is handled, not aborted.
@(private)
on_response :: proc "c" (connection: rawptr, sender: cstring, path: cstring, iface: cstring, signal: cstring, params: rawptr, user_data: rawptr) {
	wait := (^Portal_Wait)(user_data)
	if wait == nil || params == nil {
		return
	}
	if g_variant_n_children(params) >= 2 {
		code_v := g_variant_get_child_value(params, 0)
		if code_v != nil {
			wait.response = g_variant_get_uint32(code_v)
			g_variant_unref(code_v)
		}
		// child 1 is the a{sv} results dict; keep a ref for the caller to parse and free.
		wait.result = g_variant_get_child_value(params, 1)
	}
	wait.done = true
}

// Activated handler: params are (o s t a{sv}) = (session, shortcut_id, timestamp, options). Reads the
// shortcut id and forwards it to the runtime callback (which emits the typed event). On the UI thread
// (spike 04 #5), so no marshalling.
@(private)
on_activated :: proc "c" (connection: rawptr, sender: cstring, path: cstring, iface: cstring, signal: cstring, params: rawptr, user_data: rawptr) {
	s := (^Portal_Session)(user_data)
	if s == nil || params == nil || s.activate_cb == nil {
		return
	}
	if g_variant_n_children(params) < 2 {
		return
	}
	id_v := g_variant_get_child_value(params, 1)
	if id_v == nil {
		return
	}
	id := g_variant_get_string(id_v, nil)
	if id != nil {
		s.activate_cb(id, s.activate_ud)
	}
	g_variant_unref(id_v)
}

// GSourceFunc for the wait timeout: mark the wait done + timed out so portal_wait stops pumping. Returns
// G_SOURCE_REMOVE (0).
@(private)
on_wait_timeout :: proc "c" (user_data: rawptr) -> c.int {
	wait := (^Portal_Wait)(user_data)
	if wait != nil {
		wait.timed_out = true
		wait.done = true
	}
	return 0 // G_SOURCE_REMOVE
}

// --- GVariant helpers (value-based, non-variadic) -----------------------------

// Build an EMPTY a{sv} dict (for options no one fills, e.g. Register).
@(private)
empty_asv :: proc() -> rawptr {
	t := g_variant_type_new("{sv}")
	arr := g_variant_new_array(t, nil, 0)
	g_variant_type_free(t)
	return arr
}

// Build one {sv} dict entry: string key → variant(string value). The floating children are consumed by
// g_variant_new_dict_entry / g_variant_new_variant.
@(private)
asv_entry :: proc(key: string, value: string) -> rawptr {
	return g_variant_new_dict_entry(
		g_variant_new_string(temp_cstring(key)),
		g_variant_new_variant(g_variant_new_string(temp_cstring(value))),
	)
}

// Build an a{sv} dict from prebuilt {sv} entries (their floating refs are consumed by the array).
@(private)
asv_array :: proc(entries: []rawptr) -> rawptr {
	t := g_variant_type_new("{sv}")
	arr := g_variant_new_array(t, len(entries) > 0 ? &entries[0] : nil, c.size_t(len(entries)))
	g_variant_type_free(t)
	return arr
}

// Look up a string value in an a{sv} dict; "" when absent or not a string. Borrows the returned cstring
// via clone (the GVariant is unref'd by the caller shortly after).
@(private)
lookup_string :: proc(dict: rawptr, key: string) -> string {
	t := g_variant_type_new("s")
	v := g_variant_lookup_value(dict, temp_cstring(key), t)
	g_variant_type_free(t)
	if v == nil {
		return ""
	}
	cs := g_variant_get_string(v, nil)
	out := cs != nil ? strings.clone(string(cs)) : ""
	g_variant_unref(v)
	return out
}

// Extract the effective trigger_description for `id` from a BindShortcuts results dict:
//   results = { "shortcuts": a(sa{sv}) },  each element (id, { "trigger_description": s, ... }).
// Returns "" when the id is absent or has no (non-empty) trigger — the honest-unavailable case.
@(private)
extract_effective_trigger :: proc(results: rawptr, id: string) -> string {
	t := g_variant_type_new("a(sa{sv})")
	shortcuts := g_variant_lookup_value(results, "shortcuts", t)
	g_variant_type_free(t)
	if shortcuts == nil {
		return ""
	}
	defer g_variant_unref(shortcuts)
	n := g_variant_n_children(shortcuts)
	out := ""
	for i in 0 ..< int(n) {
		elem := g_variant_get_child_value(shortcuts, c.size_t(i)) // (s a{sv})
		if elem == nil {
			continue
		}
		sid_v := g_variant_get_child_value(elem, 0)
		props := g_variant_get_child_value(elem, 1)
		if sid_v != nil && props != nil {
			sid := g_variant_get_string(sid_v, nil)
			if sid != nil && string(sid) == id {
				out = lookup_string(props, "trigger_description")
			}
		}
		if sid_v != nil {g_variant_unref(sid_v)}
		if props != nil {g_variant_unref(props)}
		g_variant_unref(elem)
		if out != "" {
			break
		}
	}
	return out
}

// --- small string helpers -----------------------------------------------------

// Sanitize a D-Bus unique name (":1.234") into a Request-handle path component ("1_234"): drop a leading
// ':' and turn '.' into '_' (spike 04's token_from_unique). Allocated on the heap (freed with the session).
@(private)
sanitize_sender :: proc(unique: string) -> string {
	s := unique
	if len(s) > 0 && s[0] == ':' {
		s = s[1:]
	}
	b := strings.builder_make()
	for r in s {
		strings.write_rune(&b, r == '.' ? '_' : r)
	}
	return strings.to_string(b)
}

// Build a unique Request handle_token for this session ("<prefix><seq>"). Temp-allocated; the caller uses
// it only to build the params and the predicted Request path within the same call.
@(private)
request_token :: proc(s: ^Portal_Session, prefix: string) -> string {
	return strings.concatenate({prefix, int_to_string(s.seq)}, context.temp_allocator)
}

// The predicted Request object path the portal will use for a call with `token`:
// /org/freedesktop/portal/desktop/request/<sender_token>/<token> (spike 04). Temp-allocated.
@(private)
request_path :: proc(sender_token: string, token: string) -> string {
	return strings.concatenate(
		{"/org/freedesktop/portal/desktop/request/", sender_token, "/", token},
		context.temp_allocator,
	)
}

// A minimal positive-int → string (avoids importing fmt for one call). Temp-allocated.
@(private)
int_to_string :: proc(n: int) -> string {
	if n == 0 {
		return "0"
	}
	buf: [20]u8
	i := len(buf)
	v := n
	for v > 0 {
		i -= 1
		buf[i] = u8('0' + v % 10)
		v /= 10
	}
	return strings.clone(string(buf[i:]), context.temp_allocator)
}
