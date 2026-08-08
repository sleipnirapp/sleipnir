package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import cfg "../../config"

// `sleipnir generate` and `sleipnir inspect` (ticket C3, docs/application-contract.md).
//
// Both compile the app ONCE as a headless `-define:SLEIPNIR_MODE=generate` binary —
// which opens no WebView (the F2 divert in the runtime) — and select the action by a
// runtime argument, so one compile serves generate / --check / inspect. The CLI is a
// thin orchestrator: emit the config-derived grants, ensure an asset holder exists,
// compile with the `gen:` collection + declared link libraries, run the binary,
// surface its exit code.
//
//	sleipnir generate [project] [--check]      -> <project>/frontend/src/generated
//	sleipnir generate --runtime <dir> [project] -> the SDK's universal slice (maintainer)
//	sleipnir inspect  [project]

// The per-app generated TypeScript output directory, by convention beside the
// frontend source. (The universal --runtime slice takes an explicit directory.)
APP_SLICE_SUBDIR :: "frontend/src/generated"

// run_generate performs `sleipnir generate`. Returns a process exit code.
run_generate :: proc(project: string, runtime_dir: string, check: bool) -> int {
	config_path, ok := resolve_config_path(project)
	if !ok {
		return 1
	}
	defer delete(config_path)

	c, cerr := cfg.load(config_path)
	if cerr.kind != .None {
		fmt.eprintfln("error: %s: %s (%s)", config_path, cerr.message, cerr.path)
		return 1
	}
	defer cfg.config_destroy(&c)
	project_dir := filepath.dir(config_path)

	bin, prep_ok := prepare_generate_binary(&c, project_dir)
	if !prep_ok {
		return 1
	}
	defer delete(bin)

	action: string
	outdir: string
	if runtime_dir != "" {
		action = check ? "runtime-check" : "runtime"
		// The generate binary runs with cwd = project_dir, so a relative --runtime
		// path would resolve there; absolutise it against the CLI's cwd first (it may
		// not exist yet, so join manually rather than filepath.abs, which stats).
		if filepath.is_abs(runtime_dir) {
			outdir = runtime_dir
		} else {
			cwd, _ := os.get_working_directory(context.allocator)
			defer delete(cwd)
			outdir, _ = filepath.join({cwd, runtime_dir})
		}
	} else {
		action = check ? "app-check" : "app"
		outdir, _ = filepath.join({project_dir, APP_SLICE_SUBDIR})
	}
	defer if runtime_dir == "" {delete(outdir)}

	return run_generate_binary(bin, action, outdir, c, project_dir)
}

// run_inspect performs `sleipnir inspect`.
run_inspect :: proc(project: string) -> int {
	config_path, ok := resolve_config_path(project)
	if !ok {
		return 1
	}
	defer delete(config_path)

	c, cerr := cfg.load(config_path)
	if cerr.kind != .None {
		fmt.eprintfln("error: %s: %s (%s)", config_path, cerr.message, cerr.path)
		return 1
	}
	defer cfg.config_destroy(&c)
	project_dir := filepath.dir(config_path)

	bin, prep_ok := prepare_generate_binary(&c, project_dir)
	if !prep_ok {
		return 1
	}
	defer delete(bin)
	return run_generate_binary(bin, "inspect", "-", c, project_dir)
}

// prepare_generate_binary emits the config-derived grants + an asset holder into
// <project>/generated, then compiles the headless generate binary. Returns its path.
@(private)
prepare_generate_binary :: proc(c: ^cfg.Config, project_dir: string) -> (string, bool) {
	generated_dir, _ := filepath.join({project_dir, GENERATED_PACKAGE_DIR})
	defer delete(generated_dir)
	if err := os.make_directory_all(generated_dir); err != nil && !os.is_dir(generated_dir) {
		fmt.eprintfln("error: could not create %s", generated_dir)
		return "", false
	}
	// Always (re)write the grants so the compiled-in config matches sleipnir.json;
	// emit an empty asset holder only if none exists (a real archive from a prior
	// build is left untouched).
	if !emit_capabilities_file(generated_dir, c.capabilities) {
		return "", false
	}
	if !ensure_asset_holder(generated_dir) {
		return "", false
	}

	flags, flags_ok := link_flags_for(c.build.link_libraries)
	if !flags_ok {
		return "", false
	}
	defer delete(flags)

	bin, _ := filepath.join({generated_dir, ".sleipnir-generate"})
	argv := generate_build_args(c.build.odin_entry, project_dir, bin, flags)
	defer delete_command(argv)
	if !run_command(argv, project_dir) {
		fmt.eprintln("error: could not compile the generate binary")
		delete(bin)
		return "", false
	}
	return bin, true
}

