package sleipnir

import "base:runtime"
import "core:encoding/json"
import webview "../platform/webview"

// The JS -> Odin half of the bridge (ticket 03 transport). The JS-reachable surface is a
// bound function, window.__sleipnir_invoke, which carries every invoke request and returns
// its response as the resolved (or rejected) value of a native Promise. Events (Odin -> JS)
// are the separate __sleipnir_receive channel added in Milestone 4.
//
// 0.4.0 ticket 07 makes the bridge PER-WINDOW: every window binds its own __sleipnir_invoke
// carrying a Window_Bridge, so each invocation knows WHICH window it came from (prompt §23).
// The bind's `arg` is the window's Window_Bridge, recovered in on_invoke; its window id is
// stamped onto the command context (dispatch), and the response goes back on that window's
// own native view. The main window is wired the same way (register_bridge below), so the
// 0.3.0 single-window app is just the one-window case of the general path.

// Per-window bridge binding (0.4.0 ticket 07). Handed to webview.bind as the invoke callback's
// `arg` so on_invoke can recover the originating window without any URL parsing (§10). Heap-owned
// by app.allocator and freed with the window record (free_window_record); window_id aliases the
// record's own id clone (freed once, by the record) and view aliases the window's native handle.
Window_Bridge :: struct {
	app:       ^App,
	window_id: string, // aliases Window.id (app.allocator); the originating-window id (§23)
	view:      webview.Instance, // the window's own native handle; where this window's responses go
}

// Bind this window's __sleipnir_invoke to a fresh Window_Bridge and record it on the window so
// the id is threaded into every command context and the response returns on the right view. The
// binding is freed when the window record is freed. UI-thread-only (touches the WebView).
@(private)
bind_window_bridge :: proc(app: ^App, win: ^Window) {
	if win.view == nil {
		return
	}
	b := new(Window_Bridge, app.allocator)
	b.app = app
	b.window_id = win.id
	b.view = win.view
	win.bridge = b
	webview.bind(win.view, "__sleipnir_invoke", on_invoke, b)
}

// Wire the implicit main window's bridge (0.4.0 ticket 07). Called by create after
// open_main_window has registered "main"; the main window is bridged and its native-close
// interception connected exactly like any other window (wire_window), so the single-window
// app rides the general per-window path.
register_bridge :: proc(app: ^App) {
	if win, found := window_lookup(app, MAIN_WINDOW_ID); found {
		wire_window(app, win)
	}
}

// C-convention callback fired by the WebView when JS calls __sleipnir_invoke.
// It cannot see Odin's context implicitly, so it re-establishes one and recovers
// the Window_Bridge from `arg` (the pointer handed to `bind`) — its app and its
// originating window id. Every failure becomes a structured error response rejected
// on the JS promise — the native process never panics on hostile or malformed input.
@(private)
on_invoke :: proc "c" (id: cstring, req: cstring, arg: rawptr) {
	context = runtime.default_context()
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	bridge := (^Window_Bridge)(arg)
	app := bridge.app

	// `req` is a JSON array of the JS call arguments; invoke() passes exactly
	// one — the stringified request envelope.
	envelope, ok := first_string_arg(string(req))
	if !ok {
		respond_error(bridge.view, id, protocol_error("bridge received a malformed argument list", "bad_arguments"))
		return
	}

	// parse_request validates the whole versioned envelope (protocol version,
	// type and id) and hands back the exact structured failure, so the bridge just
	// forwards it — the contract lives in protocol.odin, not here. These are
	// pre-dispatch failures, so no operation name is stamped.
	request, perr, parsed := parse_request(envelope)
	if !parsed {
		respond_error(bridge.view, id, perr)
		return
	}

	// Stamp the originating window id so window-scoped commands (prompt §23) can read it.
	response := dispatch(app, request, bridge.window_id)
	data, serialized := serialize_response(response)
	if !serialized {
		respond_error(bridge.view, id, Protocol_Error{code = error_code_string(.SERIALIZATION_FAILED), message = "could not serialise the response"})
		return
	}
	webview.respond(bridge.view, id, response.ok ? 0 : 1, data)
}

// Decode the JSON argument array and return its first element as a string.
@(private = "file")
first_string_arg :: proc(req: string) -> (string, bool) {
	value, err := json.parse_string(req, allocator = context.temp_allocator)
	if err != .None {
		return "", false
	}
	array, is_array := value.(json.Array)
	if !is_array || len(array) == 0 {
		return "", false
	}
	s, is_string := array[0].(json.String)
	if !is_string {
		return "", false
	}
	return s, true
}

// Reject the JS promise with a structured error, and log it natively (the
// frontend may not surface it). Used for failures that occur before or instead
// of a normal dispatched response, so the Protocol_Error carries no operation.
// Answers on the originating window's own view (0.4.0 ticket 07 per-window bridge).
@(private = "file")
respond_error :: proc(view: webview.Instance, id: cstring, perr: Protocol_Error) {
	debug_log("[sleipnir] bridge error %s: %s", perr.code, perr.message)
	response := Response {
		type  = "response",
		ok    = false,
		error = perr,
	}
	data, ok := serialize_response(response)
	if !ok {
		data = `{"protocol":1,"type":"response","ok":false,"error":{"code":"SERIALIZATION_FAILED","message":"serialisation failed"}}`
	}
	webview.respond(view, id, 1, data)
}
