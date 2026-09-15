package webview

// Darwin global-shortcut backend — honest-unavailable stub (0.5.0 macOS port, ticket 01 prefactor).
// Satisfies the shortcut seam that shortcuts_linux.odin implements over the XDG GlobalShortcuts portal, so
// the runtime compiles and links on macOS while the global-shortcuts capability degrades honestly (its
// Platform_Support.macos stays below .Tested). Ticket 13 replaces this with Carbon RegisterEventHotKey (or
// a CGEventTap / global NSEvent monitor), handles the input-monitoring permission prompt, and flips the
// capability to tested.

// The private session state Shortcut_Session (shortcuts.odin) points at. Empty on Darwin until the Carbon
// backend gives it real state; the stub never constructs one (session_open returns nil).
@(private)
Portal_Session :: struct {}

// Open a global-shortcut session. Returns nil on macOS: no backend yet, so shortcuts are honestly
// unavailable, never a faked grab.
shortcut_session_open :: proc(app_id: string, cb: Shortcut_Activate_Callback, user_data: rawptr) -> Shortcut_Session {
	return nil
}

// Bind an accelerator. No session exists on macOS, so this reports failure (no effective accelerator).
shortcut_bind :: proc(session: Shortcut_Session, id: string, accelerator: string) -> (effective: string, ok: bool) {
	return "", false
}

// Unbind an accelerator. No-op stub on macOS (no session).
shortcut_unbind :: proc(session: Shortcut_Session, id: string) {
}

// Close the global-shortcut session. No-op stub on macOS (session_open never returns a live session).
shortcut_session_close :: proc(session: Shortcut_Session) {
}
