package sleipnir

import "base:runtime"
import "core:encoding/json"
import "core:sync"
import "core:testing"

// Capability descriptor + availability model (0.5.0 §1/§2). Headless unit tests over
// the shared metadata: that registration derives and enforces the public name, that
// the four availability states are computed from platform / probe / permission with
// permission kept distinct, and that the reserved getCapability / listCapabilities
// commands answer through dispatch() ungated. No WebView is opened — the handlers are
// trivial and every capability funnels through the same registry the runtime uses.

@(private = "file")
noop_cap :: proc(ctx: ^Capability_Context, req: struct {}) -> (struct {}, Command_Error) {
	return {}, {}
}

@(private = "file")
probe_true :: proc(app: ^App) -> bool {return true}

@(private = "file")
probe_false :: proc(app: ^App) -> bool {return false}

// A headless App with just the two registries and a heap allocator, matching the
// runtime's real ownership. state defaults to .Created so capability() accepts
// registrations.
@(private = "file")
new_avail_app :: proc() -> App {
	app := App {
		commands     = make(map[string]Command_Entry),
		capabilities = make(map[string]Capability_Entry),
		allocator    = runtime.default_context().allocator,
	}
	app.config.title = "Test App"
	return app
}

@(private = "file")
free_avail_app :: proc(app: ^App) {
	delete(app.commands)
	delete(app.capabilities)
}

// A capability tested on the HOST platform — so these availability-model tests (probe/permission/status
// logic) exercise a supported capability wherever they run, not just on Linux. The model itself is
// platform-neutral; only the per-OS .Tested flag differs. (The deliberately-unsupported cases below set
// their own Platform_Support, e.g. {linux = .Planned}, rather than using this helper.)
@(private = "file")
tested_host :: proc() -> Platform_Support {
	when ODIN_OS == .Darwin {
		return Platform_Support{macos = .Tested}
	} else when ODIN_OS == .Windows {
		return Platform_Support{windows = .Tested}
	} else {
		return Platform_Support{linux = .Tested}
	}
}

// --- §1 Capability metadata ---------------------------------------------------

// The public (dotted) name is the single projection of the reserved command — the
// identity the SDK and getCapability both key on. A registered capability is
// discoverable under that derived name.
@(test)
capability_public_name_projects_command :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)

	capability(&app, "sleipnir:tray:set-icon", "tray.manage", tested_host(), noop_cap)
	name, ok := capability_public_name("sleipnir:tray:set-icon", context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, name, "tray.setIcon")

	info, found := get_capability(&app, "tray.setIcon")
	testing.expect(t, found, "capability should be discoverable under its public name")
	testing.expect_value(t, info.name, "tray.setIcon")
}

// A duplicate RPC command is refused — the registry keeps the first registration.
@(test)
capability_duplicate_command_refused :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)

	capability(&app, "sleipnir:demo:one", "dialog.open", tested_host(), noop_cap)
	capability(&app, "sleipnir:demo:one", "dialog.save", tested_host(), noop_cap)
	testing.expect_value(t, len(app.capabilities), 1)
	entry := app.capabilities["sleipnir:demo:one"]
	testing.expect_value(t, entry.permission, "dialog.open") // first wins
}

// Two DISTINCT commands that collapse to the same public TypeScript name are refused
// (§1 "duplicate TypeScript names fail"): "demo:read-text" and "demo:readText" both
// dot to "demo.readText".
@(test)
capability_duplicate_public_name_refused :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)

	capability(&app, "sleipnir:demo:read-text", "dialog.open", tested_host(), noop_cap)
	capability(&app, "sleipnir:demo:readText", "dialog.open", tested_host(), noop_cap)
	testing.expect_value(t, len(app.capabilities), 1)
	_, has := app.capabilities["sleipnir:demo:readText"]
	testing.expect(t, !has, "the colliding public-name registration must be refused")
}

// A command that does not map to a valid public name is an unsupported capability and
// is refused clearly (§1) — here a final segment that is not a valid identifier.
@(test)
capability_invalid_public_name_refused :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)

	capability(&app, "sleipnir:demo:123", "dialog.open", tested_host(), noop_cap)
	testing.expect_value(t, len(app.capabilities), 0)
}

// --- §2 Availability ----------------------------------------------------------

@(test)
availability_available_when_supported_and_granted :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)
	app.capability_config = Capability_Config{dialog_open = true}
	capability(&app, "sleipnir:demo:open", "dialog.open", tested_host(), noop_cap)

	info, ok := get_capability(&app, "demo.open")
	testing.expect(t, ok)
	testing.expect_value(t, info.status, "available")
	testing.expect(t, info.available)
	testing.expect(t, info.enabled)
	testing.expect_value(t, info.platform, PLATFORM)
	testing.expect_value(t, info.reason, "")
}

