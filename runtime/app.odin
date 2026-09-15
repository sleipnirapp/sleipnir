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
	// Application lifetime policy and startup mode (0.4.0 ticket 04, prompt §2/§3). Both are
	// value enums whose zero value is the 0.3.0-alpha-compatible default (exit-on-last-window
	// -close, started visible), so an existing app that leaves them unset keeps its old
	// behaviour. create copies the whole config, so they are immutable after startup; the
	// vocabulary, validation and decision logic live in lifetime.odin.
	lifetime:   Application_Lifetime,
	startup:    Startup_Mode,
	// Close behavior of the implicit main window (0.4.0 ticket 18, prompt §9/§21). The zero value
	// .Destroy preserves 0.3.0-alpha behaviour: closing the main window destroys it (and, under the
	// default Exit_On_Last_Window_Close policy, exits the app). An app opts into .Hide to make the
	// main window hide-but-stay-registered on close — the resident pattern: a hidden main window
	// keeps its frontend (and thus its tray/menu event receiver) alive and re-showable, and under
	// Explicit_Exit the application lives on. Only meaningful alongside a policy that keeps the app
	// running once the window hides (e.g. Explicit_Exit); the field only sets the main window's
	// close_behavior — it is threaded into main_window_config (window_registry.odin).
	main_window_close_behavior: Window_Close_Behavior,
	// Optional static system tray (0.4.0 ticket 11, prompt §15/§16). When present, the runtime
	// creates the tray at startup (the application declares it, like the main window — no frontend
	// tray.create grant is needed, §32) and destroys it during shutdown. create() validates and
	// deep-clones it into app-owned storage, so the caller keeps ownership of its own config. Absent
	// (the zero value) means the app has no tray. See tray.odin.
	tray:       Maybe(Tray_Config),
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

// The application lifecycle state machine — its states (Application_Status), legal
// transitions, exit-reason record and shutdown order — lives in lifecycle.odin (0.4.0
// ticket 03). App.state below holds the current state, read/written atomically because emit
// and a background exit request may observe or advance it while the UI thread transitions
// the app.

