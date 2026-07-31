package sleipnir

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// The JSON RPC protocol shared by JavaScript and Odin. This is the contract;
// keep it deterministic, versionable and backwards compatible (see AGENTS.md).
//
// `payload` is carried as raw JSON text on both the request and the response,
// so a command handler owns the (de)serialisation of its own argument and
// result types (no framework-wide schema, no hidden marshalling).
//
// Every wire message carries a `protocol` version as its first key. A request
// must send the version this runtime speaks; a response and an event are stamped
// with it. That lets the frontend SDK discover an incompatible runtime (the
// ticket-07 handshake reads it) and lets this runtime reject a request from an
// incompatible client rather than mis-decoding it.

// The RPC protocol version. Bump only on a breaking change to the wire shapes
// below. This is the single source of truth: the serialisers stamp it and
// parse_request validates against it, so the version lives in exactly one place.
PROTOCOL_VERSION :: 1

Request :: struct {
	protocol: int,
	id:       string,
	type:     string, // "invoke"
	command:  string,
	payload:  string, // raw JSON, decoded per-command
}

Protocol_Error :: struct {
	code:      string,
	message:   string,
	operation: string,     // the command/capability name; stamped centrally by dispatch(). "" (absent for pre-dispatch failures) is omitted from the wire.
	details:   json.Value, // optional structured context; a nil value is omitted from the wire
}

// Build the `details` object carrying the specific transport failure that the
// §21 PROTOCOL_ERROR code collapses (bad envelope / unsupported version / decode).
// Allocated in the temp allocator so a rejected message frees with the request.
@(private)
reason_details :: proc(reason: string) -> json.Value {
	d := make(json.Object, 1, context.temp_allocator)
	d["reason"] = reason
	return d
}

// A transport-level PROTOCOL_ERROR carrying its specific reason in details.
@(private)
protocol_error :: proc(message, reason: string) -> Protocol_Error {
	return Protocol_Error {
		code = error_code_string(.PROTOCOL_ERROR),
		message = message,
		details = reason_details(reason),
	}
}

Response :: struct {
	id:      string,
	type:    string, // "response"
	ok:      bool,
	payload: string, // raw JSON
	error:   Maybe(Protocol_Error),
}

// Parse and validate an incoming JavaScript message as an invoke request. Never
// crashes on malformed or hostile input: every rejection returns ok=false with a
// structured Protocol_Error naming the failure, so the bridge answers with an
// error response instead of panicking.
//
// Validation runs in a fixed order and stops at the first failure:
//
//   - the envelope must be a JSON object (else INVALID_MESSAGE);
//   - it must carry a numeric `protocol` version — absent/non-numeric is
//     INVALID_MESSAGE, a value this runtime does not speak is PROTOCOL_MISMATCH;
//   - `type` must be "invoke" (else INVALID_MESSAGE);
//   - `id` must be a non-empty string (AGENTS.md: every invocation is identifiable).
//
// An absent `command` is allowed through — it dispatches to UNKNOWN_COMMAND, so a
// missing command is one uniform failure rather than two. The parse tree is built
// in the temp allocator; on the success path the returned strings are cloned into
// context.allocator so the Request outlives it. Nothing is cloned on a rejection
// path, so a rejected message allocates nothing lasting.
parse_request :: proc(data: string) -> (request: Request, err: Protocol_Error, ok: bool) {
	// Every transport-level rejection is one code — PROTOCOL_ERROR (X5): the granular
	// parse/version/decode failures collapse into it, and the specific failure is
	// carried in details.reason so a client can still tell them apart.
	value, parse_err := json.parse_string(data, allocator = context.temp_allocator)
	if parse_err != .None {
		return {}, protocol_error("could not parse the RPC request", "malformed_json"), false
	}
	obj, is_obj := value.(json.Object)
	if !is_obj {
		return {}, protocol_error("the RPC request must be a JSON object", "not_an_object"), false
	}

	version, has_version := object_int(obj, "protocol")
	if !has_version {
		return {}, protocol_error("the RPC request is missing its protocol version", "missing_protocol"), false
	}
	if version != PROTOCOL_VERSION {
		return {}, protocol_error(
			fmt.tprintf("unsupported protocol version %d (this runtime speaks %d)", version, PROTOCOL_VERSION),
			"protocol_mismatch",
		), false
	}

	if object_string(obj, "type") != "invoke" {
		return {}, protocol_error(`the RPC request type must be "invoke"`, "bad_type"), false
	}

	id := object_string(obj, "id")
	if id == "" {
		return {}, protocol_error("the RPC request is missing its id", "missing_id"), false
	}

	// Valid: clone the fields that must outlive the temporary parse tree.
	request.protocol = int(version)
	request.id = strings.clone(id)
	request.type = strings.clone("invoke")
	request.command = strings.clone(object_string(obj, "command"))

	// Re-serialise the payload subtree back to raw JSON text so per-command
	// handlers can unmarshal it into their own types.
	if payload_value, has_payload := obj["payload"]; has_payload {
		if text, unparse_err := json.unparse(payload_value); unparse_err == nil {
			request.payload = text
		}
	}
	return request, {}, true
}

