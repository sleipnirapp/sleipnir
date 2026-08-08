package sleipnir

import "base:runtime"
import "core:sync"
import "core:testing"

// Global-shortcut registry, normalisation and gate (shortcuts.odin / shortcut_events.odin /
// shortcut_capabilities.odin, ticket 10). The headless half of prompt §27 "Shortcuts": register, a
// duplicate id, an accelerator conflict, an invalid accelerator, unregister, a repeated unregister,
// list, the activation event, honest degradation (no backend / empty trigger / refused bind), the
// permission gate, and cleanup during shutdown. No portal session is opened — app.shortcut_session
// stays nil and the injected FAKE backend records binds and returns an effective trigger, exactly as
// the tray/window/menu units drive the model without the native seam. The native portal bind + on-screen
// activation are HITL-confirmed by the Showcase (ticket 20); the recipe itself was proven by spike 04.

// A headless App with an allocated shortcut registry and a FAKE backend that always binds, echoing the
// (normalised) accelerator back as the effective trigger. state defaults to Created, so ops are admitted
// until a test moves it to .Stopping.
@(private = "file")
new_shortcut_test_app :: proc() -> App {
	app := App{allocator = runtime.default_context().allocator}
	app.shortcuts = make(map[string]^Shortcut, app.allocator)
	app.shortcut_backend = fake_ok_backend()
	return app
}

@(private = "file")
free_shortcut_test_app :: proc(app: ^App) {
	shortcut_registry_free(app)
	delete(app.shortcuts)
}

// A fake backend that binds successfully, returning the requested (already-normalised) accelerator as the
// effective trigger — enough to prove register/duplicate/conflict/list/activation without a compositor.
@(private = "file")
fake_ok_backend :: proc() -> Shortcut_Backend {
	return Shortcut_Backend {
		available = proc(user_data: rawptr) -> bool {return true},
		bind = proc(user_data: rawptr, id: string, accelerator: string) -> (string, bool) {return accelerator, true},
		unbind = proc(user_data: rawptr, id: string) {},
	}
}

@(private = "file")
is_err :: proc(err: Maybe(Command_Error)) -> bool {
	_, has := err.?
	return has
}

@(private = "file")
err_code :: proc(err: Maybe(Command_Error)) -> string {
	if e, has := err.?; has {
		return e.code
	}
	return ""
}

// --- normalisation ------------------------------------------------------------

@(test)
shortcut_normalize_canonicalises :: proc(t: ^testing.T) {
	// Modifier order is canonicalised, aliases folded, the key upper-cased — so equivalent requests map
	// to ONE string (which is what makes the conflict check meaningful).
	a, ok_a := normalize_accelerator("Ctrl+Shift+Space", context.temp_allocator)
	testing.expect(t, ok_a)
	testing.expect_value(t, a, "Ctrl+Shift+SPACE")

	b, ok_b := normalize_accelerator("shift+control+space", context.temp_allocator)
	testing.expect(t, ok_b)
	testing.expect_value(t, b, "Ctrl+Shift+SPACE") // same canonical form as `a`

	c, ok_c := normalize_accelerator("Super+A", context.temp_allocator)
	testing.expect(t, ok_c)
	testing.expect_value(t, c, "Super+A")

	// meta/cmd/win all fold to Super.
	d, ok_d := normalize_accelerator("cmd+k", context.temp_allocator)
	testing.expect(t, ok_d)
	testing.expect_value(t, d, "Super+K")

	// a bare (modifier-less) function key is allowed.
	e, ok_e := normalize_accelerator("F5", context.temp_allocator)
	testing.expect(t, ok_e)
	testing.expect_value(t, e, "F5")
}

@(test)
shortcut_normalize_rejects_malformed :: proc(t: ^testing.T) {
	_, ok1 := normalize_accelerator("", context.temp_allocator)
	testing.expect(t, !ok1, "empty accelerator is rejected")
	_, ok2 := normalize_accelerator("Ctrl+", context.temp_allocator)
	testing.expect(t, !ok2, "a trailing '+' (empty token) is rejected")
	_, ok3 := normalize_accelerator("Ctrl+Shift", context.temp_allocator)
	testing.expect(t, !ok3, "modifiers with no key are rejected")
	_, ok4 := normalize_accelerator("Ctrl+A+B", context.temp_allocator)
	testing.expect(t, !ok4, "two non-modifier keys are rejected")
	_, ok5 := normalize_accelerator("Ctrl+@", context.temp_allocator)
	testing.expect(t, !ok5, "a non-alphanumeric key is rejected")
}

