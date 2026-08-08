package sleipnir

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "../archive"
import "gen:generated"
import webview "../platform/webview"

// Where the window loads its frontend from, fixed at build time (see App_Config's
// note). A bare `odin build` — and `sleipnir build` — leaves this "embedded" and
// serves the compiled-in assets over the sleipnir:// scheme; the dev CLI and the
// Makefile's dev-app target pass -define:SLEIPNIR_ASSET_MODE=dev to load the Vite
// dev server (with HMR) instead. One binary, one asset source, decided by how it
// was compiled — never a runtime field.
ASSET_MODE :: #config(SLEIPNIR_ASSET_MODE, "embedded")

// Open the implicit MAIN window for `app` via the platform WebView seam and load
// the frontend from wherever this build's ASSET_MODE points — the Vite dev server
// ("dev") or the compiled-in production assets over the sleipnir:// scheme
// (anything else). Returns a structured error (never crashes) when the WebView
// cannot be initialised or the frontend cannot be loaded.
//
// This is the 0.3.0-compatible single-window entry (§22): create() calls it once to
// stand up the one implicit window every existing app has. The public, multi-window
// creation API — create_window(app, config) and the show/hide/focus/close/destroy
// operations — lives in window_ops.odin; this proc is the internal main-window
// bootstrap those ops build on, not part of that public surface.
open_main_window :: proc(app: ^App) -> (err: Error) {
	inst, ok := webview.open(
		app.config.title,
		app.config.width,
		app.config.height,
		app.config.resizable,
		app.config.debug,
	)
	if !ok {
		fmt.eprintln("[sleipnir] WebView initialisation failed (webview_create returned null)")
		return .Webview_Init_Failed
	}
	app.view = inst

	// Extract the implicit main window into the registry (ticket 05, prompt §22): the registry is
	// now the authoritative record of what windows exist, and existing 0.3.0-alpha apps get their
	// single window mapped in for free. Registration cannot fail here — the registry is empty, the
	// id is "main" and the app is still Created — but the structured error is honoured defensively.
	if _, werr := window_register(app, main_window_config(app.config), inst); werr != nil {
		return .Window_Registration_Failed
	}

	if e := load_main_window(app); e != .None {
		return e
	}
	// Honour a non-Visible startup mode on the just-opened main window (0.4.0 ticket 17). Done here,
	// before run() enters the loop, so the requested state is in place when the window is first
	// mapped — a Hidden window is unmapped before it ever paints (no flash). Windowless never reaches
	// this proc (create() skips open_main_window for it).
	apply_main_window_startup_mode(app)
	return .None
}

// Apply the declared non-Visible startup mode to the main window (0.4.0 ticket 17, prompt §3). The
// window has already been opened (and shown by webview.open's set_size) and registered. Called from
// open_main_window before the event loop starts.
//
//   - Visible   — the window was already shown by open(); nothing to do.
//   - Hidden    — unmap it so it never appears on screen (the loop has not iterated, so no flash),
//                 and record the hidden-but-alive state (Ready -> Hidden; born Ready per
//                 main_window_config, which sets visible=false for Hidden).
//   - Minimized — iconify it: it stays mapped and restorable, reported visible=true with the
//                 minimized flag set (main_window_config), so its status needs no change.
//
// UI-thread-only (it touches the native window). The native hide/iconify effects are compile-linked
// here; their on-screen result is confirmed live by the Tray Monitor (ticket 14).
@(private)
apply_main_window_startup_mode :: proc(app: ^App) {
	switch app.config.startup {
	case .Visible:
	// already shown by open()
	case .Hidden:
		webview.hide(app.view)
		if win, ok := window_lookup(app, MAIN_WINDOW_ID); ok {
			sync.atomic_store(&win.status, Window_Status.Hidden)
		}
	case .Minimized:
		webview.iconify(app.view)
	case .Windowless:
	// unreachable: open_main_window is not called for a windowless startup
	}
}

