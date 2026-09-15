package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import cfg "../../config"

// `sleipnir build` — produce the standalone executable with the frontend
// embedded, driven entirely by sleipnir.json (brief M7). The seven documented
// steps are: read the config, run beforeBuildCommand, validate frontendDist,
// pack the asset archive, compile the app in release mode, place the output in
// outputDir, and report the resulting executable path.

// The runtime's generated asset package. The packer writes the .slpassets
// archive and its #load holder here so the compile step embeds them; it lives at
// <project>/generated, a sibling of the config file (see tools/asset_generator).
GENERATED_PACKAGE_DIR :: "generated"

// The compile-time asset mode selecting embedded (single-binary) assets over the
// dev server. Matches runtime/window.odin's SLEIPNIR_ASSET_MODE #config.
ASSET_MODE_EMBEDDED :: "embedded"

// The WebKitGTK pkg-config module the Linux build links against, mirroring the
// Makefile. Resolving these link flags is the one platform-specific step in an
// otherwise platform-neutral CLI; other build hosts are planned, not yet wired.
when ODIN_OS == .Linux {
	WEBKIT_PKG :: "webkit2gtk-4.1"
	// The system-tray backend (0.4.0 ticket 11) is part of the runtime, so every Sleipnir binary
	// links it — it is not a transitive dependency of WebKit. Always added to the link line,
	// alongside WebKit and the app's declared linkLibraries, mirroring the Makefile's TRAY_PKG.
	TRAY_PKG :: "ayatana-appindicator3-0.1"
}

