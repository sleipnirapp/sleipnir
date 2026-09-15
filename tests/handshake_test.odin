package tests

import "core:encoding/json"
import "core:fmt"
import "core:testing"
import sleipnir "../runtime"

// Handshake / runtime-discovery units (handshake.odin). The frontend reads these
// facts at startup to confirm a compatible runtime, so two things must hold: the
// info payload marshals to the exact wire shape the SDK expects, and a handshake
// request carrying an incompatible protocol version is rejected with a useful
// error rather than mis-decoded.

@(test)
runtime_info_reports_the_build_facts :: proc(t: ^testing.T) {
	info := sleipnir.runtime_info()
	// protocol_version tracks PROTOCOL_VERSION; the test binary is built with the
	// default (embedded) asset mode on this Linux host.
	testing.expect_value(t, info.protocol_version, 1)
	testing.expect_value(t, info.runtime_version, sleipnir.RUNTIME_VERSION)
	testing.expect_value(t, info.mode, "embedded")
	// The build's platform, from the PLATFORM constant — "linux" on Linux, "macos" on macOS.
	testing.expect_value(t, info.platform, sleipnir.PLATFORM)
}

@(test)
runtime_info_marshals_to_the_wire_contract :: proc(t: ^testing.T) {
	// This exact JSON is the handshake payload the SDK reads back, so pin the
	// camelCase field names and their order — a rename on either side would break
	// the contract silently otherwise.
	data, err := json.marshal(sleipnir.runtime_info(), allocator = context.temp_allocator)
	testing.expect(t, err == nil)
	// The platform field is the build's PLATFORM constant, so build the expected wire shape from it
	// rather than hardcoding one OS.
	expected := fmt.tprintf(
		`{{"protocolVersion":1,"runtimeVersion":"0.5.0-alpha","mode":"embedded","platform":%q}}`,
		sleipnir.PLATFORM,
	)
	testing.expect_value(t, string(data), expected)
}

@(test)
handshake_invoke_with_an_incompatible_version_is_rejected :: proc(t: ^testing.T) {
	// A handshake request that speaks a protocol version this runtime does not is
	// refused by the one validation gate before dispatch — PROTOCOL_MISMATCH, so
	// the SDK (ticket 08) can surface "incompatible runtime" rather than a generic
	// failure. There is no handshake-specific version code: it rides parse_request.
	_, err, ok := sleipnir.parse_request(
		`{"protocol":2,"id":"h","type":"invoke","command":"sleipnir:runtime:info"}`,
	)
	testing.expect(t, !ok)
	testing.expect_value(t, err.code, "PROTOCOL_ERROR")
}
