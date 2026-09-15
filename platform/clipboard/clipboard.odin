package clipboard_native

// Shared clipboard seam type (macOS port ticket 01; clipboard capability shipped earlier). The public
// `clipboard` capability hands this package the opaque parent window handle and plain strings, and never
// sees a toolkit type. Read_Result is defined platform-neutrally so the capability reads one result shape
// either backend produces: the GTK/GDK clipboard (clipboard_linux.odin) or NSPasteboard
// (clipboard_darwin.odin, ticket 07).

// Outcome of read_text.
//
//   - ok=false                    the backend could not reach the clipboard (nil
//                                 window or no clipboard object) — the capability
//                                 maps this to a structured error.
//   - ok=true, text=""            the clipboard holds no text (empty, or a
//                                 non-text selection) — a normal empty read.
//   - ok=true, text=<non-empty>   `text` is the clipboard contents, heap-cloned
//                                 with context.allocator; the CALLER owns it and
//                                 must delete it.
Read_Result :: struct {
	text: string,
	ok:   bool,
}