App :: struct {
	config:                App_Config,
	commands:              map[string]Command_Entry,
	capabilities:          map[string]Capability_Entry, // gated runtime capabilities (F1)
	events:                map[string]Event_Entry,      // typed event catalog (S3); enforces emit
	capability_config:     Capability_Config,           // configured grants (X1); zero value denies all
	user_state:            rawptr,                       // application-owned state (F3); nil until set
	view:                  webview.Instance,
	assets:                archive.Archive, // parsed embedded assets; resolver arg + tray-icon source
	assets_decoded:        bool,            // the compiled-in asset archive has been parsed into `assets` (0.4.0 ticket 19); set once by ensure_asset_archive, whether or not the sleipnir:// scheme is registered — so a DEV build (no scheme) can still resolve a tray icon from the compiled-in bytes
	assets_ready:          bool,            // assets parsed AND the sleipnir:// scheme registered once (0.4.0 ticket 07); all windows share the default WebKit context, so the scheme is registered exactly once. Implies assets_decoded

	allocator:             mem.Allocator,   // captured at create; frees every App-owned allocation
	state:                 Application_Status, // the lifecycle state machine (lifecycle.odin); atomic; guards post-shutdown ops
	exit_reason:           Application_Exit_Reason, // why shutdown began; frozen by the first accepted request; atomic
	exit_code:             int,             // process exit code implied by exit_reason; atomic
	internal_registration: bool,            // transient: true only while create registers reserved runtime names
	// Background task runtime (S2). `tasks` is the frozen-after-Created registry of
	// startable handlers; `task_records` holds live and terminal task state, guarded
	// by `task_mutex`; `next_task_id` mints monotonic ids. See tasks.odin.
	tasks:                 map[string]Task_Entry,
	task_records:          map[string]^Task_Record,
	task_mutex:            sync.Mutex,
	next_task_id:          int,
	// Window model & synchronized registry (0.4.0 ticket 05). The application-owned, mutex-guarded
	// set of live windows — never a mutable global (prompt §5); two Apps never share one. The
	// implicit main window is registered here at create (window.odin); ticket 06 adds create /
	// close / show / hide of further windows. See window_registry.odin.
	windows:               map[string]^Window,
	window_mutex:          sync.Mutex,
	// Native menus (0.4.0 ticket 10). The application-owned, mutex-guarded set of installed menus,
	// keyed by the window whose in-window menubar hosts them ("main" for the application menu). Like
	// the window registry it is never a global and two Apps never share it; the native GtkMenuBar
	// handles it holds stay private. install_menu / set_menu_item own it; menu_registry_free frees
	// it in the shutdown menu hook. See menu.odin.
	menus:                 map[string]^Installed_Menu,
	menu_mutex:            sync.Mutex,
	// System tray (0.4.0 ticket 11). The application-owned tray — one per application, or nil when the
	// app declared none. Unlike the window/menu registries it is a single optional value, not a map:
	// there is one tray per app this release (prompt §15). Guarded by tray_mutex (a background thread
	// may mutate it via g_main_context_invoke). Created from static App_Config at create(), the native
	// indicator built at run() startup (tray_mount_native), destroyed in the shutdown tray hook. Never
	// a global; two Apps never share one. See tray.odin.
	tray:                  ^Tray,
	tray_mutex:            sync.Mutex,
	// Application-scoped global shortcuts (0.5.0 ticket 10, prompt §4/§16). The application-owned,
	// mutex-guarded set of registered shortcuts — never a global; two Apps never share it. Keyed by
	// the stable application-scoped id. `shortcut_backend` is the injectable platform seam (a struct of
	// proc pointers): production wires the XDG GlobalShortcuts portal (spike 04) at create()/run(), and
	// headless tests inject a fake that records binds and returns an effective trigger, so the whole
	// registry — register/unregister/list/conflict/activation/shutdown — is testable without a display.
	// `shortcut_session` is the opaque native portal session the real backend opens at run() startup
	// (nil headless and where no portal backend / matching .desktop is present, which is honest
	// SHORTCUT_UNAVAILABLE). See shortcuts.odin.
	shortcuts:             map[string]^Shortcut,
	shortcut_mutex:        sync.Mutex,
	shortcut_backend:      Shortcut_Backend,
	shortcut_session:      webview.Shortcut_Session,
	// Application desktop notifications (0.5.0 ticket 09, prompt §3/§16). The application-owned,
	// mutex-guarded notification registry — never a global; two Apps never share it. `notification_seq`
	// mints stable ids that are never reused for the runtime's lifetime; `notification_by_server` maps the
	// daemon's server id back to the stable id (for the activation/closed signals); `notification_tags`
	// maps a tag to its current server id (so a repeated tag updates in place); `notification_icons`
	// dedupes materialised embedded-asset icon temp files (removed at teardown). `notification_backend` is
	// the injectable platform seam (production wires the freedesktop Notifications D-Bus daemon at
	// create()/run(); headless tests inject a fake). `notification_session` is the opaque native session
	// the real backend opens at run() startup (nil headless / where no daemon runs — honest
	// NOTIFICATIONS_UNAVAILABLE). See notifications.odin.
	notification_by_server: map[u32]string,
	notification_tags:     map[string]u32,
	notification_icons:    map[string]string,
	notification_seq:      int,
	notification_mutex:    sync.Mutex,
	notification_backend:  Notification_Backend,
	notification_session:  webview.Notification_Session,
	// File drag-and-drop backend (0.5.0 ticket 11, prompt §5). The injectable platform seam that installs a
	// window's native drag-dest (production wires the GTK drag-dest, spike 05; headless tests inject a
	// fake). Drag-drop holds NO application-owned registry — a dropped path becomes an fs_auth grant (below,
	// revoked at shutdown by fs_auth_revoke_all) and the native drag-dest dies with its window's widget, so
	// there is no map, no mutex, and no shutdown hook (spike 05). See dragdrop.odin.
	drag_backend:          Drag_Backend,
	// Application filesystem watchers (0.5.0 ticket 12, prompt §8/§16). The application-owned,
	// mutex-guarded watcher registry — never a global; two Apps never share it. Keyed by the stable
	// application-scoped id (`watch-<n>`, minted monotonically from `watch_seq` and never reused, so a
	// stopped id can be told apart from one that never existed). Watchers belong to the APPLICATION, not
	// a window, and every one is stopped during the deterministic shutdown sequence — there are no
	// persistent watchers (prompt §8). `watch_backend` is the injectable platform seam (production wires
	// the inotify backend, which runs a single background reader thread that emits change events through
	// the thread-safe event channel; headless tests inject a fake that records start/stop). `watch_session`
	// is the opaque inotify session the real backend lazily opens on the first watcher (nil headless and
	// until then). See watch.odin / watch_inotify.odin.
	watchers:              map[string]^Watcher,
	watch_mutex:           sync.Mutex,
	watch_seq:             int,
	watch_backend:         Watch_Backend,
	watch_session:         ^Watch_Session,
	// Deep-link launch link (0.5.0 ticket 13, prompt §7). The single deep link the app was launched with,
	// captured once from argv at run() startup (deeplink_capture_initial) and read-only thereafter, so it
	// needs no lock — like the immutable command/event registries (AGENTS.md's locking rule). None until a
	// valid, configured deep link is seen on the launch command line; getInitial reads it, and later links
	// arrive as the sleipnir:deep-links:opened event instead. Its two strings are app-owned (cloned into
	// app.allocator) and freed in free_app_memory. Deep-link reception owns NO other resource: there is no
	// thread, session, or registry — refusing links during shutdown is the existing `>= .Stopping` state
	// guard (accept_deep_link), so deep links add NO shutdown step (like drag-drop, ticket 11). See
	// deeplinks.odin.
	initial_deep_link:     Maybe(Deep_Link),
	// Whether a frontend has completed the reserved handshake (sleipnir:runtime:info) yet (0.5.0 ticket 15).
	// The macOS deep-link OS adapter (Apple Events) delivers BOTH launch and live links through one path with
	// no cold/warm marker; this flag is that marker — a URL delivered before any frontend has connected is the
	// launch link (captured for getInitial), one delivered after is a live link (emitted). Set once by
	// dispatch when the handshake command runs; UI-thread-only (dispatch and the OS adapter both run there),
	// so it needs no lock. Unused on Linux, where argv already separates launch from live.
	frontend_connected:    bool,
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
	// The implicit main window could not be entered into the registry at create() (0.4.0 ticket 05).
	// A startup failure, not a wire code: cannot occur under create()'s invariants (empty registry,
	// non-empty id, still Created), but the structured error is honoured defensively rather than
	// ignored. The frontend-facing WINDOW_* wire codes live in the Error_Code enum (errors.odin).
	Window_Registration_Failed,
	// Application lifetime / startup config validation (0.4.0 ticket 04, prompt §3). Raised by
	// create() at startup — before any resource is acquired — so an impossible configuration
	// fails clearly instead of opening a window that ignores the config. These are startup
	// errors, not wire codes: like the other registration/startup failures they never enter the
	// Error_Code enum that crosses the RPC boundary (see errors.odin).
	Invalid_Lifetime_Config, // e.g. windowless startup declared with exit-on-last-window-close
	Startup_Mode_Unsupported, // the startup mode's window mechanic is not yet realisable in this build (05/06/07)
	// The static App_Config tray was rejected at create() (0.4.0 ticket 11, prompt §15/§16): an empty
	// id, an unsupported/absent icon, or a malformed tray menu. Like the lifetime/startup validation
	// above this is a startup error, not a wire code — an impossible static tray fails create() rather
	// than opening an app whose declared tray silently never appears. The frontend-facing TRAY_* wire
	// codes live in the Error_Code enum (errors.odin).
	Invalid_Tray_Config,
}

