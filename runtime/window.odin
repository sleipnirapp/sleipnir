package sleipnir

import "core:fmt"
import "core:strings"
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

// Open the native window for `app` via the platform WebView seam and load the
// frontend from wherever this build's ASSET_MODE points — the Vite dev server
// ("dev") or the compiled-in production assets over the sleipnir:// scheme
// (anything else). Returns a structured error (never crashes) when the WebView
// cannot be initialised or the frontend cannot be loaded.
create_window :: proc(app: ^App) -> (err: Error) {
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

	when ASSET_MODE == "dev" {
		return load_dev(app)
	} else {
		return load_embedded(app)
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
		clipboard_read = g.clipboard_read,
		clipboard_write = g.clipboard_write,
		fs_read = g.fs_read,
		fs_write = g.fs_write,
	}
}

// Change the native window title of an open app. UI-thread-only (it touches the
// native WebView, which is not thread-safe).
set_title :: proc(app: ^App, title: string) {
	webview.set_title(app.view, title)
}

// Resize the native window, honouring the app's `resizable` config (a fixed window
// stays fixed at the new size). UI-thread-only.
set_size :: proc(app: ^App, width, height: int) {
	webview.set_size(app.view, width, height, app.config.resizable)
}

// Serve the embedded production assets: parse the compiled-in `.slpassets` archive,
// register the sleipnir:// scheme (backed by the runtime's asset resolver over that
// archive) and navigate to `entry_path` under it. No dev server, no Node.js — bytes
// come from the single embedded archive. The parsed archive is owned by the ^App and
// handed to the scheme handler as its resolver arg; free_app_memory releases it.
@(private)
load_embedded :: proc(app: ^App) -> Error {
	arc, derr := archive.decode(generated.ARCHIVE, app.allocator)
	if derr != .None {
		fmt.eprintfln("[sleipnir] embedded asset archive is invalid: %v", derr)
		return .Asset_Archive_Invalid
	}
	app.assets = arc

	if !webview.register_asset_scheme(app.view, resolve_asset, &app.assets) {
		fmt.eprintln("[sleipnir] failed to register the sleipnir:// asset scheme")
		return .Asset_Scheme_Failed
	}

	entry := app.config.entry_path
	if entry == "" {
		entry = "/index.html"
	}
	url := strings.concatenate({"sleipnir://localhost", entry}, context.temp_allocator)
	if !webview.navigate(app.view, url) {
		fmt.eprintfln("[sleipnir] failed to navigate to embedded entry %q", url)
		return .Asset_Load_Failed
	}
	fmt.printfln("[sleipnir] asset mode: embedded (%s)", url)
	return .None
}

// Point the window at the Vite dev server so the frontend runs with HMR intact.
@(private)
load_dev :: proc(app: ^App) -> Error {
	if app.config.dev_url == "" {
		fmt.eprintln("[sleipnir] no dev_url configured; nothing to load")
		return .Dev_Url_Load_Failed
	}
	if !webview.navigate(app.view, app.config.dev_url) {
		fmt.eprintfln("[sleipnir] failed to navigate to dev URL %q", app.config.dev_url)
		return .Dev_Url_Load_Failed
	}
	fmt.printfln("[sleipnir] asset mode: dev (%s)", app.config.dev_url)
	return .None
}
