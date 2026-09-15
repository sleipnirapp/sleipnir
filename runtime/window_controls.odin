package sleipnir

import "core:sync"
import webview "../platform/webview"

// Richer window controls (0.5.0 ticket 14, prompt §9/§15). Extends the 0.4.0 window subsystem
// (window_ops.odin drives create/show/hide/focus/close/destroy) with the common per-window controls
// a desktop app expects: set the title, read and set the size, minimise / maximise / restore, and
// toggle resizability. These REUSE the existing window.read (getters) / window.manage (mutators)
// permissions and the existing window ops seam (platform/webview) — this is not a new capability
// namespace, just more operations on the one already there (ticket 14).
//
// Honesty over completeness (prompt §9). Availability is per-platform. On the tested GNOME/Wayland GTK3
// backend the operations the compositor does not let a client drive return WINDOW_OPERATION_UNAVAILABLE
// rather than pretending to succeed; on macOS (0.5.0 port, ticket 03) these same operations work, because
// AppKit does let a client place and float its windows:
//
//   - setPosition / getPosition — Wayland gives clients no global window coordinates and ignores a
//     client move; the compositor owns placement. Honest-unavailable on Linux, never a phantom (0,0).
//     On macOS they drive/read the NSWindow frame origin (Cocoa screen coordinates).
//   - setAlwaysOnTop — keep-above is an X11 hint the Wayland compositor does not honour for clients;
//     on macOS it sets the NSWindow level (floating vs normal).
//
// The split is a compile-time `when ODIN_OS` in the placement ops below, so each platform keeps exactly
// its own behavior and the API surface stays complete and forward-portable. Coordinate semantics for
// whatever ships are documented in docs/windows.md.
//
// Threading (prompt §29): every op here is UI-thread-only — it touches the WebView / GtkWindow,
// which is not thread-safe. Each looks the window up through the mutex-guarded registry, then makes
// the native seam call and emits its event OUTSIDE any lock (§29), exactly like window_ops.odin. The
// native calls are guarded on win.view != nil so the validation + registry + event logic runs
// headless (nil-view test windows), like the 0.4.0 window ops.

// The window's size in logical pixels (prompt §9 getSize). The camelCase json tags are the wire
// contract the generated TypeScript WindowSize surfaces.
Window_Size :: struct {
	width:  int `json:"width"`,
	height: int `json:"height"`,
}

// The window's position in screen coordinates (prompt §9 getPosition). Modelled so the API surface
// is complete, but getPosition is WINDOW_OPERATION_UNAVAILABLE on Wayland (see the file comment), so
// no honest value is ever returned on this backend.
Window_Position :: struct {
	x: int `json:"x"`,
	y: int `json:"y"`,
}

// The largest window dimension setSize accepts. GDK carries some geometry through 16-bit fields, so a
// dimension beyond this is rejected as INVALID_WINDOW_GEOMETRY rather than handed to the toolkit to
// clamp or wrap silently. Small and explicit (AGENTS.md) — a sane ceiling, not a policy knob.
MAX_WINDOW_DIMENSION :: 32767

// Resolve a window for a control operation: it must be registered (else WINDOW_NOT_FOUND) and not
// destroyed (else WINDOW_DESTROYED). Factored out so every control op below shares one addressing
// contract with the 0.4.0 ops. Thread-safe (window_lookup locks); the returned ^Window stays valid
// for the synchronous UI-thread op that follows (only this thread frees a record).
@(private)
window_control_target :: proc(app: ^App, id: string) -> (^Window, Maybe(Command_Error)) {
	win, found := window_lookup(app, id)
	if !found {
		return nil, runtime_error(.WINDOW_NOT_FOUND, "no window with this id is registered")
	}
	if sync.atomic_load(&win.status) == .Destroyed {
		return nil, runtime_error(.WINDOW_DESTROYED, "the window has been destroyed")
	}
	return win, nil
}

// Set a window's native title (prompt §9 setTitle / window.manage). No window event is listed for a
// title change (§11), so none is emitted. UI-thread-only.
set_window_title :: proc(app: ^App, id: string, title: string) -> Maybe(Command_Error) {
	win, err := window_control_target(app, id)
	if err != nil {
		return err
	}
	if win.view != nil {
		webview.set_title(win.view, title)
	}
	return nil
}

