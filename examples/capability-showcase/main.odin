package main

// The Sleipnir Capability Showcase — the 0.5.0-alpha reference application
// (ticket 20, prompt §22). It is the runtime-validation vehicle: the concrete proof
// that every 0.5.0-alpha native capability composes into a real app built ENTIRELY
// on Sleipnir's PUBLIC APIs, with each capability's on-screen native effect
// HITL-confirmed against the real Linux/WebKitGTK backend and every
// unavailable/denied state shown honestly (never faked, §16).
//
// Like the Notes and tray-monitor examples, no showcase behaviour leaks into the
// runtime (AGENTS.md example / runtime boundary): this file is the whole native
// adapter. It has no app commands, no background tasks and no tray — all section
// behaviour lives in the frontend, driven over the public TypeScript SDK.
//
// Two registration classes (per the capability model):
//   - capability PACKAGES must be registered here, before run(): the GTK-backed
//     dialogs/clipboard (`capabilities`), the scoped filesystem + watchers (`fs`),
//     external URLs (`shell`), and application directories (`paths`). shell, paths
//     and fs.watch are registered in NO other example — this is their first
//     end-to-end coverage.
//   - runtime BUILT-INS (window/application, notifications, shortcuts, deep links,
//     drag-drop) auto-register during create(); they are NOT called here and need
//     only the matching grants declared in sleipnir.json.
//
// Every call is still deny-by-default: registering a package only makes its commands
// dispatchable; a call succeeds only if sleipnir.json grants its permission.

import "core:fmt"
import "core:os"
import capabilities "../../capabilities"
import fs "../../capabilities/filesystem"
import paths "../../capabilities/paths"
import shell "../../capabilities/shell"
import sleipnir "../../runtime"

main :: proc() {
	app, err := sleipnir.create(
		{
			title = "Sleipnir Capability Showcase",
			width = 820,
			height = 900,
			resizable = true,
			dev_url = "http://localhost:5173",
			entry_path = "/index.html",
			// identifier is REQUIRED for the $APP_* filesystem roots and the paths
			// capability; without it those honestly resolve to CAPABILITY_UNAVAILABLE
			// (prompt §11 / capabilities/paths). Setting it lets the tested box show the
			// available happy path as well as the honest failures.
			identifier = "dev.sleipnir.capability-showcase",
		},
	)
	if err != .None {
		fmt.eprintfln("[capability-showcase] could not create the application: %v", err)
		os.exit(1)
	}

	// Register the capability packages whose commands the frontend invokes. The
	// runtime built-ins (window/notifications/shortcuts/deep-links/drag-drop) are
	// already registered by create(); only these library packages must be opted in.
	capabilities.register(app) // dialogs (message/confirm) + clipboard — GTK-backed
	fs.register(app) // scoped filesystem + fs.watch (register_watch_capabilities)
	shell.register(app) // shell.openExternal — safe external URLs
	paths.register(app) // paths.getApplicationDirectories

	if run_err := sleipnir.run(app); run_err != .None {
		fmt.eprintfln("[capability-showcase] run() failed: %v", run_err)
	}

	// run() has returned (the frontend called application.exit, which begins the
	// deterministic shutdown sequence). Tear down explicitly rather than relying on
	// process termination (AGENTS.md: deterministic release path).
	sleipnir.destroy(app)
}
