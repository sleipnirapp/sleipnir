package sleipnir

// The frontend/runtime handshake (ticket 07; brief "Protocol handshake", lines
// 457–476). At startup the frontend reads a small set of runtime facts — the
// protocol version it must speak, the runtime version, whether this build serves
// dev or embedded assets, and the target platform — so the SDK can confirm it is
// talking to a compatible runtime before it invokes anything else.
//
// It is exposed as a BUILT-IN COMMAND rather than a new bridge message: this
// reuses the ticket-06 invoke path (validation, versioning, structured errors)
// and adds no new JS-reachable surface. create registers it before any
// application command, so the reserved name is claimed first (a colliding app
// registration is refused by commands.odin).
//
// Detecting an incompatible protocol version needs no special code here: a
// handshake request that carries the wrong `protocol` version is rejected by
// parse_request with PROTOCOL_MISMATCH, exactly like any other invoke — that IS
// the "detect incompatible version and fail with a useful error" path. This
// deliberately stops short of capability negotiation (brief line 476).

// The runtime version, single source of truth. Bump on a release; unlike
// PROTOCOL_VERSION (which gates wire compatibility) this is informational — the
// frontend surfaces it, it does not switch behaviour on it.
RUNTIME_VERSION :: "0.4.0-alpha"

// The reserved name of the built-in handshake command. Under the reserved
// `sleipnir:` namespace (colon convention, ticket F1) so an application command
// can never shadow it; the SDK wraps this as runtimeInfo(). Renamed from the old
// dot-separated `sleipnir.runtimeInfo` (breaking change → CHANGELOG-0.3.0-alpha).
RUNTIME_INFO_COMMAND :: "sleipnir:runtime:info"

// Whether this build serves the Vite dev server or the compiled-in production
// assets, derived from the same compile-time switch the window uses (ASSET_MODE
// in window.odin). One binary, one mode — never a runtime field.
when ASSET_MODE == "dev" {
	RUNTIME_MODE :: "development"
} else {
	RUNTIME_MODE :: "embedded"
}

// The target platform, taken from the actual compile target so it stays honest as
// the platform seam grows. Only Linux is runtime-tested this effort (AGENTS.md
// platform states); the macOS/Windows arms are seam-ready, not validated.
when ODIN_OS == .Linux {
	PLATFORM :: "linux"
} else when ODIN_OS == .Darwin {
	PLATFORM :: "macos"
} else when ODIN_OS == .Windows {
	PLATFORM :: "windows"
} else {
	PLATFORM :: "unknown"
}

// The runtime facts the frontend reads at startup. The field names are the wire
// contract (camelCase via json tags, to match the SDK's RuntimeInfo type); the
// values are all compile-time constants, so this payload is a pure function of
// the build.
Runtime_Info :: struct {
	protocol_version: int    `json:"protocolVersion"`,
	runtime_version:  string `json:"runtimeVersion"`,
	mode:             string `json:"mode"`,
	platform:         string `json:"platform"`,
}

// The current build's runtime facts. Allocation-free and side-effect-free — a
// plain read of the compile-time constants — so it is cheap to call and trivial
// to test. The built-in command below is a thin wrapper over it.
runtime_info :: proc() -> Runtime_Info {
	return Runtime_Info {
		protocol_version = PROTOCOL_VERSION,
		runtime_version = RUNTIME_VERSION,
		mode = RUNTIME_MODE,
		platform = PLATFORM,
	}
}

// The built-in command handler. A typed command like any other (no request
// payload, a Runtime_Info response), so the runtime marshals its result through
// the ordinary ticket-04 pipeline.
@(private)
runtime_info_command :: proc(ctx: ^Command_Context, req: struct {}) -> (Runtime_Info, Command_Error) {
	return runtime_info(), {}
}

