package sleipnir

import "core:fmt"
import webview "../platform/webview"

// Milestone 1 static page: proves the chain Odin -> platform WebView -> WebKitGTK
// actually renders. Milestone 2 replaces this with navigation to the Vite dev URL.
@(private)
M1_STATIC_HTML ::
	`<!doctype html><html><head><meta charset="utf-8"><title>Sleipnir</title></head>` +
	`<body style="font-family: system-ui, sans-serif; margin: 3rem;">` +
	`<h1>Sleipnir — Milestone 1</h1>` +
	`<p>This static HTML was set from Odin through the native WebKitGTK WebView.</p>` +
	`</body></html>`

// Open the native window for `app` via the platform WebView seam and show the
// Milestone 1 static page. Returns a structured error (never crashes) when the
// WebView cannot be initialised.
create_window :: proc(app: ^App) -> (err: Error) {
	inst, ok := webview.open(app.config.title, app.config.width, app.config.height)
	if !ok {
		fmt.eprintln("[sleipnir] WebView initialisation failed (webview_create returned null)")
		return .Webview_Init_Failed
	}
	app.view = inst
	webview.set_html(inst, M1_STATIC_HTML)
	return .None
}
