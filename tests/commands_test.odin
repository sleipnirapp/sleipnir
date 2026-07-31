package tests

import "core:encoding/json"
import "core:fmt"
import "core:testing"
import sleipnir "../runtime"

// Typed command-registry dispatch units (commands.odin). Sleipnir owns the
// JSON <-> struct pipeline, so these assert the runtime decodes a request into
// the handler's struct, marshals its response back, and turns every failure into
// a structured error Response without panicking.
//
// These build an App value directly rather than through `create`, so no native
// WebView is needed — dispatch only reads the commands map.

@(private = "file")
Greet_Request :: struct {
	name: string,
}

@(private = "file")
Greet_Response :: struct {
	message: string,
}

// A typed handler: request decoded by the runtime, response marshalled by it.
@(private = "file")
greet :: proc(ctx: ^sleipnir.Command_Context, req: Greet_Request) -> (Greet_Response, sleipnir.Command_Error) {
	if req.name == "" {
		return {}, sleipnir.command_error("INVALID_NAME", "name cannot be empty")
	}
	return Greet_Response{message = fmt.tprintf("Hello, %s", req.name)}, {}
}

// A command with neither a request nor a response payload — empty structs on both
// sides prove the pipeline handles the no-payload case.
@(private = "file")
ping :: proc(ctx: ^sleipnir.Command_Context, req: struct {}) -> (struct {}, sleipnir.Command_Error) {
	return {}, {}
}

// Like greet, but attaches structured `details` to its error — proving the
// optional detail payload survives the whole typed pipeline (handler ->
// Command_Error -> Response.error -> wire).
@(private = "file")
strict_greet :: proc(ctx: ^sleipnir.Command_Context, req: Greet_Request) -> (Greet_Response, sleipnir.Command_Error) {
	if req.name == "" {
		details, _ := json.parse_string(`{"field":"name"}`, allocator = context.temp_allocator)
		return {}, sleipnir.command_error("INVALID_NAME", "name cannot be empty", details)
	}
	return Greet_Response{message = fmt.tprintf("Hello, %s", req.name)}, {}
}

@(private = "file")
new_app :: proc() -> sleipnir.App {
	return sleipnir.App{commands = make(map[string]sleipnir.Command_Entry)}
}

// The happy path: a JSON payload is decoded into Greet_Request, the handler runs,
// and its Greet_Response is marshalled back — proving the type-erased handler is
// actually recovered and invoked (the rawptr round-trip works).
@(test)
dispatch_runs_a_typed_command :: proc(t: ^testing.T) {
	app := new_app()
	defer delete(app.commands)
	sleipnir.command(&app, "greet", greet)

	response := sleipnir.dispatch(&app, sleipnir.Request{id = "1", command = "greet", payload = `{"name":"Ada"}`})
	testing.expect(t, response.ok)
	testing.expect_value(t, response.id, "1")
	testing.expect_value(t, response.payload, `{"message":"Hello, Ada"}`)
	_, is_err := response.error.?
	testing.expect(t, !is_err)
}

// A command with empty request and response structs dispatches with an empty
// payload and returns an empty JSON object.
@(test)
dispatch_runs_a_no_payload_command :: proc(t: ^testing.T) {
	app := new_app()
	defer delete(app.commands)
	sleipnir.command(&app, "ping", ping)

	response := sleipnir.dispatch(&app, sleipnir.Request{id = "2", command = "ping"})
	testing.expect(t, response.ok)
	testing.expect_value(t, response.payload, "{}")
}

// A malformed payload is rejected by the runtime's decode step as a structured
// INVALID_REQUEST error — the handler never runs.
@(test)
dispatch_rejects_a_malformed_payload :: proc(t: ^testing.T) {
	app := new_app()
	defer delete(app.commands)
	sleipnir.command(&app, "greet", greet)

	response := sleipnir.dispatch(&app, sleipnir.Request{id = "3", command = "greet", payload = `{"name":`})
	testing.expect(t, !response.ok)
	err, is_err := response.error.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "PROTOCOL_ERROR")
}

// A handler's own structured error is surfaced verbatim on the response.
@(test)
dispatch_surfaces_a_handler_error :: proc(t: ^testing.T) {
	app := new_app()
	defer delete(app.commands)
	sleipnir.command(&app, "greet", greet)

	response := sleipnir.dispatch(&app, sleipnir.Request{id = "4", command = "greet", payload = `{"name":""}`})
	testing.expect(t, !response.ok)
	err, is_err := response.error.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "INVALID_NAME")
}

// A handler's structured `details` reach the error Response and, end-to-end, the
// wire — embedded after code/message, never as a quoted string.
@(test)
dispatch_surfaces_handler_error_details :: proc(t: ^testing.T) {
	app := new_app()
	defer delete(app.commands)
	sleipnir.command(&app, "greet", strict_greet)

	response := sleipnir.dispatch(&app, sleipnir.Request{id = "6", command = "greet", payload = `{"name":""}`})
	testing.expect(t, !response.ok)
	err, is_err := response.error.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "INVALID_NAME")
	testing.expect(t, err.details != nil)

	data, ok := sleipnir.serialize_response(response)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		data,
		`{"protocol":1,"id":"6","type":"response","ok":false,"error":{"code":"INVALID_NAME","message":"name cannot be empty","operation":"greet","details":{"field":"name"}}}`,
	)
}

@(test)
dispatch_rejects_an_unknown_command :: proc(t: ^testing.T) {
	app := new_app()
	defer delete(app.commands)

	response := sleipnir.dispatch(&app, sleipnir.Request{id = "5", command = "nope"})
	testing.expect(t, !response.ok)
	err, is_err := response.error.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "UNKNOWN_COMMAND")
}

// A duplicate registration is refused, so the first handler wins and the registry
// never silently overwrites a command.
@(test)
command_rejects_a_duplicate_registration :: proc(t: ^testing.T) {
	app := new_app()
	defer delete(app.commands)

	sleipnir.command(&app, "greet", greet)
	sleipnir.command(&app, "greet", greet)
	testing.expect_value(t, len(app.commands), 1)
}