// Create an application and initialise the native WebView. Returns a structured
// error instead of crashing when the window cannot be created. On any failure
// path every resource allocated so far — including a WebView that was created
// before a later step failed — is released before returning, so a failed create
// leaks nothing.
create :: proc(config: App_Config) -> (app: ^App, err: Error) {
	// Validate the lifetime + startup policy first, before any allocation, so an impossible
	// configuration fails clearly (prompt §3) and leaks nothing — nothing is owned yet.
	if verr := validate_lifetime_startup(config); verr != .None {
		return nil, verr
	}
	allocator := context.allocator
	app = new(App, allocator)
	app.allocator = allocator
	app.config = clone_config(config, allocator)
	app.commands = make(map[string]Command_Entry, allocator)
	app.capabilities = make(map[string]Capability_Entry, allocator)
	app.events = make(map[string]Event_Entry, allocator)
	app.tasks = make(map[string]Task_Entry, allocator)
	app.task_records = make(map[string]^Task_Record, allocator)
	app.windows = make(map[string]^Window, allocator)
	app.menus = make(map[string]^Installed_Menu, allocator)
	app.fs_auth = make(map[string]Fs_Auth_Entry, allocator)
	app.shortcuts = make(map[string]^Shortcut, allocator)
	// Wire the production global-shortcut backend — the XDG GlobalShortcuts portal (spike 04). It stays
	// dormant (available() false) until run() startup opens its portal session (shortcut_mount_native);
	// in the headless generate build and where no portal/.desktop is present the session stays nil, so
	// availability degrades honestly. Headless unit tests bypass create() and inject their own fake
	// backend, so this real backend never runs there.
	app.shortcut_backend = portal_shortcut_backend(app)
	app.notification_by_server = make(map[u32]string, app.allocator)
	app.notification_tags = make(map[string]u32, app.allocator)
	app.notification_icons = make(map[string]string, app.allocator)
	// Wire the production notification backend — the freedesktop Notifications D-Bus daemon (ticket 09).
	// Like the shortcut backend it stays dormant (available() false) until run() startup opens its session
	// (notification_mount_native); in the headless generate build and where no daemon runs the session
	// stays nil, so availability degrades honestly. Headless unit tests inject their own fake backend.
	app.notification_backend = notification_backend_production(app)
	// Wire the production drag-drop backend — the native GTK drag-dest (ticket 11, spike 05). Installed per
	// window at wire_window when the build granted dragDrop.files; a no-op otherwise. Headless unit tests
	// inject their own fake backend, so this real backend never runs there.
	app.drag_backend = webview_drag_backend()
	app.watchers = make(map[string]^Watcher, allocator)
	// Wire the production filesystem-watch backend — inotify (ticket 12). Like the shortcut/notification
	// backends it is dormant until the first watcher opens the inotify session lazily; in the headless
	// generate build the session stays nil and no worker thread is spawned. Headless unit tests inject
	// their own fake backend, so this real backend never runs there.
	app.watch_backend = native_watch_backend(app)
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
		if e := install_static_tray(app, config); e != .None {
			free_app_memory(app)
			return nil, e
		}
		return app, .None
	}

	// Windowless startup (0.4.0 ticket 17, prompt §3): start with NO initial window. Skip opening
	// the main window and binding its bridge — app.view stays nil. run() brings GTK up and runs a
	// bare event loop; a window may be created later via create_window (which joins that same loop
	// and binds its own per-window bridge). The reserved commands and the static tray below are
	// registered regardless, so a windowless app still has its runtime surface and its tray.
	if app.config.startup != .Windowless {
		if e := open_main_window(app); e != .None {
			// open_main_window may have opened the WebView before a later load step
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
	}
	// Register the runtime's built-in reserved commands (the ticket-07 handshake)
	// before the caller registers any of its own, so a reserved name is always
	// claimed first (a colliding app registration is then refused). register_builtins
	// itself enables the internal-registration flag so its reserved `sleipnir:` names
	// pass command()'s namespace guard.
	register_builtins(app)
	// Install the optional static tray (0.4.0 ticket 11). Validates + deep-clones the declared
	// Tray_Config into app-owned storage (the native indicator is built later, at run() startup);
	// a malformed static tray fails create() as a startup error rather than launching an app whose
	// tray silently never appears. The main window and bridge are already up, so a failure here
	// tears them down on the leak-free path, exactly like an open_main_window failure.
	if e := install_static_tray(app, config); e != .None {
		if app.view != nil {
			webview.destroy(app.view)
		}
		free_app_memory(app)
		return nil, e
	}
	return app, .None
}