// run_build performs the build and returns a process exit code (0 success, 1 on
// any failed step).
run_build :: proc(project: string) -> int {
	// 1. Locate, read and validate the configuration. The config path is made
	// absolute up front so every derived path (dist, entry, output, generated) is
	// absolute and the steps below never depend on this process's working dir.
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

	// filepath.dir borrows an interior slice of config_path (no allocation); it
	// stays valid for the rest of run_build and must not be freed.
	project_dir := filepath.dir(config_path)

	fmt.printfln("sleipnir build: %s", c.product_name)

	// 2. Run the configured frontend build, if any.
	if c.build.before_build_command != "" {
		if !run_shell(c.build.before_build_command, project_dir) {
			fmt.eprintfln("error: beforeBuildCommand failed: %s", c.build.before_build_command)
			return 1
		}
	}

	// 3. Validate the built frontend directory exists before packing it.
	if !os.is_dir(c.build.frontend_dist) {
		fmt.eprintfln("error: frontendDist not found: %s", c.build.frontend_dist)
		fmt.eprintln("hint: check build.frontendDist in sleipnir.json and that the frontend build ran")
		return 1
	}

	// 4. Pack frontend/dist into the embedded .slpassets archive, written into the
	// app's own generated package (beside its config) so the compile step embeds it,
	// and emit the capability grants from sleipnir.json into the same package so the
	// runtime compiles in exactly the declared permissions.
	generated_dir, _ := filepath.join({project_dir, GENERATED_PACKAGE_DIR})
	defer delete(generated_dir)
	if err := os.make_directory_all(generated_dir); err != nil && !os.is_dir(generated_dir) {
		fmt.eprintfln("error: could not create %s", generated_dir)
		return 1
	}
	if !emit_capabilities_file(generated_dir, c.capabilities) {
		return 1
	}
	pack_cmd := []string {
		"odin",
		"run",
		"tools/asset_generator",
		"--",
		c.build.frontend_dist,
		generated_dir,
	}
	// The asset generator is a repo-root dev tool (`tools/asset_generator`), so this
	// step runs from the CLI's invocation directory rather than the project dir; the
	// dist and output paths are absolute, so only the tool path depends on the cwd.
	if !run_command(pack_cmd, ".") {
		fmt.eprintln("error: asset generation failed")
		return 1
	}

	// 5 + 6. Compile the application in release mode, embedding the assets, into
	// outputDir (created if absent).
	if mk_err := os.make_directory_all(c.build.output_dir);
	   mk_err != nil && !os.is_dir(c.build.output_dir) {
		fmt.eprintfln("error: could not create output directory: %s", c.build.output_dir)
		return 1
	}
	exe_name := executable_name(c.product_name)
	defer delete(exe_name)

	// On macOS the output is a `.app` bundle (Contents/MacOS/<exe> + Info.plist), the structure the OS
	// requires for bundled-app features (notifications, deep-link URL types) and the anchor for later code
	// signing; every other host emits the bare executable into outputDir (0.5.0 macOS port, ticket 04).
	// The compile target (exe_path) is the only thing that differs — the compile invocation is shared.
	bundle_dir := ""
	exe_path := ""
	when ODIN_OS == .Darwin {
		bundle_dir, _ = filepath.join({c.build.output_dir, strings.concatenate({c.product_name, ".app"})})
		macos_dir, _ := filepath.join({bundle_dir, "Contents", "MacOS"})
		resources_dir, _ := filepath.join({bundle_dir, "Contents", "Resources"})
		defer delete(macos_dir)
		defer delete(resources_dir)
		if mk := os.make_directory_all(macos_dir); mk != nil && !os.is_dir(macos_dir) {
			fmt.eprintfln("error: could not create bundle directory: %s", macos_dir)
			return 1
		}
		// Resources/ is created for later bundled resources / code signing; empty is valid.
		os.make_directory_all(resources_dir)
		exe_path, _ = filepath.join({macos_dir, exe_name})
	} else {
		exe_path, _ = filepath.join({c.build.output_dir, exe_name})
	}
	defer delete(bundle_dir)
	defer delete(exe_path)

	flags, flags_ok := link_flags_for(c.build.link_libraries)
	if !flags_ok {
		return 1
	}
	defer delete(flags)
	build_cmd := build_args(c.build.odin_entry, project_dir, exe_path, flags)
	defer delete_command(build_cmd)
	if !run_command(build_cmd, project_dir) {
		fmt.eprintln("error: odin build failed")
		return 1
	}

	// 7. On macOS, write the bundle's Info.plist; report the resulting artifact path.
	when ODIN_OS == .Darwin {
		plist_path, _ := filepath.join({bundle_dir, "Contents", "Info.plist"})
		defer delete(plist_path)
		if !write_info_plist(plist_path, c, exe_name) {
			fmt.eprintfln("error: could not write %s", plist_path)
			return 1
		}
		fmt.printfln("built %s", bundle_dir)
	} else {
		fmt.printfln("built %s", exe_path)
	}
	return 0
}

// resolve_config_path accepts either a sleipnir.json file or a directory holding
// one, and returns its absolute path. It prints its own diagnostic and returns
// ok=false on any failure.
@(private)
resolve_config_path :: proc(project: string) -> (string, bool) {
	target := project
	if os.is_dir(project) {
		target, _ = filepath.join({project, "sleipnir.json"}, context.temp_allocator)
	}
	if !os.exists(target) {
		fmt.eprintfln("error: configuration not found: %s", target)
		return "", false
	}
	abs, abs_err := filepath.abs(target)
	if abs_err != nil {
		fmt.eprintfln("error: could not resolve %s", target)
		return "", false
	}
	return abs, true
}

// build_args builds the `odin build` argv for a release, embedded build. It is
// pure (constructs strings only) so the exact compile invocation can be unit
// tested. Every element is owned by `allocator`; free with delete_command.
@(private)
build_args :: proc(
	odin_entry, project_dir, exe_path, flags: string,
	allocator := context.allocator,
) -> []string {
	out := make([dynamic]string, 0, 8, allocator)
	append(&out, strings.clone("odin", allocator))
	append(&out, strings.clone("build", allocator))
	append(&out, strings.clone(odin_entry, allocator))
	append(&out, strings.concatenate({"-define:SLEIPNIR_ASSET_MODE=", ASSET_MODE_EMBEDDED}, allocator))
	// The runtime resolves its embedded assets + capability grants through the `gen:`
	// collection rooted at the app's project directory (X3).
	append(&out, strings.concatenate({"-collection:gen=", project_dir}, allocator))
	append(&out, strings.clone("-o:speed", allocator))
	append(&out, strings.concatenate({"-out:", exe_path}, allocator))
	if flags != "" {
		append(&out, strings.concatenate({"-extra-linker-flags:", flags}, allocator))
	}
	return out[:]
}

