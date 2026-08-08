package webview

// Linux file drag-and-drop backend, behind the platform seam (0.5.0 ticket 11, prompt §5/§18/§24).
//
// The mechanism is the spike-05-LOCKED one, proven end-to-end on real hardware (GNOME 50 / Wayland /
// GTK3 / webkit2gtk-4.1): a NATIVE GTK drag-dest installed on the window's `WebKitWebView` widget with
// flags `0`, so the framework — not WebKit's internal HTML5 drop site — owns every drag phase (§5 "no
// page cooperation, drop-into-native only, no drag-source"). ZERO new dependencies: the drag-dest +
// selection + filename APIs ride the same gtk-3 / glib link line the asset scheme already uses; the
// WebView widget is the existing BROWSER_CONTROLLER native handle (bindings.odin).
//
// The recipe inside `drag-data-received` (spike 05): gtk_selection_data_get_uris() → for each URI
// g_filename_from_uri() → a real filesystem path; g_file_test(IS_DIR) → the kind. Only `text/uri-list`
// is a registered target and only `file://` URIs become paths, so any non-file drag (plain text, a bare
// URL) is rejected structurally — a fabricated path never crosses the seam (§5, dragDrop.text deferred).
//
// No GTK/GDK handle crosses the seam (§18): the trampoline receives only the window id string it was
// installed with, the extracted path strings, and a directory flag. The GdkDragContext, GtkSelectionData
// and GtkWidget stay private here. Threading: every drag edge fires on the UI thread (the GMainContext
// owner — spike 05 confirmed with pthread_equal), so the trampoline emits directly with no marshalling.
//
// Coalescing the spurious leave (spike 05, the one real caveat): GTK fires a `drag-leave` immediately
// before every `drag-drop`. Forwarding it verbatim would show the frontend a phantom left→dropped on
// every successful drop. So a `drag-leave` does not emit immediately — it schedules a low-priority idle
// that emits `left`; a following `drag-drop` (dispatched before the loop goes idle) cancels it. The
// result is a clean enter→dropped on a drop and enter→left only when the pointer truly exits. A per-
// window in-drag flag is enough (spike 05). This GTK-timing logic is HITL-confirmed by the Native
// Capability Showcase (ticket 20); the runtime side it drives is headless-tested (runtime/dragdrop_test).
//
// Platform state: the mechanism was runtime-proven by the throwaway spike (spike-05). This in-repo
// integration's on-screen drop is HITL-confirmed by the Showcase, exactly as the tray render was first
// confirmed by the Tray Monitor. Destroying the window destroys the widget and its drag-dest with it, so
// no drop can reach a gone window and the per-window state frees itself on the widget's "destroy" signal.

import "base:runtime"
import "core:c"
import "core:strings"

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

// Per-window drag-dest state. Heap-owned, captured by the four GTK signal closures and the widget's
// "destroy" handler; `window_id` is cloned so it outlives the caller's string. `in_drag` tracks whether a
// drag is currently over the WebView (for the enter edge + leave coalescing); `pending_leave` is the idle
// source id buffering a leave (0 = none), cancelled by a following drop.
@(private)
Drag_Dest :: struct {
	window_id:     cstring,
	entered:       Drag_Edge_Callback,
	left:          Drag_Edge_Callback,
	dropped:       Drag_Dropped_Callback,
	user_data:     rawptr,
	in_drag:       bool,
	pending_leave: c.uint,
}

// A GtkTargetEntry — the drop targets a drag-dest accepts. Only `text/uri-list` is registered, so a
// non-file drag makes gtk_drag_dest_find_target return GDK_NONE and the drop is refused before any data
// transfer (spike 05, the first structural gate).
@(private)
Gtk_Target_Entry :: struct {
	target: cstring,
	flags:  c.uint,
	info:   c.uint,
}

// GdkDragAction GDK_ACTION_COPY (1 << 1) and G_FILE_TEST_IS_DIR (1 << 2). GDK_NONE is the null GdkAtom.
@(private)
GDK_ACTION_COPY :: c.int(2)
@(private)
G_FILE_TEST_IS_DIR :: c.int(4)

// New foreign symbols this file needs. The gobject / glib primitives already declared package-wide
// (g_signal_connect_data, g_object_unref, g_source_remove) are reused directly — foreign procs are
// package-scoped in Odin, so re-declaring them would be a redefinition. Only symbols NOT yet declared
// anywhere in the package appear below. The libraries are re-imported under file-unique names (the tray /
// shortcut backends do the same); every symbol rides the existing gtk-3 / glib link line — ZERO new deps.
foreign import dd_gtk "system:gtk-3"
foreign import dd_glib "system:glib-2.0"

