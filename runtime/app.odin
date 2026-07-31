package sleipnir

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "../archive"
import webview "../platform/webview"

// Public entry point of the Sleipnir runtime.
//
// Lifecycle (ticket 02 — deterministic, no reliance on process termination):
//
//	create            -> allocate ^App, init the platform WebView, bind the bridge
//	command*          -> register command handlers (before run)
//	run               -> enter the event loop; returns when the window closes or
//	                     close() is called
//	close (optional)  -> ask the running loop to exit, from the UI thread
//	destroy           -> release the native WebView and every App-owned allocation
//
// Ownership and threading contract:
//
//   - The CALLER owns the ^App returned by create and MUST call destroy to
//     release it. Cleanup is deterministic; nothing here relies on process exit
//     (AGENTS.md forbids that).
//   - create captures context.allocator and uses it for every App-owned
//     allocation (the App struct, its command registry, and a private copy of the
//     config strings). destroy frees them with that same allocator. The allocator
//     must outlive the App.
//   - create copies the config strings (title, dev_url, entry_path) into the App,
//     so the caller may free or reuse its own strings as soon as create returns.
//   - Command handlers receive their payload as raw JSON text and do not receive
//     the ^App, so they cannot retain runtime state through the registry; any
//     state a handler needs it must own itself. The registry is frozen once run
//     starts — register every command before calling run.
//   - create, command, run, close, and destroy are UI-thread-only (they touch the
//     native WebView, which is not thread-safe). The one exception is emit, which
//     is explicitly safe from any thread (see events.odin).
//
// Where the window loads its frontend from is a BUILD-TIME choice, not a public
// config field: a bare `odin build` (and `sleipnir build`) compiles the embedded
// production assets; the dev CLI and the Makefile's dev-app target pass
// -define:SLEIPNIR_ASSET_MODE=dev to point at the Vite dev server with HMR
// instead (see ASSET_MODE in window.odin). Application code always supplies both
// dev_url and entry_path; the build decides which one the runtime uses. This keeps
// the public API to one asset source per binary rather than a runtime toggle.

// The public configuration an application fills in and hands to create. An
// ordinary struct with explicit fields — no builders, no hidden globals
// (AGENTS.md). Every field is optional; create copies the three strings, so the
// caller keeps ownership of its own storage and may free or reuse it immediately.
App_Config :: struct {
	title:      string,
	width:      int,
	height:     int,
	resizable:  bool, // allow the user to resize the window; the zero value (false) pins it to width×height
	debug:      bool, // open the WebKit inspector (development aid)
	dev_url:    string,
	entry_path: string,
	// Application identifier, e.g. "com.example.notes" (ticket S4). Used to derive
	// the per-application $APP_DATA / $APP_CONFIG / $APP_CACHE filesystem roots under
	// the platform XDG directories. Only required when the app declares an $APP_*
	// filesystem scope; an app that uses only $USER_SELECTED may leave it empty.
	identifier: string,
	// Application-owned state (ticket F3). A caller-owned pointer to any Odin value
	// the application wants its command/capability/task handlers to reach. The
	// runtime NEVER copies, serialises or frees it — the caller owns its lifetime and
	// any cross-thread synchronisation (AGENTS.md: explicit ownership). It must
	// outlive run(); recover it in a handler with sleipnir.state(ctx, ^T).
	state:      rawptr,
}

// Lifecycle state, so runtime operations after shutdown fail cleanly instead of
// touching a torn-down WebView. Read/written atomically because emit may observe
// it from a background thread while the UI thread transitions the app. The zero
// value is `.Created`, so an App value built directly (as the tests do) starts in
// a sane state.
Lifecycle :: enum {
	Created   = 0, // create succeeded; not yet running
	Running,       // inside run(): the event loop is live
	Closing,       // shutdown in progress: new tasks/capabilities are refused (X6)
	Closed,        // run() returned and task threads were joined
	Destroyed,     // destroy() released native and Odin resources
}

