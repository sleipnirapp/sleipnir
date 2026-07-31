package main

import "core:fmt"
import "core:sync"
import "core:thread"
import "core:time"
import sleipnir "../../runtime"

// The canonical Sleipnir example. A registered `greet` command is invoked from
// the frontend's "Call Odin" button and its typed response is displayed.
//
// Dev vs. embedded is a build-time choice the runtime makes, not something the
// example configures: the Makefile passes `-define:SLEIPNIR_ASSET_MODE=dev` for
// the two-terminal dev run, and a bare `odin build` produces the standalone
// embedded binary. The example just supplies dev_url and entry_path.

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

// A registered command. It receives its request already decoded into a typed
// struct and returns a typed response — the runtime owns the JSON on both sides,
// so application code never touches raw payloads. A zero-value Command_Error
// means success; a non-empty one is surfaced to the frontend as an error.
greet :: proc(ctx: ^sleipnir.Command_Context, req: Greet_Request) -> (Greet_Response, sleipnir.Command_Error) {
	if req.name == "" {
		return {}, sleipnir.command_error("INVALID_NAME", "name cannot be empty")
	}
	return Greet_Response{message = fmt.tprintf("Hello, %s from Odin", req.name)}, {}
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
		// Hand emit a typed value; the runtime marshals it. This proves the
		// Odin -> JS event path is independent of the greet request path.
		sleipnir.emit(ticker.app, "counter:tick", Tick{count = count})
		free_all(context.temp_allocator)
	}
}

main :: proc() {
	app, err := sleipnir.create({
		title      = "Sleipnir Hello",
		width      = 1000,
		height     = 700,
		resizable  = true,
		dev_url    = "http://localhost:5173",
		entry_path = "/index.html",
	})
	if err != .None {
		panic("Could not create Sleipnir application")
	}

	sleipnir.command(app, "greet", greet)
	// Events are typed and registered (S3): declare counter:tick before emitting it,
	// or the enforced emit drops it.
	sleipnir.register_event(app, "counter:tick", Tick)

	// Milestone 4: drive counter:tick from a background thread. No init_context
	// is passed, so the thread gets its own default context (its own temp
	// allocator, cleaned up automatically when it returns).
	ticker := Ticker{app = app, running = true}
	timer := thread.create_and_start_with_data(&ticker, count_ticks)

	if run_err := sleipnir.run(app); run_err != .None {
		fmt.eprintfln("[hello] run() failed: %v", run_err)
	}

	// The window has closed and run() has marked the app Closed (so any final
	// tick is dropped by emit's guard). Stop and join the timer thread *before*
	// destroy releases the WebView, so the emitter can never touch a torn-down
	// app. Then destroy for deterministic cleanup — not process exit.
	sync.atomic_store(&ticker.running, false)
	thread.join(timer)
	thread.destroy(timer)
	sleipnir.destroy(app)
}
