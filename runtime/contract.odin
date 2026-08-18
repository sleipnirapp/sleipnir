package sleipnir

import "core:fmt"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strings"
import "../contract"

// Headless contract generation & inspection (tickets F2/C2/C3,
// docs/application-contract.md). The CLI compiles the application with
// -define:SLEIPNIR_MODE=generate; in that mode create() opens no WebView and run()
// diverts here — the lifecycle is create -> the app's own registration -> dump the
// contract -> exit, so the "no GUI launch" rule holds and the generated set is
// exactly the registry production serves from (registered ≡ served ≡ generated).
//
// The runtime builds a NEUTRAL contract.Spec from its registries and hands it to
// the contract package (which never imports the runtime, avoiding a cycle). The same
// walk feeds `generate` (writes deterministic files), `--check` (byte-compares) and
// `inspect` (prints the §17 report).

SLEIPNIR_MODE :: #config(SLEIPNIR_MODE, "run")

// run_generate_mode is the entry the run() divert calls under SLEIPNIR_MODE=generate.
// It parses the CLI-supplied runtime arguments, builds the contract, performs the
// requested action, and returns a process exit code. Argument layout:
//
//	<binary> <action> <outdir> <name> <version> <identifier>
//
// action ∈ { app, app-check, runtime, runtime-check, inspect }. For `inspect`,
// <outdir> is ignored. name/version/identifier are the authoritative app metadata
// the CLI read from sleipnir.json.
@(private)
run_generate_mode :: proc(app: ^App) -> int {
	args := os.args[1:]
	if len(args) < 1 {
		fmt.eprintln("[sleipnir:generate] missing action argument")
		return 2
	}
	action := args[0]
	outdir := len(args) > 1 ? args[1] : ""
	name := len(args) > 2 ? args[2] : app.config.title
	version := len(args) > 3 ? args[3] : ""
	identifier := len(args) > 4 ? args[4] : app.config.identifier

	meta := App_Meta{name = name, version = version, identifier = identifier}

	switch action {
	case "inspect":
		return do_inspect(app, meta)
	case "app":
		return do_generate_app(app, meta, outdir, false)
	case "app-check":
		return do_generate_app(app, meta, outdir, true)
	case "runtime":
		return do_generate_runtime(app, meta, outdir, false)
	case "runtime-check":
		return do_generate_runtime(app, meta, outdir, true)
	}
	fmt.eprintfln("[sleipnir:generate] unknown action %q", action)
	return 2
}

App_Meta :: struct {
	name:       string,
	version:    string,
	identifier: string,
}

// --- actions ------------------------------------------------------------------

@(private)
do_generate_app :: proc(app: ^App, meta: App_Meta, outdir: string, check: bool) -> int {
	// Whole-app JSON (universal capabilities + app commands/events/tasks).
	full := build_spec(app, meta, .All)
	rfull, ferr := contract.build(full, context.allocator)
	if ferr.message != "" {
		fmt.eprintfln("[sleipnir:generate] %s", ferr.message)
		return 1
	}
	json := contract.emit_json(full, &rfull, context.allocator)

	// App-only TypeScript (app commands/events/tasks; universal types come from the
	// SDK's committed slice).
	app_spec := build_spec(app, meta, .App)
	rapp, aerr := contract.build(app_spec, context.allocator)
	if aerr.message != "" {
		fmt.eprintfln("[sleipnir:generate] %s", aerr.message)
		return 1
	}
	contract_ts := contract.emit_app_contract_ts(&rapp, context.allocator)
	api_ts := contract.emit_app_api_ts(&rapp, context.allocator)

	files := []Gen_File {
		{"sleipnir-contract.json", json},
		{"sleipnir-contract.ts", contract_ts},
		{"sleipnir-api.ts", api_ts},
	}
	return write_or_check(outdir, files, check)
}

@(private)
do_generate_runtime :: proc(app: ^App, meta: App_Meta, outdir: string, check: bool) -> int {
	rt_spec := build_spec(app, meta, .Runtime)
	r, err := contract.build(rt_spec, context.allocator)
	if err.message != "" {
		fmt.eprintfln("[sleipnir:generate] %s", err.message)
		return 1
	}
	contract_ts := contract.emit_runtime_contract_ts(rt_spec, &r, context.allocator)
	api_ts := contract.emit_runtime_api_ts(&r, context.allocator)
	files := []Gen_File {
		{"sleipnir-runtime-contract.ts", contract_ts},
		{"sleipnir-runtime-api.ts", api_ts},
	}
	return write_or_check(outdir, files, check)
}

