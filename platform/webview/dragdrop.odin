package webview

// Shared file drag-and-drop seam types (0.5.0 ticket 11; macOS port ticket 01). Only these plain values
// cross the seam (§18): the resolved filesystem paths, a directory flag, and the window id echoed back —
// never a GTK/Cocoa handle. Defined platform-neutrally so the runtime drives one drag-drop contract that
// either backend implements: the GTK drag-dest (dragdrop_linux.odin) or an NSDraggingDestination on the
// WKWebView content view (dragdrop_darwin.odin, ticket 10).

import "core:c"

// One dropped item as it crosses the seam (§18): the real filesystem `path` (a file:// URI resolved to a
// path) and whether it is a directory (so the runtime scopes a directory grant vs a file grant). The
// basename is derived runtime-side, so no extra string crosses here.
Drag_Dropped_File :: struct {
	path:   cstring,
	is_dir: c.int,
}

// The runtime callback fired (on the UI thread) for a bare drag edge — enter or leave. `window_id` is the
// id the runtime installed this drag-dest with (echoed back so the runtime targets the right window); it
// only emits the typed event (§18 — no arbitrary native hop).
Drag_Edge_Callback :: proc "c" (window_id: cstring, user_data: rawptr)

// The runtime callback fired (on the UI thread) for a completed drop. `files` points at `count` dropped
// items; `x`/`y` are the drop coordinates in the widget. The runtime mints the fs_auth grants and emits
// the typed FilesDropped event; this seam never touches the auth store.
Drag_Dropped_Callback :: proc "c" (window_id: cstring, files: [^]Drag_Dropped_File, count: c.int, x: c.int, y: c.int, user_data: rawptr)
