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
	webview_set_title :: proc(w: webview_t, title: cstring) -> c.int ---
	webview_set_size :: proc(w: webview_t, width, height: c.int, hint: Size_Hint) -> c.int ---
	webview_set_html :: proc(w: webview_t, html: cstring) -> c.int ---
	webview_navigate :: proc(w: webview_t, url: cstring) -> c.int ---
	webview_bind :: proc(w: webview_t, name: cstring, fn: Bind_Callback, arg: rawptr) -> c.int ---
	webview_return :: proc(w: webview_t, id: cstring, status: c.int, result: cstring) -> c.int ---
	webview_eval :: proc(w: webview_t, js: cstring) -> c.int ---
	webview_dispatch :: proc(w: webview_t, fn: Dispatch_Callback, arg: rawptr) -> c.int ---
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

// Point the window at a URL (e.g. the Vite dev server). Returns ok=false when
// the native call rejects the request synchronously (webview_error_t != OK); a
// server that is merely unreachable still returns ok — WebKit renders its own
// error page asynchronously, so the caller cannot detect that here.
navigate :: proc(inst: Instance, url: string) -> bool {
	return webview_navigate(webview_t(inst), temp_cstring(url)) == 0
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
