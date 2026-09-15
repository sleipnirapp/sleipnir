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
		app_version = "0.5.0-alpha",
		runtime_version = "0.5.0-alpha",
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
	expect_contains(t, out, "Runtime: 0.5.0-alpha")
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

// --- 0.5.0 §21: availability, configured policy, long-lived resources -----------

// Two resource-owning capabilities: fs.watch.start (a File_Watcher) and shortcuts.register (a
// Shortcut), plus their linux-tested platform support. Used both by the render test (so the report has
// a Long-lived resources section and the API list has names) and the resource/unsupported unit tests.
@(private = "file")
POLICY_CAPS := []contract.Capability_Spec {
	{
		command = "sleipnir:fs:watch:start",
		permission = "filesystem.watch",
		req_info = type_info_of(Inspect_Empty),
		res_info = type_info_of(Inspect_Empty),
		platforms = {"tested", "planned", "planned"},
	},
	{
		command = "sleipnir:shortcuts:register",
		permission = "shortcuts.manage",
		req_info = type_info_of(Inspect_Empty),
		res_info = type_info_of(Inspect_Empty),
		platforms = {"tested", "planned", "planned"},
	},
}

// One available and one unavailable-with-reason capability, so the Availability section renders a
// status column and a reason on the non-available row (the §2 "granted but unavailable" case).
@(private = "file")
POLICY_AVAILABILITY := []Capability_Info {
	{name = "shell.openExternal", available = true, enabled = true, platform = "linux", status = "available", reason = ""},
	{
		name = "deepLinks.getInitial",
		available = false,
		enabled = true,
		platform = "linux",
		status = "unavailable",
		reason = "the \"deepLinks.getInitial\" capability backend is not available on this system",
	},
}

@(private = "file")
POLICY_FS_SCOPES := []contract.Fs_Scope {
	{root = "$USER_SELECTED", mode = "read"},
	{root = "$APP_DATA/**", mode = "watch"},
}

@(private = "file")
POLICY_URL_SCHEMES := []string{"https", "http", "mailto"}

@(private = "file")
POLICY_DEEP_LINK_SCHEMES := []string{"sleipnir-demo"}

// The §21 additions render: Availability (separate from Enabled, with reasons), the configured URL /
// deep-link / watch policy sections, the read/write scopes kept apart from the watch scopes, and the
// long-lived resources projected from the registered capabilities.
@(test)
inspect_renders_availability_policies_resources :: proc(t: ^testing.T) {
	spec := inspect_sample_spec()
	spec.capabilities = POLICY_CAPS
	spec.url_schemes = POLICY_URL_SCHEMES
	spec.deep_link_schemes = POLICY_DEEP_LINK_SCHEMES
	spec.fs_scopes = POLICY_FS_SCOPES
	r, err := contract.build(spec, context.temp_allocator)
	defer contract.resolved_destroy(&r)
	testing.expect_value(t, err.message, "")

	facts := Inspect_Facts {
		status          = "created",
		tray_menu_items = -1,
		availability    = POLICY_AVAILABILITY,
	}
	out := render_inspect(spec, &r, facts, context.temp_allocator)

	// Availability is its own section (enabled ≠ available), and the unavailable row carries its reason.
	expect_contains(t, out, "Availability:")
	expect_contains(t, out, "shell.openExternal")
	expect_contains(t, out, "deepLinks.getInitial")
	expect_contains(t, out, "unavailable")
	expect_contains(t, out, "backend is not available on this system")

	// Configured policy sections.
	expect_contains(t, out, "External URL schemes:")
	expect_contains(t, out, "  https")
	expect_contains(t, out, "Deep-link schemes:")
	expect_contains(t, out, "  sleipnir-demo")
	expect_contains(t, out, "Filesystem watch scopes:")
	expect_contains(t, out, "  $APP_DATA/**")

	// Read/write scopes stay in their own section; the watch scope is not mixed in.
	expect_contains(t, out, "Filesystem scopes:")
	expect_contains(t, out, "  read  $USER_SELECTED")

	// Long-lived resources projected from the registered capabilities.
	expect_contains(t, out, "Long-lived resources:")
	expect_contains(t, out, "File_Watcher")
	expect_contains(t, out, "release with fs.watch.stop")
	expect_contains(t, out, "Shortcut")
	expect_contains(t, out, "release with shortcuts.unregister")
}

