package dialogs_native

// Shared dialogs seam types (macOS port ticket 01; dialogs capability shipped earlier). The public
// `dialogs` capability hands this package an opaque parent window (the native window handle the webview
// seam exposes as a rawptr) and these plain-data options, and never sees a toolkit type. Defined
// platform-neutrally so the capability builds one request/response shape either backend consumes: the GTK
// GtkFileChooserNative / GtkMessageDialog backend (dialogs_linux.odin) or NSOpenPanel / NSSavePanel /
// NSAlert (dialogs_darwin.odin, ticket 08).

// A file-type filter passed from the capability. `patterns` are glob patterns such as "*.txt" (the
// capability builds them from user extensions); this package stays free of any notion of a bare extension.
Filter :: struct {
	name:     string,
	patterns: []string,
}

// Outcome of a file / save / directory chooser.
//
//   - ok=false     the backend could not present the dialog (nil parent or a toolkit
//                  failure) — the capability maps this to a structured error.
//   - ok=true, accepted=false   a normal user cancel; `path` is empty.
//   - ok=true, accepted=true    `path` holds the selection, heap-cloned with
//                  context.allocator; the CALLER owns it and must delete it.
Result :: struct {
	path:     string,
	accepted: bool,
	ok:       bool,
}

Message_Level :: enum {
	Info,
	Warning,
	Error,
}
