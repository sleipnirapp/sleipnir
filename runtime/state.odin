package sleipnir

// Application-owned state accessor (ticket F3, docs/application-state.md).
//
// The application hands create() a pointer to any Odin value via App_Config.state;
// a command or capability handler recovers it as its own concrete type here. This
// is the ONE explicit type site (a plain cast) — there is no dependency-injection
// container, no service locator, and no hidden mutable global (AGENTS.md). The
// runtime never locks the state: an app that touches it from a worker thread
// synchronises it itself.
//
//	App_State :: struct { notes: Notes_Service }
//	app, _ := sleipnir.create({ title = "Notes", state = &my_state })
//	// inside a handler:
//	s := sleipnir.state(ctx, App_State)   // -> ^App_State
//
// Returns nil when no state was configured. The returned pointer aliases the
// caller's value (not a copy), so mutations are visible to the application.
state :: proc {
	state_from_command,
	state_from_capability,
	state_from_task,
}

state_from_command :: proc(ctx: ^Command_Context, $T: typeid) -> ^T {
	return (^T)(ctx.user_state)
}

state_from_capability :: proc(ctx: ^Capability_Context, $T: typeid) -> ^T {
	return (^T)(ctx.user_state)
}

state_from_task :: proc(ctx: ^Task_Context, $T: typeid) -> ^T {
	return (^T)(ctx.user_state)
}