// Install the application's static tray from its config, if it declared one. Returns .None when
// there is no tray or the tray was installed cleanly, or .Invalid_Tray_Config when the declared
// Tray_Config is rejected (empty id, bad icon, malformed menu). The wire-tier reason is logged; the
// startup Error is what create() surfaces to the caller.
@(private)
install_static_tray :: proc(app: ^App, config: App_Config) -> Error {
	tray_config, has := config.tray.?
	if !has {
		return .None
	}
	if err, is_err := install_tray(app, tray_config).?; is_err {
		fmt.eprintfln("[sleipnir] invalid static tray config: %s (%s)", err.message, err.code)
		return .Invalid_Tray_Config
	}
	return .None
}

// Enter the native event loop. Drives the lifecycle state machine (lifecycle.odin):
// Created -> Starting -> Running, blocks in the loop until the window is closed by the user
// or an exit is requested (close(), or a future tray/menu Quit), then runs the deterministic
// shutdown sequence and lands in Stopped before returning. It does NOT release resources —
// the caller calls destroy for that, after it has stopped and joined any threads that emit
// through this app (see the ownership contract above). Splitting run from destroy is what
// lets the hello example's counter:tick timer be stopped and joined before the WebView is
// torn down, closing the POC's teardown race. Returns .Invalid_State (without entering the
// loop) if called anywhere but the Created state, and .None once the loop has returned.
run :: proc(app: ^App) -> Error {
	// Contract-generation build: instead of an event loop, walk the registries, dump
	// the contract (or inspect), and exit. The app's main() is unchanged — this
	// divert is what makes `sleipnir generate`/`inspect` reflect the exact served set.
	when SLEIPNIR_MODE == "generate" {
		os.exit(run_generate_mode(app))
	}
	// Created -> Starting. transition fails clearly (without entering the loop) if the app
	// is anywhere else, so a run() after shutdown is a safe no-op that leaves the state be.
	if err := transition(app, .Starting); err != .None {
		fmt.eprintln("[sleipnir] run() ignored: app is not in the Created state")
		return err
	}
	emit_lifecycle(app, EVENT_APP_STARTING, Application_Lifecycle_Event{})
	// Starting -> Running: publish before entering the loop so emit and inspect see Running.
	transition(app, .Running)
	emit_lifecycle(app, EVENT_APP_READY, Application_Lifecycle_Event{})
	// Windowless startup (0.4.0 ticket 17): bring GTK up before anything touches it. Normally
	// webview_create does this when the main window opens, but a windowless app opened none — so the
	// tray mount and later window creation would hit an uninitialised toolkit. init_windowless fails
	// only when no display is reachable; treat that as a runtime failure and run the shutdown
	// sequence rather than entering (or aborting in) the loop.
	windowless := app.config.startup == .Windowless
	if windowless {
		if !webview.init_windowless() {
			fmt.eprintln("[sleipnir] windowless startup failed: GTK could not be initialised (no display?)")
			begin_shutdown(app, .Runtime_Failure)
			shutdown_sequence(app)
			transition(app, .Stopped)
			return .Webview_Init_Failed
		}
	}
	// Build the native tray now the app is Running and GTK is up (0.4.0 ticket 11). A no-op unless a
	// static tray was declared; where no StatusNotifier host runs it degrades honestly (no fake tray),
	// so this never blocks the loop from starting.
	tray_mount_native(app)
	// Open the global-shortcut portal session now the app is Running and GTK is up (0.5.0 ticket 10).
	// A no-op in the headless generate build; where no portal backend or matching .desktop is present
	// it degrades honestly (session stays nil, later registrations return SHORTCUT_UNAVAILABLE), so it
	// never blocks the loop from starting.
	shortcut_mount_native(app)
	// Open the notification session now the app is Running and GTK is up (0.5.0 ticket 09). A no-op in the
	// headless generate build; where no notification daemon runs it degrades honestly (session stays nil,
	// later shows return NOTIFICATIONS_UNAVAILABLE), so it never blocks the loop from starting.
	notification_mount_native(app)
	// Capture the deep link the app was launched with, if any (0.5.0 ticket 13). The OS launches a scheme
	// handler as `<binary> <url>`, so this scans os.args for the first argument whose scheme is configured
	// and records it for getInitial. A normal launch carries no deep-link argument and this is a silent
	// no-op. It is the only OS adapter this release; later links (0.7.0 packaging) call accept_deep_link
	// the same way. No native call, so it degrades to nothing where no link is present.
	deeplink_capture_initial(app, os.args[1:])
	// Install the macOS deep-link OS adapter (0.5.0 ticket 15): register the Apple Event (`GURL`) handler so
	// a launch or live custom-scheme URL reaches deeplink_accept_os. Installed before the loop so a cold-start
	// URL queued for the app is delivered as soon as the loop pumps. A no-op on Linux (deeplink_install returns
	// false there — argv reception, captured above, covers it), so this never affects the Linux path.
	webview.deeplink_install(deeplink_os_trampoline, app)
	// Enter the event loop. A normal app runs the main window's loop; a windowless app runs a bare
	// GTK loop with no window (0.4.0 ticket 17). Both iterate the same global default GMainContext,
	// so a window created later is serviced by whichever loop is running.
	if windowless {
		webview.run_windowless()
	} else {
		webview.run(app.view)
	}
	// The loop has returned. If nobody claimed shutdown yet, the user closed the OS window —
	// claim it now as Last_Window_Closed. First-wins: a prior close()/tray Quit keeps its own
	// reason (begin_shutdown returns false and changes nothing). This moves us to Stopping so
	// any in-flight cross-thread emit is dropped and no new task/capability op starts.
	//
	// A windowless loop only ever returns because request_exit called terminate_windowless (it has
	// no window to close), and request_exit already claimed shutdown with the real reason — so this
	// fallback is a first-wins no-op there. For a windowed app the last window closing ends the loop;
	// whether that exits the app is the lifetime-policy branch consumed in window_destroy_core (06).
	begin_shutdown(app, .Last_Window_Closed)
	// Run the deterministic shutdown order (§30): cancel + JOIN task workers (the F3 "state
	// outlives tasks" guarantee, X6), revoke temporary fs authorizations after they are
	// joined, and the window/tray/menu/event seams the later tickets fill in. Then Stopped.
	shutdown_sequence(app)
	transition(app, .Stopped)
	return .None
}