@(private)
do_inspect :: proc(app: ^App, meta: App_Meta) -> int {
	full := build_spec(app, meta, .All)
	r, err := contract.build(full, context.allocator)
	if err.message != "" {
		fmt.eprintfln("[sleipnir:inspect] %s", err.message)
		return 1
	}
	// Defensive validation over the shared metadata (prompt §26 "detect invalid combinations /
	// duplicate IDs"). create() already rejects an impossible lifetime/startup combo and a malformed
	// static tray before the app ever reaches here, so these are the same guarantees restated at the
	// inspection boundary rather than a second config model: a duplicate declared-window id is
	// impossible today (only the static main window is declared) but is checked so a future static
	// multi-window config can never render a misleading report.
	if verr := validate_lifetime_startup(app.config); verr != .None {
		fmt.eprintfln("[sleipnir:inspect] invalid lifetime/startup configuration: %v", verr)
		return 1
	}
	if dup, found := first_duplicate_window_id(full.windows); found {
		fmt.eprintfln("[sleipnir:inspect] duplicate window id: %s", dup)
		return 1
	}

	// Restated scheme / scope / platform invariants (prompt §21 "detect invalid schemes / watcher
	// scopes / unsupported APIs"). Config loading already rejects a malformed URL or deep-link scheme,
	// an ill-formed watch scope, and — via the platform-tested rule — a capability the current platform
	// cannot back, all before create() lets the app reach generate mode. So these restate the SAME
	// guarantees over the runtime-accessible metadata at the inspection boundary (never a second config
	// model), refusing to render a misleading report rather than trusting the input blindly. Like the
	// duplicate-window-id gate above, the well-formed 0.5.0 configs never trip them.
	if bad, found := first_invalid_url_scheme(app.capability_config.url_schemes); found {
		fmt.eprintfln("[sleipnir:inspect] invalid external URL scheme: %q", bad)
		return 1
	}
	if bad, found := first_invalid_deep_link_scheme(app.capability_config.deep_link_schemes); found {
		fmt.eprintfln("[sleipnir:inspect] invalid deep-link scheme: %q", bad)
		return 1
	}
	if bad, found := first_invalid_watch_scope(app.capability_config.fs_watch); found {
		fmt.eprintfln("[sleipnir:inspect] invalid filesystem watch scope: %q", bad)
		return 1
	}
	if bad, found := first_unsupported_capability(full.capabilities); found {
		fmt.eprintfln("[sleipnir:inspect] capability not supported on %s: %s", PLATFORM, bad)
		return 1
	}

	// The static facts inspect shows on top of the shared contract: the live lifecycle status (the
	// app is in Created here — inspect never starts the loop), the tray's visibility + static menu
	// size, and each capability's runtime availability (§2, from the shared list_capabilities model).
	// All read the same registries/config build_spec walked, so this is a projection for rendering, not
	// a separate inspection model (§21).
	facts := Inspect_Facts {
		status              = application_status_string(application_status(app)),
		enabled_permissions = enabled_permission_names(app.capability_config, context.allocator),
		availability        = list_capabilities(app, context.allocator),
		tray_menu_items     = -1,
	}
	if t, ok := app.config.tray.?; ok {
		facts.tray_visible = t.visible
		facts.tray_menu_items = len(t.menu.items)
	}

	report := render_inspect(full, &r, facts, context.allocator)
	fmt.print(report)
	return 0
}

// The static facts inspect renders alongside the shared contract.Spec. Kept as a small render input
// (not a parallel walk of the registries): status is the live lifecycle state, tray_visible/
// tray_menu_items describe the declared static tray, and enabled_permissions are the granted
// permission names in sorted order.
Inspect_Facts :: struct {
	status:              string,
	tray_visible:        bool,
	tray_menu_items:     int, // top-level items in the static tray menu; < 0 when no tray is declared
	enabled_permissions: []string,
	// Each registered capability's runtime availability (0.5.0 §2), computed by list_capabilities — the
	// SAME model the sleipnir:runtime:list-capabilities query serves. Kept in the facts (not walked
	// inside render_inspect) because the availability probe needs the ^App; the renderer stays pure.
	availability:        []Capability_Info,
}