App :: struct {
	config:                App_Config,
	commands:              map[string]Command_Entry,
	capabilities:          map[string]Capability_Entry, // gated runtime capabilities (F1)
	events:                map[string]Event_Entry,      // typed event catalog (S3); enforces emit
	capability_config:     Capability_Config,           // configured grants (X1); zero value denies all
	user_state:            rawptr,                       // application-owned state (F3); nil until set
	view:                  webview.Instance,
	assets:                archive.Archive, // parsed embedded assets (embedded mode only); resolver arg
	allocator:             mem.Allocator,   // captured at create; frees every App-owned allocation
	state:                 Lifecycle,       // accessed atomically; guards post-shutdown operations
	internal_registration: bool,            // transient: true only while create registers reserved runtime names
	// Background task runtime (S2). `tasks` is the frozen-after-Created registry of
	// startable handlers; `task_records` holds live and terminal task state, guarded
	// by `task_mutex`; `next_task_id` mints monotonic ids. See tasks.odin.
	tasks:                 map[string]Task_Entry,
	task_records:          map[string]^Task_Record,
	task_mutex:            sync.Mutex,
	next_task_id:          int,
	// Temporary user-selected filesystem authorizations (ticket S5). A synchronized,
	// never-persisted store of grants minted by sleipnir:fs:authorize-path and
	// consulted by the filesystem capability's containment check. Kept separate from
	// the static capability_config scopes; every entry is revoked at shutdown. See
	// fs_auth.odin.
	fs_auth:               map[string]Fs_Auth_Entry,
	fs_auth_mutex:         sync.Mutex,
	next_auth_id:          int,
}

Error :: enum {
	None = 0,
	Webview_Init_Failed,
	Dev_Url_Load_Failed,
	Asset_Scheme_Failed,
	Asset_Archive_Invalid, // the compiled-in .slpassets archive could not be parsed
	Asset_Load_Failed,
	Invalid_State, // an operation was called from the wrong lifecycle state (e.g. run() after shutdown)
	Not_Implemented,
}

// Create an application and initialise the native WebView. Returns a structured
// error instead of crashing when the window cannot be created. On any failure
// path every resource allocated so far — including a WebView that was created
// before a later step failed — is released before returning, so a failed create
// leaks nothing.
create :: proc(config: App_Config) -> (app: ^App, err: Error) {
	allocator := context.allocator
	app = new(App, allocator)
	app.allocator = allocator
	app.config = clone_config(config, allocator)
	app.commands = make(map[string]Command_Entry, allocator)
	app.capabilities = make(map[string]Capability_Entry, allocator)
	app.events = make(map[string]Event_Entry, allocator)
	app.tasks = make(map[string]Task_Entry, allocator)
	app.task_records = make(map[string]^Task_Record, allocator)
	app.fs_auth = make(map[string]Fs_Auth_Entry, allocator)
	// The caller-owned state pointer is carried verbatim (F3): never copied or freed.
	app.user_state = config.state
	// Copy the compiled-in capability grants (X1). The `generated` package holds them
	// as plain data (deny-all until `sleipnir generate`/`build` rewrites it); the
	// slices are static, compiled-in storage, so referencing them is leak-free and
	// they need no freeing. A binary built without generation denies every capability.
	app.capability_config = grants_from_generated()
	app.state = .Created

	// Headless contract-generation build (F2): no WebView, no bridge — just the
	// registries, so run() can walk them and dump the contract. register_builtins is
	// still needed so reserved commands/events appear in the contract.
	when SLEIPNIR_MODE == "generate" {
		register_builtins(app)
		return app, .None
	}

	if e := create_window(app); e != .None {
		// create_window may have opened the WebView before a later load step
		// failed; release it here so the failure path is leak-free.
		if app.view != nil {
			webview.destroy(app.view)
		}
		free_app_memory(app)
		return nil, e
	}
	// Bind the JS↔Odin bridge before the event loop starts, so its glue is in
	// place for the first page load (ticket 03 transport).
	register_bridge(app)
	// Register the runtime's built-in reserved commands (the ticket-07 handshake)
	// before the caller registers any of its own, so a reserved name is always
	// claimed first (a colliding app registration is then refused). register_builtins
	// itself enables the internal-registration flag so its reserved `sleipnir:` names
	// pass command()'s namespace guard.
	register_builtins(app)
	return app, .None
}

