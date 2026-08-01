package tests

import "core:testing"
import sleipnir "../runtime"

// Lifecycle guards (app.odin / commands.odin / events.odin). These exercise the
// state machine that keeps runtime operations safe across shutdown, using only
// the public API and App values built directly — no native WebView, so they run
// headless. The guarded paths deliberately return before touching app.view, which
// is why a nil view is safe here.

// A minimal typed handler (no request, no response payload) for registry guard
// tests that only care whether a name was inserted, not what it does.
@(private = "file")
noop_command :: proc(ctx: ^sleipnir.Command_Context, req: struct {}) -> (struct {}, sleipnir.Command_Error) {
	return {}, {}
}

// An App built directly starts in .Created (the enum zero value), so commands can
// be registered before run() with no explicit setup.
@(test)
app_zero_value_is_created :: proc(t: ^testing.T) {
	app: sleipnir.App
	testing.expect_value(t, app.state, sleipnir.Application_Status.Created)
}

// The registry is frozen once the app leaves Created: a register after run() has
// started is refused, so it cannot race the bridge's unsynchronised reads.
@(test)
command_after_run_is_refused :: proc(t: ^testing.T) {
	app := sleipnir.App {
		commands = make(map[string]sleipnir.Command_Entry),
		state    = .Running,
	}
	defer delete(app.commands)

	sleipnir.command(&app, "late", noop_command)
	testing.expect_value(t, len(app.commands), 0)
}

// A register while still Created succeeds, confirming the guard blocks only the
// post-start states rather than everything.
@(test)
command_before_run_is_accepted :: proc(t: ^testing.T) {
	app := sleipnir.App {
		commands = make(map[string]sleipnir.Command_Entry),
		state    = .Created,
	}
	defer delete(app.commands)

	sleipnir.command(&app, "early", noop_command)
	testing.expect_value(t, len(app.commands), 1)
}

// A typed event payload, marshalled by emit — the runtime carries the JSON now,
// so the test hands over an ordinary Odin value like real application code.
Tick_Event :: struct {
	count: int,
}

// emit drops the event (returns false) whenever the app is not Running, so a
// background emitter racing shutdown can never inject into a dead page. Neither
// closed nor destroyed touches the (nil) view.
@(test)
emit_is_dropped_when_not_running :: proc(t: ^testing.T) {
	stopped := sleipnir.App{state = .Stopped}
	testing.expect(t, !sleipnir.emit(&stopped, "counter:tick", Tick_Event{count = 1}))

	destroyed := sleipnir.App{state = .Destroyed}
	testing.expect(t, !sleipnir.emit(&destroyed, "counter:tick", Tick_Event{count = 1}))

	created := sleipnir.App{state = .Created}
	testing.expect(t, !sleipnir.emit(&created, "counter:tick", Tick_Event{count = 1}))
}

// run() is a no-op unless the app is Created, so calling it after shutdown returns
// immediately (without entering an event loop) instead of touching a torn-down
// WebView. The state is left unchanged.
@(test)
run_after_destroy_is_a_noop :: proc(t: ^testing.T) {
	app := sleipnir.App{state = .Destroyed}
	sleipnir.run(&app)
	testing.expect_value(t, app.state, sleipnir.Application_Status.Destroyed)
}

// close() only terminates a running loop; on a non-running app it is a no-op and
// must not touch the (nil) view.
@(test)
close_when_not_running_is_a_noop :: proc(t: ^testing.T) {
	app := sleipnir.App{state = .Created}
	sleipnir.close(&app)
	testing.expect_value(t, app.state, sleipnir.Application_Status.Created)
}

// No new work may be registered once shutdown has begun (prompt §1/§30): a command
// registration while Stopping is refused, exactly like the post-Created guard, so a late
// registration can never race the shutdown sequence.
@(test)
command_during_shutdown_is_refused :: proc(t: ^testing.T) {
	app := sleipnir.App {
		commands = make(map[string]sleipnir.Command_Entry),
		state    = .Stopping,
	}
	defer delete(app.commands)

	sleipnir.command(&app, "late", noop_command)
	testing.expect_value(t, len(app.commands), 0)
}