// render_inspect builds the §26 human report from the shared metadata (`spec` + resolved `r`) plus
// the static `facts`. It is a pure string function so the exact layout is unit-testable without
// launching an app.
@(private)
render_inspect :: proc(
	spec: contract.Spec,
	r: ^contract.Resolved,
	facts: Inspect_Facts,
	allocator := context.allocator,
) -> string {
	b := strings.builder_make(allocator)

	fmt.sbprintfln(&b, "Application: %s", spec.app_name)
	fmt.sbprintfln(&b, "Version: %s", spec.app_version)
	fmt.sbprintfln(&b, "Runtime: %s", spec.runtime_version)
	fmt.sbprintfln(&b, "Protocol: %d", spec.protocol_version)
	fmt.sbprintfln(&b, "Platform: %s", PLATFORM)

	// Lifecycle: the live status plus the declared lifetime policy + startup mode (prompt §26).
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "Lifecycle:")
	fmt.sbprintfln(&b, "  status      %s", facts.status)
	fmt.sbprintfln(&b, "  lifetime    %s", spec.lifetime)
	fmt.sbprintfln(&b, "  startup     %s", spec.startup)

	// Windows: the statically-declared windows (the main window today; a windowless startup declares
	// none). Windows minted later through sleipnir:window:create are dynamic and never appear here.
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "Windows:")
	if len(spec.windows) == 0 {
		fmt.sbprintln(&b, "  (none)")
	} else {
		windows := slice.clone(spec.windows, context.temp_allocator)
		slice.sort_by(windows, proc(a, b: contract.Window_Decl) -> bool {return a.id < b.id})
		for w in windows {
			fmt.sbprintfln(&b, "  %s", w.id)
			fmt.sbprintfln(&b, "    initial                  %s", bool_word(w.initial))
			fmt.sbprintfln(&b, "    close behavior           %s", w.close_behavior)
			fmt.sbprintfln(&b, "    participates in lifetime %s", bool_word(w.participates_in_lifetime))
			fmt.sbprintfln(&b, "    route                    %s", w.route)
		}
	}

	// Tray: the static tray declaration (id/enabled) plus its live visibility flag. Absent = none.
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "Tray:")
	if spec.tray.enabled {
		fmt.sbprintfln(&b, "  id       %s", spec.tray.id)
		fmt.sbprintfln(&b, "  enabled  %s", bool_word(true))
		fmt.sbprintfln(&b, "  visible  %s", bool_word(facts.tray_visible))
	} else {
		fmt.sbprintln(&b, "  (none)")
	}

	// Menus: the statically-declared menus. There is no static application menu in this release — the
	// frontend sets application/window menus through menu.manage (shown under the APIs below) — so the
	// only static menu is the tray's.
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "Menus:")
	fmt.sbprintln(&b, "  application  none")
	fmt.sbprintfln(&b, "  tray         %s", menu_size_word(facts.tray_menu_items))

	// Enabled capabilities: the permission names the build actually granted (deny-by-default).
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "Enabled capabilities:")
	if len(facts.enabled_permissions) == 0 {
		fmt.sbprintln(&b, "  (none)")
	} else {
		for p in facts.enabled_permissions {
			fmt.sbprintfln(&b, "  %s", p)
		}
	}

	// Availability: each registered capability's runtime status (§2), computed by the SAME model the
	// sleipnir:runtime:list-capabilities query serves — available / unavailable / unsupported /
	// permission-denied. Reported SEPARATELY from "Enabled capabilities" above precisely so a reader can
	// tell a granted-but-unavailable capability apart from an available-but-ungranted one (enabled ≠
	// available, §2). A non-available row carries its short, user-safe reason.
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "Availability:")
	if len(facts.availability) == 0 {
		fmt.sbprintln(&b, "  (none)")
	} else {
		for info in facts.availability {
			if info.reason == "" {
				fmt.sbprintfln(&b, "  %-30s %s", info.name, info.status)
			} else {
				fmt.sbprintfln(&b, "  %-30s %-17s %s", info.name, info.status, info.reason)
			}
		}
	}

	// Configured policy the build permits (§21): the external-URL scheme allowlist, the deep-link scheme
	// allowlist, the filesystem read/write scopes, and the filesystem WATCH scopes — each shown only
	// when the app declared any (the scope-free-omits-the-section shape). Watch scopes are a distinct
	// 0.5.0 policy — an independent scope list (ticket 12) — so they render as their own section rather
	// than mixed into the read/write scopes.
	if len(spec.url_schemes) > 0 {
		fmt.sbprintln(&b)
		fmt.sbprintln(&b, "External URL schemes:")
		for s in spec.url_schemes {
			fmt.sbprintfln(&b, "  %s", s)
		}
	}
	if len(spec.deep_link_schemes) > 0 {
		fmt.sbprintln(&b)
		fmt.sbprintln(&b, "Deep-link schemes:")
		for s in spec.deep_link_schemes {
			fmt.sbprintfln(&b, "  %s", s)
		}
	}
	if fs_has_mode(spec.fs_scopes, false) {
		fmt.sbprintln(&b)
		fmt.sbprintln(&b, "Filesystem scopes:")
		for s in spec.fs_scopes {
			if s.mode == "watch" {continue}
			fmt.sbprintfln(&b, "  %-5s %s", s.mode, s.root)
		}
	}
	if fs_has_mode(spec.fs_scopes, true) {
		fmt.sbprintln(&b)
		fmt.sbprintln(&b, "Filesystem watch scopes:")
		for s in spec.fs_scopes {
			if s.mode != "watch" {continue}
			fmt.sbprintfln(&b, "  %s", s.root)
		}
	}

	// Native TypeScript APIs: every registered sleipnir:* capability, by its dotted SDK name.
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "Native TypeScript APIs:")
	names := make([dynamic]string, 0, len(r.capabilities), context.temp_allocator)
	for c in r.capabilities {
		append(&names, strings.concatenate({"sleipnir.", c.dotted}, context.temp_allocator))
	}
	slice.sort(names[:])
	for n in names {
		fmt.sbprintfln(&b, "  %s", n)
	}

	// Long-lived resources: the capability-owned resources that outlive a single call and MUST be
	// released (§21) — a filesystem watcher (File_Watcher: a background inotify thread) and a global
	// shortcut (Shortcut: a portal binding). Detected from the registered capabilities in `spec` (a
	// projection of the shared metadata, not a separate model); each names how the frontend releases it.
	resources := long_lived_resources(spec, context.temp_allocator)
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "Long-lived resources:")
	if len(resources) == 0 {
		fmt.sbprintln(&b, "  (none)")
	} else {
		for res in resources {
			fmt.sbprintfln(&b, "  %-13s %s (release with %s)", res.type_name, res.owner, res.release)
		}
	}

	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "Platform support:")
	fmt.sbprintfln(&b, "  linux   %s", spec.platforms.linux)
	fmt.sbprintfln(&b, "  macos   %s", spec.platforms.macos)
	fmt.sbprintfln(&b, "  windows %s", spec.platforms.windows)

	return strings.to_string(b)
}

