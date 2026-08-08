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
	// Connect a GObject signal handler, with a destroy-notify that frees the closure's user
	// data when the handler is disconnected (0.4.0 ticket 07 native close interception). Used
	// to intercept the window-manager close on a GtkWindow. GConnectFlags 0 = default (after=0).
	g_signal_connect_data :: proc(instance: rawptr, detailed_signal: cstring, c_handler: Delete_Event_Callback, data: rawptr, destroy_data: Closure_Notify, connect_flags: c.int) -> c.ulong ---
	// Disconnect every handler on `instance` matching `func` (mask G_SIGNAL_MATCH_FUNC). Frees
	// the matched closure's user data via its destroy-notify. Used to drop a window's close
	// handler before its bundled data is freed, when the native window outlives the record.
	g_signal_handlers_disconnect_matched :: proc(instance: rawptr, mask: c.int, signal_id: c.uint, detail: u32, closure: rawptr, func: Delete_Event_Callback, data: rawptr) -> c.uint ---
}

// GSignalMatchType G_SIGNAL_MATCH_FUNC (1 << 3): match a handler by its function pointer alone.
@(private)
G_SIGNAL_MATCH_FUNC :: c.int(8)

// GTK "delete-event" handler: gboolean(GtkWidget*, GdkEvent*, gpointer). Returning TRUE (1)
// vetoes GTK's default destroy, so the runtime — not the toolkit — decides what a user close
// does (hide / destroy / app-exit per the window's close behavior and the lifetime policy).
@(private)
Delete_Event_Callback :: #type proc "c" (widget: rawptr, event: rawptr, user_data: rawptr) -> c.int

// GClosureNotify: frees a closure's user data when the signal handler is disconnected.
@(private)
Closure_Notify :: #type proc "c" (data: rawptr, closure: rawptr)

// The runtime callback fired (on the UI/loop thread) when the user requests closing a window.
// `arg` is the pointer the runtime handed to on_close_request; the runtime recovers its state
// from it and applies the window's close behavior. The native destroy is always vetoed.
Close_Callback :: #type proc "c" (arg: rawptr)

// Bundles the runtime's close callback + its arg across the C signal boundary. Heap-owned by
// on_close_request and freed by close_binding_free when the handler is disconnected (window
// destroyed), so nothing leaks per window.
@(private)
Close_Binding :: struct {
	callback: Close_Callback,
	arg:      rawptr,
}

// Intercept the window-manager close ("delete-event") on this window's GtkWindow so the runtime
// stays in control of what closing does (0.4.0 ticket 07, prompt §9/§21). Without this the
// vendored webview lib would let the toolkit destroy the window (and, on the last window, quit
// the shared run loop) — ignoring the window's configured close behavior and the app's lifetime
// policy. The connected handler vetoes the native destroy (returns TRUE) and invokes `callback`,
// which routes into the runtime's close logic. Returns ok=false when the window handle is
// unavailable. UI-thread-only.
on_close_request :: proc(inst: Instance, callback: Close_Callback, arg: rawptr) -> bool {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return false
	}
	b := new(Close_Binding)
	b.callback = callback
	b.arg = arg
	g_signal_connect_data(win, "delete-event", delete_event_handler, b, close_binding_free, 0)
	return true
}

// Runs on the run-loop thread when the user tries to close the window. Forwards to the runtime
// callback (which re-establishes its own Odin context) and returns TRUE to veto GTK's destroy —
// the window stays until the runtime explicitly destroys it. No allocation here.
@(private)
delete_event_handler :: proc "c" (widget: rawptr, event: rawptr, user_data: rawptr) -> c.int {
	b := (^Close_Binding)(user_data)
	b.callback(b.arg)
	return 1 // TRUE: stop the default handler, so the window is not destroyed by the toolkit
}

// Free the Close_Binding when GLib disconnects the handler (window destroyed). Re-establishes an
// Odin context with the default heap allocator on_close_request allocated against, mirroring the
// eval / run_eval_job cross-context free pattern above.
@(private)
close_binding_free :: proc "c" (data: rawptr, closure: rawptr) {
	context = runtime.default_context()
	free((^Close_Binding)(data))
}

// Drop the close handler on_close_request connected, freeing its bundled Close_Binding (via the
// destroy-notify above). The runtime calls this when a window's registry record — which owns the
// arg the handler carries — is torn down while the native window itself LIVES ON: the main window,
// whose handle is app.view and is destroyed only at app teardown. (A secondary window's own
// webview.destroy already disconnects its handlers, so this is not needed there.) No-op when the
// window handle is unavailable (already destroyed). UI-thread-only.
disconnect_close :: proc(inst: Instance) {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return
	}
	g_signal_handlers_disconnect_matched(win, G_SIGNAL_MATCH_FUNC, 0, 0, nil, delete_event_handler, nil)
}

