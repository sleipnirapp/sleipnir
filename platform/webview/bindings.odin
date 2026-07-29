package webview

// Linux / WebKitGTK backend for the native window, behind the platform seam.
//
// The Sleipnir runtime calls the Odin-friendly procedures below (open / set_html
// / run / destroy) and never sees a C type. Adding macOS (WKWebView) or Windows
// (WebView2) later means adding a sibling backend behind these same procedures,
// per AGENTS.md's runtime/platform separation.
//
// Links the vendored webview/webview C API (native/libwebview.a — build it with
// platform/webview/native/build_libwebview.sh). The WebKitGTK + libstdc++ link
// flags are supplied by the build command (see the Makefile) and resolved via
// pkg-config, so the long, distro-specific library list stays out of the source.

import "core:c"
import "core:strings"

// Opaque native WebView handle held by the runtime.
Instance :: distinct rawptr

@(private)
webview_t :: distinct rawptr

@(private)
Size_Hint :: enum c.int {
	None  = 0, // resizable
	Min   = 1,
	Max   = 2,
	Fixed = 3,
}

foreign import wv "native/libwebview.a"

@(default_calling_convention = "c")
foreign wv {
	webview_create :: proc(debug: c.int, window: rawptr) -> webview_t ---
	webview_destroy :: proc(w: webview_t) -> c.int ---
	webview_run :: proc(w: webview_t) -> c.int ---
	webview_set_title :: proc(w: webview_t, title: cstring) -> c.int ---
	webview_set_size :: proc(w: webview_t, width, height: c.int, hint: Size_Hint) -> c.int ---
	webview_set_html :: proc(w: webview_t, html: cstring) -> c.int ---
}

// Open a native window sized from the config. `debug` enables the WebKit
// inspector. Returns ok=false when the platform WebView cannot be created; the
// caller logs and surfaces a structured error.
open :: proc(title: string, width, height: int, debug := false) -> (Instance, bool) {
	w := webview_create(c.int(debug ? 1 : 0), nil)
	if w == nil {
		return nil, false
	}
	webview_set_title(w, temp_cstring(title))
	webview_set_size(w, c.int(width), c.int(height), .None)
	return Instance(w), true
}

// Replace the window contents with a static HTML string.
set_html :: proc(inst: Instance, html: string) {
	webview_set_html(webview_t(inst), temp_cstring(html))
}

// Enter the native event loop; blocks until the window closes.
run :: proc(inst: Instance) {
	webview_run(webview_t(inst))
}

// Tear down the native WebView. Call after `run` returns.
destroy :: proc(inst: Instance) {
	webview_destroy(webview_t(inst))
}

// webview copies these strings synchronously (GTK window title / load_html), so
// a temp-allocator cstring that outlives the single call is sufficient.
@(private)
temp_cstring :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}
