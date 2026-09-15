package webview

// Darwin system-tray backend (0.5.0 macOS port, ticket 12). Implements the tray seam — the same contract
// tray_linux.odin drives over libayatana-appindicator3 — with NSStatusItem / NSStatusBar, replacing the
// ticket-01 honest-unavailable stub and flipping the system tray to tested on macOS. The windowless
// NSApplication/CFRunLoop loop the resident model needs is in bindings_darwin.odin (init/run/terminate
// _windowless).
//
// The tray's menu is an ordinary NSMenu built by the SAME build_menu_into machinery as the global main menu
// (menu_darwin.odin) — parameterised by the activation selector so a tray click routes to the tray callback
// (source "tray-menu") while a main-menu click routes to the window menu callback, with no duplicated tree
// walk. macOS has one status bar, so a single current tray binding is exact, mirroring the main menu's
// single current_menu_cb (UI-thread-only, like every window/menu op). No AppKit type crosses the seam
// (§18): the runtime hands plain values (id, icon path, tooltip, Menu_Node tree) and holds only the opaque
// Tray_Handle (an NSStatusItem* here).
//
// Icon: the runtime resolves an embedded-asset or host-path icon to a .png/.svg file path before calling us
// (an asset is materialised to a temp file for the tray's lifetime), so the backend just loads an NSImage
// from that path — no in-memory bytes cross the seam, exactly as the SNI backend takes a path.

import NS "core:sys/darwin/Foundation"
import "base:intrinsics"
import "base:runtime"
import "core:strings"

// objc_send stand-ins for the AppKit classes Odin's Foundation does not bind. Dispatch is dynamic; the
// attribute only names a receiver class for the compiler.
@(private)
@(objc_class = "NSStatusBar")
Status_Bar :: struct {
	using _: NS.Object,
}

@(private)
@(objc_class = "NSStatusItem")
Status_Item :: struct {
	using _: NS.Object,
}

@(private)
@(objc_class = "NSButton")
Status_Button :: struct {
	using _: NS.Object,
}

// NSVariableStatusItemLength (-1): the status item sizes itself to its content (icon).
@(private)
NS_VARIABLE_STATUS_ITEM_LENGTH :: NS.Float(-1)

// The active tray's runtime callback + user_data. One global is exact: macOS has a single status bar and the
// runtime mounts one tray. Registered action selector for tray items (added once to NSObject), like the main
// menu's. UI-thread-only.
@(private)
tray_action_sel: NS.SEL
@(private)
tray_action_ready: bool
@(private)
current_tray_cb: Menu_Activate_Callback
@(private)
current_tray_ud: rawptr

// Whether a tray host is present. On macOS the system status bar is always available in a GUI session, so
// this is true; the runtime still only mounts a tray when one is configured.
tray_available :: proc() -> bool {
	return true
}

// Create the native status item with an initial icon and tooltip. Retained so our handle stays valid until
// tray_destroy removes it. Starts hidden (setVisible:NO); the runtime applies the configured visibility via
// tray_set_visible after mounting the menu, matching the GTK backend's PASSIVE start. Returns nil if the
// status bar or item cannot be created. UI-thread-only.
tray_create :: proc(id: string, icon: string, tooltip: string) -> Tray_Handle {
	bar := intrinsics.objc_send(^Status_Bar, Status_Bar, "systemStatusBar")
	if bar == nil {
		return nil
	}
	item := intrinsics.objc_send(^Status_Item, bar, "statusItemWithLength:", NS_VARIABLE_STATUS_ITEM_LENGTH)
	if item == nil {
		return nil
	}
	intrinsics.objc_send(nil, item, "retain") // hold our own reference across the tray's lifetime
	intrinsics.objc_send(nil, item, "setVisible:", NS.BOOL(false))
	handle := Tray_Handle(item)
	tray_set_icon(handle, icon)
	tray_set_tooltip(handle, tooltip)
	return handle
}

// Replace the tray icon by loading an NSImage from `icon` (a .png/.svg file path the runtime resolved) and
// setting it on the status item's button. A path that fails to load leaves the current image. No-op on a nil
// handle.
tray_set_icon :: proc(handle: Tray_Handle, icon: string) {
	if handle == nil {
		return
	}
	button := status_button(handle)
	if button == nil {
		return
	}
	path := ns_menu_string(icon)
	defer intrinsics.objc_send(nil, path, "release")
	img := intrinsics.objc_send(^NS.Image, NS.Image_alloc(), "initWithContentsOfFile:", path)
	if img == nil {
		return
	}
	intrinsics.objc_send(nil, button, "setImage:", img)
	intrinsics.objc_send(nil, img, "release") // setImage: retains it; drop our +1 from alloc/init
}

