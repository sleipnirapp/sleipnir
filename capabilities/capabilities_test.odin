package capabilities

import "core:sync"
import "core:testing"
import "../dialogs"
import "../runtime"

// Non-GUI capability units (docs/native-capabilities.md, prompt §24). The dialog
// bodies open modal GTK windows and are exercised by hand on Linux; what stays a
// deterministic headless unit is the filter translation and the registration
// wiring (names, permissions, platform availability). Linking this test proves the
// GTK/GDK symbols the dialog/clipboard backends bind against resolve.

@(test)
to_dialog_filters_maps_extensions :: proc(t: ^testing.T) {
	out := to_dialog_filters({{name = "Notes", extensions = {"json", "md"}}})
	testing.expect_value(t, len(out), 1)
	testing.expect_value(t, out[0].name, "Notes")
	testing.expect_value(t, len(out[0].extensions), 2)
	testing.expect_value(t, out[0].extensions[0], "json")
}

@(test)
to_dialog_filters_maps_empty_to_nil :: proc(t: ^testing.T) {
	testing.expect_value(t, len(to_dialog_filters(nil)), 0)
	testing.expect_value(t, len(to_dialog_filters({})), 0)
}

@(test)
register_installs_the_native_capabilities :: proc(t: ^testing.T) {
	app := runtime.App {
		commands     = make(map[string]runtime.Command_Entry),
		capabilities = make(map[string]runtime.Capability_Entry),
	}
	defer delete(app.commands)
	defer delete(app.capabilities)

	register(&app)

	testing.expect_value(t, len(app.capabilities), 9)
	cases := [][2]string {
		{"sleipnir:dialog:open-file", "dialog.open"},
		{"sleipnir:dialog:open-directory", "dialog.open"},
		{"sleipnir:dialog:save-file", "dialog.save"},
		{"sleipnir:dialog:message", "dialog.message"},
		{"sleipnir:dialog:confirm", "dialog.confirm"},
		{"sleipnir:clipboard:read-text", "clipboard.readText"},
		{"sleipnir:clipboard:write-text", "clipboard.writeText"},
		// hasText/clear reuse the read/write permissions (ticket 16, no new grant).
		{"sleipnir:clipboard:has-text", "clipboard.readText"},
		{"sleipnir:clipboard:clear", "clipboard.writeText"},
	}
	for c in cases {
		entry, found := app.capabilities[c[0]]
		testing.expectf(t, found, "capability %q should be registered", c[0])
		testing.expect_value(t, entry.permission, c[1])
		testing.expect_value(t, entry.platforms.linux, runtime.Platform_State.Tested)
	}
}

// --- Richer dialogs: message + confirm (0.5.0 ticket 15, prompt §10/§27) -------
//
// The modal GTK step is behind the presenter seam, so the request→wire mapping (level parsing,
// cancel handling, backend-failure mapping) and the owner resolution are exercised headless, exactly
// like the shell.openExternal opener seam. Each fake is a file-scoped proc (Odin procs cannot
// capture, so per-fake state lives at file scope) — mirroring the shell capability's test seams.

// Each recorder owns file-scoped state (Odin procs cannot capture) — one per test, so the parallel
// test runner never races two tests on one global, exactly like the shell.openExternal opener seams.
@(private = "file")
delivered_message: dialogs.Message_Options

@(private = "file")
delivered_reached: bool

@(private = "file")
record_delivered :: proc(window: rawptr, opts: dialogs.Message_Options) -> dialogs.Error {
	delivered_reached = true
	delivered_message = opts
	return .None
}

@(private = "file")
defaulted_level: dialogs.Message_Level

@(private = "file")
record_defaulted :: proc(window: rawptr, opts: dialogs.Message_Options) -> dialogs.Error {
	defaulted_level = opts.level
	return .None
}

@(private = "file")
level_tripwire_reached: bool

@(private = "file")
level_tripwire :: proc(window: rawptr, opts: dialogs.Message_Options) -> dialogs.Error {
	level_tripwire_reached = true
	return .None
}

@(private = "file")
fail_message :: proc(window: rawptr, opts: dialogs.Message_Options) -> dialogs.Error {
	return .Failed
}

@(private = "file")
confirm_affirmative :: proc(window: rawptr, opts: dialogs.Confirm_Options) -> (bool, dialogs.Error) {
	return true, .None
}

@(private = "file")
confirm_cancelled :: proc(window: rawptr, opts: dialogs.Confirm_Options) -> (bool, dialogs.Error) {
	return false, .None
}

@(private = "file")
confirm_backend_failure :: proc(window: rawptr, opts: dialogs.Confirm_Options) -> (bool, dialogs.Error) {
	return false, .Failed
}

@(test)
present_message_delivers_to_backend :: proc(t: ^testing.T) {
	delivered_reached = false
	err := present_message(nil, {title = "T", message = "hi", level = "warning"}, record_delivered)
	testing.expect_value(t, err.code, "")
	testing.expect(t, delivered_reached)
	testing.expect_value(t, delivered_message.level, dialogs.Message_Level.Warning)
	testing.expect_value(t, delivered_message.message, "hi")
}

@(test)
present_message_defaults_empty_level_to_info :: proc(t: ^testing.T) {
	err := present_message(nil, {message = "hi"}, record_defaulted)
	testing.expect_value(t, err.code, "")
	testing.expect_value(t, defaulted_level, dialogs.Message_Level.Info)
}

