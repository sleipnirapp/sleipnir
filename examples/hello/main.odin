package main

import "core:encoding/json"
import "core:fmt"
import sleipnir "../../runtime"

// The canonical Sleipnir example. A registered `greet` command is invoked from
// the frontend's "Call Odin" button and its typed response is displayed.

Greet_Request :: struct {
	name: string,
}

Greet_Response :: struct {
	message: string,
}

// A registered command. It unmarshals its raw-JSON payload into a typed request
// and marshals a typed response back to JSON — the handler owns its own
// (de)serialisation, so the runtime stays free of per-command schema knowledge.
greet :: proc(payload: string) -> (result: string, err: Maybe(sleipnir.Protocol_Error)) {
	request: Greet_Request
	if json.unmarshal_string(payload, &request) != nil {
		return "", sleipnir.Protocol_Error {
			code = "INVALID_ARGUMENT",
			message = "greet expects a { name: string } payload",
		}
	}

	response := Greet_Response {
		message = fmt.tprintf("Hello, %s from Odin", request.name),
	}
	data, marshal_err := json.marshal(response, allocator = context.temp_allocator)
	if marshal_err != nil {
		return "", sleipnir.Protocol_Error {
			code = "COMMAND_FAILED",
			message = "could not serialise the greet response",
		}
	}
	return string(data), nil
}

main :: proc() {
	app, err := sleipnir.create({
		title      = "Sleipnir Hello",
		width      = 1000,
		height     = 700,
		dev_url    = "http://localhost:5173",
		entry_path = "/index.html",
	})
	if err != .None {
		panic("Could not create Sleipnir application")
	}

	sleipnir.command(app, "greet", greet)

	// TODO: emit a periodic counter:tick event (Milestone 4).

	sleipnir.run(app)
}
