package sleipnir

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import webview "../platform/webview"

// File drag-and-drop INTO Sleipnir WebView windows (0.5.0 ticket 11, prompt §5/§16/§17/§18/§24).
//
// Drag-and-drop is EVENT-DRIVEN, not command-driven: the frontend never invokes a native command (prompt
// §5 "no custom native commands"). The OS delivers a drop; the runtime emits a typed event and mints a
// temporary filesystem authorization for each dropped path. The whole surface is therefore three reserved
// events plus the `dragDrop.files` grant that gates them — there is no capability() entry and nothing on
// the authorize() invoke path, because there is no invoke.
//
// The permission model (prompt §5, the smallest that draws a line): `dragDrop.files` is deny-by-default,
// checked ONCE at mount (dragdrop_mount). No grant ⇒ the native drag-dest is never installed, so no drop
// event fires and no path is ever authorized. dragDrop.text is DEFERRED this release (documented, not a
// dead grant): only `text/uri-list` file drops are surfaced; non-file drags are rejected structurally by
// the native seam (spike 05), matching prompt §5 "unsupported text formats ignored/rejected explicitly".
//
// The security core (prompt §5/§16, spike 05): a dropped path is treated EXACTLY like a dialog-selected
// path — canonicalized (symlink-resolved) and registered into the temporary-authorization store
// (fs_auth.odin) as a `.Read` grant; a dropped DIRECTORY is directory-scoped, a dropped FILE file-scoped.
// A drop conveys intent to READ the item; write stays deny-by-default. Because every fs_auth grant is
// already application-scoped, revocable, and revoked at shutdown (fs_auth_revoke_all), a dropped-path grant
// inherits all three for free — so drag-drop adds NO new long-lived resource and NO new shutdown hook
// (spike 05): the existing step-6 fs_auth_revoke_all covers it, and the native drag-dest dies with its
// window's widget. Dropped paths never silently become unrestricted filesystem paths.
//
// Threading (prompt §24): every drag edge fires on the window's UI thread (spike 05), so the trampolines
// emit directly with no marshalling. The native seam (platform/webview/dragdrop.odin) hands over only
// strings — a window id, resolved paths, a directory flag — never a GdkDragContext or GtkWidget (§18).

// --- reserved events ----------------------------------------------------------

// The reserved drag-drop event names (prompt §5). The trio the frontend listens on: a drag entering the
// window, leaving without dropping, and a completed drop. The native seam coalesces GTK's spurious leave
// so the sequence is a clean enter→dropped on a drop and enter→left only on a real exit (spike 05).
EVENT_DRAG_DROP_ENTERED :: "sleipnir:drag-drop:entered"
EVENT_DRAG_DROP_LEFT :: "sleipnir:drag-drop:left"
EVENT_DRAG_DROP_DROPPED :: "sleipnir:drag-drop:dropped"

// Payload of sleipnir:drag-drop:entered and :left (prompt §5). Carries only the originating window id —
// the event is delivered to that window, and enter/left drive a frontend drop affordance (highlight),
// which needs no more (the drop position rides the dropped event). No native handle (§18).
Drag_Drop_Event :: struct {
	window_id: string `json:"windowId"`,
}

// One dropped item (prompt §5 DragDropFile). The `path` is the dropped filesystem path as delivered; the
// `name` is its basename. The temporary authorization is minted on the path's CANONICAL form (below); the
// event reports the path the user dropped, exactly as a dialog result reports the path the user selected.
// No native handle (§18).
Drag_Drop_File :: struct {
	path: string `json:"path"`,
	name: string `json:"name"`,
}

// Payload of sleipnir:drag-drop:dropped (prompt §5 FilesDroppedEvent). The originating window id, the
// dropped files, and the drop coordinates in the window (optional — a frontend may position feedback with
// them, or ignore them). No native handle (§18).
Files_Dropped_Event :: struct {
	window_id: string           `json:"windowId"`,
	files:     []Drag_Drop_File `json:"files"`,
	x:         Maybe(i32)       `json:"x"`,
	y:         Maybe(i32)       `json:"y"`,
}

