package main

import "base:intrinsics"
import "core:c/libc"
import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import cfg "../../config"

// `sleipnir dev` — the developer loop (brief M7 `dev` half). It orchestrates the
// steps a developer would otherwise run across two terminals: start the frontend
// dev server, wait for it, compile and launch the native app in dev asset mode,
// then watch the Odin sources and rebuild + restart the app on every change.
//
// Scope (the ticket's documented decision): this is the *full-supervision* cut,
// but kept honest and small.
//
//   - When build.beforeDevCommand is set, `dev` starts it as a supervised child
//     (the frontend dev server) and shuts it down on exit. It never claims to
//     have started the dev server when it did not: an empty beforeDevCommand is
//     reported, and `dev` then just waits for devUrl while the developer starts
//     the frontend themselves.
//   - Readiness is a TCP connect to devUrl's host:port, not a full HTTP check —
//     enough to know the dev server is accepting connections.
//   - The file watch is mtime polling over the project's *.odin files (portable,
//     no inotify), and any change triggers a whole-app rebuild + restart. Finer
//     granularity is intentionally deferred.
//   - Frontend hot-reload is entirely Vite's job; `dev` never touches the
//     frontend once the dev server is up.
//
// Child stdio is inherited, so Vite/app/compiler output is forwarded verbatim.
// Ctrl-C (or closing the app window) tears every child down deterministically.

// The compile-time asset mode selecting the dev server over embedded assets.
// Matches runtime/window.odin's SLEIPNIR_ASSET_MODE #config and the Makefile's
// `dev-app` target.
ASSET_MODE_DEV :: "dev"

// How long to wait for the dev server to accept connections before giving up:
// DEV_URL_ATTEMPTS probes spaced DEV_URL_INTERVAL apart (~30s total).
DEV_URL_ATTEMPTS :: 120
DEV_URL_INTERVAL :: 250 * time.Millisecond

// The file-watch poll cadence. Also bounds how quickly Ctrl-C is noticed.
WATCH_INTERVAL :: 300 * time.Millisecond

// After a change is first seen, wait this long before rebuilding so a burst of
// editor writes (save-all, formatters) coalesces into a single rebuild.
WATCH_DEBOUNCE :: 200 * time.Millisecond

// Directory names never descended into while watching: version control, the
// frontend/node_modules tree, and build output. Source *.odin files live
// elsewhere; skipping these keeps each poll cheap.
WATCH_SKIP_DIRS :: []string{".git", "node_modules", "frontend", "build", "generated", "dist"}

// Set by the SIGINT/SIGTERM handler and polled by the watch loop, which then
// tears the children down in order. i32 (not bool) so the atomic intrinsics
// accept it; the handler must touch nothing else — no context, no allocation.
@(private = "file")
g_stop: i32

@(private = "file")
on_signal :: proc "c" (sig: i32) {
	intrinsics.atomic_store_explicit(&g_stop, 1, .Seq_Cst)
}

@(private = "file")
stop_requested :: proc() -> bool {
	return intrinsics.atomic_load_explicit(&g_stop, .Seq_Cst) != 0
}