// Load the implicit main window's frontend from wherever this build's ASSET_MODE points (0.4.0
// ticket 07). Preserves the exact 0.3.0 behavior — dev navigates to the configured Vite server,
// embedded parses the compiled-in archive, registers the sleipnir:// scheme once, and navigates
// to the entry path — but now routes through the same per-window helpers (dev_window_url /
// embedded_window_url / ensure_embedded_assets) that secondary windows use, so there is one
// loader, not two. Returns an app-side startup Error (not a wire code): a main-window load
// failure is a create()-time fault, unlike a secondary window's frontend-facing errors.
@(private)
load_main_window :: proc(app: ^App) -> Error {
	when ASSET_MODE == "dev" {
		if app.config.dev_url == "" {
			fmt.eprintln("[sleipnir] no dev_url configured; nothing to load")
			return .Dev_Url_Load_Failed
		}
		url := dev_window_url(app.config.dev_url, "")
		if !webview.navigate(app.view, url) {
			fmt.eprintfln("[sleipnir] failed to navigate to dev URL %q", url)
			return .Dev_Url_Load_Failed
		}
		fmt.printfln("[sleipnir] asset mode: dev (%s)", url)
		return .None
	} else {
		if e := ensure_embedded_assets(app, app.view); e != .None {
			return e
		}
		url := embedded_window_url(app.config.entry_path)
		if !webview.navigate(app.view, url) {
			fmt.eprintfln("[sleipnir] failed to navigate to embedded entry %q", url)
			return .Asset_Load_Failed
		}
		fmt.printfln("[sleipnir] asset mode: embedded (%s)", url)
		return .None
	}
}

// grants_from_generated maps the compiled-in capability grants (plain data in the
// generated package) onto the runtime's Capability_Config. Kept here beside the
// other `generated` package use so the collection import stays in one file. The
// filesystem scope slices are static compiled-in storage — referenced, never freed.
@(private)
grants_from_generated :: proc() -> Capability_Config {
	g := generated.CAPABILITY_CONFIG
	return Capability_Config {
		dialog_open = g.dialog_open,
		dialog_save = g.dialog_save,
		dialog_message = g.dialog_message,
		dialog_confirm = g.dialog_confirm,
		clipboard_read = g.clipboard_read,
		clipboard_write = g.clipboard_write,
		fs_read = g.fs_read,
		fs_write = g.fs_write,
		fs_watch = g.fs_watch,
		window_read = g.window_read,
		window_manage = g.window_manage,
		window_create = g.window_create,
		application_read = g.application_read,
		application_exit = g.application_exit,
		menu_read = g.menu_read,
		menu_manage = g.menu_manage,
		tray_read = g.tray_read,
		tray_manage = g.tray_manage,
		shell_open_external = g.shell_open_external,
		url_schemes = g.url_schemes,
		shortcuts_manage = g.shortcuts_manage,
		shortcuts_read = g.shortcuts_read,
		notifications_show = g.notifications_show,
		paths_read = g.paths_read,
		drag_drop_files = g.drag_drop_files,
		deep_link_schemes = g.deep_link_schemes,
	}
}

// Parse the compiled-in `.slpassets` archive and register the sleipnir:// scheme ONCE for the
// whole application (0.4.0 ticket 07). Every window's WebView shares the one default WebKit
// context, so the scheme is registered on it a single time (registering twice is an error); the
// parsed archive is app-owned and handed to the scheme handler as its resolver arg. Idempotent:
// a no-op once app.assets_ready is set, so any later window loading embedded content just reuses
// it. No dev server, no Node.js — bytes come from the single embedded archive. free_app_memory
// releases the archive.
//
// `view` is the WebView through which the shared default context is reached to register the scheme.
// A normal app passes the main window (app.view). A WINDOWLESS app (0.4.0 ticket 17) has no main
// window — app.view is nil — so the FIRST later window created after startup passes its OWN view
// here (load_window_content); the scheme lands on the same shared default context either way, and
// every subsequent window short-circuits on app.assets_ready.
@(private)
ensure_embedded_assets :: proc(app: ^App, view: webview.Instance) -> Error {
	if app.assets_ready {
		return .None
	}
	if e := ensure_asset_archive(app); e != .None {
		return e
	}
	if !webview.register_asset_scheme(view, resolve_asset, &app.assets) {
		fmt.eprintln("[sleipnir] failed to register the sleipnir:// asset scheme")
		return .Asset_Scheme_Failed
	}
	app.assets_ready = true
	return .None
}

