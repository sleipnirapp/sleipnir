package tests

import "core:encoding/json"
import "core:testing"
import sleipnir "../runtime"

// RPC protocol units (protocol.odin). These were proven by Milestone 3's
// throwaway harness; this is the committed version. The contract between JS and
// Odin must stay deterministic (fixed key order) and must never panic on
// malformed input — every bad message becomes ok=false, not a crash.

Named :: struct {
	name: string,
}

@(test)
parse_request_reads_a_well_formed_message :: proc(t: ^testing.T) {
	request, _, ok := sleipnir.parse_request(
		`{"protocol":1,"id":"7","type":"invoke","command":"greet","payload":{"name":"Ada"}}`,
	)
	defer free_request(request)

	testing.expect(t, ok)
	testing.expect_value(t, request.protocol, 1)
	testing.expect_value(t, request.id, "7")
	testing.expect_value(t, request.type, "invoke")
	testing.expect_value(t, request.command, "greet")

	// The payload subtree is re-serialised to raw JSON so a handler can unmarshal
	// it into its own type; round-trip it to confirm the value survived.
	decoded: Named
	testing.expect(t, json.unmarshal_string(request.payload, &decoded) == nil)
	testing.expect_value(t, decoded.name, "Ada")
	delete(decoded.name) // unmarshal cloned the string into context.allocator
}

@(test)
parse_request_allows_a_missing_command :: proc(t: ^testing.T) {
	// A well-formed envelope with no command parses cleanly (ok=true) with an empty
	// command — dispatch later turns that into one uniform UNKNOWN_COMMAND failure
	// rather than a second rejection path here.
	request, _, ok := sleipnir.parse_request(`{"protocol":1,"id":"7","type":"invoke"}`)
	defer free_request(request)
	testing.expect(t, ok)
	testing.expect_value(t, request.command, "")
}

@(test)
parse_request_never_panics_on_bad_input :: proc(t: ^testing.T) {
	// Malformed JSON, a non-object top level, and an empty object all return
	// cleanly rather than crashing. The empty object now fails validation (no
	// protocol version, no id) — INVALID_MESSAGE, not a crash.
	for bad in ([]string{`{not json`, `"just a string"`, `[1,2,3]`, `42`, `{}`}) {
		_, err, ok := sleipnir.parse_request(bad)
		testing.expectf(t, !ok, "expected %q to be rejected", bad)
		testing.expectf(t, err.code == "INVALID_MESSAGE", "expected %q -> INVALID_MESSAGE, got %q", bad, err.code)
	}
}

@(test)
parse_request_rejects_an_incompatible_protocol_version :: proc(t: ^testing.T) {
	// A version this runtime does not speak is told apart from a merely malformed
	// message: PROTOCOL_MISMATCH, so the SDK (ticket 07 handshake) can surface a
	// useful "incompatible runtime" error rather than a generic parse failure.
	_, err, ok := sleipnir.parse_request(`{"protocol":2,"id":"7","type":"invoke","command":"greet"}`)
	testing.expect(t, !ok)
	testing.expect_value(t, err.code, "PROTOCOL_MISMATCH")
}

@(test)
parse_request_rejects_a_missing_protocol_version :: proc(t: ^testing.T) {
	// An unversioned request (e.g. an old client) is refused rather than decoded on
	// a best-effort guess.
	_, err, ok := sleipnir.parse_request(`{"id":"7","type":"invoke","command":"greet"}`)
	testing.expect(t, !ok)
	testing.expect_value(t, err.code, "INVALID_MESSAGE")
}

@(test)
parse_request_rejects_a_non_invoke_type :: proc(t: ^testing.T) {
	_, err, ok := sleipnir.parse_request(`{"protocol":1,"id":"7","type":"event","command":"greet"}`)
	testing.expect(t, !ok)
	testing.expect_value(t, err.code, "INVALID_MESSAGE")
}

@(test)
parse_request_rejects_a_missing_id :: proc(t: ^testing.T) {
	// Every invocation must be identifiable (AGENTS.md), so an empty/absent id is
	// refused before dispatch.
	_, err, ok := sleipnir.parse_request(`{"protocol":1,"type":"invoke","command":"greet"}`)
	testing.expect(t, !ok)
	testing.expect_value(t, err.code, "INVALID_MESSAGE")
}

