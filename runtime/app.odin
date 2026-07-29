package sleipnir

import "core:fmt"
import "core:mem"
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
}

// Lifecycle state, so runtime operations after shutdown fail cleanly instead of
// touching a torn-down WebView. Read/written atomically because emit may observe
// it from a background thread while the UI thread transitions the app. The zero
// value is `.Created`, so an App value built directly (as the tests do) starts in
// a sane state.
Lifecycle :: enum {
	Created   = 0, // create succeeded; not yet running
	Running,       // inside run(): the event loop is live
	Closed,        // run() returned (window closed or close() called)
	Destroyed,     // destroy() released native and Odin resources
}

App :: struct {
	config:    App_Config,
	commands:  map[string]Command_Entry,
	view:      webview.Instance,
	assets:    archive.Archive, // parsed embedded assets (embedded mode only); resolver arg
	allocator: mem.Allocator,   // captured at create; frees every App-owned allocation
	state:     Lifecycle,       // accessed atomically; guards post-shutdown operations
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
	app.state = .Created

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
	// Register the runtime's built-in commands (the ticket-07 handshake) before
	// the caller registers any of its own, so a reserved name is always claimed
	// first (a colliding app registration is then refused).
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
	if sync.atomic_load(&app.state) != .Created {
		fmt.eprintln("[sleipnir] run() ignored: app is not in the Created state")
		return .Invalid_State
	}
	sync.atomic_store(&app.state, .Running)
	webview.run(app.view)
	// The loop has returned. Mark the app Closed *before* the caller tears it
	// down, so a late cross-thread emit is dropped rather than racing teardown.
	sync.atomic_store(&app.state, .Closed)
	return .None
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
	return c
}

// Free every App-owned allocation with the allocator captured at create. Frees
// the App struct last. Does not touch the native WebView (that is destroy's job).
@(private)
free_app_memory :: proc(app: ^App) {
	delete(app.config.title, app.allocator)
	delete(app.config.dev_url, app.allocator)
	delete(app.config.entry_path, app.allocator)
	delete(app.commands)
	// No-op when the assets were never parsed (dev mode never fills app.assets).
	archive.free_archive(&app.assets, app.allocator)
	free(app, app.allocator)
}