// Ask a running event loop to exit, so a blocked run() returns. UI-thread-only. This is the
// Explicit_Request exit source (prompt §20): it records that reason (first-wins) and unblocks
// the loop. A no-op unless the app is Running — request_exit returns a structured .Invalid_State
// then, which close() intentionally swallows to keep its fire-and-forget signature.
close :: proc(app: ^App) {
	request_exit(app, .Explicit_Request)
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
	// Free every registered window record and the registry map (shutdown_windows already emptied it
	// in the run() path; this covers the no-run() teardown). Native handles are not touched here —
	// the main window's handle is destroyed above via webview.destroy.
	window_registry_free(app)
	// Free every installed menu record and the registry map (shutdown_menus already emptied it in
	// the run() path; this covers the no-run() teardown, like the window registry above). Native
	// menubars are children of their windows and were destroyed with them, so nothing native is
	// touched here — menu_registry_free frees only Odin memory and no-ops on the second call.
	menu_registry_free(app)
	// Free the application tray (0.4.0 ticket 11). shutdown_tray already destroyed the native
	// indicator and freed the record in the run() path; this covers the no-run() teardown, where the
	// static tray was installed at create() but never mounted (its handle is nil, so only Odin memory
	// is freed). No-ops on the second call (app.tray is nil).
	tray_registry_free(app)
	// Free the global-shortcut registry (0.5.0 ticket 10). shutdown_shortcuts already unbound every
	// shortcut and closed the portal session in the run() path; this covers the no-run() teardown,
	// where the session was never opened (nil). No-ops on the second call (the map is emptied).
	shortcut_registry_free(app)
	// Free the notification registry (0.5.0 ticket 09). shutdown_notifications already closed the native
	// session in the run() path; this covers the no-run() teardown, where the session was never opened
	// (nil). No-ops on the second call (the maps are emptied).
	notification_registry_free(app)
	// Free the filesystem-watch registry (0.5.0 ticket 12). shutdown_watchers already stopped every
	// watcher and joined the inotify worker in the run() path; this covers the no-run() teardown, where
	// the session was never opened (nil). No-ops on the second call (the map is emptied).
	watch_registry_free(app)
	// Free the captured deep-link launch link (0.5.0 ticket 13). Its two strings are app-owned; deep links
	// own no other resource (no thread/session/registry — nothing for the shutdown sequence to stop), so
	// this is the whole of their teardown. No-ops when no launch link was captured (the Maybe is nil).
	if link, has := app.initial_deep_link.?; has {
		delete(link.url, app.allocator)
		delete(link.scheme, app.allocator)
		app.initial_deep_link = nil
	}
	// Free every remaining temporary authorization (shutdown already revoked them in
	// the run() path; this covers the no-run() teardown) and the store map.
	fs_auth_free(app)
	delete(app.commands)
	delete(app.capabilities)
	delete(app.events)
	delete(app.shortcuts)
	delete(app.notification_by_server)
	delete(app.notification_tags)
	delete(app.notification_icons)
	delete(app.watchers)
	// Free every task record (workers are already joined by shutdown_tasks) and the
	// two task maps. Safe to call even if run() was never entered.
	free_task_records(app)
	delete(app.tasks)
	delete(app.task_records)
	// No-op when the assets were never parsed (dev mode never fills app.assets).
	archive.free_archive(&app.assets, app.allocator)
	free(app, app.allocator)
}