// delete_command frees an argv slice whose elements are all owned (build_args).
@(private)
delete_command :: proc(command: []string, allocator := context.allocator) {
	for s in command {
		delete(s, allocator)
	}
	delete(command, allocator)
}

// executable_name derives a filesystem-friendly executable name from the
// product name: ASCII-lowercased, with every run of unsupported characters
// collapsed to a single dash and leading/trailing dashes trimmed. "Sleipnir
// Notes" -> "sleipnir-notes". Falls back to "app" if nothing usable remains.
@(private)
executable_name :: proc(product_name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	defer strings.builder_destroy(&b)

	prev_dash := false
	for r in product_name {
		lower := r
		if lower >= 'A' && lower <= 'Z' {
			lower += 'a' - 'A'
		}
		is_word := (lower >= 'a' && lower <= 'z') || (lower >= '0' && lower <= '9') ||
			lower == '_' || lower == '.'
		if is_word {
			strings.write_rune(&b, lower)
			prev_dash = false
		} else if !prev_dash && strings.builder_len(b) > 0 {
			// A run of separators/unsupported characters becomes one dash; the
			// leading guard keeps a leading run from producing a leading dash.
			strings.write_rune(&b, '-')
			prev_dash = true
		}
	}

	name := strings.trim_right(strings.to_string(b), "-")
	if name == "" {
		return strings.clone("app", allocator)
	}
	return strings.clone(name, allocator)
}

// link_flags_for returns the extra linker flags for a build, or ok=false (having
// printed a diagnostic) when they cannot be resolved.
//
// On Linux this is the WebKitGTK pkg-config link line, the app's declared
// `build.linkLibraries` pkg-config modules (X3 — deny-by-default: an app links only
// what it declares), plus the C++ runtime (libwebview.a is C++). A faithful port of
// the Makefile's NOTES_LDFLAGS, kept a pure pkg-config call.
//
// On macOS the Cocoa/WKWebView backend links the WebKit + Cocoa frameworks and libc++
// (the macOS analog of Linux's -lstdc++); the tray is part of the runtime but needs no
// separate library there. macOS has no pkg-config for system frameworks, so each
// declared `build.linkLibraries` entry is mapped to a plain `-l<name>` flag (e.g.
// "sqlite3" -> "-lsqlite3") — the natural macOS analog of the Linux pkg-config lib. An
// entry needing a `-framework` or a multi-library expansion is NOT yet handled on
// macOS; that richer mapping is a documented follow-up (docs/platform-support.md).
@(private)
link_flags_for :: proc(libraries: []string, allocator := context.allocator) -> (string, bool) {
	when ODIN_OS == .Linux {
		modules := make([dynamic]string, context.temp_allocator)
		append(&modules, "pkg-config", "--libs", WEBKIT_PKG, TRAY_PKG)
		for lib in libraries {
			append(&modules, lib)
		}
		state, out, _, err := os.process_exec(
			os.Process_Desc{command = modules[:]},
			context.temp_allocator,
		)
		if err != nil || !state.exited || state.exit_code != 0 {
			fmt.eprintfln("error: pkg-config --libs failed (are WebKitGTK and the declared linkLibraries installed?)")
			return "", false
		}
		libs := strings.trim_space(string(out))
		return strings.concatenate({libs, " -lstdc++"}, allocator), true
	} else when ODIN_OS == .Darwin {
		b := strings.builder_make(context.temp_allocator)
		// Carbon: RegisterEventHotKey (global-shortcuts backend, ticket 13). UserNotifications:
		// UNUserNotificationCenter (notifications backend, ticket 14).
		strings.write_string(&b, "-framework WebKit -framework Cocoa -framework Carbon -framework UserNotifications -lc++")
		for lib in libraries {
			// A linkLibraries entry is a pkg-config MODULE name on Linux. macOS has no pkg-config for
			// system frameworks, so a plain library name (e.g. "sqlite3") becomes -l<name>, resolving the
			// system/Homebrew dylib — but a GTK-stack pkg-config module (e.g. "gtk+-3.0", "glib-2.0") has
			// NO -l equivalent on macOS: those toolkits do not exist there, and their capabilities are
			// provided by AppKit instead. Such entries carry version/`+` punctuation invalid in a `-l`
			// name, so a plain-name test (letters/digits/_/- only, no `+` or `.`) tells the two apart:
			// plain names are linked, pkg-config modules are skipped with a clear note rather than emitting
			// a broken `-l`. A `-framework` mapping for macOS-only deps remains a documented follow-up.
			if is_plain_library_name(lib) {
				strings.write_string(&b, " -l")
				strings.write_string(&b, lib)
			} else {
				fmt.eprintfln(
					"note: skipping linkLibraries entry %q on macOS — it is a pkg-config module with no -l equivalent (AppKit provides its capabilities)",
					lib,
				)
			}
		}
		return strings.clone(strings.to_string(b), allocator), true
	} else {
		fmt.eprintln("error: sleipnir build supports Linux (WebKitGTK) and macOS (Cocoa/WebKit) build hosts")
		return "", false
	}
}

