package main

// The Sleipnir Tray Monitor — the 0.4.0 reference application (ticket 14, prompt §28).
//
// It is the resident-model validation vehicle: the concrete proof that the
// application/window lifetime split, the system tray, native menus, background
// tasks, typed events, and the generated TypeScript + application contract all
// compose into a real app built ENTIRELY on Sleipnir's PUBLIC APIs. Like the Notes
// example, no tray-monitor behaviour leaks into the runtime (AGENTS.md example /
// runtime boundary): this file is the whole native adapter.
//
// Resident model (ticket 14 build guidance):
//
//   - startup = .Hidden       the main window is created but not shown; its
//                             frontend loads and stays resident while hidden.
//   - lifetime = .Explicit_Exit  closing the window never exits the app; it lives
//                             in the tray until the user quits through it (or the
//                             frontend calls application.exit).
//
// Every control decision lives in the FRONTEND, driven over the public TypeScript
// API: the static tray menu emits `sleipnir:menu:activated` (source "tray-menu")
// and the resident page reacts — showing / hiding / focusing the main window,
// starting and cancelling the background task, updating the tray tooltip, and
// exiting the application. A menu action never invokes arbitrary Odin (§14/§32).
//
// The ONLY Odin-side logic here is one registered background task. Its handler runs
// on a worker thread, reports progress, and is cooperatively cancellable — enough
// to validate progress reporting and safe shutdown while a task is active.

import "core:fmt"
import "core:os"
import "core:time"
import sleipnir "../../runtime"

// The background task's request and result. The frontend starts it with an
// optional step count via `tasks.start("monitor:work", { steps })`; the runtime
// decodes it into this struct. `processed` rides back in the completion event.
Work_Request :: struct {
	steps: int `json:"steps"`,
}

Work_Result :: struct {
	processed: int `json:"processed"`,
}

// The registered background task. It runs on a worker thread (not the UI thread),
// so it may sleep freely; it reports progress through `task_progress` (emitting
// `sleipnir:task:progress`) and polls `task_cancelled` between steps so a Cancel
// from the tray menu or the window takes effect promptly. Returning
// `task_cancelled_error()` marks the task cancelled; a normal return completes it.
monitor_work :: proc(ctx: ^sleipnir.Task_Context, req: Work_Request) -> (Work_Result, sleipnir.Command_Error) {
	steps := req.steps
	if steps <= 0 {
		steps = 20
	}
	for i in 1 ..= steps {
		if sleipnir.task_cancelled(ctx) {
			return {processed = i - 1}, sleipnir.task_cancelled_error()
		}
		time.sleep(300 * time.Millisecond)
		sleipnir.task_progress(ctx, i, steps, fmt.tprintf("processing step %d of %d", i, steps))
	}
	return {processed = steps}, {}
}

main :: proc() {
	// The tray is declared statically in App_Config (ticket 11: tray creation is
	// static app-config only — there is no frontend tray.create). The runtime
	// validates and builds it itself, so it needs no capability grant; the frontend
	// only inspects and mutates the tray the app declared. The icon is an EMBEDDED
	// asset key ("/icons/tray.png", packed from frontend/dist), never a host path,
	// so the generated contract carries no machine-specific path (§16).
	app, err := sleipnir.create(
		{
			title = "Sleipnir Tray Monitor",
			width = 560,
			height = 520,
			resizable = true,
			dev_url = "http://localhost:5173",
			entry_path = "/index.html",
			identifier = "dev.sleipnir.tray-monitor",
			lifetime = .Explicit_Exit,
			startup = .Hidden,
			// The resident affordance (ticket 18): closing the main window HIDES it (keeps it
			// registered and its frontend — the tray-menu event receiver — alive) instead of
			// destroying it. Under Explicit_Exit the app then lives in the tray until Quit.
			main_window_close_behavior = .Hide,
			tray = sleipnir.Tray_Config {
				id = "tray-monitor",
				icon = sleipnir.Tray_Asset_Icon{asset = "/icons/tray.png"},
				tooltip = "Sleipnir Tray Monitor",
				visible = true,
				menu = sleipnir.Menu {
					items = {
						{id = "show", label = "Show window", kind = .Action, enabled = true},
						{id = "hide", label = "Hide window", kind = .Action, enabled = true},
						{id = "run", label = "Run background task", kind = .Action, enabled = true},
						{id = "cancel", label = "Cancel task", kind = .Action, enabled = true},
						{kind = .Separator},
						{id = "quit", label = "Quit", kind = .Action, enabled = true},
					},
				},
			},
		},
	)
	if err != .None {
		fmt.eprintfln("[tray-monitor] could not create the application: %v", err)
		os.exit(1)
	}

	// The one native behaviour: the cancellable background task. Everything else —
	// window show/hide/focus, tray tooltip updates, and application exit — is driven
	// from the resident frontend through the built-in reserved capabilities.
	sleipnir.register_task(app, "monitor:work", monitor_work)

	if run_err := sleipnir.run(app); run_err != .None {
		fmt.eprintfln("[tray-monitor] run() failed: %v", run_err)
	}

	// run() has returned (the app exited through the tray/window via application.exit,
	// which begins the deterministic shutdown sequence — including draining any active
	// task). Tear down deterministically rather than relying on process exit.
	sleipnir.destroy(app)
}
