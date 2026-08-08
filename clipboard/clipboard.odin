package clipboard

// Built-in clipboard capability (brief Milestone 9): native read/write/clear of
// clipboard text exposed as ordinary Odin procedures — no plugin system, no
// builders, no hidden global state (AGENTS.md). The clipboard is resolved through
// the application's native window (the webview seam), and the GTK implementation
// is isolated in the platform seam (platform/clipboard), so this package holds
// only the cross-platform public API and the translation to it.
//
// Usage:
//
//	import clipboard "sleipnir/clipboard"
//
//	err := clipboard.write_text(app, "Hello")
//	value, err := clipboard.read_text(app) // caller owns `value`
//	present, err := clipboard.has_text(app) // presence, without reading
//	clipboard.clear(app)
//
// Scope (brief lines 794–800): text only — read, write, presence, and clear. Images,
// HTML and custom formats are deliberately out of scope.
//
// THREADING: clipboard access is UI-thread-bound (GTK is not thread-safe, and a
// read spins a nested event loop to fetch the selection). Call these on the UI
// thread — in practice from a registered command handler, which the runtime
// already invokes on the UI thread. Calling them from a background thread is
// undefined.
//
// Platform support: Linux / WebKitGTK is implemented and runtime-tested. macOS and
// Windows are planned — the platform/clipboard seam is shaped for a sibling
// backend but none exists yet.

import native "../platform/clipboard"

Error :: enum {
	None      = 0,
	No_Window, // no native window was supplied (not created yet, or destroyed)
	Failed,    // the platform backend could not access the clipboard
}

// Write UTF-8 `text` to the system clipboard, using `window` (the app's native
// top-level, resolved by the caller through the webview seam) to reach the
// display. Returns .None on success, .No_Window for a nil window, or .Failed when
// the backend could not set the clipboard. Never crashes. UI-thread-only.
write_text :: proc(window: rawptr, text: string) -> Error {
	if window == nil {
		return .No_Window
	}
	if !native.write_text(window, text) {
		return .Failed
	}
	return .None
}

// Read UTF-8 text from the system clipboard. On success the returned string is
// heap-allocated with context.allocator — the CALLER owns it and must delete it.
// A clipboard that holds no text returns ("", .None), not an error. UI-thread-only.
read_text :: proc(window: rawptr) -> (text: string, err: Error) {
	if window == nil {
		return "", .No_Window
	}
	r := native.read_text(window)
	if !r.ok {
		return "", .Failed
	}
	return r.text, .None
}

// Report whether the system clipboard holds text, without reading its contents (a
// presence check, not a read — it never copies the text). Returns .No_Window for a
// nil window, .Failed when the backend could not reach the clipboard, or (present,
// .None) otherwise. UI-thread-only.
has_text :: proc(window: rawptr) -> (present: bool, err: Error) {
	if window == nil {
		return false, .No_Window
	}
	found, ok := native.has_text(window)
	if !ok {
		return false, .Failed
	}
	return found, .None
}

// Clear the system clipboard (replaces its contents with empty text — the portable
// clear across X11 / Wayland, where an app can only set, not erase, a selection).
// UI-thread-only.
clear :: proc(window: rawptr) -> Error {
	if window == nil {
		return .No_Window
	}
	if !native.clear(window) {
		return .Failed
	}
	return .None
}
