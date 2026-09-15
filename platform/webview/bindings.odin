package webview

// Cross-platform native-window seam over the vendored webview/webview C API.
//
// The Sleipnir runtime calls the Odin-friendly procedures below (open / set_html / run / destroy / …)
// and never sees a C type. The procedures in THIS file are backend-agnostic: they bind only the
// webview/webview C API (webview_create/run/navigate/bind/eval/dispatch/…), which is identical on every
// OS, so they compile and behave the same on Linux (WebKitGTK) and macOS (Cocoa/WKWebView). The
// platform-specific half of the seam — window controls, close interception, the `sleipnir://` asset
// scheme and the windowless loop — lives in bindings_linux.odin / bindings_darwin.odin behind the same
// Odin procedure names, per AGENTS.md's runtime/platform separation.
//
// Links the vendored webview/webview C API (native/libwebview.a — build it with
// platform/webview/native/build_libwebview.sh). The platform frameworks / libraries libwebview.a itself
// references (WebKitGTK + libstdc++ on Linux, WebKit + Cocoa on macOS) are supplied by the build command
// (see the Makefile / the `sleipnir` CLI), so they stay out of the source.

import "base:runtime"
import "core:c"
import "core:strings"

// Opaque native WebView handle held by the runtime.
Instance :: distinct rawptr

// The runtime supplies this to `register_asset_scheme` so the platform scheme
// handler can turn a request path into bytes without the runtime ever seeing a
// WebKit type. `ok=false` means a genuine miss — the handler answers not-found.
Asset_Resolver :: #type proc(path: string, arg: rawptr) -> (data: []u8, content_type: string, ok: bool)

@(private)
webview_t :: distinct rawptr

@(private)
Size_Hint :: enum c.int {
	None  = 0, // resizable
	Min   = 1,
	Max   = 2,
	Fixed = 3,
}

// Callback for a JS function bound with `bind`. It is invoked by the WebView
// with C calling convention (no Odin context), so the runtime recovers its
// state from `arg` — the pointer passed to `bind`. `id` identifies the call for
// `respond`; `req` is a JSON array of the JS arguments.
Bind_Callback :: #type proc "c" (id: cstring, req: cstring, arg: rawptr)

// Callback scheduled onto the run-loop thread by `webview_dispatch`. webview is
// not thread-safe, so anything touching it from another thread rides this.
@(private)
Dispatch_Callback :: #type proc "c" (w: webview_t, arg: rawptr)

// The runtime callback fired (on the UI/loop thread) when the user requests closing a window.
// `arg` is the pointer the runtime handed to on_close_request; the runtime recovers its state
// from it and applies the window's close behavior. The native destroy is always vetoed. The
// platform backend (bindings_linux.odin / bindings_darwin.odin) wires this onto its native
// close signal; the type is shared so both backends present the same on_close_request signature.
Close_Callback :: #type proc "c" (arg: rawptr)

foreign import wv "native/libwebview.a"

@(default_calling_convention = "c")
foreign wv {
	webview_create :: proc(debug: c.int, window: rawptr) -> webview_t ---
	webview_destroy :: proc(w: webview_t) -> c.int ---
	webview_run :: proc(w: webview_t) -> c.int ---
	webview_terminate :: proc(w: webview_t) -> c.int ---
	webview_set_title :: proc(w: webview_t, title: cstring) -> c.int ---
	webview_set_size :: proc(w: webview_t, width, height: c.int, hint: Size_Hint) -> c.int ---
	webview_set_html :: proc(w: webview_t, html: cstring) -> c.int ---
	webview_navigate :: proc(w: webview_t, url: cstring) -> c.int ---
	webview_bind :: proc(w: webview_t, name: cstring, fn: Bind_Callback, arg: rawptr) -> c.int ---
	webview_return :: proc(w: webview_t, id: cstring, status: c.int, result: cstring) -> c.int ---
	webview_eval :: proc(w: webview_t, js: cstring) -> c.int ---
	webview_dispatch :: proc(w: webview_t, fn: Dispatch_Callback, arg: rawptr) -> c.int ---
	webview_get_native_handle :: proc(w: webview_t, kind: c.int) -> rawptr ---
}

// webview_get_native_handle kind selectors (webview.h webview_native_handle_kind_t). Backend-agnostic
// selectors: UI_WINDOW yields the top-level window (GtkWindow* on WebKitGTK, NSWindow* on Cocoa) and
// BROWSER_CONTROLLER the web-view controller (WebKitWebView* / WKWebView*). The platform backend
// interprets the returned rawptr; the runtime never sees it.
@(private)
UI_WINDOW :: c.int(0)
@(private)
BROWSER_CONTROLLER :: c.int(2)