// Enter the native event loop. Blocks until the window is closed by the user or
// close() is called, then marks the app Closed and returns to the caller. It does
// NOT release resources — the caller calls destroy for that, after it has stopped
// and joined any threads that emit through this app (see the ownership contract
// above). Splitting run from destroy is what lets the hello example's counter:tick
// timer be stopped and joined before the WebView is torn down, closing the POC's
// teardown race. Returns .Invalid_State (without entering the loop) if called
// anywhere but the Created state, and .None once the loop has returned normally.
run :: proc(app: ^App) -> Error {
	// Contract-generation build: instead of an event loop, walk the registries, dump
	// the contract (or inspect), and exit. The app's main() is unchanged — this
	// divert is what makes `sleipnir generate`/`inspect` reflect the exact served set.
	when SLEIPNIR_MODE == "generate" {
		os.exit(run_generate_mode(app))
	}
	if sync.atomic_load(&app.state) != .Created {
		fmt.eprintln("[sleipnir] run() ignored: app is not in the Created state")
		return .Invalid_State
	}
	sync.atomic_store(&app.state, .Running)
	webview.run(app.view)
	// The loop has returned. Enter Closing so any in-flight cross-thread emit is
	// dropped and no new task/capability op starts, then cancel and JOIN every task
	// worker before the caller tears the app down — the F3 "state outlives tasks"
	// guarantee (X6). Only then publish Closed.
	sync.atomic_store(&app.state, .Closing)
	shutdown_tasks(app)
	// Revoke every temporary user-selected authorization AFTER the task workers are
	// joined — a worker could still be reading through a grant until then (S5/X6).
	fs_auth_revoke_all(app)
	sync.atomic_store(&app.state, .Closed)
	return .None
}

// Resolve the app's native top-level window handle — the parent dialogs and the
// clipboard need — through the webview seam, or nil when the app has no usable
// WebView (not created yet, or destroyed). The capability handlers pass this to
// the dialogs/clipboard packages so those packages need no runtime dependency.
native_window :: proc(app: ^App) -> rawptr {
	if app == nil || app.view == nil {
		return nil
	}
	return webview.native_window(app.view)
}

// Ask a running event loop to exit, so a blocked run() returns. UI-thread-only.
// A no-op unless the app is running.
close :: proc(app: ^App) {
	if sync.atomic_load(&app.state) != .Running {
		return
	}
	webview.terminate(app.view)
}

// Release the native WebView and every App-owned allocation. Idempotent: a second
// call is ignored. The caller must have returned from run() and stopped any
// threads that emit through this app before calling destroy — after destroy the
// ^App is freed and must not be used again.
destroy :: proc(app: ^App) {
	if sync.atomic_load(&app.state) == .Destroyed {
		fmt.eprintln("[sleipnir] destroy() ignored: app already destroyed")
		return
	}
	if app.view != nil {
		webview.destroy(app.view)
	}
	// Publish Destroyed before freeing, so a racing reader sees the flag rather
	// than freed memory; the ownership contract still requires emitters to be
	// stopped first — this is defence in depth, not a substitute.
	sync.atomic_store(&app.state, .Destroyed)
	free_app_memory(app)
}

// Copy the config strings into `allocator` so the App owns them independently of
// the caller's storage. strings.clone("") yields "", which free_app_memory
// deletes safely.
@(private)
clone_config :: proc(config: App_Config, allocator: mem.Allocator) -> App_Config {
	c := config
	c.title = strings.clone(config.title, allocator)
	c.dev_url = strings.clone(config.dev_url, allocator)
	c.entry_path = strings.clone(config.entry_path, allocator)
	c.identifier = strings.clone(config.identifier, allocator)
	return c
}

// Free every App-owned allocation with the allocator captured at create. Frees
// the App struct last. Does not touch the native WebView (that is destroy's job).
@(private)
free_app_memory :: proc(app: ^App) {
	delete(app.config.title, app.allocator)
	delete(app.config.dev_url, app.allocator)
	delete(app.config.entry_path, app.allocator)
	delete(app.config.identifier, app.allocator)
	// Free every remaining temporary authorization (shutdown already revoked them in
	// the run() path; this covers the no-run() teardown) and the store map.
	fs_auth_free(app)
	delete(app.commands)
	delete(app.capabilities)
	delete(app.events)
	// Free every task record (workers are already joined by shutdown_tasks) and the
	// two task maps. Safe to call even if run() was never entered.
	free_task_records(app)
	delete(app.tasks)
	delete(app.task_records)
	// No-op when the assets were never parsed (dev mode never fills app.assets).
	archive.free_archive(&app.assets, app.allocator)
	free(app, app.allocator)
}