// generate_build_args builds the headless generate compile argv: SLEIPNIR_MODE=generate
// (so run() diverts, no WebView), the `gen:` collection rooted at the project dir,
// and the app's link flags. Pure (strings only) for testability.
@(private)
generate_build_args :: proc(odin_entry, project_dir, out, flags: string, allocator := context.allocator) -> []string {
	out_dyn := make([dynamic]string, 0, 8, allocator)
	append(&out_dyn, strings.clone("odin", allocator))
	append(&out_dyn, strings.clone("build", allocator))
	append(&out_dyn, strings.clone(odin_entry, allocator))
	append(&out_dyn, strings.clone("-define:SLEIPNIR_MODE=generate", allocator))
	append(&out_dyn, strings.concatenate({"-collection:gen=", project_dir}, allocator))
	append(&out_dyn, strings.concatenate({"-out:", out}, allocator))
	if flags != "" {
		append(&out_dyn, strings.concatenate({"-extra-linker-flags:", flags}, allocator))
	}
	return out_dyn[:]
}

@(private)
run_generate_binary :: proc(bin, action, outdir: string, c: cfg.Config, project_dir: string) -> int {
	argv := []string{bin, action, outdir, c.product_name, c.version, c.identifier}
	joined := strings.join(argv, " ", context.temp_allocator)
	fmt.printfln("$ %s", joined)
	if !exec(argv, project_dir) {
		return 1
	}
	return 0
}