// Open a native window sized from the config. `resizable` chooses the size hint
// (a fixed window is pinned to width×height); `debug` enables the WebKit
// inspector. Returns ok=false when the platform WebView cannot be created; the
// caller logs and surfaces a structured error.
open :: proc(title: string, width, height: int, resizable := true, debug := false) -> (Instance, bool) {
	w := webview_create(c.int(debug ? 1 : 0), nil)
	if w == nil {
		return nil, false
	}
	webview_set_title(w, temp_cstring(title))
	webview_set_size(w, c.int(width), c.int(height), size_hint(resizable))
	return Instance(w), true
}

// Change the native window title. webview copies the string synchronously, so a
// temp-allocator cstring is sufficient.
set_title :: proc(inst: Instance, title: string) {
	webview_set_title(webview_t(inst), temp_cstring(title))
}

// Resize the native window. `resizable` selects the same size hint as `open`, so a
// window created fixed stays fixed at the new size.
set_size :: proc(inst: Instance, width, height: int, resizable := true) {
	webview_set_size(webview_t(inst), c.int(width), c.int(height), size_hint(resizable))
}

// Map the runtime's resizable flag onto the native size hint, keeping the
// platform-private Size_Hint enum from leaking past this seam (AGENTS.md).
@(private)
size_hint :: proc(resizable: bool) -> Size_Hint {
	return .None if resizable else .Fixed
}

// Replace the window contents with a static HTML string.
set_html :: proc(inst: Instance, html: string) {
	webview_set_html(webview_t(inst), temp_cstring(html))
}

// Point the window at a URL (e.g. the Vite dev server). Returns ok=false when
// the native call rejects the request synchronously (webview_error_t != OK); a
// server that is merely unreachable still returns ok — WebKit renders its own
// error page asynchronously, so the caller cannot detect that here.
navigate :: proc(inst: Instance, url: string) -> bool {
	return webview_navigate(webview_t(inst), temp_cstring(url)) == 0
}

// The native top-level window handle (GtkWindow* on WebKitGTK, NSWindow* on Cocoa), or nil if the
// WebView cannot supply it. Returned as an opaque rawptr so no toolkit type crosses this seam:
// sibling capabilities (e.g. dialogs) hand it back to their own platform backend to parent a modal
// dialog. UI-thread-only, like every other WebView operation.
native_window :: proc(inst: Instance) -> rawptr {
	return webview_get_native_handle(webview_t(inst), UI_WINDOW)
}

// Bind a native callback to a new global JS function `name`. `arg` is handed
// back to every call so the runtime can recover its state. Returns ok=false if a
// binding with that name already exists.
bind :: proc(inst: Instance, name: string, callback: Bind_Callback, arg: rawptr) -> bool {
	return webview_bind(webview_t(inst), temp_cstring(name), callback, arg) == 0
}

// Respond to a bound call identified by `id`. `status` 0 resolves the JS promise
// with `result`; any other value rejects it. `result` must be valid JSON (or ""
// for JS `undefined`). `id` is passed straight back from the `Bind_Callback`.
respond :: proc(inst: Instance, id: cstring, status: int, result: string) -> bool {
	return webview_return(webview_t(inst), id, c.int(status), temp_cstring(result)) == 0
}

// A pending eval marshalled onto the run-loop thread. Heap-allocated by `eval`
// and freed by `run_eval_job` once the JavaScript has been evaluated.
@(private)
Eval_Job :: struct {
	js: cstring,
}

// Evaluate JavaScript in the current page. Safe to call from any thread: because
// webview is not thread-safe, the work is scheduled onto the run-loop thread via
// webview_dispatch rather than run inline. The runtime uses this to push
// Odin -> JS events (ticket 03), which originate on a background timer thread.
eval :: proc(inst: Instance, js: string) {
	job := new(Eval_Job)
	job.js = strings.clone_to_cstring(js)
	webview_dispatch(webview_t(inst), run_eval_job, job)
}

// Runs on the run-loop thread. Re-establishes an Odin context (the C caller has
// none) with the default heap allocator that `eval` allocated against, evaluates
// the queued JS, then frees the job.
@(private)
run_eval_job :: proc "c" (w: webview_t, arg: rawptr) {
	context = runtime.default_context()
	job := (^Eval_Job)(arg)
	webview_eval(w, job.js)
	delete(job.js)
	free(job)
}

// Enter the native event loop; blocks until the window closes.
run :: proc(inst: Instance) {
	webview_run(webview_t(inst))
}

// Request the native event loop to exit, so a blocked `run` returns. Safe to call
// from any thread: webview schedules the termination onto the run-loop thread. The
// runtime uses this for programmatic shutdown (close()); user-initiated window
// close returns from `run` on its own.
terminate :: proc(inst: Instance) {
	webview_terminate(webview_t(inst))
}

// Tear down the native WebView. Call after `run` returns.
destroy :: proc(inst: Instance) {
	webview_destroy(webview_t(inst))
}

// webview copies these strings synchronously (window title / load_html / navigate), so
// a temp-allocator cstring that outlives the single call is sufficient.
@(private)
temp_cstring :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}