@(default_calling_convention = "c")
foreign dd_gtk {
	gtk_drag_dest_set :: proc(widget: rawptr, flags: c.int, targets: [^]Gtk_Target_Entry, n_targets: c.int, actions: c.int) ---
	gtk_drag_dest_find_target :: proc(widget: rawptr, context_: rawptr, target_list: rawptr) -> rawptr ---
	gtk_drag_get_data :: proc(widget: rawptr, context_: rawptr, target: rawptr, time: c.uint) ---
	gtk_drag_finish :: proc(context_: rawptr, success: c.int, del: c.int, time: c.uint) ---
	gtk_selection_data_get_uris :: proc(selection_data: rawptr) -> [^]cstring ---
	gdk_drag_status :: proc(context_: rawptr, action: c.int, time: c.uint) ---
}

@(default_calling_convention = "c")
foreign dd_glib {
	g_filename_from_uri :: proc(uri: cstring, hostname: ^cstring, error: ^rawptr) -> cstring ---
	g_file_test :: proc(filename: cstring, test: c.int) -> c.int ---
	g_free :: proc(mem: rawptr) ---
	g_strfreev :: proc(str_array: [^]cstring) ---
}

// Install a native file-drop target on `inst`'s WebView for the window identified by `window_id` (spike
// 05). Returns false when the WebView cannot supply its widget handle (the honest DRAG_DROP_UNAVAILABLE
// case the runtime reports). The drag-dest and its per-window state die with the widget when the window is
// destroyed — a "destroy" handler frees the Odin state — so no drop can reach a gone window and nothing
// leaks per window. UI-thread-only (it touches the native widget).
dragdrop_install :: proc(
	inst: Instance,
	window_id: string,
	entered: Drag_Edge_Callback,
	left: Drag_Edge_Callback,
	dropped: Drag_Dropped_Callback,
	user_data: rawptr,
) -> bool {
	widget := webview_get_native_handle(webview_t(inst), BROWSER_CONTROLLER)
	if widget == nil {
		return false
	}
	dest := new(Drag_Dest)
	dest.window_id = strings.clone_to_cstring(window_id)
	dest.entered = entered
	dest.left = left
	dest.dropped = dropped
	dest.user_data = user_data

	// flags=0 → the framework owns every phase (WebKit's HTML5 drop site bypassed, §5). One target,
	// COPY action.
	targets := [1]Gtk_Target_Entry{{target = temp_cstring("text/uri-list"), flags = 0, info = 0}}
	gtk_drag_dest_set(widget, 0, &targets[0], 1, GDK_ACTION_COPY)

	dd_connect(widget, "drag-motion", on_drag_motion, dest)
	dd_connect(widget, "drag-leave", on_drag_leave, dest)
	dd_connect(widget, "drag-drop", on_drag_drop, dest)
	dd_connect(widget, "drag-data-received", on_drag_data_received, dest)
	// Free the per-window state when the widget is destroyed (the window closed) — the single
	// deterministic release path for the drag-dest (AGENTS.md), needing no shutdown hook (spike 05).
	dd_connect(widget, "destroy", on_dest_destroy, dest)
	return true
}

// Connect a GTK signal handler on `widget`, sharing `data` across the closure boundary. The package's
// g_signal_connect_data is typed for the delete-event handler; the drag handlers have different C
// signatures but are all plain C function pointers, so they are transmuted to the shared callback type at
// the ABI boundary (the C side invokes each with its real argument list regardless of the Odin type).
@(private = "file")
dd_connect :: proc(widget: rawptr, signal: cstring, handler: $T, data: rawptr) {
	g_signal_connect_data(widget, signal, transmute(Delete_Event_Callback)handler, data, nil, 0)
}

// drag-motion: `gboolean (GtkWidget*, GdkDragContext*, gint, gint, guint, gpointer)`. GTK fires it
// continuously while the pointer is over the dest; the first one is the `enter` edge. We answer
// gdk_drag_status(COPY) so the copy cursor shows a drop is allowed, and cancel any buffered leave (a
// re-enter). Returns TRUE to keep the drag alive.
@(private)
on_drag_motion :: proc "c" (widget: rawptr, context_: rawptr, x: c.int, y: c.int, time: c.uint, user_data: rawptr) -> c.int {
	dest := (^Drag_Dest)(user_data)
	if dest == nil {
		return 0
	}
	cancel_pending_leave(dest)
	if !dest.in_drag {
		dest.in_drag = true
		if dest.entered != nil {
			dest.entered(dest.window_id, dest.user_data)
		}
	}
	gdk_drag_status(context_, GDK_ACTION_COPY, time)
	return 1
}

// drag-leave: `void (GtkWidget*, GdkDragContext*, guint, gpointer)`. Do NOT emit `left` here — GTK fires
// a spurious leave immediately before every drop (spike 05). Buffer it on a low-priority idle that a
// following drop cancels; a real exit (no drop) lets the idle run and emit the clean `left`.
@(private)
on_drag_leave :: proc "c" (widget: rawptr, context_: rawptr, time: c.uint, user_data: rawptr) {
	dest := (^Drag_Dest)(user_data)
	if dest == nil || dest.pending_leave != 0 {
		return
	}
	dest.pending_leave = g_idle_add(flush_leave, dest)
}