@(default_calling_convention = "c")
foreign glib {
	g_error_new_literal :: proc(domain: u32, code: c.int, message: cstring) -> rawptr ---
	g_error_free :: proc(error: rawptr) ---
	// Iterate the default GMainContext once (0.4.0 ticket 17 windowless loop). may_block=TRUE
	// blocks until an event is available, exactly as the vendored webview run loop does
	// (g_main_context_iteration(nullptr, TRUE)); nil context selects the global default one.
	g_main_context_iteration :: proc(ctx: rawptr, may_block: c.int) -> c.int ---
	// Schedule `function` to run once on the default GMainContext's thread, waking it if it is
	// blocked in an iteration (0.4.0 ticket 17). Thread-safe — the windowless loop is stopped
	// from another thread this way, mirroring the vendored lib's dispatch-based terminate.
	g_idle_add :: proc(function: G_Idle_Func, data: rawptr) -> c.uint ---
}

// GSourceFunc: a callback g_idle_add runs on the loop thread. Returns G_SOURCE_REMOVE (0) to
// fire once. Used only to set the windowless loop's stop flag from the loop thread.
@(private)
G_Idle_Func :: #type proc "c" (data: rawptr) -> c.int

// GTK3 window operations behind the seam (0.4.0 ticket 06). The native top-level is a
// GtkWindow* (UI_WINDOW handle), which is-a GtkWidget, so show/hide take it directly and
// present raises + focuses it. These ride the same webkit2gtk-4.1 pkg-config link line as
// libwebview (it pulls in gtk-3 transitively), so no extra link flag is needed; no GTK type
// crosses this seam — the runtime only ever hands us an opaque Instance.
foreign import gtk "system:gtk-3"

@(default_calling_convention = "c")
foreign gtk {
	gtk_widget_show :: proc(widget: rawptr) ---
	gtk_widget_hide :: proc(widget: rawptr) ---
	gtk_window_present :: proc(window: rawptr) ---
	gtk_window_iconify :: proc(window: rawptr) ---
	// Richer window controls (0.5.0 ticket 14). All operate on the same GtkWindow* (UI_WINDOW handle)
	// as show/hide/iconify above; they ride the same gtk-3 link line, so no GTK type crosses the seam.
	gtk_window_deiconify :: proc(window: rawptr) ---
	gtk_window_maximize :: proc(window: rawptr) ---
	gtk_window_unmaximize :: proc(window: rawptr) ---
	gtk_window_resize :: proc(window: rawptr, width, height: c.int) ---
	gtk_window_get_size :: proc(window: rawptr, width, height: ^c.int) ---
	gtk_window_set_resizable :: proc(window: rawptr, resizable: c.int) ---
	// Initialise GTK without aborting on failure (GTK3: gboolean gtk_init_check(int*, char***)).
	// Normally webview_create does this; a windowless app (0.4.0 ticket 17) never creates a webview
	// at startup, so it initialises GTK itself before mounting a tray or running the bare loop.
	// Idempotent — a later webview_create calls it again harmlessly. Returns 0 (FALSE) when no
	// display is reachable, so the runtime can fail clearly instead of aborting.
	gtk_init_check :: proc(argc: rawptr, argv: rawptr) -> c.int ---
}

// Windowless run-loop stop flag (0.4.0 ticket 17). Written only on the loop thread (inside the
// g_idle_add callback terminate_windowless schedules) and read only on the loop thread (the loop
// condition), so no atomic is needed — the cross-thread wake is g_idle_add's job, not this flag's.
@(private)
windowless_stop: bool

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

// Map the native window onto the screen (0.4.0 ticket 06 show_window). Restores a
// previously hidden window without disturbing its WebView or frontend state — GTK
// re-maps the same widget. ok=false when the WebView cannot supply its window handle,
// so the runtime can surface WINDOW_OPERATION_FAILED. UI-thread-only.
show :: proc(inst: Instance) -> bool {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return false
	}
	gtk_widget_show(win)
	return true
}

// Unmap the native window (0.4.0 ticket 06 hide_window). The window stays alive — its
// WebView and frontend state are untouched (prompt §21 Hide) — merely not shown; show
// re-maps it. ok=false when the window handle is unavailable. UI-thread-only.
hide :: proc(inst: Instance) -> bool {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return false
	}
	gtk_widget_hide(win)
	return true
}

// Raise the native window and give it keyboard focus (0.4.0 ticket 06 focus_window).
// ok=false when the window handle is unavailable. UI-thread-only.
focus :: proc(inst: Instance) -> bool {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return false
	}
	gtk_window_present(win)
	return true
}