// run_dev runs the developer loop and returns a process exit code (0 on a clean
// shutdown, 1 on a setup failure). It blocks until Ctrl-C, a termination signal,
// or the app window closing.
run_dev :: proc(project: string) -> int {
	// 1. Locate, read and validate the configuration. As in `build`, the path is
	// absolutised up front so every derived path is independent of the cwd.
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

	// filepath.dir borrows an interior slice of config_path; valid for run_dev,
	// never freed.
	project_dir := filepath.dir(config_path)

	fmt.printfln("sleipnir dev: %s", c.product_name)

	// Resolve the compile invocation once; reused for the initial build and every
	// rebuild. Link flags are the one platform-specific step (see build.odin).
	flags, flags_ok := link_flags_for(c.build.link_libraries)
	if !flags_ok {
		return 1
	}
	defer delete(flags)

	// Emit the capability grants (and, if absent, an asset holder) so the dev build
	// compiles in the same declared permissions production enforces.
	generated_dir, _ := filepath.join({project_dir, GENERATED_PACKAGE_DIR})
	defer delete(generated_dir)
	if err := os.make_directory_all(generated_dir); err != nil && !os.is_dir(generated_dir) {
		fmt.eprintfln("error: could not create %s", generated_dir)
		return 1
	}
	if !emit_capabilities_file(generated_dir, c.capabilities) {
		return 1
	}
	if !ensure_asset_holder(generated_dir) {
		return 1
	}

	if err := os.make_directory_all(c.build.output_dir);
	   err != nil && !os.is_dir(c.build.output_dir) {
		fmt.eprintfln("error: could not create output directory: %s", c.build.output_dir)
		return 1
	}
	exe_name := executable_name(c.product_name)
	defer delete(exe_name)
	dev_exe := strings.concatenate({exe_name, "-dev"})
	defer delete(dev_exe)
	exe_path, _ := filepath.join({c.build.output_dir, dev_exe})
	defer delete(exe_path)

	build_cmd := dev_build_args(c.build.odin_entry, project_dir, exe_path, flags)
	defer delete_command(build_cmd)

	// 2. Start (and take ownership of) the frontend dev server, if configured.
	vite: os.Process
	have_vite: bool
	if c.build.before_dev_command != "" {
		vite, have_vite = spawn({"sh", "-c", c.build.before_dev_command}, project_dir)
		if !have_vite {
			fmt.eprintfln("error: beforeDevCommand failed to start: %s", c.build.before_dev_command)
			return 1
		}
	} else {
		fmt.println(
			"note: no build.beforeDevCommand configured — start your frontend dev server yourself.",
		)
		fmt.printfln("      sleipnir dev will wait for %s to respond.", c.build.dev_url)
	}

	// 3. Wait until the dev server is accepting connections.
	target, target_ok := parse_dev_target(c.build.dev_url)
	if !target_ok {
		fmt.eprintfln("error: could not parse build.devUrl: %q", c.build.dev_url)
		stop_optional(vite, have_vite)
		return 1
	}
	defer delete(target)
	fmt.printfln("sleipnir dev: waiting for dev server at %s", c.build.dev_url)
	if !wait_for_dev_url(target, DEV_URL_ATTEMPTS) {
		fmt.eprintfln("error: dev server at %s did not respond in time", c.build.dev_url)
		stop_optional(vite, have_vite)
		return 1
	}

	// 4 + 5. Compile the app in dev mode and launch it.
	fmt.println("sleipnir dev: building the application")
	if !run_command(build_cmd, project_dir) {
		fmt.eprintln("error: initial build failed")
		stop_optional(vite, have_vite)
		return 1
	}
	app, have_app := spawn({exe_path}, project_dir)
	if !have_app {
		fmt.eprintln("error: could not launch the application")
		stop_optional(vite, have_vite)
		return 1
	}

	// Install the shutdown handlers only now that there are children to reap.
	libc.signal(libc.SIGINT, on_signal)
	libc.signal(libc.SIGTERM, on_signal)

	// 6 + 7. Watch the Odin sources and rebuild + restart on change until asked to
	// stop or the app window closes. `seen` is the newest source mtime we have
	// already acted on; a newer one means a change.
	fmt.println("sleipnir dev: watching Odin sources (edit and save to rebuild; Ctrl-C to stop)")
	seen := newest_odin_mtime(project_dir)
	for {
		if stop_requested() {
			break
		}
		if have_app && !process_alive(app) {
			fmt.println("sleipnir dev: application exited")
			have_app = false
			break
		}

		latest := newest_odin_mtime(project_dir)
		if latest > seen {
			time.sleep(WATCH_DEBOUNCE)
			seen = newest_odin_mtime(project_dir)
			fmt.println("sleipnir dev: change detected, rebuilding")
			if run_command(build_cmd, project_dir) {
				if have_app {
					stop_process(app)
				}
				app, have_app = spawn({exe_path}, project_dir)
				if !have_app {
					fmt.eprintln("error: rebuild launched but the app failed to start")
				}
			} else {
				fmt.eprintln("error: rebuild failed — keeping the previous app running")
			}
			continue
		}

		time.sleep(WATCH_INTERVAL)
		free_all(context.temp_allocator)
	}

	// 10. Tear the children down in order: the app first, then the dev server.
	fmt.println("sleipnir dev: shutting down")
	if have_app {
		stop_process(app)
	}
	stop_optional(vite, have_vite)
	return 0
}

