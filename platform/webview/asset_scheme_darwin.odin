package webview

// Darwin production asset scheme (0.5.0 macOS port, ticket 05): serve the embedded frontend over the
// `sleipnir://` custom scheme through WKWebView's WKURLSchemeHandler, the counterpart of the Linux
// WebKitGTK register-uri-scheme path, so a production build loads its single-binary assets with no dev
// server and no HTTP server.
//
// Resolved design question (the ticket's first task): WKWebView copies its WKWebViewConfiguration when the
// view is initialised, so a URL scheme handler MUST be set on the configuration BEFORE the view is created;
// it cannot be added to a live WKWebView. The vendored webview library creates the WKWebView (and its
// configuration) internally, and register_asset_scheme is called AFTER that — so neither the public WKWebView
// API nor the seam's call ordering can install the handler on the live view. Rejected alternatives: a
// loopback HTTP server (AGENTS.md forbids a runtime server for production assets) and a file:// load (loses
// the resolver's SPA fallback and 404 semantics, and changes the origin). The chosen resolution: a tiny hook
// in the vendored Cocoa backend registers our handler on the configuration at creation time
// (cocoa_webkit.hh window_settings → sleipnir_asset_scheme_handler), and the handler resolves each task
// through a package-global resolver that register_asset_scheme sets later. So the handler is installed early
// (per WKWebView) but only answers once the runtime has wired the resolver — and a dev build, which never
// registers a resolver nor navigates sleipnir://, simply never invokes it.
//
// The handler runs on the main thread (WKWebView dispatches scheme tasks there) and answers synchronously
// from app.assets, which is immutable after startup — so it needs no lock. No AppKit type crosses the seam
// (§18): the runtime hands only the Asset_Resolver (path → bytes/content-type) and its arg.

import NS "core:sys/darwin/Foundation"
import "base:intrinsics"
import "base:runtime"

// objc_send stand-ins for the classes this backend messages that Odin's Foundation does not bind. Dispatch is
// dynamic; the attribute only names a receiver class for the compiler.
@(private)
@(objc_class = "NSObject")
Scheme_Handler :: struct {
	using _: NS.Object,
}
@(private)
@(objc_class = "NSObject")
Scheme_Task :: struct {
	using _: NS.Object,
}
@(private)
@(objc_class = "NSURLResponse")
URL_Response :: struct {
	using _: NS.Object,
}
@(private)
@(objc_class = "NSHTTPURLResponse")
HTTP_Response :: struct {
	using _: NS.Object,
}

// The one resolver + arg the scheme handler answers from (set by register_asset_scheme). A single global is
// exact: every window shares one embedded archive, and the handler is stateless. UI-thread-only.
@(private)
asset_resolver_proc: Asset_Resolver
@(private)
asset_resolver_arg: rawptr

// The registered handler class and the single shared instance vended to the vendored backend.
@(private)
scheme_handler_class: NS.Class
@(private)
scheme_handler_instance: NS.id

// Register the production `sleipnir://` scheme resolver (ticket 05). The handler object itself is installed on
// each WKWebView's configuration at creation by the vendored backend (which calls
// sleipnir_asset_scheme_handler); this call just wires the resolver the handler answers from, so it is
// effectively "arm the handler". Returns false only if the handler object could not be created (so the caller
// surfaces a structured error instead of navigating to a dead scheme). UI-thread-only.
register_asset_scheme :: proc(inst: Instance, resolver: Asset_Resolver, arg: rawptr) -> bool {
	asset_resolver_proc = resolver
	asset_resolver_arg = arg
	return ensure_scheme_handler() != nil
}

// Lazily register the handler class and create the shared instance. Called both from register_asset_scheme
// and (via the exported C hook below) from the vendored backend at WKWebView creation, so it must be safe to
// call before the resolver is wired. Returns the instance, or nil on failure.
@(private)
ensure_scheme_handler :: proc() -> NS.id {
	if scheme_handler_instance != nil {
		return scheme_handler_instance
	}
	cls := NS.objc_lookUpClass("SleipnirSchemeHandler")
	if cls == nil {
		cls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSObject"), "SleipnirSchemeHandler", 0)
		if cls == nil {
			return nil
		}
		if proto := NS.objc_getProtocol("WKURLSchemeHandler"); proto != nil {
			NS.class_addProtocol(cls, proto)
		}
		NS.class_addMethod(cls, NS.sel_registerName("webView:startURLSchemeTask:"), auto_cast on_start_scheme_task, "v@:@@")
		NS.class_addMethod(cls, NS.sel_registerName("webView:stopURLSchemeTask:"), auto_cast on_stop_scheme_task, "v@:@@")
		NS.objc_registerClassPair(cls)
	}
	scheme_handler_class = cls
	obj := NS.class_createInstance(cls, 0)
	if obj == nil {
		return nil
	}
	scheme_handler_instance = intrinsics.objc_send(NS.id, (^Scheme_Handler)(obj), "init")
	return scheme_handler_instance
}