@(private)
bool_word :: proc(v: bool) -> string {
	return v ? "true" : "false"
}

// menu_size_word renders a menu's item count: "none" for an absent (< 0) or empty menu, otherwise
// "N item"/"N items".
@(private)
menu_size_word :: proc(n: int) -> string {
	if n <= 0 {
		return "none"
	}
	if n == 1 {
		return "1 item"
	}
	return fmt.aprintf("%d items", n, allocator = context.temp_allocator)
}

// first_duplicate_window_id returns the first window id that appears more than once in the declared
// windows, or ok=false when every id is unique. Used by inspect to refuse rendering a report whose
// windows would collide (prompt §26 "detect duplicate IDs").
@(private)
first_duplicate_window_id :: proc(windows: []contract.Window_Decl) -> (dup: string, ok: bool) {
	seen := make(map[string]bool, context.temp_allocator)
	for w in windows {
		if seen[w.id] {
			return w.id, true
		}
		seen[w.id] = true
	}
	return "", false
}

// first_invalid_url_scheme / first_invalid_deep_link_scheme return the first configured scheme that is
// not a well-formed RFC-3986 scheme (empty, a non-letter lead, or a bad character), or ok=false when
// all are valid. Both reuse the runtime-local deep_link_scheme_valid — the SAME RFC-3986 check the shell
// capability and config loader carry their own copies of (the runtime must not import the capabilities
// packages, so it cannot share theirs). They exist so inspect restates §21's "detect invalid schemes"
// at its boundary; config loading already rejects a malformed scheme first.
@(private)
first_invalid_url_scheme :: proc(schemes: []string) -> (string, bool) {
	for s in schemes {
		if !deep_link_scheme_valid(s) {
			return s, true
		}
	}
	return "", false
}

