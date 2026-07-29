package sleipnir

import webview "../platform/webview"

// Public entry point of the Sleipnir runtime.
//
// `asset_mode` chooses where the window loads its frontend from: `.Dev` points at
// the Vite dev server (`dev_url`, with HMR); `.Embedded` serves the compiled-in
// production assets over the sleipnir:// scheme, starting at `entry_path`.

// Where the window loads its frontend from. The zero value is `.Dev` so a Config
// built without setting it defaults to the dev server (and fails loudly if none
// is configured) rather than silently expecting embedded assets.
Asset_Mode :: enum {
	Dev      = 0,
	Embedded,
}

Config :: struct {
	title:      string,
	width:      int,
	height:     int,
	dev_url:    string,
	entry_path: string,
	asset_mode: Asset_Mode,
}

App :: struct {
	config:   Config,
	commands: map[string]Command_Proc,
	view:     webview.Instance,
}

Error :: enum {
	None = 0,
	Webview_Init_Failed,
	Dev_Url_Load_Failed,
	Asset_Scheme_Failed,
	Asset_Load_Failed,
	Not_Implemented,
}

// Create an application and initialise the native WebView. Returns a structured
// error instead of crashing when the window cannot be created.
create :: proc(config: Config) -> (app: ^App, err: Error) {
	app = new(App)
	app.config = config
	app.commands = make(map[string]Command_Proc)
	if e := create_window(app); e != .None {
		delete(app.commands)
		free(app)
		return nil, e
	}
	// Bind the JS↔Odin bridge before the event loop starts, so its glue is in
	// place for the first page load (ticket 03 transport).
	register_bridge(app)
	return app, .None
}

// Enter the native event loop. Blocks until the window closes, then tears the
// native WebView down.
//
// `app` is intentionally not freed here: run() returns control to the caller,
// which may still hold references — e.g. the hello example's counter:tick timer
// thread emits through `app`. The process exits immediately afterwards, so the
// OS reclaims it; freeing here would dangle those references.
run :: proc(app: ^App) {
	webview.run(app.view)
	webview.destroy(app.view)
}