// The C hook the vendored Cocoa backend calls at WKWebView creation to obtain the handler to install on the
// configuration (a weak extern there, so a build without this symbol just skips the scheme). Exported with C
// linkage under the name the patch references. Safe to call before the resolver is wired — the handler only
// reads the resolver when a task actually arrives.
@(export)
@(link_name = "sleipnir_asset_scheme_handler")
sleipnir_asset_scheme_handler :: proc "c" () -> rawptr {
	context = runtime.default_context()
	return rawptr(ensure_scheme_handler())
}

// webView:startURLSchemeTask: — a sleipnir:// resource was requested. Resolve the URL's path through the
// runtime resolver and answer the task: a hit streams the bytes with the resolver's content type; a miss (or
// no resolver wired) answers a 404. Runs on the main thread and completes synchronously (app.assets is
// immutable after startup). Mirrors the Linux scheme handler's serve/404 behaviour.
@(private)
on_start_scheme_task :: proc "c" (self: NS.id, cmd: NS.SEL, webview: NS.id, task: NS.id) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	req := intrinsics.objc_send(^NS.URLRequest, (^Scheme_Task)(task), "request")
	if req == nil {
		respond_not_found(task, nil)
		return
	}
	url := intrinsics.objc_send(^NS.URL, req, "URL")
	if url == nil {
		respond_not_found(task, nil)
		return
	}
	path_ns := intrinsics.objc_send(^NS.String, url, "path")
	path := path_ns != nil ? NS.String_odinString(path_ns) : ""

	if asset_resolver_proc == nil {
		respond_not_found(task, url)
		return
	}
	data, content_type, ok := asset_resolver_proc(path, asset_resolver_arg)
	if !ok {
		respond_not_found(task, url)
		return
	}
	respond_ok(task, url, data, content_type)
}

// webView:stopURLSchemeTask: — the task was cancelled. We answer synchronously in start, so there is nothing
// in flight to stop.
@(private)
on_stop_scheme_task :: proc "c" (self: NS.id, cmd: NS.SEL, webview: NS.id, task: NS.id) {
}

// Answer a task with a 200 response (content type + length) followed by the bytes. The NSURLResponse and
// NSData are autorelease-free allocations released after the task has copied what it needs.
@(private)
respond_ok :: proc(task: NS.id, url: ^NS.URL, data: []u8, content_type: string) {
	mime := ns_menu_string(content_type)
	defer intrinsics.objc_send(nil, mime, "release")
	resp := intrinsics.objc_send(^URL_Response, URL_Response, "alloc")
	resp = intrinsics.objc_send(
		^URL_Response,
		resp,
		"initWithURL:MIMEType:expectedContentLength:textEncodingName:",
		url,
		mime,
		NS.Integer(len(data)),
		NS.id(nil),
	)
	defer intrinsics.objc_send(nil, resp, "release")
	intrinsics.objc_send(nil, (^Scheme_Task)(task), "didReceiveResponse:", resp)

	ptr: rawptr = len(data) > 0 ? raw_data(data) : nil
	nsdata := intrinsics.objc_send(^NS.Data, NS.Data, "dataWithBytes:length:", ptr, NS.UInteger(len(data)))
	intrinsics.objc_send(nil, (^Scheme_Task)(task), "didReceiveData:", nsdata)
	intrinsics.objc_send(nil, (^Scheme_Task)(task), "didFinish")
}

// Answer a task with an empty HTTP 404 — the honest "missing asset" the Linux handler also returns, so SPA
// fallback and genuine not-found stay a runtime-resolver decision, not a native one. When `url` is nil
// (a malformed task) the task is simply finished with no response.
@(private)
respond_not_found :: proc(task: NS.id, url: ^NS.URL) {
	if url == nil {
		intrinsics.objc_send(nil, (^Scheme_Task)(task), "didFinish")
		return
	}
	resp := intrinsics.objc_send(^HTTP_Response, HTTP_Response, "alloc")
	resp = intrinsics.objc_send(
		^HTTP_Response,
		resp,
		"initWithURL:statusCode:HTTPVersion:headerFields:",
		url,
		NS.Integer(404),
		NS.id(nil),
		NS.id(nil),
	)
	defer intrinsics.objc_send(nil, resp, "release")
	intrinsics.objc_send(nil, (^Scheme_Task)(task), "didReceiveResponse:", resp)
	intrinsics.objc_send(nil, (^Scheme_Task)(task), "didFinish")
}