// emit_capabilities_file writes generated/capabilities.odin from the config grants.
@(private)
emit_capabilities_file :: proc(generated_dir: string, caps: cfg.Capabilities_Config) -> bool {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package generated\n\n")
	strings.write_string(&b, "// GENERATED FILE — do not edit by hand.\n")
	strings.write_string(&b, "// Produced by `sleipnir generate` / `sleipnir build` from sleipnir.json.\n\n")
	strings.write_string(&b, "Capabilities :: struct {\n")
	strings.write_string(&b, "\tdialog_open:      bool,\n")
	strings.write_string(&b, "\tdialog_save:      bool,\n")
	strings.write_string(&b, "\tdialog_message:   bool,\n")
	strings.write_string(&b, "\tdialog_confirm:   bool,\n")
	strings.write_string(&b, "\tclipboard_read:   bool,\n")
	strings.write_string(&b, "\tclipboard_write:  bool,\n")
	strings.write_string(&b, "\tfs_read:          []string,\n")
	strings.write_string(&b, "\tfs_write:         []string,\n")
	strings.write_string(&b, "\tfs_watch:         []string,\n")
	strings.write_string(&b, "\twindow_read:      bool,\n")
	strings.write_string(&b, "\twindow_manage:    bool,\n")
	strings.write_string(&b, "\twindow_create:    bool,\n")
	strings.write_string(&b, "\tapplication_read: bool,\n")
	strings.write_string(&b, "\tapplication_exit: bool,\n")
	strings.write_string(&b, "\tmenu_read:        bool,\n")
	strings.write_string(&b, "\tmenu_manage:      bool,\n")
	strings.write_string(&b, "\ttray_read:        bool,\n")
	strings.write_string(&b, "\ttray_manage:      bool,\n")
	strings.write_string(&b, "\tshell_open_external: bool,\n")
	strings.write_string(&b, "\turl_schemes:         []string,\n")
	strings.write_string(&b, "\tshortcuts_manage:    bool,\n")
	strings.write_string(&b, "\tshortcuts_read:      bool,\n")
	strings.write_string(&b, "\tnotifications_show:  bool,\n")
	strings.write_string(&b, "\tpaths_read:          bool,\n")
	strings.write_string(&b, "\tdrag_drop_files:     bool,\n")
	strings.write_string(&b, "\tdeep_link_schemes:   []string,\n")
	strings.write_string(&b, "}\n\n")
	strings.write_string(&b, "CAPABILITY_CONFIG := Capabilities{\n")
	write_bool_field(&b, "dialog_open", caps.dialog_open)
	write_bool_field(&b, "dialog_save", caps.dialog_save)
	write_bool_field(&b, "dialog_message", caps.dialog_message)
	write_bool_field(&b, "dialog_confirm", caps.dialog_confirm)
	write_bool_field(&b, "clipboard_read", caps.clipboard_read)
	write_bool_field(&b, "clipboard_write", caps.clipboard_write)
	write_scope_field(&b, "fs_read", caps.fs_read)
	write_scope_field(&b, "fs_write", caps.fs_write)
	write_scope_field(&b, "fs_watch", caps.fs_watch)
	write_bool_field(&b, "window_read", caps.window_read)
	write_bool_field(&b, "window_manage", caps.window_manage)
	write_bool_field(&b, "window_create", caps.window_create)
	write_bool_field(&b, "application_read", caps.application_read)
	write_bool_field(&b, "application_exit", caps.application_exit)
	write_bool_field(&b, "menu_read", caps.menu_read)
	write_bool_field(&b, "menu_manage", caps.menu_manage)
	write_bool_field(&b, "tray_read", caps.tray_read)
	write_bool_field(&b, "tray_manage", caps.tray_manage)
	write_bool_field(&b, "shell_open_external", caps.shell_open_external)
	write_scope_field(&b, "url_schemes", caps.url_schemes)
	write_bool_field(&b, "shortcuts_manage", caps.shortcuts_manage)
	write_bool_field(&b, "shortcuts_read", caps.shortcuts_read)
	write_bool_field(&b, "notifications_show", caps.notifications_show)
	write_bool_field(&b, "paths_read", caps.paths_read)
	write_bool_field(&b, "drag_drop_files", caps.drag_drop_files)
	write_scope_field(&b, "deep_link_schemes", caps.deep_link_schemes)
	strings.write_string(&b, "}\n")

	path, _ := filepath.join({generated_dir, "capabilities.odin"}, context.temp_allocator)
	if err := os.write_entire_file_from_string(path, strings.to_string(b)); err != nil {
		fmt.eprintfln("error: could not write %s", path)
		return false
	}
	return true
}

@(private)
write_bool_field :: proc(b: ^strings.Builder, name: string, value: bool) {
	strings.write_string(b, "\t")
	strings.write_string(b, name)
	strings.write_string(b, " = ")
	strings.write_string(b, value ? "true" : "false")
	strings.write_string(b, ",\n")
}

@(private)
write_scope_field :: proc(b: ^strings.Builder, name: string, scopes: []string) {
	strings.write_string(b, "\t")
	strings.write_string(b, name)
	strings.write_string(b, " = []string{")
	for s, i in scopes {
		strings.write_string(b, "\"")
		strings.write_string(b, s) // scope globs never contain a quote
		strings.write_string(b, "\"")
		if i < len(scopes) - 1 {
			strings.write_string(b, ", ")
		}
	}
	strings.write_string(b, "},\n")
}

// ensure_asset_holder writes an empty asset holder only if generated/ lacks one, so
// generate mode compiles without a frontend build; a real archive is left untouched.
@(private)
ensure_asset_holder :: proc(generated_dir: string) -> bool {
	path, _ := filepath.join({generated_dir, "assets_archive.odin"}, context.temp_allocator)
	if os.exists(path) {
		return true
	}
	stub := "package generated\n\n// GENERATED FILE — placeholder for `sleipnir generate` (no assets embedded).\n\nARCHIVE := []u8{}\n"
	if err := os.write_entire_file_from_string(path, stub); err != nil {
		fmt.eprintfln("error: could not write %s", path)
		return false
	}
	return true
}