// The scheme/scope validators inspect restates §21 with (invalid URL scheme, invalid deep-link scheme,
// invalid watch scope). Authoritative validation is at config load; these are the runtime-accessible
// well-formedness checks inspect refuses to render past.
@(test)
inspect_scheme_and_scope_validators :: proc(t: ^testing.T) {
	// URL schemes: standard ones pass; a digit-led scheme is invalid.
	_, ok_url := first_invalid_url_scheme({"https", "http", "mailto"})
	testing.expect(t, !ok_url, "standard url schemes are valid")
	bad, url_found := first_invalid_url_scheme({"https", "1nope"})
	testing.expect(t, url_found, "a scheme with a digit lead is invalid")
	testing.expect_value(t, bad, "1nope")

	// Deep-link schemes reuse the same RFC-3986 rule.
	_, ok_dl := first_invalid_deep_link_scheme({"sleipnir-demo", "myapp"})
	testing.expect(t, !ok_dl, "hyphen/letters are valid deep-link schemes")
	dl, dl_found := first_invalid_deep_link_scheme({"good", "bad scheme"})
	testing.expect(t, dl_found, "a scheme with a space is invalid")
	testing.expect_value(t, dl, "bad scheme")

	// Watch scopes: non-empty & NUL-free are well-formed; an empty scope is not.
	_, ok_scope := first_invalid_watch_scope({"$APP_DATA/**", "$APP_CONFIG/**"})
	testing.expect(t, !ok_scope, "glob scopes are well-formed")
	_, empty_found := first_invalid_watch_scope({""})
	testing.expect(t, empty_found, "an empty watch scope is ill-formed")
}

// first_unsupported_capability is the §21 "detect unsupported APIs" gate: a capability not tested on the
// build platform makes inspect refuse. POLICY_CAPS is fs.watch.start + shortcuts.register, both
// linux-tested with planned macOS/Windows arms (their Darwin backends are later ports — tickets 09/13), so
// the gate passes on Linux and correctly trips on another host until those land.
@(test)
inspect_first_unsupported_capability :: proc(t: ^testing.T) {
	_, found := first_unsupported_capability(POLICY_CAPS)
	when ODIN_OS == .Linux {
		testing.expect(t, !found, "linux-tested capabilities are supported on Linux")
	} else {
		testing.expect(t, found, "a linux-only capability is unsupported on this platform")
	}

	unsupported := []contract.Capability_Spec {
		{command = "sleipnir:future:op", permission = "future.use", platforms = {"planned", "planned", "planned"}},
	}
	_, ok := first_unsupported_capability(unsupported)
	testing.expect(t, ok, "a capability not tested on this platform is unsupported")
}

// long_lived_resources projects the resource-owning capabilities (File_Watcher, Shortcut) from the
// shared spec; a spec without them yields none.
@(test)
inspect_long_lived_resources :: proc(t: ^testing.T) {
	got := long_lived_resources(contract.Spec{capabilities = POLICY_CAPS}, context.temp_allocator)
	testing.expect_value(t, len(got), 2)
	have_watcher, have_shortcut := false, false
	for res in got {
		if res.type_name == "File_Watcher" {have_watcher = true}
		if res.type_name == "Shortcut" {have_shortcut = true}
	}
	testing.expect(t, have_watcher, "fs.watch.start yields a File_Watcher")
	testing.expect(t, have_shortcut, "shortcuts.register yields a Shortcut")

	// INSPECT_CAPS (tray.get + window.create) own no long-lived resource.
	none := long_lived_resources(contract.Spec{capabilities = INSPECT_CAPS}, context.temp_allocator)
	testing.expect_value(t, len(none), 0)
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