@(test)
serialize_response_writes_fixed_key_order :: proc(t: ^testing.T) {
	data, ok := sleipnir.serialize_response(
		sleipnir.Response{id = "7", type = "response", ok = true, payload = `{"message":"hi"}`},
	)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		data,
		`{"protocol":1,"id":"7","type":"response","ok":true,"payload":{"message":"hi"}}`,
	)
}

@(test)
serialize_response_defaults_empty_payload_to_null :: proc(t: ^testing.T) {
	data, ok := sleipnir.serialize_response(
		sleipnir.Response{id = "7", type = "response", ok = true},
	)
	testing.expect(t, ok)
	testing.expect_value(t, data, `{"protocol":1,"id":"7","type":"response","ok":true,"payload":null}`)
}

@(test)
serialize_response_writes_structured_error :: proc(t: ^testing.T) {
	data, ok := sleipnir.serialize_response(
		sleipnir.Response {
			id = "7",
			type = "response",
			ok = false,
			error = sleipnir.Protocol_Error{code = "UNKNOWN_COMMAND", message = "no such command"},
		},
	)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		data,
		`{"protocol":1,"id":"7","type":"response","ok":false,"error":{"code":"UNKNOWN_COMMAND","message":"no such command"}}`,
	)
}

@(test)
serialize_response_writes_error_details :: proc(t: ^testing.T) {
	// Optional `details` are embedded as a JSON value after `message`, keeping the
	// key order deterministic. A single-key object makes the expected output exact
	// regardless of map iteration order.
	details, parse_err := json.parse_string(`{"field":"name"}`, allocator = context.temp_allocator)
	testing.expect(t, parse_err == .None)

	data, ok := sleipnir.serialize_response(
		sleipnir.Response {
			id = "7",
			type = "response",
			ok = false,
			error = sleipnir.Protocol_Error {
				code = "INVALID_NAME",
				message = "bad",
				details = details,
			},
		},
	)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		data,
		`{"protocol":1,"id":"7","type":"response","ok":false,"error":{"code":"INVALID_NAME","message":"bad","details":{"field":"name"}}}`,
	)
}

@(test)
serialize_response_rejects_an_invalid_payload :: proc(t: ^testing.T) {
	// A handler that returns non-JSON must fail the response rather than corrupt
	// the wire format.
	_, ok := sleipnir.serialize_response(
		sleipnir.Response{id = "7", type = "response", ok = true, payload = `{not json`},
	)
	testing.expect(t, !ok)
}

@(test)
serialize_response_escapes_the_id :: proc(t: ^testing.T) {
	// An id carrying a quote must be escaped, never break out of the string.
	data, ok := sleipnir.serialize_response(
		sleipnir.Response{id = `a"b`, type = "response", ok = true},
	)
	testing.expect(t, ok)
	testing.expect_value(t, data, `{"protocol":1,"id":"a\"b","type":"response","ok":true,"payload":null}`)
}

@(test)
serialize_event_writes_fixed_key_order :: proc(t: ^testing.T) {
	data, ok := sleipnir.serialize_event("counter:tick", `{"count":3}`)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		data,
		`{"protocol":1,"type":"event","event":"counter:tick","payload":{"count":3}}`,
	)
}

@(test)
serialize_event_defaults_empty_payload_to_null :: proc(t: ^testing.T) {
	data, ok := sleipnir.serialize_event("ready", "")
	testing.expect(t, ok)
	testing.expect_value(t, data, `{"protocol":1,"type":"event","event":"ready","payload":null}`)
}

@(test)
serialize_event_rejects_an_invalid_payload :: proc(t: ^testing.T) {
	_, ok := sleipnir.serialize_event("counter:tick", `{oops`)
	testing.expect(t, !ok)
}

// parse_request clones its string fields into context.allocator so the Request
// outlives the temporary parse tree; free them so the test runner's leak check
// stays quiet.
@(private = "file")
free_request :: proc(r: sleipnir.Request) {
	delete(r.id)
	delete(r.type)
	delete(r.command)
	delete(r.payload)
}
