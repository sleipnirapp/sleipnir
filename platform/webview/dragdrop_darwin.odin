package webview

// Darwin file drag-and-drop backend (0.5.0 macOS port, ticket 10). Implements the dragdrop_install seam —
// the same contract dragdrop_linux.odin drives over a GTK drag-dest — against Cocoa's dragging-destination
// protocol on the WKWebView, replacing the ticket-01 honest-unavailable stub and flipping drag-drop to
// tested on macOS.
//
// Mechanism (§5 "drop-into-native only, no page cooperation, no drag-source"): the WKWebView the vendored
// backend creates (BROWSER_CONTROLLER) fills the window's content view and sits on top, so it is the view
// under the pointer during a drag. WKWebView already implements the dragging-destination methods for the
// page's own HTML5 drop site, which §5 explicitly does NOT want — so this backend REPLACES that behaviour
// per instance: it registers a runtime subclass of the view's class overriding draggingEntered:/
// draggingUpdated:/draggingExited:/performDragOperation:, re-points the instance at it with object_setClass
// (the technique KVO itself uses — per-instance, so Apple's WKWebView class is never mutated globally), and
// registers the instance for the file-URL dragged type only. A non-file drag then matches no registered
// type and never reaches the view — the same structural gate the GTK side gets from a uri-list-only target
// (§5, dragDrop.text deferred).
//
// Unlike GTK — which fires a spurious drag-leave immediately before every drop, forcing the Linux backend
// to coalesce it — Cocoa delivers EITHER draggingExited: (a real exit) OR performDragOperation: (a drop),
// never both, so the enter→dropped / enter→left sequence is clean with no buffering.
//
// No AppKit type crosses the seam (§18): the overrides receive only the NSDraggingInfo, resolve the drop
// to plain path strings + a directory flag, and hand those to the runtime trampolines, which mint the
// fs_auth grants and emit the typed events. Threading: every dragging message runs on the UI thread (the
// only thread that drives the view), so the trampolines are invoked directly and the dest registry — keyed
// on the view pointer, like the close-binding registry — needs no lock.
//
// Lifetime: the per-window Drag_Dest_Darwin is heap-owned and referenced from the registry for the life of
// the window's view. macOS gives no per-view "destroyed" signal (the GTK side frees on the widget's
// "destroy"), and the runtime deliberately adds NO drag-drop shutdown hook (the drag-dest is meant to die
// with its window). For the typical single-window app that is one small record reclaimed by the OS at exit;
// a re-install for the same view replaces and frees the prior record, so repeated installs never accumulate.

import NS "core:sys/darwin/Foundation"
import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"

// Minimal objc_send stand-ins (Odin's Foundation binds neither NSView nor NSDraggingInfo). The @(objc_class)
// attribute lets each type name a receiver for intrinsics.objc_send; dispatch is dynamic, so the real class
// behind the pointer (our subclass for the view, an AppKit NSDraggingInfo impl for the sender) answers.
@(private)
@(objc_class = "NSView")
Drop_View :: struct {
	using _: NS.Object,
}

@(private)
@(objc_class = "NSObject")
Dragging_Info :: struct {
	using _: NS.Object,
}

// The largest single drop this backend surfaces at once, matching the GTK backend's ceiling (a generous
// cap for a hand drag; a larger drop is truncated rather than growing an unbounded buffer in a C callback).
// Defined here because dragdrop_linux.odin — where the Linux copy lives — does not compile on Darwin.
@(private)
MAX_DROP_FILES :: 256

// NSDragOperation bits (AppKit): None refuses the drag, Copy shows the copy cursor and accepts it.
@(private)
NS_DRAG_OPERATION_NONE :: NS.UInteger(0)
@(private)
NS_DRAG_OPERATION_COPY :: NS.UInteger(1)

// The UTI for a file reference on the pasteboard (NSPasteboardTypeFileURL). Registering only this type is
// the first structural gate: a non-file drag matches nothing and never reaches the view (§5).
@(private)
PASTEBOARD_TYPE_FILE_URL :: "public.file-url"

// Per-window drag-dest state, mirroring the GTK Drag_Dest. Heap-owned, referenced from drag_dests for the
// life of the view; `window_id` is cloned so it outlives the caller. No coalescing state is needed on Cocoa
// (no spurious leave), and the view pointer is the registry key rather than a stored field.
@(private)
Drag_Dest_Darwin :: struct {
	window_id: cstring,
	entered:   Drag_Edge_Callback,
	left:      Drag_Edge_Callback,
	dropped:   Drag_Dropped_Callback,
	user_data: rawptr,
}