// Iconify (minimise) the native window (0.4.0 ticket 17 Minimized startup). The window stays
// mapped and alive — restored by show/focus (gtk_window_present) — merely iconified. Called at
// startup for a Minimized main window (the window was shown by open, then iconified). ok=false
// when the window handle is unavailable. UI-thread-only.
iconify :: proc(inst: Instance) -> bool {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return false
	}
	gtk_window_iconify(win)
	return true
}

// Un-iconify (restore from minimised) the native window (0.5.0 ticket 14 restore). The counterpart
// of iconify; a no-op on a window that is not iconified. ok=false when the window handle is
// unavailable. UI-thread-only.
deiconify :: proc(inst: Instance) -> bool {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return false
	}
	gtk_window_deiconify(win)
	return true
}

// Maximise the native window (0.5.0 ticket 14 maximize). Reliable on GNOME/Wayland — the compositor
// honours a client maximise request. ok=false when the window handle is unavailable. UI-thread-only.
maximize :: proc(inst: Instance) -> bool {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return false
	}
	gtk_window_maximize(win)
	return true
}

// Un-maximise the native window (0.5.0 ticket 14 restore). A no-op on a window that is not
// maximised. ok=false when the window handle is unavailable. UI-thread-only.
unmaximize :: proc(inst: Instance) -> bool {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return false
	}
	gtk_window_unmaximize(win)
	return true
}

// Resize the native window to width×height (0.5.0 ticket 14 setSize). Unlike set_size above (which
// also re-applies the size hint), this changes only the size, leaving the window's resizability as
// set_resizable last left it. The runtime validates the geometry before calling. ok=false when the
// window handle is unavailable. UI-thread-only.
resize :: proc(inst: Instance, width, height: int) -> bool {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return false
	}
	gtk_window_resize(win, c.int(width), c.int(height))
	return true
}

// Read the native window's current size in logical pixels (0.5.0 ticket 14 getSize). Returns the
// live toolkit size — authoritative even after a user drag-resize. ok=false when the window handle
// is unavailable. UI-thread-only.
get_size :: proc(inst: Instance) -> (width, height: int, ok: bool) {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return 0, 0, false
	}
	w, h: c.int
	gtk_window_get_size(win, &w, &h)
	return int(w), int(h), true
}

// Set whether the user may resize the native window (0.5.0 ticket 14 setResizable). ok=false when
// the window handle is unavailable. UI-thread-only.
set_resizable :: proc(inst: Instance, resizable: bool) -> bool {
	win := webview_get_native_handle(webview_t(inst), UI_WINDOW)
	if win == nil {
		return false
	}
	gtk_window_set_resizable(win, c.int(resizable ? 1 : 0))
	return true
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

// Bring GTK up for a windowless application (0.4.0 ticket 17). A windowless app never creates a
// webview at startup, so nothing has initialised GTK yet — a tray mount or a later window would
// otherwise touch an uninitialised toolkit. Returns false when no display is reachable, so run()
// can fail clearly rather than the GTK call aborting the process. Idempotent (gtk_init_check is),
// so a window created later re-initialising via webview_create is harmless. UI-thread-only.
init_windowless :: proc() -> bool {
	return gtk_init_check(nil, nil) != 0
}

// Run the native event loop with NO window (0.4.0 ticket 17 windowless startup). Iterates the
// global default GMainContext exactly as the vendored webview loop does — so a window created
// later (its own webview on the same default context) is serviced automatically — and a tray and
// background tasks stay live. Blocks until terminate_windowless is called. init_windowless must
// have succeeded first. UI-thread-only (it IS the UI thread once entered).
run_windowless :: proc() {
	windowless_stop = false
	for !windowless_stop {
		g_main_context_iteration(nil, 1) // TRUE: block until the next event
	}
}

// Request the native event loop to exit, so a blocked `run` returns. Safe to call
// from any thread: webview schedules the termination onto the run-loop thread. The
// runtime uses this for programmatic shutdown (close()); user-initiated window
// close returns from `run` on its own.
terminate :: proc(inst: Instance) {
	webview_terminate(webview_t(inst))
}

// Request the windowless loop to exit (0.4.0 ticket 17), the run_windowless counterpart of
// terminate. Safe to call from any thread: g_idle_add schedules the stop onto the loop thread AND
// wakes a blocked iteration, so a background task (a windowless app's only exit source, since it
// has no frontend to drive a tray menu) can shut the app down. A no-op wake if the loop already
// stopped — the queued source just runs against a context nothing is iterating.
terminate_windowless :: proc() {
	g_idle_add(windowless_quit, nil)
}

// Runs on the loop thread (scheduled by terminate_windowless): sets the stop flag so the next loop
// condition check exits, and returns G_SOURCE_REMOVE so it fires exactly once. No Odin context is
// needed — it touches only the package flag.
@(private)
windowless_quit :: proc "c" (data: rawptr) -> c.int {
	windowless_stop = true
	return 0 // G_SOURCE_REMOVE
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
