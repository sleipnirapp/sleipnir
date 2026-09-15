package webview

// Darwin system-tray backend — honest-unavailable stub (0.5.0 macOS port, ticket 01 prefactor). Satisfies
// the tray seam that tray_linux.odin implements over libayatana-appindicator3, so the runtime compiles
// and links on macOS while the system-tray capability degrades honestly (its Platform_Support.macos stays
// below .Tested). Ticket 12 replaces this with an NSStatusItem / NSStatusBar backend (and the Darwin
// windowless NSApplication/CFRunLoop) and flips the capability to tested.

// Whether a tray host is present. Returns false on macOS: no backend yet, so the runtime reports
// TRAY_UNAVAILABLE and shows no fake tray.
tray_available :: proc() -> bool {
	return false
}

// Create a native tray. Returns nil on macOS (no backend): the runtime treats a nil handle as "no native
// tray", the honest-unavailable case.
tray_create :: proc(id: string, icon: string, tooltip: string) -> Tray_Handle {
	return nil
}

// Update the tray icon. No-op stub on macOS (no handle).
tray_set_icon :: proc(handle: Tray_Handle, icon: string) {
}

// Update the tray tooltip. No-op stub on macOS (no handle).
tray_set_tooltip :: proc(handle: Tray_Handle, tooltip: string) {
}

// Show or hide the tray. No-op stub on macOS (no handle).
tray_set_visible :: proc(handle: Tray_Handle, visible: bool) {
}

// Attach a menu to the tray. No-op stub on macOS (no handle).
tray_set_menu :: proc(handle: Tray_Handle, nodes: []Menu_Node, cb: Menu_Activate_Callback, user_data: rawptr) {
}

// Destroy the tray. No-op stub on macOS (no handle).
tray_destroy :: proc(handle: Tray_Handle) {
}
