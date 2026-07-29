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

import "base:runtime"
import "core:c"
import "core:fmt"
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

// webview_get_native_handle kind selectors (webview.h webview_native_handle_kind_t).
@(private)
UI_WINDOW :: c.int(0) // top-level window: GtkWindow* on the WebKitGTK backend
@(private)
BROWSER_CONTROLLER :: c.int(2)

// G_IO_ERROR_NOT_FOUND from gio — the error code a missing static asset finishes
// its request with (a real WebKit not-found, not an empty body).
@(private)
G_IO_ERROR_NOT_FOUND :: c.int(1)

// WebKitGTK / GLib symbols the production asset scheme needs. They ride the same
// pkg-config link line as libwebview (webkit2gtk-4.1 transitively pulls in
// gio/gobject/glib) and stay behind this seam so no WebKit or glib type reaches
// the runtime — the runtime only ever hands us an Asset_Resolver.
foreign import webkit "system:webkit2gtk-4.1"
foreign import gio "system:gio-2.0"
foreign import gobject "system:gobject-2.0"
foreign import glib "system:glib-2.0"

@(default_calling_convention = "c")
foreign webkit {
	webkit_web_view_get_context :: proc(web_view: rawptr) -> rawptr ---
	webkit_web_context_register_uri_scheme :: proc(ctx: rawptr, scheme: cstring, callback: Scheme_Callback, user_data: rawptr, destroy: rawptr) ---
	webkit_uri_scheme_request_get_path :: proc(request: rawptr) -> cstring ---
	webkit_uri_scheme_request_finish :: proc(request: rawptr, stream: rawptr, stream_length: i64, content_type: cstring) ---
	webkit_uri_scheme_request_finish_error :: proc(request: rawptr, error: rawptr) ---
}

@(default_calling_convention = "c")
foreign gio {
	g_memory_input_stream_new_from_data :: proc(data: rawptr, len: int, destroy: rawptr) -> rawptr ---
	g_io_error_quark :: proc() -> u32 ---
}

@(default_calling_convention = "c")
foreign gobject {
	g_object_unref :: proc(obj: rawptr) ---
}

@(default_calling_convention = "c")
foreign glib {
	g_error_new_literal :: proc(domain: u32, code: c.int, message: cstring) -> rawptr ---
	g_error_free :: proc(error: rawptr) ---
}

@(private)
Scheme_Callback :: #type proc "c" (request: rawptr, user_data: rawptr)

// Carries the runtime's resolver across the C scheme handler. Allocated once by
// register_asset_scheme and handed to WebKit as the scheme's user_data; the
// scheme lives until the process exits, so it is never freed.
@(private)
Scheme_Context :: struct {
	resolver: Asset_Resolver,
	arg:      rawptr,
}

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

// Register the production `sleipnir://` URI scheme so the embedded frontend is
// served in-process from `resolver`, with no HTTP server and no Node.js. Reaches
// the WebKitWebContext through the native WebView handle and installs a C handler
// that streams the resolver's bytes; a resolver miss becomes a real not-found.
//
// Call after `open` (the WebView, and thus its handle and context, exist as soon
// as webview_create returns) and before navigating to a sleipnir:// URL. Returns
// ok=false if the native handle or context is unavailable, so the caller can
// surface a structured error instead of navigating to a dead scheme.
register_asset_scheme :: proc(inst: Instance, resolver: Asset_Resolver, arg: rawptr) -> bool {
	handle := webview_get_native_handle(webview_t(inst), BROWSER_CONTROLLER)
	if handle == nil {
		return false
	}
	ctx := webkit_web_view_get_context(handle)
	if ctx == nil {
		return false
	}
	sc := new(Scheme_Context) // program-lifetime; the scheme outlives every request
	sc.resolver = resolver
	sc.arg = arg
	webkit_web_context_register_uri_scheme(ctx, "sleipnir", scheme_handler, sc, nil)
	return true
}

// Runs on the run-loop thread with C calling convention (no Odin context), once
// per sleipnir:// request. It re-establishes a context, asks the runtime resolver
// for the path's bytes, and either streams them back or finishes the request with
// a real not-found error. Each resolution is logged so a headless run can verify
// the embedded assets loaded (pixel screenshots are unavailable on this box).
@(private)
scheme_handler :: proc "c" (request: rawptr, user_data: rawptr) {
	context = runtime.default_context()
	sc := (^Scheme_Context)(user_data)
	path := string(webkit_uri_scheme_request_get_path(request))
	data, content_type, ok := sc.resolver(path, sc.arg)
	if !ok {
		fmt.eprintfln("[sleipnir] asset %q -> not found", path)
		err := g_error_new_literal(g_io_error_quark(), G_IO_ERROR_NOT_FOUND, "sleipnir: asset not found")
		webkit_uri_scheme_request_finish_error(request, err)
		g_error_free(err)
		return
	}
	fmt.eprintfln("[sleipnir] asset %q -> hit (%s, %d bytes)", path, content_type, len(data))

	// The bytes are the compiled-in []u8 (program lifetime), so a nil destroy is
	// safe. WebKit takes its own ref on the stream and copies content_type, so we
	// release both once finish returns.
	stream := g_memory_input_stream_new_from_data(raw_data(data), len(data), nil)
	ct := strings.clone_to_cstring(content_type)
	webkit_uri_scheme_request_finish(request, stream, i64(len(data)), ct)
	delete(ct)
	g_object_unref(stream)
}

// The native top-level window handle (GtkWindow* on this backend), or nil if the
// WebView cannot supply it. Returned as an opaque rawptr so no GTK type crosses
// this seam: sibling capabilities (e.g. dialogs) hand it back to their own
// platform backend to parent a modal dialog. UI-thread-only, like every other
// WebView operation.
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

// webview copies these strings synchronously (GTK window title / load_html), so
// a temp-allocator cstring that outlives the single call is sufficient.
@(private)
temp_cstring :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}
