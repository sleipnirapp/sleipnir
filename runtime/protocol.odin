package sleipnir

import "core:encoding/json"
import "core:strings"

// The JSON RPC protocol shared by JavaScript and Odin. This is the contract;
// keep it deterministic, versionable and backwards compatible (see AGENTS.md).
//
// `payload` is carried as raw JSON text on both the request and the response,
// so a command handler owns the (de)serialisation of its own argument and
// result types (no framework-wide schema, no hidden marshalling).

Request :: struct {
	id:      string,
	type:    string, // "invoke"
	command: string,
	payload: string, // raw JSON, decoded per-command
}

Protocol_Error :: struct {
	code:    string,
	message: string,
}

Response :: struct {
	id:      string,
	type:    string, // "response"
	ok:      bool,
	payload: string, // raw JSON
	error:   Maybe(Protocol_Error),
}

// Parse an incoming JavaScript message. Never crashes on malformed input: any
// decode failure or shape mismatch returns ok=false. The parse tree is built in
// the temp allocator; the returned strings are cloned into `context.allocator`
// so the Request outlives that tree.
parse_request :: proc(data: string) -> (request: Request, ok: bool) {
	value, err := json.parse_string(data, allocator = context.temp_allocator)
	if err != .None {
		return {}, false
	}
	obj, is_obj := value.(json.Object)
	if !is_obj {
		return {}, false
	}

	request.id = strings.clone(object_string(obj, "id"))
	request.type = strings.clone(object_string(obj, "type"))
	request.command = strings.clone(object_string(obj, "command"))

	// Re-serialise the payload subtree back to raw JSON text so per-command
	// handlers can unmarshal it into their own types.
	if payload_value, has_payload := obj["payload"]; has_payload {
		if text, unparse_err := json.unparse(payload_value); unparse_err == nil {
			request.payload = text
		}
	}
	return request, true
}

// Serialise a successful or error response to JSON. Keys are written in a fixed
// order so the wire format is deterministic (see AGENTS.md). On success the
// raw-JSON `payload` is embedded as a JSON value (not a quoted string); an error
// response carries the structured { code, message } instead. Returns ok=false
// only when the payload is not valid JSON.
serialize_response :: proc(response: Response) -> (data: string, ok: bool) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"id":`)
	write_json_string(&b, response.id)
	strings.write_string(&b, `,"type":"response","ok":`)
	strings.write_string(&b, response.ok ? "true" : "false")

	if err, is_err := response.error.?; is_err {
		strings.write_string(&b, `,"error":{"code":`)
		write_json_string(&b, err.code)
		strings.write_string(&b, `,"message":`)
		write_json_string(&b, err.message)
		strings.write_byte(&b, '}')
	} else {
		payload := response.payload if response.payload != "" else "null"
		// Never emit invalid JSON: a handler returning garbage fails the response
		// rather than corrupting the wire.
		if _, parse_err := json.parse_string(payload, allocator = context.temp_allocator);
		   parse_err != .None {
			return "", false
		}
		strings.write_string(&b, `,"payload":`)
		strings.write_string(&b, payload)
	}

	strings.write_byte(&b, '}')
	return strings.to_string(b), true
}

// Serialise an Odin -> JS event to JSON with keys in a fixed order, matching
// serialize_response's determinism (see AGENTS.md). `payload` is raw JSON text
// embedded as a value — exactly like a successful response payload — so an
// event's emitter owns its own marshalling. Returns ok=false when the payload is
// not valid JSON, so a malformed event is dropped rather than corrupting the
// event channel.
serialize_event :: proc(event: string, payload: string) -> (data: string, ok: bool) {
	body := payload if payload != "" else "null"
	if _, parse_err := json.parse_string(body, allocator = context.temp_allocator);
	   parse_err != .None {
		return "", false
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"event","event":`)
	write_json_string(&b, event)
	strings.write_string(&b, `,"payload":`)
	strings.write_string(&b, body)
	strings.write_byte(&b, '}')
	return strings.to_string(b), true
}

// Read a string-valued object field, or "" when it is absent or not a string.
@(private = "file")
object_string :: proc(obj: json.Object, key: string) -> string {
	value, has := obj[key]
	if !has {
		return ""
	}
	s, is_string := value.(json.String)
	if !is_string {
		return ""
	}
	return s
}

// Write a JSON string literal (quoted and escaped) for `s`, reusing the encoder
// so escaping stays correct for quotes, backslashes and control characters.
@(private = "file")
write_json_string :: proc(b: ^strings.Builder, s: string) {
	encoded, err := json.marshal(s, allocator = context.temp_allocator)
	if err != nil {
		strings.write_string(b, `""`)
		return
	}
	strings.write_bytes(b, encoded)
}