@(private)
first_invalid_deep_link_scheme :: proc(schemes: []string) -> (string, bool) {
	for s in schemes {
		if !deep_link_scheme_valid(s) {
			return s, true
		}
	}
	return "", false
}

// first_invalid_watch_scope returns the first ill-formed filesystem watch scope, or ok=false when all
// are well-formed. The AUTHORITATIVE watch-scope validation (root token, containment, symlink policy)
// lives in the scoped filesystem package config loading enforces — which the runtime must not import —
// so, like the scheme checks, inspect restates only the well-formedness reachable from here: a scope
// must be non-empty and free of an embedded NUL.
@(private)
first_invalid_watch_scope :: proc(scopes: []string) -> (string, bool) {
	for s in scopes {
		if s == "" {
			return s, true
		}
		for r in s {
			if r == 0 {
				return s, true
			}
		}
	}
	return "", false
}

// cap_current_platform_state returns the capability's declared support state ("tested"/"compiles"/
// "planned") for the platform this build targets.
@(private)
cap_current_platform_state :: proc(p: contract.Platforms) -> string {
	when PLATFORM == "linux" {
		return p.linux
	} else when PLATFORM == "macos" {
		return p.macos
	} else when PLATFORM == "windows" {
		return p.windows
	} else {
		return ""
	}
}

// first_unsupported_capability returns the first registered capability the current build platform does
// not implement (its platform state is not "tested"), or ok=false when every capability is supported
// here. It restates, at the inspection boundary, the rule that a capability served on this platform must
// be runtime-tested on it (AGENTS.md; §2 "unsupported never silently succeeds") — inspect refuses to
// render a report advertising an API the platform cannot back. Every 0.5.0 capability is linux-tested,
// so this never trips today; like the duplicate-window-id gate it guards a future mis-registration.
@(private)
first_unsupported_capability :: proc(caps: []contract.Capability_Spec) -> (string, bool) {
	for c in caps {
		if cap_current_platform_state(c.platforms) != "tested" {
			name, _ := capability_public_name(c.command, context.temp_allocator)
			return name, true
		}
	}
	return "", false
}

// fs_has_mode reports whether any scope's mode is (watch=true) or is not (watch=false) the watch mode.
// Lets inspect render the read/write scopes and the watch scopes as separate sections, each omitted
// when it would be empty.
@(private)
fs_has_mode :: proc(scopes: []contract.Fs_Scope, watch: bool) -> bool {
	for s in scopes {
		if (s.mode == "watch") == watch {
			return true
		}
	}
	return false
}

// FS_WATCH_START_COMMAND is a runtime-local copy of the filesystem-watch start command name. The watch
// capability is registered from the scoped filesystem package (ticket 12) the runtime must not import,
// so — like deep_link_scheme_valid's copy of the scheme check — inspect names the command here to detect
// the File_Watcher resource without crossing the package boundary.
FS_WATCH_START_COMMAND :: "sleipnir:fs:watch:start"

// One long-lived resource type an application's capabilities can own. `type_name` is the wire resource
// type (File_Watcher / Shortcut), `owner` the capability namespace that creates it, `release` the method
// that frees it.
Resource_Line :: struct {
	type_name: string,
	owner:     string,
	release:   string,
}

// long_lived_resources projects the registered capabilities in `spec` into the resource types that
// outlive a single call and must be released (§21). It is a pure scan of the shared metadata — the
// presence of the resource-creating command IS the signal — so it stays a projection, never a separate
// inspection model. Today two capabilities own such a resource: fs.watch.start creates a File_Watcher,
// and shortcuts.register creates a Shortcut.
@(private)
long_lived_resources :: proc(spec: contract.Spec, allocator := context.allocator) -> []Resource_Line {
	out := make([dynamic]Resource_Line, 0, 2, allocator)
	for c in spec.capabilities {
		switch c.command {
		case FS_WATCH_START_COMMAND:
			append(&out, Resource_Line{type_name = "File_Watcher", owner = "fs.watch", release = "fs.watch.stop"})
		case SHORTCUTS_REGISTER_COMMAND:
			append(&out, Resource_Line{type_name = "Shortcut", owner = "shortcuts", release = "shortcuts.unregister"})
		}
	}
	return out[:]
}