// Parse the compiled-in `.slpassets` archive into app.assets WITHOUT touching the WebView or the
// sleipnir:// scheme (0.4.0 ticket 19). ensure_embedded_assets uses this for the WebView path, but it
// is also the ONLY way non-WebView assets become available in a DEV build: there the WebView loads the
// frontend from the Vite dev server, so the scheme is never registered and app.assets would otherwise
// stay empty — leaving a static tray's embedded-asset icon unable to resolve. Decoding the compiled-in
// bytes here makes the tray icon available in dev exactly as it is in production, with no machine paths
// and no change to the fast dev loop. Idempotent (guarded by assets_decoded, shared with the ready
// flag). In a DEV build an EMPTY holder — a project that has never been built, so `sleipnir generate`
// left `ARCHIVE := []u8{}` — is not an error: it yields no assets, and the caller degrades honestly
// (the tray reports unavailable, never a fake). An embedded build keeps the strict contract: an
// unparseable or empty archive is a genuine startup failure.
@(private)
ensure_asset_archive :: proc(app: ^App) -> Error {
	if app.assets_decoded {
		return .None
	}
	when ASSET_MODE == "dev" {
		if len(generated.ARCHIVE) == 0 {
			// No assets compiled into this dev build (no prior `sleipnir build`). Mark decoded so we do
			// not retry, and leave app.assets empty — a purely honest "no assets available" state.
			app.assets_decoded = true
			return .None
		}
	}
	arc, derr := archive.decode(generated.ARCHIVE, app.allocator)
	if derr != .None {
		fmt.eprintfln("[sleipnir] embedded asset archive is invalid: %v", derr)
		return .Asset_Archive_Invalid
	}
	app.assets = arc
	app.assets_decoded = true
	return .None
}

// Validate a window's frontend route (0.4.0 ticket 07, prompt §10/§31). A route is a PATH into
// the single shared frontend build, never a way to reach outside it: an empty route (the app's
// default entry) is fine, but a full URL (contains "://"), a route that does not begin with "/",
// or one carrying a ".." traversal segment is rejected with INVALID_WINDOW_ROUTE. Pure and
// deterministic, so route resolution is headless-testable without opening a WebView.
validate_route :: proc(route: string) -> Maybe(Command_Error) {
	if route == "" {
		return nil
	}
	if strings.contains(route, "://") {
		return runtime_error(.INVALID_WINDOW_ROUTE, "a window route must be a path, not a full URL")
	}
	if route[0] != '/' {
		return runtime_error(.INVALID_WINDOW_ROUTE, "a window route must begin with '/'")
	}
	if route_has_traversal(route) {
		return runtime_error(.INVALID_WINDOW_ROUTE, "a window route must not contain a '..' segment")
	}
	return nil
}

// Whether any "/"-separated segment of the route is exactly "..", i.e. a path-traversal attempt.
@(private)
route_has_traversal :: proc(route: string) -> bool {
	rest := route
	for seg in strings.split_iterator(&rest, "/") {
		if seg == ".." {
			return true
		}
	}
	return false
}

// The dev-server URL a window loads: the configured Vite origin with the window's route appended
// (0.4.0 ticket 07, prompt §10 development mode). One dev server for every window — an empty route
// is the origin itself (the main window's `/`), otherwise the route is joined onto it (trailing
// slash on the origin collapsed so "http://host/" + "/settings" is not "http://host//settings").
// Pure, so it is headless-testable regardless of this build's ASSET_MODE.
dev_window_url :: proc(dev_url, route: string) -> string {
	if route == "" {
		return dev_url
	}
	base := strings.trim_right(dev_url, "/")
	return strings.concatenate({base, route}, context.temp_allocator)
}