@(test)
availability_permission_denied_when_not_granted :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)
	// grant NOT set
	capability(&app, "sleipnir:demo:open", "dialog.open", tested_host(), noop_cap)

	info, _ := get_capability(&app, "demo.open")
	testing.expect_value(t, info.status, "permission-denied")
	testing.expect(t, !info.available)
	testing.expect(t, !info.enabled)
	testing.expect(t, info.reason != "", "a denied capability must carry a reason")
}

@(test)
availability_unsupported_when_platform_not_tested :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)
	app.capability_config = Capability_Config{dialog_open = true} // granted, but platform planned
	capability(&app, "sleipnir:demo:open", "dialog.open", Platform_Support{linux = .Planned}, noop_cap)

	info, _ := get_capability(&app, "demo.open")
	testing.expect_value(t, info.status, "unsupported")
	testing.expect(t, !info.available)
	// enabled reflects the grant ALONE, independent of platform support.
	testing.expect(t, info.enabled)
}

// A granted, supported capability whose runtime backend probe fails is `unavailable`,
// NOT permission-denied — and enabled stays true, proving availability and permission
// are distinct axes (§2).
@(test)
availability_unavailable_when_probe_fails :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)
	app.capability_config = Capability_Config{dialog_open = true}
	capability(&app, "sleipnir:demo:open", "dialog.open", tested_host(), noop_cap, probe_false)

	info, _ := get_capability(&app, "demo.open")
	testing.expect_value(t, info.status, "unavailable")
	testing.expect(t, !info.available)
	testing.expect(t, info.enabled) // granted, but backend down
	testing.expect(t, info.reason != "")
}

@(test)
availability_available_when_probe_passes :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)
	app.capability_config = Capability_Config{dialog_open = true}
	capability(&app, "sleipnir:demo:open", "dialog.open", tested_host(), noop_cap, probe_true)

	info, _ := get_capability(&app, "demo.open")
	testing.expect_value(t, info.status, "available")
	testing.expect(t, info.available)
}

// listCapabilities returns every capability, name-sorted for determinism.
@(test)
availability_list_is_sorted :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)
	capability(&app, "sleipnir:demo:zebra", "dialog.open", tested_host(), noop_cap)
	capability(&app, "sleipnir:demo:alpha", "dialog.open", tested_host(), noop_cap)

	infos := list_capabilities(&app, context.temp_allocator)
	testing.expect_value(t, len(infos), 2)
	testing.expect_value(t, infos[0].name, "demo.alpha")
	testing.expect_value(t, infos[1].name, "demo.zebra")
}

// --- introspection through dispatch() -----------------------------------------

@(private = "file")
call :: proc(app: ^App, command, payload: string) -> Response {
	return dispatch(app, Request{id = "1", command = command, payload = payload})
}

@(test)
introspection_get_capability_through_dispatch :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)
	app.capability_config = Capability_Config{dialog_open = true}
	capability(&app, "sleipnir:demo:open", "dialog.open", tested_host(), noop_cap)

	res := call(&app, RUNTIME_GET_CAPABILITY_COMMAND, `{"name":"demo.open"}`)
	testing.expect(t, res.ok, "get-capability should succeed")
	info: Capability_Info
	perr := json.unmarshal_string(res.payload, &info, allocator = context.temp_allocator)
	testing.expect(t, perr == nil, "payload should decode to a CapabilityInfo")
	testing.expect_value(t, info.name, "demo.open")
	testing.expect_value(t, info.status, "available")
}

@(test)
introspection_get_capability_unknown_name :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)

	res := call(&app, RUNTIME_GET_CAPABILITY_COMMAND, `{"name":"nope.missing"}`)
	testing.expect(t, !res.ok)
	e, is_err := res.error.?
	testing.expect(t, is_err)
	testing.expect_value(t, e.code, "UNKNOWN_CAPABILITY")
}

@(test)
introspection_list_capabilities_through_dispatch :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)
	capability(&app, "sleipnir:demo:alpha", "dialog.open", tested_host(), noop_cap)
	capability(&app, "sleipnir:demo:beta", "dialog.save", tested_host(), noop_cap)

	res := call(&app, RUNTIME_LIST_CAPABILITIES_COMMAND, "")
	testing.expect(t, res.ok)
	infos: []Capability_Info
	perr := json.unmarshal_string(res.payload, &infos, allocator = context.temp_allocator)
	testing.expect(t, perr == nil)
	testing.expect_value(t, len(infos), 2)
}

// Introspection is ungated and mutates nothing, so it is answered even after shutdown
// has begun (state >= .Stopping) — unlike an application command, which is refused.
@(test)
introspection_answered_during_shutdown :: proc(t: ^testing.T) {
	app := new_avail_app()
	defer free_avail_app(&app)
	capability(&app, "sleipnir:demo:alpha", "dialog.open", tested_host(), noop_cap)
	sync.atomic_store(&app.state, .Stopping)

	res := call(&app, RUNTIME_LIST_CAPABILITIES_COMMAND, "")
	testing.expect(t, res.ok, "introspection must answer during shutdown")
}
