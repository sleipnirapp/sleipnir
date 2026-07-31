package tests

import "core:testing"
import sleipnir "../runtime"

// Capability registry + permission gate units (capabilities.odin, F1/S1). These
// prove the deny-by-default gate, the reserved namespace, and that a capability
// call funnels through the SAME dispatch() as a command — so a hand-typed reserved
// command cannot bypass authorize() (the AGENTS.md security boundary). No WebView
// is needed: dispatch only reads the registries and the capability config.

Echo_Req :: struct {
	value: string `json:"value"`,
}
Echo_Res :: struct {
	value: string `json:"value"`,
}

echo_capability :: proc(
	ctx: ^sleipnir.Capability_Context,
	req: Echo_Req,
) -> (
	Echo_Res,
	sleipnir.Command_Error,
) {
	return Echo_Res{value = req.value}, {}
}

reserved_probe_command :: proc(
	ctx: ^sleipnir.Command_Context,
	req: Echo_Req,
) -> (
	Echo_Res,
	sleipnir.Command_Error,
) {
	return Echo_Res{value = req.value}, {}
}

@(private = "file")
new_cap_app :: proc() -> sleipnir.App {
	return sleipnir.App {
		commands = make(map[string]sleipnir.Command_Entry),
		capabilities = make(map[string]sleipnir.Capability_Entry),
	}
}

@(private = "file")
free_cap_app :: proc(app: ^sleipnir.App) {
	delete(app.commands)
	delete(app.capabilities)
}

// A registered capability lands in the capabilities registry (not commands), with
// its permission and captured contract types.
@(test)
capability_registers_with_metadata :: proc(t: ^testing.T) {
	app := new_cap_app()
	defer free_cap_app(&app)

	sleipnir.capability(&app, "sleipnir:test:echo", "dialog.open", {linux = .Tested}, echo_capability)

	entry, found := app.capabilities["sleipnir:test:echo"]
	testing.expect(t, found)
	testing.expect_value(t, entry.permission, "dialog.open")
	testing.expect(t, entry.req_info != nil)
	testing.expect(t, entry.res_info != nil)
	testing.expect_value(t, len(app.commands), 0)
}

// A duplicate capability name is refused — the registry never silently overwrites.
@(test)
capability_rejects_duplicate :: proc(t: ^testing.T) {
	app := new_cap_app()
	defer free_cap_app(&app)

	sleipnir.capability(&app, "sleipnir:test:echo", "dialog.open", {linux = .Tested}, echo_capability)
	sleipnir.capability(&app, "sleipnir:test:echo", "dialog.open", {linux = .Tested}, echo_capability)
	testing.expect_value(t, len(app.capabilities), 1)
}

// An application command may not claim a reserved sleipnir: name (RESERVED_NAMESPACE).
@(test)
command_refuses_reserved_namespace :: proc(t: ^testing.T) {
	app := new_cap_app()
	defer free_cap_app(&app)

	sleipnir.command(&app, "sleipnir:evil", reserved_probe_command)
	testing.expect_value(t, len(app.commands), 0)
}

// Deny-by-default: with no grant, dispatch returns CAPABILITY_DENIED before the
// handler runs — this is the raw-invoke-cannot-bypass proof.
@(test)
dispatch_denies_ungranted_capability :: proc(t: ^testing.T) {
	app := new_cap_app()
	defer free_cap_app(&app)
	sleipnir.capability(&app, "sleipnir:test:echo", "dialog.open", {linux = .Tested}, echo_capability)

	response := sleipnir.dispatch(
		&app,
		sleipnir.Request{id = "1", command = "sleipnir:test:echo", payload = `{"value":"hi"}`},
	)
	testing.expect(t, !response.ok)
	err, is_err := response.error.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "CAPABILITY_DENIED")
}

// A granted capability dispatches through authorize() and runs its handler.
@(test)
dispatch_runs_granted_capability :: proc(t: ^testing.T) {
	app := new_cap_app()
	defer free_cap_app(&app)
	app.capability_config = sleipnir.Capability_Config{dialog_open = true}
	sleipnir.capability(&app, "sleipnir:test:echo", "dialog.open", {linux = .Tested}, echo_capability)

	response := sleipnir.dispatch(
		&app,
		sleipnir.Request{id = "2", command = "sleipnir:test:echo", payload = `{"value":"hi"}`},
	)
	testing.expect(t, response.ok)
	testing.expect_value(t, response.payload, `{"value":"hi"}`)
}

// A capability not tested on this platform is unavailable, even when granted — no
// fake success on unsupported platforms (AGENTS.md).
@(test)
dispatch_reports_unavailable_capability :: proc(t: ^testing.T) {
	app := new_cap_app()
	defer free_cap_app(&app)
	app.capability_config = sleipnir.Capability_Config{dialog_open = true}
	// Only macos declared tested; on this Linux host the capability is unavailable.
	sleipnir.capability(&app, "sleipnir:test:echo", "dialog.open", {macos = .Tested}, echo_capability)

	response := sleipnir.dispatch(
		&app,
		sleipnir.Request{id = "3", command = "sleipnir:test:echo", payload = `{"value":"hi"}`},
	)
	testing.expect(t, !response.ok)
	err, is_err := response.error.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "CAPABILITY_UNAVAILABLE")
}
