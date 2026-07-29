package sleipnir

import "core:fmt"
import "core:strings"
import webview "../platform/webview"

// Open the native window for `app` via the platform WebView seam and load the
// frontend from wherever `config.asset_mode` points — the Vite dev server (`.Dev`)
// or the compiled-in production assets over the sleipnir:// scheme (`.Embedded`).
// Returns a structured error (never crashes) when the WebView cannot be
// initialised or the frontend cannot be loaded.
create_window :: proc(app: ^App) -> (err: Error) {
	inst, ok := webview.open(app.config.title, app.config.width, app.config.height)
	if !ok {
		fmt.eprintln("[sleipnir] WebView initialisation failed (webview_create returned null)")
		return .Webview_Init_Failed
	}
	app.view = inst

	switch app.config.asset_mode {
	case .Embedded:
		return load_embedded(app)
	case .Dev:
		return load_dev(app)
	}
	return .None
}

// Serve the embedded production assets: register the sleipnir:// scheme (backed by
// the runtime's asset resolver) and navigate to `entry_path` under it. No dev
// server, no Node.js — bytes come from the compiled-in table.
@(private)
load_embedded :: proc(app: ^App) -> Error {
	if !webview.register_asset_scheme(app.view, resolve_asset, nil) {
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
