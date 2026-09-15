package webview

// Darwin / Cocoa + WKWebView backend for the native window, behind the platform seam (0.5.0 macOS port,
// ticket 03). The cross-platform half of the seam (open / navigate / bind / eval / run / destroy, on the
// webview C API) is in bindings.odin and already works on Cocoa; this file implements the platform half —
// the window controls, native close interception and window placement — against the NSWindow the webview
// hands back through webview_get_native_handle(UI_WINDOW).
//
// Binding approach (the pattern later capability tickets reuse — documented in docs/research/macos-port.md
// and docs/platform-support.md): Odin ships a rich AppKit surface in `core:sys/darwin/Foundation` (the
// `NS` alias below) — NSWindow, NSApplication, NSMenu, NSPasteboard, NSOpenPanel, plus the Objective-C
// runtime primitives (objc_allocateClassPair / class_addMethod / a WindowDelegate builder) — and Odin has
// first-class Objective-C interop via `intrinsics.objc_send`. So the seam calls the bound `NS.Window_*`
// procedures where they exist and drops to `intrinsics.objc_send(Ret, obj, "selector:", args…)` for the
// few methods Odin has not bound (miniaturize:/zoom:/setContentSize:/…), mirroring how the Linux side
// hand-binds the GTK symbols it needs. Importing the NS package also links Foundation + Cocoa (its
// `@(require) foreign import "system:Cocoa.framework"`), which the build already passes. No AppKit type
// crosses the seam — the runtime only ever hands us an opaque Instance.
//
// Threading: every procedure here is UI-thread-only, like the GTK side — it touches the NSWindow, which
// (like the WebView) must be driven from the main thread. The close-binding registry below is touched
// only on that thread, so it needs no lock (the runtime's own window registry is the mutex-guarded one).

import NS "core:sys/darwin/Foundation"
import "base:intrinsics"

// The NSWindow behind an Instance, or nil when the WebView cannot supply it (its handle is UI_WINDOW —
// the top-level window, an NSWindow* on the Cocoa backend, per bindings.odin).
@(private)
ns_window :: proc(inst: Instance) -> ^NS.Window {
	return (^NS.Window)(webview_get_native_handle(webview_t(inst), UI_WINDOW))
}

// --- window controls (0.5.0 ticket 03) ---------------------------------------
//
// Each mirrors the GTK body in bindings_linux.odin: resolve the native window (ok=false when it is
// unavailable, so the runtime surfaces WINDOW_OPERATION_FAILED), then drive the NSWindow.

// Map the native window onto the screen and make it active — the counterpart of GTK's gtk_widget_show.
// makeKeyAndOrderFront: restores a previously ordered-out window without disturbing its WebView state.
show :: proc(inst: Instance) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	NS.Window_makeKeyAndOrderFront(w, nil)
	return true
}

// Order the native window off-screen (GTK gtk_widget_hide). The window stays alive — its WebView and
// frontend state are untouched — merely not shown; show re-orders it front.
hide :: proc(inst: Instance) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	NS.Window_orderOut(w, nil)
	return true
}

// Raise the native window and give it keyboard focus (GTK gtk_window_present).
focus :: proc(inst: Instance) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	NS.Window_makeKeyAndOrderFront(w, nil)
	return true
}

// Minimise the native window into the Dock (GTK gtk_window_iconify → NSWindow miniaturize:).
iconify :: proc(inst: Instance) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	intrinsics.objc_send(nil, w, "miniaturize:", NS.id(nil))
	return true
}

// Restore a minimised window from the Dock (GTK gtk_window_deiconify → NSWindow deminiaturize:). A no-op
// on a window that is not miniaturised.
deiconify :: proc(inst: Instance) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	intrinsics.objc_send(nil, w, "deminiaturize:", NS.id(nil))
	return true
}

// Maximise (zoom) the native window (GTK gtk_window_maximize). NSWindow zoom: TOGGLES, so it is only sent
// when the window is not already zoomed — making maximize idempotent, matching the GTK contract.
maximize :: proc(inst: Instance) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	if !intrinsics.objc_send(NS.BOOL, w, "isZoomed") {
		intrinsics.objc_send(nil, w, "zoom:", NS.id(nil))
	}
	return true
}

// Un-maximise the native window (GTK gtk_window_unmaximize). zoom: only when currently zoomed, so this is
// a no-op on a normal window — the idempotent counterpart of maximize.
unmaximize :: proc(inst: Instance) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	if intrinsics.objc_send(NS.BOOL, w, "isZoomed") {
		intrinsics.objc_send(nil, w, "zoom:", NS.id(nil))
	}
	return true
}

// Resize the native window's content area to width×height logical points (GTK gtk_window_resize).
// setContentSize: changes only the size, leaving resizability as set_resizable last left it.
resize :: proc(inst: Instance, width, height: int) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	intrinsics.objc_send(nil, w, "setContentSize:", NS.Size{width = NS.Float(width), height = NS.Float(height)})
	return true
}