// view (WKWebView*) → its drag-dest. Lazily created; UI-thread-only, so unlocked (like close_bindings).
@(private)
drag_dests: map[rawptr]^Drag_Dest_Darwin

// The runtime subclass overriding the dragging-destination methods, registered once and shared by every
// window's view (each is re-pointed at it with object_setClass). nil until the first install.
@(private)
drop_subclass: NS.Class

// Install a native file-drop target on `inst`'s WebView for `window_id` (ticket 10). Resolves the WKWebView
// (BROWSER_CONTROLLER), re-points it at the drag-handling subclass, registers it for file-URL drags, and
// records the per-window callbacks. Returns false when the WebView cannot supply its view handle (the
// honest DRAG_DROP_UNAVAILABLE case the runtime reports). UI-thread-only.
dragdrop_install :: proc(
	inst: Instance,
	window_id: string,
	entered: Drag_Edge_Callback,
	left: Drag_Edge_Callback,
	dropped: Drag_Dropped_Callback,
	user_data: rawptr,
) -> bool {
	view := webview_get_native_handle(webview_t(inst), BROWSER_CONTROLLER)
	if view == nil {
		return false
	}
	if !ensure_drop_subclass(NS.id(view)) {
		return false
	}

	if drag_dests == nil {
		drag_dests = make(map[rawptr]^Drag_Dest_Darwin)
	}
	// Replace any prior dest for this view so a re-install never leaks the previous record.
	if old, ok := drag_dests[view]; ok {
		delete(old.window_id)
		free(old)
	}
	dest := new(Drag_Dest_Darwin)
	dest.window_id = strings.clone_to_cstring(window_id)
	dest.entered = entered
	dest.left = left
	dest.dropped = dropped
	dest.user_data = user_data
	drag_dests[view] = dest

	// Point the instance at our subclass (per-instance override; the global class is untouched) and accept
	// only file-URL drags.
	NS.object_setClass(NS.id(view), drop_subclass)
	objs := [1]^NS.Object{(^NS.Object)(NS.AT(PASTEBOARD_TYPE_FILE_URL))}
	types := NS.Array_alloc()
	types = NS.Array_initWithObjects(types, &objs[0], 1)
	defer intrinsics.objc_send(nil, types, "release")
	intrinsics.objc_send(nil, (^Drop_View)(view), "registerForDraggedTypes:", types)
	return true
}

// Free every window's drag-dest and clear the registry — the deterministic release path for the macOS
// drag-drop backend (AGENTS.md: every native resource has a deterministic release, no reliance on process
// exit). Called from the runtime shutdown sequence after the windows are destroyed, so no drop can fire
// against a freed dest. The re-pointed WKWebView class (drop_subclass) is a process-lifetime registration,
// like the shared close delegate, and is not disposed. UI-thread-only. Idempotent (a no-op once cleared).
dragdrop_teardown :: proc() {
	for _, dest in drag_dests {
		delete(dest.window_id)
		free(dest)
	}
	delete(drag_dests)
	drag_dests = nil
}

// Register the drag-handling subclass once, deriving it from the WebView instance's own class so every
// inherited behaviour (rendering, the page bridge) is preserved and only the dragging-destination methods
// are overridden. Returns false if the class pair could not be created.
@(private)
ensure_drop_subclass :: proc(view: NS.id) -> bool {
	if drop_subclass != nil {
		return true
	}
	// Reuse the class if it was already registered (mirrors the other ensure-class seams).
	if existing := NS.objc_lookUpClass("SleipnirDropWebView"); existing != nil {
		drop_subclass = existing
		return true
	}
	super := NS.object_getClass(view)
	if super == nil {
		return false
	}
	cls := NS.objc_allocateClassPair(super, "SleipnirDropWebView", 0)
	if cls == nil {
		return false
	}
	// NSUInteger return ("Q" on the 64-bit macOS targets Sleipnir builds); "B" is BOOL, "v" void.
	NS.class_addMethod(cls, NS.sel_registerName("draggingEntered:"), auto_cast on_dragging_entered, "Q@:@")
	NS.class_addMethod(cls, NS.sel_registerName("draggingUpdated:"), auto_cast on_dragging_updated, "Q@:@")
	NS.class_addMethod(cls, NS.sel_registerName("draggingExited:"), auto_cast on_dragging_exited, "v@:@")
	NS.class_addMethod(cls, NS.sel_registerName("performDragOperation:"), auto_cast on_perform_drag, "B@:@")
	NS.objc_registerClassPair(cls)
	drop_subclass = cls
	return true
}