// Register the runtime's built-in commands on `app`. Called by create while the
// app is still Created, before application code registers anything, so a built-in
// name is always claimed first. Kept as one proc so the built-in surface is
// discoverable in a single place rather than scattered through create.
@(private)
register_builtins :: proc(app: ^App) {
	// The built-ins live under the reserved `sleipnir:` namespace, which command()
	// refuses for application registrations. Toggle the internal flag so the runtime
	// may claim its own reserved names through the same registration path.
	app.internal_registration = true
	defer app.internal_registration = false
	command(app, RUNTIME_INFO_COMMAND, runtime_info_command)
	// The reserved window-identity command backing sleipnir.window.current() (0.4.0 ticket 07,
	// prompt §7/§10). Registered here so its reserved name is claimed before any app command.
	command(app, WINDOW_CURRENT_COMMAND, current_window_command)

	// Seed the reserved task lifecycle events into the event registry so worker
	// emits pass the enforced-emit check and the events appear in the generated
	// contract like any app event (S3 / tasks.md). Each carries its own payload.
	register_event(app, TASK_EVENT_STARTED, Task_Info)
	register_event(app, TASK_EVENT_PROGRESS, Task_Progress_Event)
	register_event(app, TASK_EVENT_COMPLETED, Task_Completed_Event)
	register_event(app, TASK_EVENT_FAILED, Task_Failed_Event)
	register_event(app, TASK_EVENT_CANCELLED, Task_Info)

	// Seed the reserved application lifecycle events (starting/ready/stopping/stopped)
	// into the registry the same way, so run()'s emits pass the enforced-emit check and
	// they appear in the generated runtime contract (0.4.0 ticket 03, prompt §1).
	register_lifecycle_events(app)

	// Seed the reserved window lifecycle events (created/ready/shown/hidden/focused/
	// close-requested/closed/destroyed) so the window operations' emits pass the
	// enforced-emit check and the events appear in the generated contract (0.4.0 ticket 06,
	// prompt §11).
	register_window_events(app)

	// Seed the reserved menu activation event (sleipnir:menu:activated) so a menu action's emit
	// passes the enforced-emit check and it appears in the generated contract (0.4.0 ticket 10,
	// prompt §13/§14).
	register_menu_events(app)

	// Seed the reserved global-shortcut activation event (sleipnir:shortcuts:activated) so a shortcut
	// activation's emit passes the enforced-emit check and it appears in the generated contract (0.5.0
	// ticket 10, prompt §4).
	register_shortcut_events(app)

	// Seed the reserved notification activation event (sleipnir:notifications:activated) so a notification
	// click's emit passes the enforced-emit check and it appears in the generated contract (0.5.0 ticket
	// 09, prompt §3).
	register_notification_events(app)

	// Seed the reserved drag-drop events (sleipnir:drag-drop:entered / :left / :dropped) so a file-drop's
	// emit passes the enforced-emit check and they appear in the generated contract (0.5.0 ticket 11,
	// prompt §5). Drag-drop is event-driven with no reserved command, so it registers events only.
	register_drag_drop_events(app)

	// Seed the reserved filesystem-watch event (sleipnir:fs:watch:event) so the inotify reader thread's
	// emits pass the enforced-emit check and it appears in the generated contract (0.5.0 ticket 12,
	// prompt §8). Watching is command-driven (start/get/list/stop) but its change notifications are a
	// reserved event, like the shortcut/notification activation events.
	register_fs_watch_events(app)

	// Seed the reserved deep-link event (sleipnir:deep-links:opened) so a received later-link's emit passes
	// the enforced-emit check and it appears in the generated contract (0.5.0 ticket 13, prompt §7). Deep
	// links are half command-driven (getInitial) and half event-driven (later links), like a mix of the
	// shortcut command + activation event.
	register_deep_link_events(app)

	// Register the permission-gated window & application control capabilities (create/get/list/
	// show/hide/focus/close/destroy, get-info/exit) so the TS sleipnir.window / sleipnir.application
	// namespaces have their reserved commands, each denied by default until the build grants it
	// (0.4.0 ticket 08, prompt §7/§8/§19/§32).
	register_window_application_capabilities(app)

	// Register the permission-gated menu control capabilities (set-application / set-window /
	// set-item-enabled / set-item-checked / set-item-label) so the TS sleipnir.menu namespace has
	// its reserved commands, each denied by default until the build grants menu.manage (0.4.0
	// ticket 10, prompt §13/§14/§32).
	register_menu_capabilities(app)

	// Register the permission-gated tray control capabilities (get / set-tooltip / set-icon /
	// set-visible / set-menu / destroy) so the TS sleipnir.tray namespace has its reserved commands,
	// each denied by default until the build grants tray.read / tray.manage (0.4.0 ticket 11,
	// prompt §17/§32).
	register_tray_capabilities(app)

	// Register the permission-gated global-shortcut capabilities (register / unregister / list) so the TS
	// sleipnir.shortcuts namespace has its reserved commands, each denied by default until the build grants
	// shortcuts.manage / shortcuts.read (0.5.0 ticket 10, prompt §4/§32).
	register_shortcut_capabilities(app)

	// Register the permission-gated notification capabilities (show / is-available) so the TS
	// sleipnir.notifications namespace has its reserved commands, each denied by default until the build
	// grants notifications.show (0.5.0 ticket 09, prompt §3/§32).
	register_notification_capabilities(app)

	// Register the permission-gated deep-link capability (get-initial) so the TS sleipnir.deepLinks
	// namespace has its reserved command, denied by default until the build grants deepLinks.read (0.5.0
	// ticket 13, prompt §7/§32).
	register_deep_link_capabilities(app)
}
