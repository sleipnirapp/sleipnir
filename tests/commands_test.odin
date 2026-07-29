package tests

import "core:testing"
import sleipnir "../runtime"

// Command-registry dispatch units (commands.odin). Dispatch never panics: an
// unregistered command and a handler that itself errors both return a structured
// error Response, mirroring the invoke path Milestone 3 verified end to end.
//
// These build an App value directly rather than through `create`, so no native
// WebView is needed — dispatch only reads the commands map.

@(private = "file")
ok_handler :: proc(payload: string) -> (result: string, err: Maybe(sleipnir.Protocol_Error)) {
	return `{"echoed":true}`, nil
}

@(private = "file")
failing_handler :: proc(payload: string) -> (result: string, err: Maybe(sleipnir.Protocol_Error)) {
	return "", sleipnir.Protocol_Error{code = "COMMAND_FAILED", message = "handler said no"}
}

@(test)
dispatch_runs_a_registered_command :: proc(t: ^testing.T) {
	app := sleipnir.App{commands = make(map[string]sleipnir.Command_Proc)}
	defer delete(app.commands)
	sleipnir.command(&app, "echo", ok_handler)

	response := sleipnir.dispatch(&app, sleipnir.Request{id = "1", command = "echo"})
	testing.expect(t, response.ok)
	testing.expect_value(t, response.id, "1")
	testing.expect_value(t, response.payload, `{"echoed":true}`)
	_, is_err := response.error.?
	testing.expect(t, !is_err)
}

@(test)
dispatch_rejects_an_unknown_command :: proc(t: ^testing.T) {
	app := sleipnir.App{commands = make(map[string]sleipnir.Command_Proc)}
	defer delete(app.commands)

	response := sleipnir.dispatch(&app, sleipnir.Request{id = "2", command = "nope"})
	testing.expect(t, !response.ok)
	err, is_err := response.error.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "UNKNOWN_COMMAND")
}

@(test)
dispatch_surfaces_a_handler_error :: proc(t: ^testing.T) {
	app := sleipnir.App{commands = make(map[string]sleipnir.Command_Proc)}
	defer delete(app.commands)
	sleipnir.command(&app, "boom", failing_handler)

	response := sleipnir.dispatch(&app, sleipnir.Request{id = "3", command = "boom"})
	testing.expect(t, !response.ok)
	err, is_err := response.error.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "COMMAND_FAILED")
}