// --- register / duplicate / conflict ------------------------------------------

@(test)
shortcut_register_binds_and_reports_effective :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()
	defer free_shortcut_test_app(&app)

	info, err := register_shortcut(&app, "toggle", "ctrl+shift+space")
	testing.expect(t, !is_err(err), "a valid registration succeeds")
	testing.expect_value(t, info.id, "toggle")
	testing.expect_value(t, info.accelerator, "Ctrl+Shift+SPACE") // the EFFECTIVE (here normalised) trigger
	testing.expect_value(t, len(app.shortcuts), 1)
}

@(test)
shortcut_register_rejects_duplicate_id :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()
	defer free_shortcut_test_app(&app)

	_, e1 := register_shortcut(&app, "toggle", "Ctrl+Shift+Space")
	testing.expect(t, !is_err(e1))
	_, e2 := register_shortcut(&app, "toggle", "Ctrl+Alt+T") // same id, different accel
	testing.expect_value(t, err_code(e2), error_code_string(.SHORTCUT_ALREADY_REGISTERED))
	testing.expect_value(t, len(app.shortcuts), 1)
}

@(test)
shortcut_register_rejects_accelerator_conflict :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()
	defer free_shortcut_test_app(&app)

	_, e1 := register_shortcut(&app, "a", "Ctrl+Shift+Space")
	testing.expect(t, !is_err(e1))
	// A different id but the SAME accelerator (in a different modifier order) conflicts deterministically.
	_, e2 := register_shortcut(&app, "b", "Shift+Ctrl+Space")
	testing.expect_value(t, err_code(e2), error_code_string(.SHORTCUT_CONFLICT))
	testing.expect_value(t, len(app.shortcuts), 1)
}

@(test)
shortcut_register_rejects_invalid_accelerator :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()
	defer free_shortcut_test_app(&app)

	_, e := register_shortcut(&app, "bad", "Ctrl+")
	testing.expect_value(t, err_code(e), error_code_string(.INVALID_ACCELERATOR))
	testing.expect_value(t, len(app.shortcuts), 0)

	_, e2 := register_shortcut(&app, "", "Ctrl+A")
	testing.expect_value(t, err_code(e2), error_code_string(.INVALID_ACCELERATOR)) // empty id
}

// --- unregister ---------------------------------------------------------------

@(test)
shortcut_unregister_removes_then_repeats_not_found :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()
	defer free_shortcut_test_app(&app)

	_, _ = register_shortcut(&app, "toggle", "Ctrl+Shift+Space")
	testing.expect(t, !is_err(unregister_shortcut(&app, "toggle")), "first unregister succeeds")
	testing.expect_value(t, len(app.shortcuts), 0)
	// A repeated unregister of the same id is a clear SHORTCUT_NOT_FOUND, not a silent success.
	testing.expect_value(t, err_code(unregister_shortcut(&app, "toggle")), error_code_string(.SHORTCUT_NOT_FOUND))
}

// --- list ---------------------------------------------------------------------

@(test)
shortcut_list_is_sorted_by_id_and_reports_effective :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()
	defer free_shortcut_test_app(&app)

	_, _ = register_shortcut(&app, "zoom", "Ctrl+Plus0") // 'plus0' is alnum; canonicalises to PLUS0
	_, _ = register_shortcut(&app, "alpha", "Super+A")

	list := list_shortcuts(&app, context.temp_allocator)
	testing.expect_value(t, len(list), 2)
	testing.expect_value(t, list[0].id, "alpha") // sorted by id
	testing.expect_value(t, list[1].id, "zoom")
	testing.expect_value(t, list[0].accelerator, "Super+A") // effective trigger
}

// --- honest degradation -------------------------------------------------------

@(test)
shortcut_register_unavailable_without_backend :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()
	defer free_shortcut_test_app(&app)
	app.shortcut_backend = {} // no backend wired ⇒ available() nil

	_, e := register_shortcut(&app, "toggle", "Ctrl+Shift+Space")
	testing.expect_value(t, err_code(e), error_code_string(.SHORTCUT_UNAVAILABLE))
	testing.expect_value(t, len(app.shortcuts), 0) // no fake grab
}

@(test)
shortcut_register_unavailable_on_empty_trigger :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()
	defer free_shortcut_test_app(&app)
	// A backend that "registers" but the compositor assigns NO trigger (GNOME inactive shortcut, spike 04).
	app.shortcut_backend = Shortcut_Backend {
		available = proc(user_data: rawptr) -> bool {return true},
		bind = proc(user_data: rawptr, id: string, accelerator: string) -> (string, bool) {return "", true},
		unbind = proc(user_data: rawptr, id: string) {},
	}
	_, e := register_shortcut(&app, "toggle", "Ctrl+Shift+Space")
	testing.expect_value(t, err_code(e), error_code_string(.SHORTCUT_UNAVAILABLE)) // honest, not a failure
	testing.expect_value(t, len(app.shortcuts), 0)
}