// Read the native window's current content size in logical points (GTK gtk_window_get_size).
// contentLayoutRect is the content area excluding the title bar — the region the frontend renders into,
// matching the size the runtime configured.
get_size :: proc(inst: Instance) -> (width, height: int, ok: bool) {
	w := ns_window(inst)
	if w == nil {
		return 0, 0, false
	}
	r := NS.Window_contentLayoutRect(w)
	return int(r.size.width), int(r.size.height), true
}

// Set whether the user may resize the native window (GTK gtk_window_set_resizable). Toggles the Resizable
// bit in the window's style mask, leaving every other style flag (title, close, miniaturise) intact.
set_resizable :: proc(inst: Instance, resizable: bool) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	mask := intrinsics.objc_send(NS.WindowStyleMask, w, "styleMask")
	if resizable {
		mask += {.Resizable}
	} else {
		mask -= {.Resizable}
	}
	NS.Window_setStyleMask(w, mask)
	return true
}

// --- window placement (0.5.0 ticket 03) --------------------------------------
//
// Darwin-only seam procs (Linux has no counterpart — Wayland gives clients no placement, so
// window_controls.odin returns WINDOW_OPERATION_UNAVAILABLE there). Coordinates are Cocoa screen
// coordinates: the origin is the window frame's bottom-left, so set_position/get_position round-trip.
// Documented in docs/windows.md.

// Move the window's frame origin to (x, y) in Cocoa screen coordinates.
set_position :: proc(inst: Instance, x, y: int) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	NS.Window_setFrameOrigin(w, NS.Point{x = NS.Float(x), y = NS.Float(y)})
	return true
}

// Read the window's frame origin in Cocoa screen coordinates.
get_position :: proc(inst: Instance) -> (x, y: int, ok: bool) {
	w := ns_window(inst)
	if w == nil {
		return 0, 0, false
	}
	r := NS.Window_frame(w)
	return int(r.origin.x), int(r.origin.y), true
}

// Keep the window above (or return it to) the normal level. NSFloatingWindowLevel floats above ordinary
// windows; NSNormalWindowLevel is the default. Reliable on macOS (unlike the Wayland keep-above hint).
set_always_on_top :: proc(inst: Instance, enabled: bool) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	NS.Window_setLevel(w, enabled ? .Floating : .Normal)
	return true
}

// --- native close interception (0.5.0 ticket 03) -----------------------------
//
// The GTK side vetoes a window-manager close by returning TRUE from a "delete-event" handler; the Cocoa
// equivalent is an NSWindowDelegate whose windowShouldClose: returns NO, which keeps the runtime — not
// AppKit — in control of what a user close does (hide / destroy / app-exit per the window's close
// behavior and the lifetime policy). The vendored webview backend installs its OWN window delegate, but it
// only handles windowWillClose: bookkeeping that is redundant with webview_destroy (which clears the
// delegate and closes directly, never consulting windowShouldClose:), so replacing it is safe: a user
// close is vetoed and routed to the runtime, while a programmatic destroy still tears down cleanly.
//
// One shared, stateless delegate instance serves every window — windowShouldClose: resolves the window
// back to its runtime callback through the close-binding registry keyed on the NSWindow. Registry and
// delegate are touched only on the UI thread (window ops are UI-thread-only), so they need no lock.

// The runtime's close callback + its arg, bundled per window (mirrors the GTK Close_Binding).
@(private)
Close_Binding_Darwin :: struct {
	callback: Close_Callback,
	arg:      rawptr,
}

// window (NSWindow*) → its runtime close binding. Lazily created; UI-thread-only.
@(private)
close_bindings: map[rawptr]Close_Binding_Darwin

// The one shared NSWindowDelegate instance, allocated on first use (its class is registered once).
@(private)
close_delegate: ^NS.WindowDelegate

// Intercept the window-manager close on this window's NSWindow so the runtime stays in control (0.4.0
// ticket 07 / macOS port ticket 03). Records the runtime callback for the window and installs the shared
// delegate; windowShouldClose: then vetoes the native close and invokes `callback`. Returns ok=false when
// the window handle is unavailable. UI-thread-only.
on_close_request :: proc(inst: Instance, callback: Close_Callback, arg: rawptr) -> bool {
	w := ns_window(inst)
	if w == nil {
		return false
	}
	if !ensure_close_delegate() {
		return false
	}
	if close_bindings == nil {
		close_bindings = make(map[rawptr]Close_Binding_Darwin)
	}
	close_bindings[rawptr(w)] = Close_Binding_Darwin{callback = callback, arg = arg}
	NS.Window_setDelegate(w, close_delegate)
	return true
}

