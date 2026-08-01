package sleipnir

import "core:strings"
import "core:testing"
import "../contract"

// Focused units for `sleipnir inspect` (0.4.0 ticket 13, prompt §26 / §34 "CLI"). The report is
// rendered by the pure render_inspect over the shared contract.Spec, so its exact §26 layout is
// asserted here without launching an app; the config validators inspect leans on
// (validate_lifetime_startup, validate_tray_config) keep their authoritative coverage in
// lifetime_test.odin / tray_test.odin and are restated here only at the inspect boundary.

@(private = "file")
Inspect_Empty :: struct {}

@(private = "file")
Inspect_Window_Ref :: struct {
	id: string `json:"id"`,
}

// Spec slice fields kept at file scope so referencing them from a returned Spec is safe (a compound
// literal's slices would live on the builder's stack frame).
@(private = "file")
INSPECT_WINDOWS := []contract.Window_Decl {
	{id = "main", initial = false, close_behavior = "hide", participates_in_lifetime = true, route = "/"},
}
@(private = "file")
INSPECT_CAPS := []contract.Capability_Spec {
	{
		command = "sleipnir:tray:get",
		permission = "tray.read",
		req_info = type_info_of(Inspect_Empty),
		res_info = type_info_of(Inspect_Empty),
		platforms = {"tested", "planned", "planned"},
	},
	{
		command = "sleipnir:window:create",
		permission = "window.create",
		req_info = type_info_of(Inspect_Window_Ref),
		res_info = type_info_of(Inspect_Window_Ref),
		platforms = {"tested", "planned", "planned"},
	},
}

// A representative 0.4.0 spec: a hide-on-close main window, an enabled tray, and two reserved
// capabilities so the TypeScript-API section has names to render.
@(private = "file")
inspect_sample_spec :: proc() -> contract.Spec {
	return contract.Spec {
		app_name = "Sleipnir Tray Monitor",
		app_version = "0.4.0-alpha",
		runtime_version = "0.4.0-alpha",
		protocol_version = 1,
		lifetime = "explicit-exit",
		startup = "windowless",
		windows = INSPECT_WINDOWS,
		default_window = "main",
		tray = {enabled = true, id = "main"},
		capabilities = INSPECT_CAPS,
		platforms = {"tested", "planned", "planned"},
	}
}

@(test)
inspect_renders_lifecycle_windows_tray_menus :: proc(t: ^testing.T) {
	spec := inspect_sample_spec()
	r, err := contract.build(spec, context.temp_allocator)
	defer contract.resolved_destroy(&r)
	testing.expect_value(t, err.message, "")

	facts := Inspect_Facts {
		status              = "created",
		tray_visible        = true,
		tray_menu_items     = 3,
		enabled_permissions = {"tray.read", "window.create"},
	}
	out := render_inspect(spec, &r, facts, context.temp_allocator)

	expect_contains(t, out, "Application: Sleipnir Tray Monitor")
	expect_contains(t, out, "Runtime: 0.4.0-alpha")
	expect_contains(t, out, "Protocol: 1")

	// Lifecycle: live status + declared lifetime/startup.
	expect_contains(t, out, "Lifecycle:")
	expect_contains(t, out, "  status      created")
	expect_contains(t, out, "  lifetime    explicit-exit")
	expect_contains(t, out, "  startup     windowless")

	// Windows: the declared main window with its four fields.
	expect_contains(t, out, "Windows:")
	expect_contains(t, out, "    initial                  false")
	expect_contains(t, out, "    close behavior           hide")
	expect_contains(t, out, "    participates in lifetime true")
	expect_contains(t, out, "    route                    /")

	// Tray: static declaration + live visibility.
	expect_contains(t, out, "Tray:")
	expect_contains(t, out, "  id       main")
	expect_contains(t, out, "  enabled  true")
	expect_contains(t, out, "  visible  true")

	// Menus: no static application menu; the tray carries three items.
	expect_contains(t, out, "Menus:")
	expect_contains(t, out, "  application  none")
	expect_contains(t, out, "  tray         3 items")

	// Enabled capabilities + native TypeScript API names (dotted).
	expect_contains(t, out, "Enabled capabilities:")
	expect_contains(t, out, "  tray.read")
	expect_contains(t, out, "  window.create")
	expect_contains(t, out, "Native TypeScript APIs:")
	expect_contains(t, out, "  sleipnir.tray.get")
	expect_contains(t, out, "  sleipnir.window.create")

	// Platform availability.
	expect_contains(t, out, "Platform support:")
	expect_contains(t, out, "  linux   tested")
	expect_contains(t, out, "  macos   planned")
	expect_contains(t, out, "  windows planned")
}