@(test)
shortcut_register_failed_on_refused_bind :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()
	defer free_shortcut_test_app(&app)
	app.shortcut_backend = Shortcut_Backend {
		available = proc(user_data: rawptr) -> bool {return true},
		bind = proc(user_data: rawptr, id: string, accelerator: string) -> (string, bool) {return "", false},
		unbind = proc(user_data: rawptr, id: string) {},
	}
	_, e := register_shortcut(&app, "toggle", "Ctrl+Shift+Space")
	testing.expect_value(t, err_code(e), error_code_string(.SHORTCUT_REGISTRATION_FAILED))
}

// --- shutdown -----------------------------------------------------------------

@(test)
shortcut_ops_refused_during_shutdown :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()
	defer free_shortcut_test_app(&app)

	_, _ = register_shortcut(&app, "toggle", "Ctrl+Shift+Space")
	sync.atomic_store(&app.state, .Stopping)
	_, e := register_shortcut(&app, "other", "Ctrl+Alt+T")
	testing.expect_value(t, err_code(e), error_code_string(.RUNTIME_SHUTTING_DOWN))
	testing.expect_value(t, err_code(unregister_shortcut(&app, "toggle")), error_code_string(.RUNTIME_SHUTTING_DOWN))
}

@(test)
shortcut_registry_free_unbinds_and_clears :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()

	_, _ = register_shortcut(&app, "a", "Ctrl+Shift+Space")
	_, _ = register_shortcut(&app, "b", "Ctrl+Alt+T")
	testing.expect_value(t, len(app.shortcuts), 2)

	shortcut_registry_free(&app) // the shutdown hook
	testing.expect_value(t, len(app.shortcuts), 0)
	shortcut_registry_free(&app) // idempotent second call is a no-op
	testing.expect_value(t, len(app.shortcuts), 0)
	delete(app.shortcuts)
}

// --- activation event ---------------------------------------------------------

@(test)
shortcut_activated_event_is_registered :: proc(t: ^testing.T) {
	app := App{allocator = runtime.default_context().allocator}
	app.events = make(map[string]Event_Entry, app.allocator)
	defer delete(app.events)
	app.internal_registration = true // reserved sleipnir: names are only accepted for runtime registration
	register_shortcut_events(&app)

	entry, ok := app.events[EVENT_SHORTCUT_ACTIVATED]
	testing.expect(t, ok, "the shortcut activation event is registered")
	testing.expect(t, entry.payload_info == type_info_of(Shortcut_Activated_Event), "registered with the typed payload")
}

@(test)
shortcut_activation_trampoline_is_safe :: proc(t: ^testing.T) {
	app := new_shortcut_test_app()
	defer free_shortcut_test_app(&app)
	app.events = make(map[string]Event_Entry, app.allocator)
	defer delete(app.events)
	app.internal_registration = true
	register_shortcut_events(&app)

	_, _ = register_shortcut(&app, "toggle", "Ctrl+Shift+Space")
	// A registered id: the trampoline looks up the effective trigger and emits (a headless no-op with no
	// live window — emit_to_all_windows returns false — but it must not crash and must find the shortcut).
	shortcut_activate_trampoline("toggle", &app)
	// An unknown id (raced with unregister): dropped cleanly, no crash.
	shortcut_activate_trampoline("ghost", &app)
	testing.expect_value(t, len(app.shortcuts), 1)
}

// --- permission gate ----------------------------------------------------------

@(test)
shortcut_permission_gate :: proc(t: ^testing.T) {
	// The manage grant gates register/unregister; the read grant gates list — deny-by-default.
	testing.expect(t, !permission_granted(Capability_Config{}, "shortcuts.manage"), "manage denied by default")
	testing.expect(t, !permission_granted(Capability_Config{}, "shortcuts.read"), "read denied by default")
	testing.expect(t, permission_granted(Capability_Config{shortcuts_manage = true}, "shortcuts.manage"), "manage granted when declared")
	testing.expect(t, permission_granted(Capability_Config{shortcuts_read = true}, "shortcuts.read"), "read granted when declared")
	// The two grants are independent axes.
	testing.expect(t, !permission_granted(Capability_Config{shortcuts_read = true}, "shortcuts.manage"), "read does not imply manage")
}