// Register the reserved drag-drop events. Called from register_builtins (handshake.odin) while the
// internal-registration flag is set, so the reserved sleipnir: names pass register_event's namespace
// guard, exactly like the shortcut, menu, window and task events. entered and left share one payload type.
@(private)
register_drag_drop_events :: proc(app: ^App) {
	register_event(app, EVENT_DRAG_DROP_ENTERED, Drag_Drop_Event)
	register_event(app, EVENT_DRAG_DROP_LEFT, Drag_Drop_Event)
	register_event(app, EVENT_DRAG_DROP_DROPPED, Files_Dropped_Event)
}

// --- drop processing (the tested core) ----------------------------------------

// One dropped path as it reaches the runtime: the resolved filesystem path and whether it is a directory.
// The runtime-facing shape the trampoline builds from the native seam's Drag_Dropped_File.
Drop_Candidate :: struct {
	path:   string,
	is_dir: bool,
}

// Process a completed drop for `window_id` (prompt §5/§16, spike 05): resolve the target window, mint a
// temporary READ authorization for each dropped path (directory → directory-scoped, file → file-scoped),
// and build the FilesDropped payload. Returns ok=false WITHOUT minting any grant when the window is unknown
// or destroyed — a destroyed window cannot receive drops, and its paths must not be authorized. A path that
// cannot be canonicalized is skipped (INVALID_DROPPED_PATH, logged) — never authorized on a fabricated
// path. The payload strings are allocated in `allocator`. UI-thread-only (fs_auth_add is UI-thread-safe).
process_drop :: proc(
	app: ^App,
	window_id: string,
	items: []Drop_Candidate,
	x: Maybe(i32),
	y: Maybe(i32),
	allocator := context.allocator,
) -> (Files_Dropped_Event, bool) {
	// A destroyed or unknown window cannot receive a drop (prompt §5). Resolve BEFORE any authorization
	// so a gone window never leaves a dangling grant behind.
	if _, terr := resolve_event_target(app, window_id); terr != nil {
		return {}, false
	}

	files := make([dynamic]Drag_Drop_File, 0, len(items), allocator)
	for item in items {
		if item.path == "" {
			continue
		}
		// Canonicalize exactly as the filesystem capability does for a dialog-selected path: a dropped
		// item always exists, so this resolves the whole chain (including a final symlink) — the form the
		// containment check needs. A path that will not resolve is skipped, never authorized.
		canonical, cerr := os.get_absolute_path(item.path, context.temp_allocator)
		if cerr != nil {
			fmt.eprintfln("[sleipnir] dropped path %q could not be resolved (INVALID_DROPPED_PATH); skipped", item.path)
			continue
		}
		kind := Fs_Kind.File
		if item.is_dir {
			kind = .Directory
		}
		// A dropped path is a dialog-selected path (spike 05): a temporary, app-scoped, revocable READ
		// grant. fs_auth_add clones into app.allocator, so it outlives this call's temp arena.
		fs_auth_add(app, canonical, .Read, kind)
		append(&files, Drag_Drop_File{path = strings.clone(item.path, allocator), name = filepath.base(item.path)})
	}
	return Files_Dropped_Event {
			window_id = strings.clone(window_id, allocator),
			files = files[:],
			x = x,
			y = y,
		},
		true
}

// --- native trampolines (UI thread) -------------------------------------------

// The native seam invokes this (on the UI thread) when a drag enters a window's WebView. `user_data` is the
// ^App the runtime handed to dragdrop_install; `window_id` is the id that window was installed with. It
// re-establishes an Odin context (the GTK caller has none) and emits the typed entered event to that
// window — the only thing an enter edge does (prompt §5: a drag edge cannot invoke arbitrary Odin).
drag_entered_trampoline :: proc "c" (window_id: cstring, user_data: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	app := (^App)(user_data)
	if app == nil {
		return
	}
	wid := string(window_id)
	emit_to_window(app, wid, EVENT_DRAG_DROP_ENTERED, Drag_Drop_Event{window_id = strings.clone(wid, context.temp_allocator)})
}