// enabled_permission_names lists the dotted permission names the config actually granted, sorted for
// a deterministic report. It mirrors the wire grant names used in the contract JSON (config_grants)
// and extends them with the 0.4.0 window/application/menu/tray grants, so `inspect` shows the whole
// deny-by-default picture in one place. Reading the Capability_Config directly (not a registry walk)
// keeps this a projection of the same config, not a separate inspection model (§26).
@(private)
enabled_permission_names :: proc(cfg: Capability_Config, allocator := context.allocator) -> []string {
	out := make([dynamic]string, 0, 16, allocator)
	add :: proc(out: ^[dynamic]string, on: bool, name: string) {
		if on {
			append(out, name)
		}
	}
	add(&out, cfg.dialog_open, "dialog.open")
	add(&out, cfg.dialog_save, "dialog.save")
	add(&out, cfg.dialog_message, "dialog.message")
	add(&out, cfg.dialog_confirm, "dialog.confirm")
	add(&out, cfg.clipboard_read, "clipboard.readText")
	add(&out, cfg.clipboard_write, "clipboard.writeText")
	add(&out, len(cfg.fs_read) > 0, "filesystem.read")
	add(&out, len(cfg.fs_write) > 0, "filesystem.write")
	add(&out, len(cfg.fs_watch) > 0, "filesystem.watch")
	add(&out, cfg.window_read, "window.read")
	add(&out, cfg.window_manage, "window.manage")
	add(&out, cfg.window_create, "window.create")
	add(&out, cfg.application_read, "application.read")
	add(&out, cfg.application_exit, "application.exit")
	add(&out, cfg.menu_read, "menu.read")
	add(&out, cfg.menu_manage, "menu.manage")
	add(&out, cfg.tray_read, "tray.read")
	add(&out, cfg.tray_manage, "tray.manage")
	add(&out, cfg.shell_open_external, "shell.openExternal")
	add(&out, cfg.shortcuts_manage, "shortcuts.manage")
	add(&out, cfg.shortcuts_read, "shortcuts.read")
	add(&out, cfg.notifications_show, "notifications.show")
	add(&out, cfg.paths_read, "paths.read")
	add(&out, cfg.drag_drop_files, "dragDrop.files")
	add(&out, len(cfg.deep_link_schemes) > 0, "deepLinks.read")
	slice.sort(out[:])
	return out[:]
}

// --- spec construction --------------------------------------------------------

Spec_Scope :: enum {
	All,     // everything (whole-app JSON)
	App,     // app commands/events/tasks only (app TS slice)
	Runtime, // sleipnir:* capabilities + runtime events (universal TS slice)
}