// dev_build_args builds the `odin build` argv for a dev-mode build: the dev asset
// mode and no release optimisation, so rebuilds are fast. Pure (constructs
// strings only) so the exact invocation is unit-testable; free with
// delete_command (shared with build.odin).
@(private)
dev_build_args :: proc(
	odin_entry, project_dir, exe_path, flags: string,
	allocator := context.allocator,
) -> []string {
	out := make([dynamic]string, 0, 7, allocator)
	append(&out, strings.clone("odin", allocator))
	append(&out, strings.clone("build", allocator))
	append(&out, strings.clone(odin_entry, allocator))
	append(&out, strings.concatenate({"-define:SLEIPNIR_ASSET_MODE=", ASSET_MODE_DEV}, allocator))
	append(&out, strings.concatenate({"-collection:gen=", project_dir}, allocator))
	append(&out, strings.concatenate({"-out:", exe_path}, allocator))
	if flags != "" {
		append(&out, strings.concatenate({"-extra-linker-flags:", flags}, allocator))
	}
	return out[:]
}

// parse_dev_target reduces a devUrl to the "host:port" string net.dial expects:
// it strips the scheme and any path, and supplies the scheme's default port when
// none is given. Pure and unit-tested. ok=false when no host remains.
@(private)
parse_dev_target :: proc(dev_url: string, allocator := context.allocator) -> (string, bool) {
	s := dev_url
	https := false
	if strings.has_prefix(s, "http://") {
		s = s[len("http://"):]
	} else if strings.has_prefix(s, "https://") {
		s = s[len("https://"):]
		https = true
	}
	if i := strings.index_any(s, "/?#"); i >= 0 {
		s = s[:i]
	}
	if s == "" {
		return "", false
	}
	if strings.contains(s, ":") {
		return strings.clone(s, allocator), true
	}
	port := https ? "443" : "80"
	return strings.concatenate({s, ":", port}, allocator), true
}

// wait_for_dev_url probes host:port until a TCP connection succeeds or `attempts`
// probes (spaced DEV_URL_INTERVAL apart) have failed. A successful connect means
// the dev server is up; the socket is closed immediately.
@(private)
wait_for_dev_url :: proc(target: string, attempts: int) -> bool {
	for _ in 0 ..< attempts {
		if stop_requested() {
			return false
		}
		socket, err := net.dial_tcp_from_hostname_and_port_string(target)
		if err == nil {
			net.close(socket)
			return true
		}
		free_all(context.temp_allocator)
		time.sleep(DEV_URL_INTERVAL)
	}
	return false
}

// newest_odin_mtime returns the newest modification time (unix nanoseconds) among
// all *.odin files under `root`, skipping WATCH_SKIP_DIRS. A rise in this value
// between polls is what a source change looks like. 0 means no sources found.
@(private)
newest_odin_mtime :: proc(root: string) -> i64 {
	newest: i64 = 0
	walk_odin_mtime(root, &newest)
	return newest
}

@(private)
walk_odin_mtime :: proc(dir: string, newest: ^i64) {
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return
	}
	for fi in entries {
		if os.is_dir(fi.fullpath) {
			skip := false
			for name in WATCH_SKIP_DIRS {
				if fi.name == name {
					skip = true
					break
				}
			}
			if !skip {
				walk_odin_mtime(fi.fullpath, newest)
			}
		} else if strings.has_suffix(fi.name, ".odin") {
			m := time.time_to_unix_nano(fi.modification_time)
			if m > newest^ {
				newest^ = m
			}
		}
	}
}

// spawn starts a child process without waiting for it (unlike build.odin's
// blocking exec), inheriting this process's stdio so its output is forwarded.
// Prints the command first. Returns ok=false with a diagnostic on failure.
@(private)
spawn :: proc(command: []string, working_dir: string) -> (os.Process, bool) {
	joined := strings.join(command, " ", context.temp_allocator)
	fmt.printfln("$ %s", joined)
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
		return {}, false
	}
	return process, true
}

// process_alive reports whether a child is still running, without blocking. A
// non-nil wait error (e.g. Timeout) is treated as "still running".
@(private)
process_alive :: proc(p: os.Process) -> bool {
	state, err := os.process_wait(p, 0)
	if err != nil {
		return true
	}
	return !state.exited
}

// stop_process asks a child to terminate (SIGTERM) and reaps it, escalating to
// SIGKILL if it does not exit promptly. Blocks until the child is gone.
@(private)
stop_process :: proc(p: os.Process) {
	_ = os.process_terminate(p)
	state, err := os.process_wait(p, 3 * time.Second)
	if err != nil || !state.exited {
		_ = os.process_kill(p)
		_, _ = os.process_wait(p)
	}
}

// stop_optional stops a child only if one was actually started, so setup-failure
// paths can tear down the dev server uniformly.
@(private)
stop_optional :: proc(p: os.Process, have: bool) {
	if have {
		stop_process(p)
	}
}