// The embedded sleipnir:// URL a window loads: the window's route under the in-process asset
// scheme (0.4.0 ticket 07, prompt §10 production mode). An empty route falls back to the app's
// default entry (/index.html). A non-index route (e.g. "/settings") is served by the SPA fallback
// (assets.odin) — index.html loads and the frontend router resolves the route — so all windows
// share one embedded build. Pure, so it is headless-testable.
embedded_window_url :: proc(route: string) -> string {
	path := route if route != "" else "/index.html"
	return strings.concatenate({"sleipnir://localhost", path}, context.temp_allocator)
}

// Resolve the frontend URL a window loads from the build's ASSET_MODE and the window's route,
// validating the route first (0.4.0 ticket 07). Returns INVALID_WINDOW_ROUTE for a malformed
// route; otherwise the dev-server URL (dev builds) or the embedded sleipnir:// URL (production).
resolve_window_url :: proc(app: ^App, route: string) -> (url: string, err: Maybe(Command_Error)) {
	if verr := validate_route(route); verr != nil {
		return "", verr
	}
	when ASSET_MODE == "dev" {
		return dev_window_url(app.config.dev_url, route), nil
	} else {
		return embedded_window_url(route), nil
	}
}

// Load a secondary window's already-resolved frontend URL (0.4.0 ticket 07). In embedded builds
// it first ensures the shared asset scheme is registered (a no-op after the first window), then
// navigates the window's own WebView. A navigation the seam rejects synchronously becomes
// WINDOW_OPERATION_FAILED. UI-thread-only. The main window uses load_main_window instead (its
// failures are startup Errors, not wire codes).
@(private)
load_window_content :: proc(app: ^App, win: ^Window, url: string) -> Maybe(Command_Error) {
	when ASSET_MODE != "dev" {
		// Register the shared asset scheme via THIS window's view (0.4.0 ticket 17): in a windowless
		// app app.view is nil, so the first later window bootstraps the scheme through its own view;
		// in a normal app this is a no-op (the main window already set app.assets_ready at startup).
		if e := ensure_embedded_assets(app, win.view); e != .None {
			return runtime_error(.WINDOW_OPERATION_FAILED, "the embedded assets could not be prepared")
		}
	}
	if win.view != nil && !webview.navigate(win.view, url) {
		return runtime_error(.WINDOW_OPERATION_FAILED, "the window could not load its frontend route")
	}
	return nil
}

// Wire a registered window into the runtime's control plane (0.4.0 ticket 07): bind its per-window
// RPC bridge (so its invokes are tagged with its id and answered on its own view) and intercept
// its native close (so the window's configured close behavior + the app's lifetime policy — never
// the toolkit — decide what closing does). Used for the implicit main window (register_bridge) and
// every window create_window mints, so both ride one path. UI-thread-only.
@(private)
wire_window :: proc(app: ^App, win: ^Window) {
	bind_window_bridge(app, win)
	if win.view != nil {
		webview.on_close_request(win.view, on_native_close, win.bridge)
	}
	// Install the native file-drop target if the build granted dragDrop.files (0.5.0 ticket 11). A no-op
	// otherwise (deny-by-default) or for a window with no native view. The drag-dest dies with the widget,
	// so there is nothing to unwind when the window closes.
	dragdrop_mount(app, win)
}

// C-convention callback the platform seam fires (on the UI/loop thread) when the user requests
// closing a native window (0.4.0 ticket 07). It re-establishes an Odin context, recovers the
// window's bridge (its app + id), and routes through close_window, so the configured close
// behavior decides — .Hide keeps the window, .Destroy tears it down and may begin application
// exit via the lifetime policy. The native destroy was already vetoed by the seam, so the runtime
// is fully in control here.
@(private)
on_native_close :: proc "c" (arg: rawptr) {
	context = runtime.default_context()
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	bridge := (^Window_Bridge)(arg)
	close_window(bridge.app, bridge.window_id)
}
