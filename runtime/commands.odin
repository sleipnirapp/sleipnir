package sleipnir

// Command registry: only explicitly registered commands may be invoked from
// JavaScript. See the "Security boundaries" section of SLEIPNIR_POC.md.
//
// SCAFFOLD: the raw-JSON handler shape below is intentional. Adapting typed
// Odin handlers (e.g. proc(Greet_Request) -> Greet_Response) onto it is an open
// design point to resolve when the runtime lands.

Command_Proc :: proc(payload: string) -> (result: string, err: Maybe(Protocol_Error))

// Register a command handler under `name` on `app`.
command :: proc(app: ^App, name: string, handler: Command_Proc) {
	// TODO: initialise app.commands lazily and store the handler.
	app.commands[name] = handler
}

// Dispatch a parsed request to its registered handler.
dispatch :: proc(app: ^App, request: Request) -> Response {
	// TODO: look up request.command; return a structured UNKNOWN_COMMAND error
	// when it is not registered.
	return Response{id = request.id, type = "response", ok = false}
}