// draggingEntered: — the drag reached the view. Emit the entered edge and answer Copy so the copy cursor
// shows the drop is allowed. Runs on the UI thread.
@(private)
on_dragging_entered :: proc "c" (self: NS.id, cmd: NS.SEL, sender: NS.id) -> NS.UInteger {
	context = runtime.default_context()
	dest := drag_dests[rawptr(self)]
	if dest == nil {
		return NS_DRAG_OPERATION_NONE
	}
	if dest.entered != nil {
		dest.entered(dest.window_id, dest.user_data)
	}
	return NS_DRAG_OPERATION_COPY
}

// draggingUpdated: — fired continuously while the drag is over the view. No edge to emit (entered already
// did); just keep answering Copy so the drop stays allowed.
@(private)
on_dragging_updated :: proc "c" (self: NS.id, cmd: NS.SEL, sender: NS.id) -> NS.UInteger {
	if drag_dests[rawptr(self)] == nil {
		return NS_DRAG_OPERATION_NONE
	}
	return NS_DRAG_OPERATION_COPY
}

// draggingExited: — the pointer left the view WITHOUT dropping (Cocoa never pairs this with a drop, unlike
// GTK). Emit the clean left edge.
@(private)
on_dragging_exited :: proc "c" (self: NS.id, cmd: NS.SEL, sender: NS.id) {
	context = runtime.default_context()
	dest := drag_dests[rawptr(self)]
	if dest == nil {
		return
	}
	if dest.left != nil {
		dest.left(dest.window_id, dest.user_data)
	}
}

// performDragOperation: — the drop happened over the view. Read the file URLs off the dragging pasteboard,
// resolve each to a real path (only file URLs — a fabricated path never crosses the seam), and hand them to
// the runtime, which mints the grants and emits the typed FilesDropped event. Returns YES iff any path
// resolved. Runs on the UI thread.
@(private)
on_perform_drag :: proc "c" (self: NS.id, cmd: NS.SEL, sender: NS.id) -> NS.BOOL {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	dest := drag_dests[rawptr(self)]
	if dest == nil {
		return false
	}
	di := (^Dragging_Info)(sender)
	pb := intrinsics.objc_send(^NS.Pasteboard, di, "draggingPasteboard")
	if pb == nil {
		return false
	}
	// [pb readObjectsForClasses:@[NSURL.class] options:nil] — the modern file-drop read. options nil returns
	// every URL; we keep only file URLs (isFileURL), so a non-file item is skipped, never turned into a path.
	url_class := NS.objc_lookUpClass("NSURL")
	if url_class == nil {
		return false
	}
	class_objs := [1]^NS.Object{(^NS.Object)(rawptr(url_class))}
	classes := NS.Array_alloc()
	classes = NS.Array_initWithObjects(classes, &class_objs[0], 1)
	defer intrinsics.objc_send(nil, classes, "release")
	urls := intrinsics.objc_send(^NS.Array, pb, "readObjectsForClasses:options:", classes, NS.id(nil))
	if urls == nil {
		return false
	}
	n_urls := int(NS.Array_count(urls))

	// The drop point in view coordinates (best-effort; the grant does not depend on it).
	loc := intrinsics.objc_send(NS.Point, di, "draggingLocation")
	vp := intrinsics.objc_send(NS.Point, (^Drop_View)(self), "convertPoint:fromView:", loc, NS.id(nil))

	// The dropped items. Each path is cloned into the temp allocator (freed by the deferred free_all), so it
	// outlives this loop and stays valid for the dest.dropped call, then is reclaimed on return.
	buf: [MAX_DROP_FILES]Drag_Dropped_File
	n := 0
	for i := 0; i < n_urls && n < MAX_DROP_FILES; i += 1 {
		url := NS.Array_objectAs(urls, NS.UInteger(i), ^NS.URL)
		if url == nil || !bool(intrinsics.objc_send(NS.BOOL, url, "isFileURL")) {
			continue
		}
		path := string(NS.URL_fileSystemRepresentation(url))
		if path == "" {
			continue
		}
		buf[n] = Drag_Dropped_File {
			path   = strings.clone_to_cstring(path, context.temp_allocator),
			is_dir = os.is_dir(path) ? 1 : 0,
		}
		n += 1
	}
	if n > 0 && dest.dropped != nil {
		dest.dropped(dest.window_id, &buf[0], c.int(n), c.int(vp.x), c.int(vp.y), dest.user_data)
	}
	return NS.BOOL(n > 0)
}
