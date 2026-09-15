package webview

// Darwin file drag-and-drop backend — honest-unavailable stub (0.5.0 macOS port, ticket 01 prefactor).
// Satisfies the dragdrop_install seam that dragdrop_linux.odin implements with a GTK drag-dest, so the
// runtime compiles and links on macOS while the drag-drop capability degrades honestly (its
// Platform_Support.macos stays below .Tested). Ticket 10 replaces this by making the WKWebView content
// view an NSDraggingDestination and flips the capability to tested.

// Install a native file-drop target on `inst`'s WebView. No-op stub on macOS: returns false so the
// runtime records that no native drag-dest was installed (the honest DRAG_DROP_UNAVAILABLE case).
dragdrop_install :: proc(
	inst: Instance,
	window_id: string,
	entered: Drag_Edge_Callback,
	left: Drag_Edge_Callback,
	dropped: Drag_Dropped_Callback,
	user_data: rawptr,
) -> bool {
	return false
}
