package sleipnir

// Desktop-notification TypeScript control surface (0.5.0 ticket 09, prompt §3/§32).
//
// This file exposes the application notification registry (notifications.odin) to the frontend as
// permission-gated reserved RPC commands, exactly like the shortcut, tray, menu and window control
// surfaces. Each maps to one native capability under the reserved `sleipnir:` namespace and is gated by
// authorize() BEFORE any native work — so a hand-typed `sleipnir:notifications:show` reaches the SAME
// dispatch()→authorize() choke point as the generated TS wrapper and cannot bypass the permission check
// (prompt §18/§32). The handlers are thin: decode, delegate to the tested runtime ops (show_notification
// / notification_available) — no notification logic lives here (prompt §33).
//
// Permission model (prompt §3, the smallest that draws a meaningful line): a single grant covers the
// whole capability.
//
//	notifications.show   show a notification / query availability
//
// Both operations carry a runtime availability probe (notification_probe), so getCapability reports
// `unavailable` honestly on a daemon-less desktop — availability stays distinct from the grant (§2).
//
// Threading: these run on the UI thread (the per-window bridge callback), where the D-Bus call is driven
// (prompt §24), like the window/menu/tray/shortcut commands.

// Reserved command names backing the sleipnir.notifications TS namespace (prompt §3). Constants so the
// registration and the tests share one spelling. `is-available` projects to the camelCase `isAvailable`.
NOTIFICATIONS_SHOW_COMMAND :: "sleipnir:notifications:show"
NOTIFICATIONS_IS_AVAILABLE_COMMAND :: "sleipnir:notifications:is-available"

// The single permission gating the whole notifications capability (prompt §3).
PERM_NOTIFICATIONS_SHOW :: "notifications.show"

// sleipnir:notifications:show (notifications.show). Shows a notification; returns its stable id.
// INVALID_NOTIFICATION / INVALID_NOTIFICATION_ICON / NOTIFICATIONS_UNAVAILABLE / NOTIFICATION_FAILED per
// the runtime op; RUNTIME_SHUTTING_DOWN during shutdown.
@(private)
notifications_show_command :: proc(ctx: ^Capability_Context, req: Notifications_Show_Request) -> (Notifications_Show_Response, Command_Error) {
	res, err := show_notification(ctx.app, req)
	if e, is_err := err.?; is_err {
		return {}, e
	}
	return res, {}
}

// sleipnir:notifications:is-available (notifications.show). Reports whether the notification backend is
// reachable right now (a daemon is running) — distinct from the permission grant (§2).
@(private)
notifications_is_available_command :: proc(ctx: ^Capability_Context, req: struct {}) -> (Notifications_Availability, Command_Error) {
	return Notifications_Availability{available = notification_available(ctx.app)}, {}
}

// Register the notification control capabilities on `app`. Called from register_builtins (handshake.odin)
// while internal registration is enabled, so their reserved `sleipnir:` names are claimed before any
// application command. Both are registered unconditionally but deny-by-default: authorize() refuses them
// unless the build declared the notifications.show grant (§32). Each carries notification_probe so the
// availability model reports `unavailable` honestly where no daemon runs — notifications is the first
// capability to wire a runtime probe (the tray's tray_available() is its template). Runtime-tested on
// Linux for the model/gate/registry path (headless units); the native banner + click activation are
// HITL-confirmed by the Native Capability Showcase (ticket 20), like the tray render.
@(private)
register_notification_capabilities :: proc(app: ^App) {
	// macOS backend (ticket 14): UNUserNotificationCenter (needs the .app bundle + bundle id from ticket 04
	// and notification authorization; availability is gated honestly on both).
	desktop_tested := Platform_Support{linux = .Tested, macos = .Tested}
	capability(app, NOTIFICATIONS_SHOW_COMMAND, PERM_NOTIFICATIONS_SHOW, desktop_tested, notifications_show_command, notification_probe)
	capability(app, NOTIFICATIONS_IS_AVAILABLE_COMMAND, PERM_NOTIFICATIONS_SHOW, desktop_tested, notifications_is_available_command, notification_probe)
}
