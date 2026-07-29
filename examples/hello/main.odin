package main

import "core:encoding/json"
import "core:fmt"
import "core:sync"
import "core:thread"
import "core:time"
import sleipnir "../../runtime"

// The canonical Sleipnir example. A registered `greet` command is invoked from
// the frontend's "Call Odin" button and its typed response is displayed.

// Dev-vs-embedded switch, chosen at compile time so one binary serves both. The
// Makefile passes `-define:SLEIPNIR_ASSET_MODE=dev` for the two-terminal dev run;
// a bare `odin build` defaults to embedded (the standalone production binary).
ASSET_MODE :: #config(SLEIPNIR_ASSET_MODE, "embedded")

Greet_Request :: struct {
	name: string,
}

Greet_Response :: struct {
	message: string,
}

// Payload of the Milestone 4 counter:tick event.
Tick :: struct {
	count: int,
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

// State shared between the main thread and the Milestone 4 timer thread.
// `running` is read and written atomically so main can stop the timer once the
// window closes, before the app is torn down.
Ticker :: struct {
	app:     ^sleipnir.App,
	running: bool,
}

// Emit a counter:tick event once a second, forever incrementing, until main
// clears `running`. This drives the frontend counter with no user interaction,
// proving the Odin -> JS event path is independent of the greet request path.
// Runs on its own thread with its own context, so its temp allocations do not
// race the main thread's.
count_ticks :: proc(data: rawptr) {
	ticker := (^Ticker)(data)
	count := 0
	for sync.atomic_load(&ticker.running) {
		time.sleep(time.Second)
		if !sync.atomic_load(&ticker.running) {
			break
		}
		count += 1
		// Marshal a typed payload, like the greet handler does — the runtime carries
		// event payloads as raw JSON text, and an emitter owns its own marshalling.
		if data, marshal_err := json.marshal(Tick{count = count}, allocator = context.temp_allocator);
		   marshal_err == nil {
			sleipnir.emit(ticker.app, "counter:tick", string(data))
		}
		free_all(context.temp_allocator)
	}
}

main :: proc() {
	app, err := sleipnir.create({
		title      = "Sleipnir Hello",
		width      = 1000,
		height     = 700,
		dev_url    = "http://localhost:5173",
		entry_path = "/index.html",
		asset_mode = ASSET_MODE == "dev" ? sleipnir.Asset_Mode.Dev : sleipnir.Asset_Mode.Embedded,
	})
	if err != .None {
		panic("Could not create Sleipnir application")
	}

	sleipnir.command(app, "greet", greet)

	// Milestone 4: drive counter:tick from a background thread. No init_context
	// is passed, so the thread gets its own default context (its own temp
	// allocator, cleaned up automatically when it returns).
	ticker := Ticker{app = app, running = true}
	timer := thread.create_and_start_with_data(&ticker, count_ticks)

	sleipnir.run(app)

	// The window has closed. Stop the timer before the process exits so it can no
	// longer touch the app that run() has torn down.
	sync.atomic_store(&ticker.running, false)
	thread.join(timer)
	thread.destroy(timer)
}