// is_plain_library_name reports whether `name` is a bare library name suitable for a `-l<name>` flag on
// macOS — letters, digits, underscore or hyphen only. A pkg-config module name carries a version/`+`
// (e.g. "gtk+-3.0", "glib-2.0"), which this rejects, so link_flags_for can `-l` real libraries like
// "sqlite3" while skipping GTK-stack modules that have no macOS equivalent. Darwin-only concern.
@(private)
is_plain_library_name :: proc(name: string) -> bool {
	if name == "" {
		return false
	}
	for r in name {
		is_alpha := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z')
		is_digit := r >= '0' && r <= '9'
		if !is_alpha && !is_digit && r != '_' && r != '-' {
			return false
		}
	}
	return true
}

// run_command prints an argv command and runs it to completion, inheriting this
// process's stdio so its output is forwarded. Returns true only on a clean exit.
@(private)
run_command :: proc(command: []string, working_dir: string) -> bool {
	joined := strings.join(command, " ", context.temp_allocator)
	fmt.printfln("$ %s", joined)
	return exec(command, working_dir)
}

// run_shell runs a shell command line (e.g. beforeBuildCommand) via `sh -c`,
// reporting the command line as the developer wrote it.
@(private)
run_shell :: proc(command_line, working_dir: string) -> bool {
	fmt.printfln("$ %s", command_line)
	return exec({"sh", "-c", command_line}, working_dir)
}

// exec starts a child process with inherited stdio and waits for it. Returns
// true only when the process exited with code 0.
@(private)
exec :: proc(command: []string, working_dir: string) -> bool {
	process, start_err := os.process_start(
		os.Process_Desc {
			command = command,
			working_dir = working_dir,
			stdout = os.stdout,
			stderr = os.stderr,
			stdin = os.stdin,
		},
	)
	if start_err != nil {
		fmt.eprintfln("error: could not start %s: %v", command[0], start_err)
		return false
	}
	state, wait_err := os.process_wait(process)
	if wait_err != nil {
		fmt.eprintfln("error: waiting for %s failed: %v", command[0], wait_err)
		return false
	}
	return state.exited && state.exit_code == 0
}
