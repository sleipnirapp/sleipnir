package sleipnir

import "core:fmt"
import "core:testing"

// Handshake wiring (handshake.odin). These reach the package-private
// register_builtins — the exact call create makes — so they prove the built-in is
// registered and dispatchable through the ordinary command pipeline, headless (no
// window). The payload shape itself is pinned in the sibling tests package.

@(test)
register_builtins_registers_the_handshake_command :: proc(t: ^testing.T) {
	app := App{commands = make(map[string]Command_Entry), events = make(map[string]Event_Entry)}
	defer delete(app.commands)
	defer delete(app.events)

	register_builtins(&app)

	_, found := app.commands[RUNTIME_INFO_COMMAND]
	testing.expect(t, found)
}

@(test)
dispatching_the_handshake_returns_the_runtime_info :: proc(t: ^testing.T) {
	app := App{commands = make(map[string]Command_Entry), events = make(map[string]Event_Entry)}
	defer delete(app.commands)
	defer delete(app.events)
	register_builtins(&app)

	response := dispatch(&app, Request{id = "h", command = RUNTIME_INFO_COMMAND})
	testing.expect(t, response.ok)
	// The platform field reflects the build's PLATFORM constant (handshake.odin) — "linux" on Linux,
	// "macos" on macOS — so the expected payload is built from it rather than hardcoded to one OS.
	expected := fmt.tprintf(
		`{{"protocolVersion":1,"runtimeVersion":"0.5.0-alpha","mode":"embedded","platform":%q}}`,
		PLATFORM,
	)
	testing.expect_value(t, response.payload, expected)
}
