package sleipnir

import "core:fmt"
import webview "../platform/webview"

// Open the native window for `app` via the platform WebView seam and point it at
// the Vite dev server (`config.dev_url`). Returns a structured error (never
// crashes) when the WebView cannot be initialised or the URL is rejected.
//
// Milestone 2 loads the dev URL so the frontend runs with Vite's HMR intact.
// Milestone 6 will choose between this dev URL and the embedded production
// assets; for now the runtime always navigates to dev_url.
create_window :: proc(app: ^App) -> (err: Error) {
	inst, ok := webview.open(app.config.title, app.config.width, app.config.height)
	if !ok {
		fmt.eprintln("[sleipnir] WebView initialisation failed (webview_create returned null)")
		return .Webview_Init_Failed
	}
	app.view = inst

	if app.config.dev_url == "" {
		fmt.eprintln("[sleipnir] no dev_url configured; nothing to load")
		return .Dev_Url_Load_Failed
	}
	if !webview.navigate(inst, app.config.dev_url) {
		fmt.eprintfln("[sleipnir] failed to navigate to dev URL %q", app.config.dev_url)
		return .Dev_Url_Load_Failed
	}
	fmt.printfln("[sleipnir] loading dev URL %q", app.config.dev_url)
	return .None
}
