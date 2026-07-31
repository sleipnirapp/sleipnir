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
	print_inspect(full, &r)
	return 0
}

// print_inspect renders the §17 human report from the live registry contract.
@(private)
print_inspect :: proc(spec: contract.Spec, r: ^contract.Resolved) {
	fmt.printfln("Application: %s", spec.app_name)
	fmt.printfln("Version: %s", spec.app_version)
	fmt.printfln("Runtime: %s", spec.runtime_version)
	fmt.printfln("Protocol: %d", spec.protocol_version)
	fmt.printfln("Platform: %s", PLATFORM)
	fmt.println()
	fmt.printfln("Application commands: %d", len(spec.commands))
	fmt.printfln("Runtime capabilities: %d", len(spec.capabilities))
	fmt.printfln("Events: %d", len(spec.events))
	fmt.printfln("Tasks: %d", len(spec.tasks))
	fmt.println()

	fmt.println("Enabled capabilities:")
	enabled := slice.clone(spec.grants, context.allocator)
	slice.sort_by(enabled, proc(a, b: contract.Grant) -> bool {return a.name < b.name})
	for g in enabled {
		if g.enabled {
			fmt.printfln("  %s", g.name)
		}
	}
	fmt.println()

	fmt.println("Native TypeScript APIs:")
	names := make([dynamic]string, context.allocator)
	for c in r.capabilities {
		append(&names, strings.concatenate({"sleipnir.", c.dotted}, context.allocator))
	}
	slice.sort(names[:])
	for n in names {
		fmt.printfln("  %s", n)
	}
	fmt.println()

	fmt.println("Filesystem scopes:")
	for s in spec.fs_scopes {
		fmt.printfln("  %-5s %s", s.mode, s.root)
	}
	fmt.println()

	fmt.println("Platform support:")
	fmt.printfln("  linux   %s", spec.platforms.linux)
	fmt.printfln("  macos   %s", spec.platforms.macos)
	fmt.printfln("  windows %s", spec.platforms.windows)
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
	return spec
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
			{name = "clipboard.readText", enabled = cfg.clipboard_read},
			{name = "clipboard.writeText", enabled = cfg.clipboard_write},
			{name = "filesystem.read", enabled = len(cfg.fs_read) > 0},
			{name = "filesystem.write", enabled = len(cfg.fs_write) > 0},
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
