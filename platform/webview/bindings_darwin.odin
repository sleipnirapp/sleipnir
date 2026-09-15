package webview

// Darwin / Cocoa+WKWebView backend for the native window — honest-unavailable stub (0.5.0 macOS port,
// ticket 01 prefactor). It satisfies the platform half of the seam that bindings_linux.odin implements
// against GTK, so `package webview` and the runtime that imports it compile and link on macOS. Every
// procedure here reports "could not operate" (ok=false) or is a no-op: no window control, close
// interception, asset scheme or windowless loop works yet. The cross-platform half (open / navigate /
// bind / eval / run / destroy, built on the webview C API) is in bindings.odin and DOES work on macOS,
// so a dev-mode window can still come up — the window-control and asset-scheme surface below is filled in
// by later tickets (03 window controls + close, 05 the `sleipnir://` asset scheme, 12 the windowless
// loop), each operating on the NSWindow / WKWebView from webview_get_native_handle.

// --- window controls (ticket 03) ---------------------------------------------

show :: proc(inst: Instance) -> bool {
	return false
}

hide :: proc(inst: Instance) -> bool {
	return false
}

focus :: proc(inst: Instance) -> bool {
	return false
}

iconify :: proc(inst: Instance) -> bool {
	return false
}

deiconify :: proc(inst: Instance) -> bool {
	return false
}

maximize :: proc(inst: Instance) -> bool {
	return false
}

unmaximize :: proc(inst: Instance) -> bool {
	return false
}

resize :: proc(inst: Instance, width, height: int) -> bool {
	return false
}

get_size :: proc(inst: Instance) -> (width, height: int, ok: bool) {
	return 0, 0, false
}

set_resizable :: proc(inst: Instance, resizable: bool) -> bool {
	return false
}

// --- close interception (ticket 03) ------------------------------------------

on_close_request :: proc(inst: Instance, callback: Close_Callback, arg: rawptr) -> bool {
	return false
}

disconnect_close :: proc(inst: Instance) {
}

// --- production asset scheme (ticket 05) -------------------------------------

register_asset_scheme :: proc(inst: Instance, resolver: Asset_Resolver, arg: rawptr) -> bool {
	return false
}

// --- windowless run loop (ticket 12) -----------------------------------------

init_windowless :: proc() -> bool {
	return false
}

run_windowless :: proc() {
}

terminate_windowless :: proc() {
}
