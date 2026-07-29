package sleipnir

import "core:fmt"

// Command registry: only explicitly registered commands may be invoked from
// JavaScript. See the "Security boundaries" section of SLEIPNIR_POC.md.
//
// A handler receives its argument as raw JSON text and returns its result as
// raw JSON text (or a structured Protocol_Error). Handlers own their own typed
// (de)serialisation — the example's `greet` unmarshals a Greet_Request and
// marshals a Greet_Response. This keeps the registry a plain map of ordinary
// Odin procedures: explicit, no generics-driven adapter, no hidden behaviour.

Command_Proc :: proc(payload: string) -> (result: string, err: Maybe(Protocol_Error))

// Register a command handler under `name` on `app`. The registry is created in
// `create`, so this is a plain map insert.
command :: proc(app: ^App, name: string, handler: Command_Proc) {
	app.commands[name] = handler
}

// Dispatch a parsed request to its registered handler. Unregistered commands
// return a structured UNKNOWN_COMMAND error; a handler's own error is surfaced
// as an error response. Never panics — every path returns a Response.
dispatch :: proc(app: ^App, request: Request) -> Response {
	handler, found := app.commands[request.command]
	if !found {
		return Response {
			id = request.id,
			type = "response",
			ok = false,
			error = Protocol_Error {
				code = "UNKNOWN_COMMAND",
				message = fmt.tprintf("no command registered under %q", request.command),
			},
		}
	}

	result, handler_err := handler(request.payload)
	if err, is_err := handler_err.?; is_err {
		return Response{id = request.id, type = "response", ok = false, error = err}
	}
	return Response{id = request.id, type = "response", ok = true, payload = result}
}
