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
	request, ok := sleipnir.parse_request(
		`{"id":"7","type":"invoke","command":"greet","payload":{"name":"Ada"}}`,
	)
	defer free_request(request)

	testing.expect(t, ok)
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
parse_request_never_panics_on_bad_input :: proc(t: ^testing.T) {
	// Malformed JSON, a non-object top level, and an empty object all return
	// cleanly rather than crashing. The empty object parses (ok=true) with empty
	// fields — a missing command later dispatches to UNKNOWN_COMMAND.
	for bad in ([]string{`{not json`, `"just a string"`, `[1,2,3]`, `42`}) {
		_, ok := sleipnir.parse_request(bad)
		testing.expectf(t, !ok, "expected %q to be rejected", bad)
	}

	empty, ok := sleipnir.parse_request(`{}`)
	defer free_request(empty)
	testing.expect(t, ok)
	testing.expect_value(t, empty.command, "")
}

@(test)
serialize_response_writes_fixed_key_order :: proc(t: ^testing.T) {
	data, ok := sleipnir.serialize_response(
		sleipnir.Response{id = "7", type = "response", ok = true, payload = `{"message":"hi"}`},
	)
	testing.expect(t, ok)
	testing.expect_value(t, data, `{"id":"7","type":"response","ok":true,"payload":{"message":"hi"}}`)
}

@(test)
serialize_response_defaults_empty_payload_to_null :: proc(t: ^testing.T) {
	data, ok := sleipnir.serialize_response(
		sleipnir.Response{id = "7", type = "response", ok = true},
	)
	testing.expect(t, ok)
	testing.expect_value(t, data, `{"id":"7","type":"response","ok":true,"payload":null}`)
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
		`{"id":"7","type":"response","ok":false,"error":{"code":"UNKNOWN_COMMAND","message":"no such command"}}`,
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
	testing.expect_value(t, data, `{"id":"a\"b","type":"response","ok":true,"payload":null}`)
}

@(test)
serialize_event_writes_fixed_key_order :: proc(t: ^testing.T) {
	data, ok := sleipnir.serialize_event("counter:tick", `{"count":3}`)
	testing.expect(t, ok)
	testing.expect_value(t, data, `{"type":"event","event":"counter:tick","payload":{"count":3}}`)
}

@(test)
serialize_event_defaults_empty_payload_to_null :: proc(t: ^testing.T) {
	data, ok := sleipnir.serialize_event("ready", "")
	testing.expect(t, ok)
	testing.expect_value(t, data, `{"type":"event","event":"ready","payload":null}`)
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
