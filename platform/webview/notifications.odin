package webview

// Shared desktop-notification seam types (0.5.0 ticket 09; macOS port ticket 01). Plain values cross the
// seam (§18: no native handle, no D-Bus/Cocoa type) so the runtime drives one notification contract that
// either backend implements: the freedesktop `org.freedesktop.Notifications` D-Bus daemon
// (notifications_linux.odin) or UNUserNotificationCenter (notifications_darwin.odin, ticket 14). The
// opaque Notification_Session points at a backend-private Notify_Session struct each backend defines.

// The runtime-facing callbacks fired (on the UI thread) when the platform reports an activation or a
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
// session bus/daemon, or no notification authorization — the honest-unavailable case). Owns the backend's
// connection/center reference, any signal subscriptions, and the runtime callbacks. Notify_Session, the
// pointee, is defined by whichever backend compiles for the target OS.
Notification_Session :: ^Notify_Session