// Drop the close binding for this window and clear its delegate (the runtime tears down a window record
// while the native window lives on — the main window at app teardown). No-op when the handle is gone.
// UI-thread-only.
disconnect_close :: proc(inst: Instance) {
	w := ns_window(inst)
	if w == nil {
		return
	}
	if close_bindings != nil {
		delete_key(&close_bindings, rawptr(w))
	}
	NS.Window_setDelegate(w, nil)
}

// Register the delegate class (once) and allocate the single shared instance. Returns false if the class
// could not be created.
@(private)
ensure_close_delegate :: proc() -> bool {
	if close_delegate != nil {
		return true
	}
	template := NS.WindowDelegateTemplate {
		windowShouldClose = on_window_should_close,
	}
	close_delegate = NS.window_delegate_register_and_alloc(template, "SleipnirWindowDelegate", context)
	return close_delegate != nil
}

// windowShouldClose: — runs on the UI thread when the user requests closing a window. Forwards to the
// runtime callback (which applies the window's close behavior) and returns NO to veto AppKit's close, so
// the window stays until the runtime explicitly destroys it (mirroring the GTK delete-event veto).
@(private)
on_window_should_close :: proc(sender: ^NS.Window) -> NS.BOOL {
	if b, ok := close_bindings[rawptr(sender)]; ok {
		b.callback(b.arg)
	}
	return false // NO: do not let AppKit close the window
}

// --- production asset scheme (ticket 05) — see asset_scheme_darwin.odin -------

// --- windowless run loop (ticket 12) -----------------------------------------
//
// A resident, window-less macOS app (0.4.0 model) has no NSWindow to run [NSApp run] against, so this drives
// the NSApplication event loop directly, the Cocoa counterpart of the Linux GMainContext iterate-until-stop
// loop. init_windowless brings NSApplication up as an Accessory app (a menu-bar/status-bar app with no Dock
// icon — the shape of a tray-resident app); run_windowless finishes launching, then pumps NSEvents until
// the stop flag is set. Because Carbon hot-key events and NSStatusItem menu tracking are dispatched by the
// main run loop while it pumps events, both the global-shortcut and tray backends stay live here.
//
// terminate_windowless must be safe from a background thread (a resident app's only exit is a worker or a
// tray Quit), so it just sets the flag; the loop blocks on a bounded timeout (not distantFuture) and re-
// checks it, giving a deterministic exit with no cross-thread run-loop wake to get wrong — the small idle
// wake cost is negligible for a resident app. UI-thread-only for run/init (they ARE the UI thread).

// Set from any thread by terminate_windowless, read on the loop thread — the windowless loop's stop
// condition, mirroring the GTK backend's windowless_stop. Accessed only through atomic load/store because
// the write comes off the loop thread (a worker or tray Quit) while the loop reads it.
@(private)
windowless_stop: bool

// How long a single pump blocks waiting for an event before re-checking the stop flag (seconds). Bounds
// shutdown latency without busy-waiting.
@(private)
WINDOWLESS_POLL_INTERVAL :: NS.TimeInterval(0.25)

// Bring NSApplication up for a windowless app. Accessory activation policy: a status-bar-only resident app
// with no Dock icon. Always succeeds on a GUI session (sharedApplication creates the app object); returns
// true so run() proceeds, matching the seam contract. UI-thread-only.
init_windowless :: proc() -> bool {
	app := NS.Application_sharedApplication()
	if app == nil {
		return false
	}
	NS.Application_setActivationPolicy(app, .Accessory)
	return true
}

// Run the native event loop with NO window (0.4.0 ticket 17). finishLaunching readies the app (the setup
// [NSApp run] would do), then each iteration drains the next event under a fresh autorelease pool. Blocks
// until terminate_windowless sets the stop flag. init_windowless must have succeeded first. UI-thread-only.
run_windowless :: proc() {
	app := NS.Application_sharedApplication()
	NS.Application_finishLaunching(app)
	intrinsics.atomic_store(&windowless_stop, false)
	for !intrinsics.atomic_load(&windowless_stop) {
		pool := NS.AutoreleasePool_init(NS.AutoreleasePool_alloc())
		until := NS.Date_dateWithTimeIntervalSinceNow(WINDOWLESS_POLL_INTERVAL)
		ev := NS.Application_nextEventMatchingMask(app, NS.EventMaskAny, until, NS.DefaultRunLoopMode, true)
		if ev != nil {
			NS.Application_sendEvent(app, ev)
		}
		NS.AutoreleasePool_drain(pool)
	}
}

// Request the windowless loop to exit (0.4.0 ticket 17), the run_windowless counterpart. Safe from any
// thread: it atomically sets the flag the loop re-checks each bounded pump (the store/load pair is why it is
// safe off-thread). No cross-thread run-loop wake is needed — the poll interval bounds the latency.
terminate_windowless :: proc() {
	intrinsics.atomic_store(&windowless_stop, true)
}