// A windowless startup declares no windows and (in this fixture) no tray, and grants nothing: each
// section reports its empty state rather than being omitted or crashing.
@(test)
inspect_renders_empty_states :: proc(t: ^testing.T) {
	spec := inspect_sample_spec()
	spec.windows = {}
	spec.default_window = ""
	spec.tray = {enabled = false, id = ""}
	r, err := contract.build(spec, context.temp_allocator)
	defer contract.resolved_destroy(&r)
	testing.expect_value(t, err.message, "")

	facts := Inspect_Facts {
		status          = "created",
		tray_menu_items = -1,
	}
	out := render_inspect(spec, &r, facts, context.temp_allocator)

	expect_contains(t, out, "Windows:\n  (none)")
	expect_contains(t, out, "Tray:\n  (none)")
	expect_contains(t, out, "  tray         none")
	expect_contains(t, out, "Enabled capabilities:\n  (none)")
}

// enabled_permission_names lists every granted permission, mirrors the contract wire grant names,
// and sorts them; a filesystem grant is enabled when its scope list is non-empty.
@(test)
inspect_enabled_permission_names :: proc(t: ^testing.T) {
	cfg := Capability_Config {
		dialog_open   = true,
		window_read   = true,
		window_create = true,
		tray_manage   = true,
		fs_read       = {"$APP_DATA/**"},
	}
	got := enabled_permission_names(cfg, context.temp_allocator)
	want := []string{
		"dialog.open",
		"filesystem.read",
		"tray.manage",
		"window.create",
		"window.read",
	}
	testing.expect_value(t, len(got), len(want))
	for w, i in want {
		testing.expect_value(t, got[i], w)
	}

	// Deny-by-default: an empty config grants nothing.
	empty := enabled_permission_names(Capability_Config{}, context.temp_allocator)
	testing.expect_value(t, len(empty), 0)
}

// first_duplicate_window_id is the inspect gate for prompt §26 "detect duplicate IDs".
@(test)
inspect_first_duplicate_window_id :: proc(t: ^testing.T) {
	_, ok := first_duplicate_window_id(
		{{id = "main"}, {id = "prefs"}},
	)
	testing.expect(t, !ok, "distinct ids are not a duplicate")

	dup, found := first_duplicate_window_id(
		{{id = "main"}, {id = "main"}},
	)
	testing.expect(t, found, "a repeated id is detected")
	testing.expect_value(t, dup, "main")
}

// The invalid-combination gates inspect refuses to render on (prompt §26). Authoritative matrices
// live in lifetime_test.odin / tray_test.odin; these pin the specific cases inspect surfaces.
@(test)
inspect_rejects_invalid_configs :: proc(t: ^testing.T) {
	// Windowless + exit-on-last-window-close is impossible: nothing could ever close to exit.
	bad_lifetime := validate_lifetime_startup(
		App_Config{startup = .Windowless, lifetime = .Exit_On_Last_Window_Close},
	)
	testing.expect_value(t, bad_lifetime, Error.Invalid_Lifetime_Config)

	// A tray with no id is rejected before it can appear in a report.
	bad_tray := validate_tray_config(Tray_Config{id = ""})
	_, is_err := bad_tray.?
	testing.expect(t, is_err, "an empty tray id fails validation")
}

@(private = "file")
expect_contains :: proc(t: ^testing.T, haystack, needle: string, loc := #caller_location) {
	testing.expectf(
		t,
		strings.contains(haystack, needle),
		"expected report to contain %q\n--- report ---\n%s",
		needle,
		haystack,
		loc = loc,
	)
}
