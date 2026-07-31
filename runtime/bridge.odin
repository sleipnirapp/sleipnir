package sleipnir

import "base:runtime"
import "core:encoding/json"
import webview "../platform/webview"

// The JS -> Odin half of the bridge (ticket 03 transport). The whole
// JS-reachable surface is a single bound function, window.__sleipnir_invoke,
// which carries every invoke request and returns its response as the resolved
// (or rejected) value of a native Promise. Events (Odin -> JS) are the separate
// __sleipnir_receive channel added in Milestone 4.

// Register the single native function JavaScript calls to invoke a command.
register_bridge :: proc(app: ^App) {
	webview.bind(app.view, "__sleipnir_invoke", on_invoke, app)
}

// C-convention callback fired by the WebView when JS calls __sleipnir_invoke.
// It cannot see Odin's context implicitly, so it re-establishes one and recovers
// the App from `arg` (the pointer handed to `bind`). Every failure becomes a
// structured error response rejected on the JS promise — the native process
// never panics on hostile or malformed input.
@(private)
on_invoke :: proc "c" (id: cstring, req: cstring, arg: rawptr) {
	context = runtime.default_context()
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	app := (^App)(arg)

	// `req` is a JSON array of the JS call arguments; invoke() passes exactly
	// one — the stringified request envelope.
	envelope, ok := first_string_arg(string(req))
	if !ok {
		respond_error(app, id, protocol_error("bridge received a malformed argument list", "bad_arguments"))
		return
	}

	// parse_request validates the whole versioned envelope (protocol version,
	// type and id) and hands back the exact structured failure, so the bridge just
	// forwards it — the contract lives in protocol.odin, not here. These are
	// pre-dispatch failures, so no operation name is stamped.
	request, perr, parsed := parse_request(envelope)
	if !parsed {
		respond_error(app, id, perr)
		return
	}

	response := dispatch(app, request)
	data, serialized := serialize_response(response)
	if !serialized {
		respond_error(app, id, Protocol_Error{code = error_code_string(.SERIALIZATION_FAILED), message = "could not serialise the response"})
		return
	}
	webview.respond(app.view, id, response.ok ? 0 : 1, data)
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
@(private = "file")
respond_error :: proc(app: ^App, id: cstring, perr: Protocol_Error) {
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
	webview.respond(app.view, id, 1, data)
}