// Replace the tray tooltip (the button's hover tooltip). No-op on a nil handle.
tray_set_tooltip :: proc(handle: Tray_Handle, tooltip: string) {
	if handle == nil {
		return
	}
	button := status_button(handle)
	if button == nil {
		return
	}
	tip := ns_menu_string(tooltip)
	defer intrinsics.objc_send(nil, tip, "release")
	intrinsics.objc_send(nil, button, "setToolTip:", tip)
}

// Show or hide the tray by flipping the status item's visibility. No-op on a nil handle.
tray_set_visible :: proc(handle: Tray_Handle, visible: bool) {
	if handle == nil {
		return
	}
	intrinsics.objc_send(nil, (^Status_Item)(handle), "setVisible:", NS.BOOL(visible))
}

// (Re)build the tray's NSMenu from `nodes` and attach it, wiring every leaf's activation to
// `cb(item_id, user_data)` via the shared tray action selector — the same build_menu_into used for the main
// menu, so a tray action emits the typed event exactly like a menu action. setMenu: retains the new menu and
// releases any previous one, so a rebuild is a plain re-attach. No-op on a nil handle. UI-thread-only.
tray_set_menu :: proc(handle: Tray_Handle, nodes: []Menu_Node, cb: Menu_Activate_Callback, user_data: rawptr) {
	if handle == nil {
		return
	}
	ensure_tray_action()
	current_tray_cb = cb
	current_tray_ud = user_data

	menu := NS.Menu_init(NS.Menu_alloc())
	intrinsics.objc_send(nil, menu, "setAutoenablesItems:", NS.BOOL(false))
	build_menu_into(menu, nodes, tray_action_sel)
	intrinsics.objc_send(nil, (^Status_Item)(handle), "setMenu:", menu)
	intrinsics.objc_send(nil, menu, "release") // the status item now owns the menu
}

// Destroy the native tray: remove the status item from the bar (which hides the icon) and drop our retain.
// After this the runtime frees its own tray-menu binding; the menu is gone, so no late activation can fire.
// No-op on a nil handle.
tray_destroy :: proc(handle: Tray_Handle) {
	if handle == nil {
		return
	}
	bar := intrinsics.objc_send(^Status_Bar, Status_Bar, "systemStatusBar")
	if bar != nil {
		intrinsics.objc_send(nil, bar, "removeStatusItem:", (^Status_Item)(handle))
	}
	intrinsics.objc_send(nil, (^Status_Item)(handle), "release") // drop our tray_create retain
}

// The status item's button (NSStatusBarButton), which carries the icon and tooltip. nil on older systems
// where the property is unavailable (so callers no-op rather than crash).
@(private)
status_button :: proc(handle: Tray_Handle) -> ^Status_Button {
	return intrinsics.objc_send(^Status_Button, (^Status_Item)(handle), "button")
}

// Register the shared tray-activation selector once (added to NSObject, like the main menu's), so a
// nil-target tray item's action resolves through the responder chain and lands in on_tray_action.
@(private)
ensure_tray_action :: proc() {
	if tray_action_ready {
		return
	}
	tray_action_sel = NS.MenuItem_registerActionCallback("sleipnirTrayActivate", on_tray_action)
	tray_action_ready = true
}

// Runs on the UI thread when a tray menu item is clicked. Recovers the Sleipnir item id from the sender's
// representedObject and forwards it to the active tray callback (which emits the typed activation event,
// source "tray-menu"). Only strings cross the seam (§18) — no native handle.
@(private)
on_tray_action :: proc "c" (unused: rawptr, name: NS.SEL, sender: ^NS.Object) {
	context = runtime.default_context()
	if current_tray_cb == nil || sender == nil {
		return
	}
	rep := NS.MenuItem_representedObject((^NS.MenuItem)(sender))
	if rep == nil {
		return
	}
	id := NS.String_odinString((^NS.String)(rep))
	current_tray_cb(strings.clone_to_cstring(id, context.temp_allocator), current_tray_ud)
}