// Read a window's current size in logical pixels (prompt §9 getSize / window.read). Returns the live
// toolkit size for a mapped native window (authoritative after a user drag-resize); for a headless
// (nil-view) window it returns the configured size, so the op stays deterministic in unit tests.
// UI-thread-only.
get_window_size :: proc(app: ^App, id: string) -> (Window_Size, Maybe(Command_Error)) {
	win, err := window_control_target(app, id)
	if err != nil {
		return {}, err
	}
	if win.view != nil {
		w, h, ok := webview.get_size(win.view)
		if !ok {
			return {}, runtime_error(.WINDOW_OPERATION_FAILED, "the native window size could not be read")
		}
		return Window_Size{width = w, height = h}, nil
	}
	return Window_Size{width = win.config.width, height = win.config.height}, nil
}

// Resize a window (prompt §9 setSize / window.manage). Validates the geometry first (INVALID_WINDOW_-
// GEOMETRY for a non-positive or out-of-range dimension) so an absurd size never reaches the toolkit,
// then resizes and emits sleipnir:window:resized carrying the new size. Leaves resizability as
// set_window_resizable last set it. UI-thread-only.
set_window_size :: proc(app: ^App, id: string, width, height: int) -> Maybe(Command_Error) {
	if verr := validate_window_geometry(width, height); verr != nil {
		return verr
	}
	win, err := window_control_target(app, id)
	if err != nil {
		return err
	}
	if win.view != nil && !webview.resize(win.view, width, height) {
		return runtime_error(.WINDOW_OPERATION_FAILED, "the native window could not be resized")
	}
	emit_window_event(app, EVENT_WINDOW_RESIZED, Window_Resized_Event{window_id = win.id, width = width, height = height})
	return nil
}

// Validate a requested window geometry (prompt §9 "geometry values validated"). Pure and headless-
// testable: a width or height that is not strictly positive, or that exceeds MAX_WINDOW_DIMENSION, is
// rejected with INVALID_WINDOW_GEOMETRY before any native call.
validate_window_geometry :: proc(width, height: int) -> Maybe(Command_Error) {
	if width <= 0 || height <= 0 {
		return runtime_error(.INVALID_WINDOW_GEOMETRY, "window width and height must be positive")
	}
	if width > MAX_WINDOW_DIMENSION || height > MAX_WINDOW_DIMENSION {
		return runtime_error(.INVALID_WINDOW_GEOMETRY, "window width and height are out of range")
	}
	return nil
}

// Minimise (iconify) a window (prompt §9 minimize / window.manage). The window stays alive and
// restorable; emits sleipnir:window:minimized. UI-thread-only.
minimize_window :: proc(app: ^App, id: string) -> Maybe(Command_Error) {
	win, err := window_control_target(app, id)
	if err != nil {
		return err
	}
	if win.view != nil && !webview.iconify(win.view) {
		return runtime_error(.WINDOW_OPERATION_FAILED, "the native window could not be minimized")
	}
	emit_window_event(app, EVENT_WINDOW_MINIMIZED, Window_Event{window_id = win.id})
	return nil
}

// Maximise a window (prompt §9 maximize / window.manage). Reliable on GNOME/Wayland (the compositor
// honours a client maximise). Emits sleipnir:window:maximized. UI-thread-only.
maximize_window :: proc(app: ^App, id: string) -> Maybe(Command_Error) {
	win, err := window_control_target(app, id)
	if err != nil {
		return err
	}
	if win.view != nil && !webview.maximize(win.view) {
		return runtime_error(.WINDOW_OPERATION_FAILED, "the native window could not be maximized")
	}
	emit_window_event(app, EVENT_WINDOW_MAXIMIZED, Window_Event{window_id = win.id})
	return nil
}

// Restore a window to its normal state (prompt §9 restore / window.manage): un-maximise and
// un-minimise so a maximised OR iconified window returns to its ordinary geometry (each native call
// is a no-op when the window is not in that state). Emits sleipnir:window:restored. UI-thread-only.
restore_window :: proc(app: ^App, id: string) -> Maybe(Command_Error) {
	win, err := window_control_target(app, id)
	if err != nil {
		return err
	}
	if win.view != nil {
		if !webview.unmaximize(win.view) || !webview.deiconify(win.view) {
			return runtime_error(.WINDOW_OPERATION_FAILED, "the native window could not be restored")
		}
	}
	emit_window_event(app, EVENT_WINDOW_RESTORED, Window_Event{window_id = win.id})
	return nil
}