// drag-drop: `gboolean (GtkWidget*, GdkDragContext*, gint, gint, guint, gpointer)`. The pointer released
// over the dest. Cancel the buffered leave, then pull the data: with flags=0 we must explicitly request
// the uri-list target, which drives drag-data-received. A drag with no supported target (GDK_NONE) is
// refused before any transfer (spike 05, first structural gate). Returning TRUE claims the drop.
@(private)
on_drag_drop :: proc "c" (widget: rawptr, context_: rawptr, x: c.int, y: c.int, time: c.uint, user_data: rawptr) -> c.int {
	dest := (^Drag_Dest)(user_data)
	if dest == nil {
		return 0
	}
	cancel_pending_leave(dest)
	target := gtk_drag_dest_find_target(widget, context_, nil)
	if target == nil {
		gtk_drag_finish(context_, 0, 0, time)
		dest.in_drag = false
		return 0
	}
	gtk_drag_get_data(widget, context_, target, time)
	return 1
}

// drag-data-received: `void (GtkWidget*, GdkDragContext*, gint, gint, GtkSelectionData*, guint, guint,
// gpointer)`. The drop payload. Parse the uri-list, resolve each file:// URI to a path (non-file URIs are
// skipped, never fabricated — spike 05, second structural gate), and hand the paths to the runtime, which
// mints the fs_auth grants and emits the typed event. Finish the drag as accepted iff any path resolved.
@(private)
on_drag_data_received :: proc "c" (
	widget: rawptr,
	context_: rawptr,
	x: c.int,
	y: c.int,
	selection_data: rawptr,
	info: c.uint,
	time: c.uint,
	user_data: rawptr,
) {
	dest := (^Drag_Dest)(user_data)
	if dest == nil {
		return
	}
	cancel_pending_leave(dest)
	dest.in_drag = false

	uris := gtk_selection_data_get_uris(selection_data)
	if uris == nil {
		gtk_drag_finish(context_, 0, 0, time)
		return
	}
	// Resolve file:// URIs into a fixed buffer of dropped items. A drop delivering more than the buffer
	// holds is truncated (extremely unlikely for a hand drag); the accepted count is what the runtime
	// sees. The path cstrings are owned by g_filename_from_uri and freed after the callback returns.
	buf: [MAX_DROP_FILES]Drag_Dropped_File
	owned: [MAX_DROP_FILES]cstring
	n := 0
	for i := 0; uris[i] != nil && n < MAX_DROP_FILES; i += 1 {
		err: rawptr
		path := g_filename_from_uri(uris[i], nil, &err)
		if path == nil {
			if err != nil {g_error_free(err)}
			continue // a non-file:// URI (text, http) — skipped, never turned into a path
		}
		owned[n] = path
		buf[n] = Drag_Dropped_File{path = path, is_dir = g_file_test(path, G_FILE_TEST_IS_DIR)}
		n += 1
	}
	if n > 0 && dest.dropped != nil {
		dest.dropped(dest.window_id, &buf[0], c.int(n), x, y, dest.user_data)
	}
	for i in 0 ..< n {
		g_free(rawptr(owned[i]))
	}
	g_strfreev(uris)
	gtk_drag_finish(context_, n > 0 ? 1 : 0, 0, time)
}

// The idle handler buffering a leave (GSourceFunc: `gboolean (gpointer)`). Runs only when a drop did NOT
// cancel it — a real pointer exit — so it emits the clean `left` edge. Returns G_SOURCE_REMOVE (0) so the
// one-shot source drops itself.
@(private)
flush_leave :: proc "c" (user_data: rawptr) -> c.int {
	dest := (^Drag_Dest)(user_data)
	if dest == nil {
		return 0
	}
	dest.pending_leave = 0
	if dest.in_drag {
		dest.in_drag = false
		if dest.left != nil {
			dest.left(dest.window_id, dest.user_data)
		}
	}
	return 0 // G_SOURCE_REMOVE
}

// Cancel a buffered leave, if any (a re-enter or a drop arrived first). Idempotent.
@(private = "file")
cancel_pending_leave :: proc "c" (dest: ^Drag_Dest) {
	if dest.pending_leave != 0 {
		g_source_remove(dest.pending_leave)
		dest.pending_leave = 0
	}
}

// The widget "destroy" handler (`void (GtkWidget*, gpointer)`): the window closed, so the drag-dest is
// gone with the widget — free the per-window Odin state. Cancels any buffered leave first so no idle fires
// against freed memory.
@(private)
on_dest_destroy :: proc "c" (widget: rawptr, user_data: rawptr) {
	context = runtime.default_context() // the destroy signal has no Odin context; delete/free need one
	dest := (^Drag_Dest)(user_data)
	if dest == nil {
		return
	}
	cancel_pending_leave(dest)
	delete(dest.window_id)
	free(dest)
}

// The largest single drop this backend surfaces at once. A generous ceiling for a hand drag; a drop with
// more items is truncated to this many rather than growing an unbounded buffer inside a C callback
// (AGENTS.md smaller/more-explicit; no silent behaviour beyond the documented cap).
@(private)
MAX_DROP_FILES :: 256