@(private)
build_spec :: proc(app: ^App, meta: App_Meta, scope: Spec_Scope) -> contract.Spec {
	spec := contract.Spec {
		app_name          = meta.name,
		app_version       = meta.version,
		app_identifier    = meta.identifier,
		runtime_version   = RUNTIME_VERSION,
		sdk_compatibility = "@sleipnir/runtime",
		protocol_version  = PROTOCOL_VERSION,
		platforms         = {linux = "tested", macos = "planned", windows = "planned"},
	}

	// Commands (application only; reserved runtime plumbing — handshake, task control
	// — is consumed through the hand-written SDK, not the generated surface).
	if scope == .All || scope == .App {
		cmds := make([dynamic]contract.Command_Spec, context.allocator)
		for name, entry in app.commands {
			if is_reserved_name(name) {
				continue
			}
			append(&cmds, contract.Command_Spec{name = name, req_info = entry.req_info, res_info = entry.res_info})
		}
		spec.commands = cmds[:]
	}

	// Capabilities (all under the reserved prefix).
	if scope == .All || scope == .Runtime {
		caps := make([dynamic]contract.Capability_Spec, context.allocator)
		for name, entry in app.capabilities {
			append(&caps, contract.Capability_Spec {
				command    = name,
				permission = entry.permission,
				req_info   = entry.req_info,
				res_info   = entry.res_info,
				platforms  = platform_strings(entry.platforms),
			})
		}
		spec.capabilities = caps[:]
	}

	// Events, partitioned by reserved (runtime) vs. application scope.
	{
		evts := make([dynamic]contract.Event_Spec, context.allocator)
		for name, entry in app.events {
			reserved := is_reserved_name(name)
			if scope == .App && reserved {continue}
			if scope == .Runtime && !reserved {continue}
			append(&evts, contract.Event_Spec {
				name         = name,
				payload_info = entry.payload_info,
				scope        = reserved ? "runtime" : "app",
			})
		}
		spec.events = evts[:]
	}

	// Tasks (application only).
	if scope == .All || scope == .App {
		tasks := make([dynamic]contract.Task_Spec, context.allocator)
		// Heap-allocate the lifecycle-event list so it outlives this proc's frame
		// (a stack literal would dangle in the returned Spec).
		task_events := slice.clone(
			[]string{TASK_EVENT_STARTED, TASK_EVENT_PROGRESS, TASK_EVENT_COMPLETED, TASK_EVENT_FAILED, TASK_EVENT_CANCELLED},
			context.allocator,
		)
		for name, entry in app.tasks {
			append(&tasks, contract.Task_Spec{name = name, req_info = entry.req_info, res_info = entry.res_info, events = task_events})
		}
		spec.tasks = tasks[:]
	}

	spec.errors = error_code_names()
	spec.permissions = capability_permissions(app)
	spec.grants = config_grants(app.capability_config)
	spec.fs_scopes = config_fs_scopes(app.capability_config)
	// Configured URL-scheme policy (0.5.0 §6/§19): the effective allowlist when shell.openExternal
	// is granted (defaults ∪ configured extras, deterministic), else empty. Same "record the
	// configured policy" role as fs_scopes above.
	if app.capability_config.shell_open_external {
		spec.url_schemes = effective_url_schemes(app.capability_config, context.allocator)
	}
	// Configured deep-link scheme policy (0.5.0 §7/§19): the schemes the app declared for
	// sleipnir.deepLinks. The schemes ARE the deepLinks.read grant (no default scheme, the
	// filesystem-scope model), so the declared list is emitted directly and deterministically — the
	// same "record the configured policy" role as fs_scopes / url_schemes above. An app that declares
	// no scheme leaves this empty (deepLinks.read ungranted).
	if len(app.capability_config.deep_link_schemes) > 0 {
		spec.deep_link_schemes = slice.clone(app.capability_config.deep_link_schemes, context.allocator)
	}

	// Declarative application posture (0.4.0 ticket 12, prompt §24). Static, derived from the
	// immutable App_Config, so it lands only in the whole-app JSON — the TS slices carry no static
	// declaration. lifetime/startup are the kebab wire spellings; the declared windows and tray are
	// the static side of those subsystems (dynamic windows/tray state are never in the contract).
	if scope == .All {
		spec.lifetime = lifetime_string(app.config.lifetime)
		spec.startup = startup_mode_string(app.config.startup)
		spec.windows = declared_windows(app)
		spec.default_window = len(spec.windows) > 0 ? MAIN_WINDOW_ID : ""
		spec.tray = tray_decl(app.config.tray)
	}
	return spec
}

// declared_windows returns the statically-declared windows — the ones the runtime creates at
// startup from config. Today that is the single main window (0.4.0 ticket 05's main_window_config);
// windows created later through the sleipnir:window:create capability are dynamic and never part of
// the static contract. A windowless startup declares no initial window, so it contributes none.
@(private)
declared_windows :: proc(app: ^App) -> []contract.Window_Decl {
	if app.config.startup == .Windowless {
		return {}
	}
	wc := main_window_config(app.config)
	out := make([]contract.Window_Decl, 1, context.allocator)
	out[0] = contract.Window_Decl {
		id                       = wc.id,
		initial                  = wc.visible,
		close_behavior           = close_behavior_string(wc.close_behavior),
		participates_in_lifetime = wc.participates_in_lifetime,
		route                    = wc.route,
	}
	return out
}

// tray_decl projects the optional static App_Config tray into the neutral contract declaration:
// enabled + id only. The tray control capabilities appear under `capabilities` regardless; this
// records just the static declaration, never the runtime tray state.
@(private)
tray_decl :: proc(tray: Maybe(Tray_Config)) -> contract.Tray_Decl {
	if t, ok := tray.?; ok {
		return contract.Tray_Decl{enabled = true, id = t.id}
	}
	return contract.Tray_Decl{enabled = false, id = ""}
}

@(private)
platform_strings :: proc(p: Platform_Support) -> contract.Platforms {
	return contract.Platforms {
		linux   = platform_state_string(p.linux),
		macos   = platform_state_string(p.macos),
		windows = platform_state_string(p.windows),
	}
}

