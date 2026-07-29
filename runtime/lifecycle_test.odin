package sleipnir

import "core:mem"
import "core:testing"

// Lifecycle memory model (app.odin). create() copies its config into the App and
// allocates the registry through the allocator captured at create; destroy()/the
// failure path release all of it through free_app_memory. These drive the same
// clone/free helpers under a tracking allocator — no native WebView, so they run
// headless and deterministically — and assert nothing leaks and nothing is
// double-freed. This is the memory half of the ticket-02 "deterministic release,
// no reliance on process exit" requirement.

// A minimal typed handler: no request, no response payload. Used only to force a
// registry insert so its storage is exercised by the leak check.
@(private = "file")
noop_command :: proc(ctx: ^Command_Context, req: struct {}) -> (struct {}, Command_Error) {
	return {}, {}
}

// Build an App the way create() does (minus the native window) and free it the
// way destroy() does, then report the tracker's leftovers.
@(private = "file")
alloc_and_free_app :: proc(config: App_Config, allocator: mem.Allocator) {
	context.allocator = allocator
	app := new(App, allocator)
	app.allocator = allocator
	app.config = clone_config(config, allocator)
	app.commands = make(map[string]Command_Entry, allocator)
	app.state = .Created
	command(app, "greet", noop_command) // exercise a registry insert so its storage is freed too
	free_app_memory(app)
}

@(test)
app_alloc_and_free_leaks_nothing :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	alloc_and_free_app(
		App_Config{title = "Sleipnir", dev_url = "http://localhost:5173", entry_path = "/index.html"},
		mem.tracking_allocator(&track),
	)

	testing.expectf(
		t,
		len(track.allocation_map) == 0,
		"App allocations leaked: %d still live",
		len(track.allocation_map),
	)
	testing.expectf(
		t,
		len(track.bad_free_array) == 0,
		"App teardown produced %d bad frees",
		len(track.bad_free_array),
	)
}

// Empty config strings clone to "" and must free without a bad free.
@(test)
app_alloc_and_free_handles_empty_config :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	alloc_and_free_app(App_Config{}, mem.tracking_allocator(&track))

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}
