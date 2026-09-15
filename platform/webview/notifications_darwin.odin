package webview

// Darwin desktop-notification backend — honest-unavailable stub (0.5.0 macOS port, ticket 01 prefactor).
// Satisfies the notification seam that notifications_linux.odin implements over the freedesktop D-Bus
// daemon, so the runtime compiles and links on macOS while the notifications capability degrades honestly
// (its Platform_Support.macos stays below .Tested). Ticket 14 replaces this with a UNUserNotificationCenter
// backend (requires the .app bundle + bundle id from ticket 04) and flips the capability to tested.

// The private session state Notification_Session (notifications.odin) points at. Empty on Darwin until the
// UNUserNotificationCenter backend gives it real state; the stub never constructs one (session_open
// returns nil), so no field is read.
@(private)
Notify_Session :: struct {}

// Open a notification session. Returns nil on macOS: no backend yet, so notifications are honestly
// unavailable (the runtime reports NOTIFICATIONS_UNAVAILABLE), never a faked session.
notification_session_open :: proc(
	app_name: string,
	action_cb: Notification_Action_Callback,
	closed_cb: Notification_Closed_Callback,
	user_data: rawptr,
) -> Notification_Session {
	return nil
}

// Post a notification. No session exists on macOS, so this reports failure (server_id 0, ok=false).
notification_notify :: proc(session: Notification_Session, payload: Notification_Payload) -> (server_id: u32, ok: bool) {
	return 0, false
}

// Close a posted notification. No-op stub on macOS (no session).
notification_close :: proc(session: Notification_Session, server_id: u32) {
}

// Close the notification session. No-op stub on macOS (session_open never returns a live session).
notification_session_close :: proc(session: Notification_Session) {
}