@(private)
platform_state_string :: proc(s: Platform_State) -> string {
	switch s {
	case .Tested:
		return "tested"
	case .Compiles:
		return "compiles"
	case .Planned:
		return "planned"
	}
	return "planned"
}

// error_code_names reflects the Error_Code enum into the wire-error catalog (single
// source: the enum in errors.odin).
@(private)
error_code_names :: proc() -> []string {
	names := reflect.enum_field_names(Error_Code)
	out := make([]string, len(names), context.allocator)
	copy(out, names)
	return out
}

@(private)
capability_permissions :: proc(app: ^App) -> []string {
	seen := make(map[string]bool, context.allocator)
	defer delete(seen)
	out := make([dynamic]string, context.allocator)
	for _, entry in app.capabilities {
		if !seen[entry.permission] {
			seen[entry.permission] = true
			append(&out, entry.permission)
		}
	}
	return out[:]
}

@(private)
config_grants :: proc(cfg: Capability_Config) -> []contract.Grant {
	return slice.clone(
		[]contract.Grant {
			{name = "dialog.open", enabled = cfg.dialog_open},
			{name = "dialog.save", enabled = cfg.dialog_save},
			{name = "dialog.message", enabled = cfg.dialog_message},
			{name = "dialog.confirm", enabled = cfg.dialog_confirm},
			{name = "clipboard.readText", enabled = cfg.clipboard_read},
			{name = "clipboard.writeText", enabled = cfg.clipboard_write},
			{name = "filesystem.read", enabled = len(cfg.fs_read) > 0},
			{name = "filesystem.write", enabled = len(cfg.fs_write) > 0},
			{name = "filesystem.watch", enabled = len(cfg.fs_watch) > 0},
			{name = "shell.openExternal", enabled = cfg.shell_open_external},
			{name = "shortcuts.manage", enabled = cfg.shortcuts_manage},
			{name = "shortcuts.read", enabled = cfg.shortcuts_read},
			{name = "notifications.show", enabled = cfg.notifications_show},
			{name = "paths.read", enabled = cfg.paths_read},
			{name = "dragDrop.files", enabled = cfg.drag_drop_files},
			{name = "deepLinks.read", enabled = len(cfg.deep_link_schemes) > 0},
		},
		context.allocator,
	)
}

@(private)
config_fs_scopes :: proc(cfg: Capability_Config) -> []contract.Fs_Scope {
	out := make([dynamic]contract.Fs_Scope, context.allocator)
	for root in cfg.fs_read {
		append(&out, contract.Fs_Scope{root = root, mode = "read"})
	}
	for root in cfg.fs_write {
		append(&out, contract.Fs_Scope{root = root, mode = "write"})
	}
	for root in cfg.fs_watch {
		append(&out, contract.Fs_Scope{root = root, mode = "watch"})
	}
	return out[:]
}

// --- file output / staleness --------------------------------------------------

Gen_File :: struct {
	name:    string,
	content: string,
}

@(private)
write_or_check :: proc(outdir: string, files: []Gen_File, check: bool) -> int {
	if outdir == "" {
		fmt.eprintln("[sleipnir:generate] no output directory given")
		return 2
	}
	if check {
		stale := false
		for f in files {
			path := join2(outdir, f.name)
			existing, rerr := os.read_entire_file(path, context.allocator)
			if rerr != nil || string(existing) != f.content {
				fmt.eprintfln("[sleipnir:generate] stale or missing: %s", path)
				stale = true
			}
		}
		return stale ? 1 : 0
	}

	if err := os.make_directory_all(outdir); err != nil && !os.is_dir(outdir) {
		fmt.eprintfln("[sleipnir:generate] could not create %s", outdir)
		return 1
	}
	for f in files {
		path := join2(outdir, f.name)
		if werr := os.write_entire_file_from_string(path, f.content); werr != nil {
			fmt.eprintfln("[sleipnir:generate] could not write %s", path)
			return 1
		}
		fmt.printfln("generated %s", path)
	}
	return 0
}

@(private)
join2 :: proc(a, b: string) -> string {
	if strings.has_suffix(a, "/") {
		return strings.concatenate({a, b}, context.allocator)
	}
	return strings.concatenate({a, "/", b}, context.allocator)
}
