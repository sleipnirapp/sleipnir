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
//	clipboard.clear(app)
//
// Scope (brief lines 794–800): text only — read, write, and clear. Images, HTML
// and custom formats are deliberately out of MVP-2.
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
import webview "../platform/webview"
import "../runtime"

Error :: enum {
	None      = 0,
	No_Window, // the app has no native window (not created yet, or destroyed)
	Failed,    // the platform backend could not access the clipboard
}

// Write UTF-8 `text` to the system clipboard. Returns .None on success, or a
// structured error if the app has no window or the backend could not set the
// clipboard. Never crashes. UI-thread-only.
write_text :: proc(app: ^runtime.App, text: string) -> Error {
	window := window_of(app)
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
read_text :: proc(app: ^runtime.App) -> (text: string, err: Error) {
	window := window_of(app)
	if window == nil {
		return "", .No_Window
	}
	r := native.read_text(window)
	if !r.ok {
		return "", .Failed
	}
	return r.text, .None
}

// Clear the system clipboard (replaces its contents with empty text — the portable
// clear across X11 / Wayland, where an app can only set, not erase, a selection).
// UI-thread-only.
clear :: proc(app: ^runtime.App) -> Error {
	window := window_of(app)
	if window == nil {
		return .No_Window
	}
	if !native.clear(window) {
		return .Failed
	}
	return .None
}

// Resolve the native top-level window whose display owns the clipboard, or nil if
// the app has no usable WebView (not yet created, or already destroyed). Mirrors
// the dialogs capability so both reach the platform through one convention.
@(private)
window_of :: proc(app: ^runtime.App) -> rawptr {
	if app == nil || app.view == nil {
		return nil
	}
	return webview.native_window(app.view)
}