// Serialise a successful or error response to JSON. Keys are written in a fixed
// order so the wire format is deterministic (see AGENTS.md). On success the
// raw-JSON `payload` is embedded as a JSON value (not a quoted string); an error
// response carries the structured { code, message } instead. Returns ok=false
// only when the payload is not valid JSON.
serialize_response :: proc(response: Response) -> (data: string, ok: bool) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"protocol":`)
	strings.write_int(&b, PROTOCOL_VERSION)
	strings.write_string(&b, `,"id":`)
	write_json_string(&b, response.id)
	strings.write_string(&b, `,"type":"response","ok":`)
	strings.write_string(&b, response.ok ? "true" : "false")

	if err, is_err := response.error.?; is_err {
		strings.write_string(&b, `,"error":{"code":`)
		write_json_string(&b, err.code)
		strings.write_string(&b, `,"message":`)
		write_json_string(&b, err.message)
		// Optional operation (the command/capability name dispatch stamped). Fixed
		// key order: after message, before details; absent ("") is omitted, so a
		// pre-dispatch error keeps its shorter shape and determinism holds.
		if err.operation != "" {
			strings.write_string(&b, `,"operation":`)
			write_json_string(&b, err.operation)
		}
		// Optional structured details, embedded as a JSON value (not a quoted
		// string). Absent details (nil) simply omit the key, so a bare
		// code/message error keeps its original shape. Determinism holds: details
		// always follow message, before the closing brace.
		if err.details != nil {
			if text, unparse_err := json.unparse(err.details, allocator = context.temp_allocator);
			   unparse_err == nil {
				strings.write_string(&b, `,"details":`)
				strings.write_string(&b, text)
			}
		}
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
	strings.write_string(&b, `{"protocol":`)
	strings.write_int(&b, PROTOCOL_VERSION)
	strings.write_string(&b, `,"type":"event","event":`)
	write_json_string(&b, event)
	strings.write_string(&b, `,"payload":`)
	strings.write_string(&b, body)
	strings.write_byte(&b, '}')
	return strings.to_string(b), true
}

// Dev-only protocol diagnostics. Compiled out of production (embedded) builds via
// the ticket-03 ASSET_MODE build switch, so no internal protocol detail is written
// there; dev builds (SLEIPNIR_ASSET_MODE=dev) get useful stderr context. This
// never touches the wire — production error responses carry only the code and
// message the runtime chose to expose (AGENTS.md; brief line 455).
@(private)
debug_log :: proc(format: string, args: ..any) {
	when ASSET_MODE == "dev" {
		fmt.eprintfln(format, ..args)
	}
}

// Read a numeric object field as an integer, accepting both the JSON integer and
// float encodings (the parser may produce either for a whole number). Returns
// ok=false when the key is absent or is not a number.
@(private = "file")
object_int :: proc(obj: json.Object, key: string) -> (value: i64, ok: bool) {
	v, has := obj[key]
	if !has {
		return 0, false
	}
	#partial switch n in v {
	case json.Integer:
		return n, true
	case json.Float:
		return i64(n), true
	}
	return 0, false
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
