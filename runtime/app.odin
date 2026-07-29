package sleipnir

import webview "../platform/webview"

// Public entry point of the Sleipnir runtime.
//
// Milestone 1 opens a native window and shows a static HTML string. `dev_url`
// and `entry_path` are part of the stable Config surface but are not consumed
// yet (Milestone 2 loads dev_url; Milestone 6 the embedded entry_path).

Config :: struct {
	title:      string,
	width:      int,
	height:     int,
	dev_url:    string,
	entry_path: string,
}

App :: struct {
	config:   Config,
	commands: map[string]Command_Proc,
	view:     webview.Instance,
	// TODO: event sink (Milestone 4).
}

Error :: enum {
	None = 0,
	Webview_Init_Failed,
	Dev_Url_Load_Failed,
	Not_Implemented,
}

// Create an application and initialise the native WebView. Returns a structured
// error instead of crashing when the window cannot be created.
create :: proc(config: Config) -> (app: ^App, err: Error) {
	app = new(App)
	app.config = config
	if e := create_window(app); e != .None {
		free(app)
		return nil, e
	}
	return app, .None
}

// Enter the native event loop. Blocks until the window closes, then tears the
// native WebView down.
run :: proc(app: ^App) {
	webview.run(app.view)
	webview.destroy(app.view)
	free(app)
}
