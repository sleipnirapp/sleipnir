package sleipnir

// Public entry point of the Sleipnir runtime.
//
// SCAFFOLD: types and signatures are in place; the native behaviour is not yet
// implemented. See SLEIPNIR_POC.md for the milestones that fill these in.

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
	// TODO: native webview handle + event sink.
}

Error :: enum {
	None = 0,
	Webview_Init_Failed,
	Dev_Url_Load_Failed,
	Not_Implemented,
}

// Create an application and initialise the native WebView.
create :: proc(config: Config) -> (app: ^App, err: Error) {
	// TODO: allocate App, initialise the platform WebView, load dev_url or the
	// embedded entry_path depending on build mode.
	return nil, .Not_Implemented
}

// Enter the native event loop. Blocks until the window closes.
run :: proc(app: ^App) {
	// TODO: drive the native WebView run loop.
}