// Set whether the user may resize a window (prompt §9 setResizable / window.manage). No window event
// is listed for a resizability change (§11), so none is emitted. UI-thread-only.
set_window_resizable :: proc(app: ^App, id: string, resizable: bool) -> Maybe(Command_Error) {
	win, err := window_control_target(app, id)
	if err != nil {
		return err
	}
	if win.view != nil && !webview.set_resizable(win.view, resizable) {
		return runtime_error(.WINDOW_OPERATION_FAILED, "the native window resizability could not be set")
	}
	return nil
}

// --- window placement (prompt §9) — platform-conditional -----------------------
//
// Window placement is one of the few operations whose availability is platform-specific rather than
// per-window: macOS lets a client place and float its windows (NSWindow setFrameOrigin / frame / level —
// bindings_darwin.odin), so these operate for real there; the GNOME/Wayland GTK3 backend does not — the
// compositor owns placement and exposes no global coordinates — so on Linux they report
// WINDOW_OPERATION_UNAVAILABLE rather than faking success or a phantom (0,0). The split is a compile-time
// `when ODIN_OS` so each platform keeps exactly its own behavior; the Darwin seam procs
// (webview.set_position/get_position/set_always_on_top) exist only there. They address the window normally
// first (so a ghost/destroyed id still reports WINDOW_NOT_FOUND / WINDOW_DESTROYED, like every other op)
// and, for a headless (nil-view) test window, resolve deterministically without a native call. Coordinate
// semantics (Cocoa bottom-left screen coordinates on macOS) are documented in docs/windows.md.

// Read a window's screen position (prompt §9 getPosition / window.read). Works on macOS; Wayland exposes
// no global window coordinates, so it is WINDOW_OPERATION_UNAVAILABLE there. UI-thread-only.
get_window_position :: proc(app: ^App, id: string) -> (Window_Position, Maybe(Command_Error)) {
	win, err := window_control_target(app, id)
	if err != nil {
		return {}, err
	}
	when ODIN_OS == .Darwin {
		if win.view != nil {
			x, y, ok := webview.get_position(win.view)
			if !ok {
				return {}, runtime_error(.WINDOW_OPERATION_FAILED, "the native window position could not be read")
			}
			return Window_Position{x = x, y = y}, nil
		}
		return Window_Position{x = 0, y = 0}, nil // headless test window
	} else {
		return {}, runtime_error(.WINDOW_OPERATION_UNAVAILABLE, "reading window position is not available on this platform")
	}
}

// Move a window to a screen position (prompt §9 setPosition / window.manage). Works on macOS; Wayland
// ignores a client move (the compositor owns placement), so it is WINDOW_OPERATION_UNAVAILABLE there.
// UI-thread-only.
set_window_position :: proc(app: ^App, id: string, x, y: int) -> Maybe(Command_Error) {
	win, err := window_control_target(app, id)
	if err != nil {
		return err
	}
	when ODIN_OS == .Darwin {
		if win.view != nil && !webview.set_position(win.view, x, y) {
			return runtime_error(.WINDOW_OPERATION_FAILED, "the native window could not be moved")
		}
		return nil
	} else {
		return runtime_error(.WINDOW_OPERATION_UNAVAILABLE, "setting window position is not available on this platform")
	}
}

// Keep a window above others (prompt §9 setAlwaysOnTop / window.manage). Works on macOS (NSWindow level);
// on Wayland keep-above is an X11 hint the compositor does not honour, so it is WINDOW_OPERATION_UNAVAILABLE
// there. UI-thread-only.
set_window_always_on_top :: proc(app: ^App, id: string, enabled: bool) -> Maybe(Command_Error) {
	win, err := window_control_target(app, id)
	if err != nil {
		return err
	}
	when ODIN_OS == .Darwin {
		if win.view != nil && !webview.set_always_on_top(win.view, enabled) {
			return runtime_error(.WINDOW_OPERATION_FAILED, "the native window level could not be set")
		}
		return nil
	} else {
		return runtime_error(.WINDOW_OPERATION_UNAVAILABLE, "always-on-top is not available on this platform")
	}
}