// The native seam invokes this (on the UI thread) when a drag leaves a window's WebView WITHOUT dropping
// (the seam has already coalesced GTK's spurious pre-drop leave — spike 05). Emits the typed left event.
drag_left_trampoline :: proc "c" (window_id: cstring, user_data: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	app := (^App)(user_data)
	if app == nil {
		return
	}
	wid := string(window_id)
	emit_to_window(app, wid, EVENT_DRAG_DROP_LEFT, Drag_Drop_Event{window_id = strings.clone(wid, context.temp_allocator)})
}

// The native seam invokes this (on the UI thread) when files are dropped on a window's WebView. Converts
// the native items, mints the temporary authorizations and emits the typed FilesDropped event
// (process_drop). An emit for a window that has since gone is dropped (process_drop returns false with no
// grant). The native path strings are borrowed for the length of this call only.
drag_dropped_trampoline :: proc "c" (
	window_id: cstring,
	files: [^]webview.Drag_Dropped_File,
	count: c.int,
	x: c.int,
	y: c.int,
	user_data: rawptr,
) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	app := (^App)(user_data)
	if app == nil {
		return
	}
	items := make([]Drop_Candidate, int(count), context.temp_allocator)
	for i in 0 ..< int(count) {
		f := files[i]
		items[i] = Drop_Candidate{path = string(f.path), is_dir = f.is_dir != 0}
	}
	xv: Maybe(i32) = i32(x)
	yv: Maybe(i32) = i32(y)
	ev, ok := process_drop(app, string(window_id), items, xv, yv, context.temp_allocator)
	if ok {
		emit_to_window(app, string(window_id), EVENT_DRAG_DROP_DROPPED, ev)
	}
}

// --- backend seam & mount -----------------------------------------------------

// The platform backend the runtime installs a window's native drag-dest through. A struct of proc pointers
// (like the shortcut/notification seams) so the mount-gating logic is exercised headless: a fake backend
// records installs, while production wires the real GTK drag-dest (webview_drag_backend). A zero value —
// `install` nil — means "no backend" (the headless generate build): dragdrop_mount is then a no-op.
Drag_Backend :: struct {
	// Install the native drag-dest for `window_id` on `view`, delivering edges to `app`. Returns whether it
	// installed (false ⇒ honest DRAG_DROP_UNAVAILABLE, e.g. the WebView has no widget handle). `seam_data`
	// is the backend's own state (nil for production; a recorder for tests).
	install:   proc(seam_data: rawptr, app: ^App, view: webview.Instance, window_id: string) -> bool,
	seam_data: rawptr,
}

// Install the file-drop target on a window if the build granted dragDrop.files (prompt §5). Called from
// wire_window for the main window and every window create_window mints, so both ride one path. Deny-by-
// default: without the grant, no drag-dest is installed — no drop event ever fires and no path is ever
// authorized. A no-op with no backend (headless generate build) or a window with no native view
// (windowless / headless test records). UI-thread-only (it touches the native widget). Registers no
// long-lived Odin state: the drag-dest dies with the widget, so there is nothing to free at shutdown
// (spike 05).
@(private)
dragdrop_mount :: proc(app: ^App, win: ^Window) {
	if !app.capability_config.drag_drop_files {
		return
	}
	if app.drag_backend.install == nil || win.view == nil {
		return
	}
	if !app.drag_backend.install(app.drag_backend.seam_data, app, win.view, win.id) {
		fmt.eprintfln("[sleipnir] drag-drop unavailable for window %q (DRAG_DROP_UNAVAILABLE): no WebView widget", win.id)
	}
}

// Build the production drag-drop backend: the native GTK drag-dest (platform/webview/dragdrop.odin), wiring
// the three UI-thread trampolines. Set on the App at create(), like the shortcut/notification backends; a
// headless unit test injects its own fake in its place. The seam carries no state (nil seam_data) — the
// per-window drag-dest state lives natively and frees itself when the widget is destroyed.
@(private)
webview_drag_backend :: proc() -> Drag_Backend {
	return Drag_Backend {
		install = proc(seam_data: rawptr, app: ^App, view: webview.Instance, window_id: string) -> bool {
			return webview.dragdrop_install(
				view,
				window_id,
				drag_entered_trampoline,
				drag_left_trampoline,
				drag_dropped_trampoline,
				app,
			)
		},
	}
}