@(test)
present_message_rejects_unknown_level :: proc(t: ^testing.T) {
	// An unrecognised level is refused, never silently downgraded to info (AGENTS.md), and the
	// backend is never reached — validation precedes presentation.
	level_tripwire_reached = false
	err := present_message(nil, {message = "hi", level = "banana"}, level_tripwire)
	testing.expect_value(t, err.code, runtime.error_code_string(.INVALID_DIALOG_OPTIONS))
	testing.expect(t, !level_tripwire_reached)
}

@(test)
present_message_maps_backend_failure :: proc(t: ^testing.T) {
	err := present_message(nil, {message = "hi", level = "info"}, fail_message)
	testing.expect_value(t, err.code, runtime.error_code_string(.DIALOG_FAILED))
}

@(test)
present_confirm_returns_true_on_affirmative :: proc(t: ^testing.T) {
	res, err := present_confirm(nil, {message = "proceed?"}, confirm_affirmative)
	testing.expect_value(t, err.code, "")
	testing.expect(t, res.confirmed)
}

@(test)
present_confirm_cancel_is_not_an_error :: proc(t: ^testing.T) {
	// A cancel resolves to confirmed=false with no error (prompt §10).
	res, err := present_confirm(nil, {message = "proceed?"}, confirm_cancelled)
	testing.expect_value(t, err.code, "")
	testing.expect(t, !res.confirmed)
}

@(test)
present_confirm_maps_backend_failure :: proc(t: ^testing.T) {
	_, err := present_confirm(nil, {message = "proceed?"}, confirm_backend_failure)
	testing.expect_value(t, err.code, runtime.error_code_string(.DIALOG_FAILED))
}

// --- owning-window resolution (prompt §10: owner specifiable, invalid/destroyed fail clearly) ---

@(private = "file")
owner_test_app :: proc() -> ^runtime.App {
	app := new(runtime.App)
	app.allocator = context.allocator
	app.windows = make(map[string]^runtime.Window)
	return app
}

@(private = "file")
free_owner_test_app :: proc(app: ^runtime.App) {
	delete(app.windows)
	free(app)
}

@(test)
resolve_owner_empty_id_uses_caller :: proc(t: ^testing.T) {
	app := owner_test_app()
	defer free_owner_test_app(app)
	win, use_caller, err := resolve_owner_window(app, "")
	testing.expect_value(t, err.code, "")
	testing.expect(t, use_caller)
	testing.expect(t, win == nil)
}

@(test)
resolve_owner_unknown_id_is_invalid_options :: proc(t: ^testing.T) {
	app := owner_test_app()
	defer free_owner_test_app(app)
	_, _, err := resolve_owner_window(app, "ghost")
	testing.expect_value(t, err.code, runtime.error_code_string(.INVALID_DIALOG_OPTIONS))
}

@(test)
resolve_owner_registered_window_resolves :: proc(t: ^testing.T) {
	app := owner_test_app()
	defer free_owner_test_app(app)
	win, _ := runtime.window_register(app, runtime.Window_Config{id = "w1"}, nil)
	got, use_caller, err := resolve_owner_window(app, "w1")
	testing.expect_value(t, err.code, "")
	testing.expect(t, !use_caller)
	testing.expect(t, got == win)
}

@(test)
resolve_owner_destroyed_window_is_invalid_options :: proc(t: ^testing.T) {
	app := owner_test_app()
	defer free_owner_test_app(app)
	win, _ := runtime.window_register(app, runtime.Window_Config{id = "w1"}, nil)
	sync.atomic_store(&win.status, runtime.Window_Status.Destroyed)
	_, _, err := resolve_owner_window(app, "w1")
	testing.expect_value(t, err.code, runtime.error_code_string(.INVALID_DIALOG_OPTIONS))
}

// --- permission gate (the real runtime.authorize over the registered entries) --

@(test)
gate_denies_message_and_confirm_without_grant :: proc(t: ^testing.T) {
	app := new(runtime.App)
	defer free(app)
	app.allocator = context.allocator
	app.commands = make(map[string]runtime.Command_Entry)
	defer delete(app.commands)
	app.capabilities = make(map[string]runtime.Capability_Entry)
	defer delete(app.capabilities)
	register(app)

	msg := app.capabilities["sleipnir:dialog:message"]
	cfm := app.capabilities["sleipnir:dialog:confirm"]

	// Deny-by-default: no grant declared.
	app.capability_config = runtime.Capability_Config{}
	denied, is_denied := runtime.authorize(app, msg).?
	testing.expect(t, is_denied)
	testing.expect_value(t, denied.code, runtime.error_code_string(.CAPABILITY_DENIED))
	_, confirm_denied := runtime.authorize(app, cfm).?
	testing.expect(t, confirm_denied)

	// Granted: the gate allows each call through to its handler.
	app.capability_config = runtime.Capability_Config{dialog_message = true, dialog_confirm = true}
	_, still_denied_msg := runtime.authorize(app, msg).?
	testing.expect(t, !still_denied_msg)
	_, still_denied_cfm := runtime.authorize(app, cfm).?
	testing.expect(t, !still_denied_cfm)
}
