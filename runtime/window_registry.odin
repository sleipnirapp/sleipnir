package sleipnir

import "core:strings"
import "core:sync"
import webview "../platform/webview"

// Window model & synchronized registry (0.4.0 ticket 05, prompt §4/§5/§22). 0.4.0 separates the
// lifetime of the APPLICATION from the lifetime of any individual window; this file introduces the
// WINDOW as a first-class, handle-independent model plus the application-owned, synchronized
// registry that tracks every window. It owns ONLY the data model and the registry bookkeeping, so
// it is fully headless-testable (no WebView required). The native window mechanics — actually
// opening / showing / hiding / closing a GTK window, per-window RPC and window events — belong to
// ticket 06; this file gives 06 (and ticket 04's exit policy) a tested registry to drive.
//
// The registry lives on ^App, never a mutable global (prompt §5: "no mutable global window
// collection"); two App instances never share one. It mirrors the fs_auth store idiom exactly: a
// map guarded by a mutex, records owned by app.allocator, deterministic removal, everything
// released at teardown.

// The stable id given to the implicit main window mapped from App_Config (prompt §22).
MAIN_WINDOW_ID :: "main"

// What closing a window does (prompt §4/§21). Destroy tears the window down and unregisters it;
// Hide keeps it registered and alive, merely unmapped. The main window defaults to Destroy
// (prompt §22). The mechanic that ACTS on this lives in ticket 06; here it is the declared model.
Window_Close_Behavior :: enum {
	Destroy = 0, // default; closing destroys and unregisters the window
	Hide,        // closing hides the window but keeps it registered (hidden-but-alive)
}

// The public, handle-independent configuration of a window (prompt §4). Only fields reliably
// implementable on the current GTK3 / WebKitGTK backend are modelled — no fields added merely to
// imitate other frameworks (AGENTS.md). Strings are copied into app.allocator at registration, so
// the caller keeps ownership of its own storage and may free or reuse it immediately.
Window_Config :: struct {
	id:                       string,                // app-scoped stable id; unique within one app
	title:                    string,
	width:                    int,
	height:                   int,
	visible:                  bool,                  // shown on screen (false = created-but-hidden)
	minimized:                bool,                  // start iconified
	resizable:                bool,                  // the zero value pins the window to width×height
	decorations:              bool,                  // native title bar / border
	close_behavior:           Window_Close_Behavior, // what closing the window does (§21)
	participates_in_lifetime: bool,                  // counts toward the last-window exit decision (§2, ticket 04)
	route:                    string,                // frontend route/entry this window loads (ticket 07 owns loading)
}

// The lifecycle states of a single window (prompt §4) — distinct vocabulary from the APPLICATION
// state machine (Application_Status): a window's Closing/Destroyed are its own, not the app's.
// Ordinal order is meaningful (Destroyed is terminal and greatest). The legal transitions, in
// prose (the executable spec is is_valid_window_transition, which ticket 06 enforces as it drives
// the mechanics):
//
//	Creating -> Ready                        native window realised (the register-then-open path)
//	Ready    -> Visible | Hidden | Closing   shown, created-but-hidden, or closed straight away
//	Visible  <-> Hidden                      show / hide toggles
//	Visible | Hidden -> Closing              close requested
//	Closing  -> Destroyed                    teardown complete; the registry removes the record
//
// A record may also be BORN at Ready or Visible when the native window was realised before the
// record (05's extraction opens the main window first, then registers it as already shown); birth
// state is not a transition, so the table governs only subsequent moves.
Window_Status :: enum {
	Creating = 0, // record created; native window not yet realised
	Ready,        // native window created, not yet shown
	Visible,      // mapped and shown on screen
	Hidden,       // created but not shown (hidden-but-alive)
	Closing,      // close requested; teardown in progress
	Destroyed,    // native window destroyed; the registry removes the record
}

// The lowercase wire spelling of a window status. An explicit switch (not enum reflection) so the
// wire spelling is chosen deliberately and never allocates. Surfaced through Window_Info.
window_status_string :: proc(status: Window_Status) -> string {
	switch status {
	case .Creating:  return "creating"
	case .Ready:     return "ready"
	case .Visible:   return "visible"
	case .Hidden:    return "hidden"
	case .Closing:   return "closing"
	case .Destroyed: return "destroyed"
	}
	return "creating"
}

// The legal window state transitions (the doc comment on Window_Status is the prose form). Ticket
// 06's window operations enforce this so an out-of-order effect fails clearly, exactly as the
// application machine's is_valid_transition guards app.odin. Kept here in the model so the
// transition contract lives with the states it constrains.
is_valid_window_transition :: proc(from, to: Window_Status) -> bool {
	switch from {
	case .Creating:  return to == .Ready
	case .Ready:     return to == .Visible || to == .Hidden || to == .Closing
	case .Visible:   return to == .Hidden || to == .Closing
	case .Hidden:    return to == .Visible || to == .Closing
	case .Closing:   return to == .Destroyed
	case .Destroyed: return false
	}
	return false
}

// One registered window. The native handle (`view`) is PRIVATE runtime state — it never appears
// in Window_Info and never crosses the wire (prompt §5/§33). Heap-owned by app.allocator; its
// owned strings (the config's id/title/route) are freed on unregister/teardown. `status` is atomic
// because a background caller (a future tray/menu callback, ticket 10/11) may read it while the UI
// thread transitions the window.
Window :: struct {
	id:     string,           // app.allocator; the registry key (aliases config.id)
	config: Window_Config,    // resolved config; its strings owned by app.allocator
	status: Window_Status,    // atomic
	view:   webview.Instance, // PRIVATE native handle; never exposed
	// The window's per-window RPC bridge binding (0.4.0 ticket 07, bridge.odin). Heap-owned by
	// app.allocator, created when the window is wired (bind_window_bridge) and freed with the
	// record below. nil for a record that was never wired (headless test windows, nil view).
	bridge: ^Window_Bridge,
}

// The public metadata of a window (prompt §5: list returns public metadata only, never native
// handles). The wire projection of a Window — deliberately WITHOUT `view`. The json tags are the
// contract the TS / inspect tickets (08/12/13) surface.
Window_Info :: struct {
	id:                       string `json:"id"`,
	title:                    string `json:"title"`,
	status:                   string `json:"status"`,
	visible:                  bool   `json:"visible"`,
	minimized:                bool   `json:"minimized"`,
	participates_in_lifetime: bool   `json:"participatesInLifetime"`,
	route:                    string `json:"route"`,
}

// Register a new window record from a resolved config and its (already-created) native handle.
// Thread-safe (mutex-guarded), like the fs_auth store. Refuses — returning a structured
// Command_Error, never crashing — when:
//
//   - shutdown has begun (state >= .Stopping)  -> RUNTIME_SHUTTING_DOWN (prompt §5: no registration
//                                                 during shutdown; same ordinal guard tasks.start uses)
//   - the id is empty                          -> INVALID_WINDOW_CONFIG
//   - the id is already registered             -> WINDOW_ALREADY_EXISTS (duplicate-id rejection)
//
// On success the id + config strings are cloned into app.allocator and the record becomes
// app-owned. The record is born Visible when the config asks to be shown (05's extraction registers
// the already-shown main window) and Ready otherwise; ticket 06 drives every later transition.
window_register :: proc(app: ^App, config: Window_Config, view: webview.Instance) -> (win: ^Window, err: Maybe(Command_Error)) {
	if config.id == "" {
		return nil, runtime_error(.INVALID_WINDOW_CONFIG, "window id must not be empty")
	}
	sync.mutex_lock(&app.window_mutex)
	defer sync.mutex_unlock(&app.window_mutex)

	// The shutdown guard is inside the lock so it cannot race a concurrent shutdown that is
	// clearing the map (window_close_all holds the same mutex).
	if sync.atomic_load(&app.state) >= .Stopping {
		return nil, runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down")
	}
	if _, exists := app.windows[config.id]; exists {
		return nil, runtime_error(.WINDOW_ALREADY_EXISTS, "a window with this id already exists")
	}

	owned := config
	owned.id = strings.clone(config.id, app.allocator)
	owned.title = strings.clone(config.title, app.allocator)
	owned.route = strings.clone(config.route, app.allocator)

	win = new(Window, app.allocator)
	win.id = owned.id
	win.config = owned
	win.status = config.visible ? .Visible : .Ready
	win.view = view
	app.windows[owned.id] = win
	return win, nil
}

// Look up a registered window by id. found = false when absent (WINDOW_NOT_FOUND is the wire code
// the window commands, ticket 06/08, raise from a false here). Thread-safe.
window_lookup :: proc(app: ^App, id: string) -> (win: ^Window, found: bool) {
	sync.mutex_lock(&app.window_mutex)
	defer sync.mutex_unlock(&app.window_mutex)
	win, found = app.windows[id]
	return
}

// Whether a fresh window with `id` could be registered right now, WITHOUT inserting anything —
// the same three admission checks window_register makes (shutdown guard, non-empty id, no
// duplicate), factored out so window_create (window_ops.odin) can reject an invalid request
// BEFORE it opens a native window, keeping the failure path leak-free (no orphaned WebView) and
// headless-testable (the error cases never touch the platform seam). Returns the structured
// error, or nil when a registration would be admitted. Thread-safe; mirrors window_register's
// guard order so the two never disagree.
window_precheck :: proc(app: ^App, id: string) -> Maybe(Command_Error) {
	if id == "" {
		return runtime_error(.INVALID_WINDOW_CONFIG, "window id must not be empty")
	}
	sync.mutex_lock(&app.window_mutex)
	defer sync.mutex_unlock(&app.window_mutex)
	if sync.atomic_load(&app.state) >= .Stopping {
		return runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down")
	}
	if _, exists := app.windows[id]; exists {
		return runtime_error(.WINDOW_ALREADY_EXISTS, "a window with this id already exists")
	}
	return nil
}

// How many registered windows count toward the last-window exit decision (prompt §2/§14). The
// window-close path (window_ops.odin) reads this after destroying a window: when it reaches zero
// and the lifetime policy exits on the last window, the application shuts down. Utility windows
// that opted out (participates_in_lifetime = false) are never counted. Thread-safe.
window_participating_count :: proc(app: ^App) -> int {
	sync.mutex_lock(&app.window_mutex)
	defer sync.mutex_unlock(&app.window_mutex)
	n := 0
	for _, win in app.windows {
		if win.config.participates_in_lifetime {
			n += 1
		}
	}
	return n
}

// Remove a window from the registry and free its record (destroyed windows removed deterministically
// — prompt §5). Returns whether a record was present; an unknown id is a safe no-op. Does NOT touch
// the native handle — native teardown is the caller's concern (today the single main window's handle
// is destroyed by destroy() via webview.destroy(app.view); ticket 06 folds per-window native destroy
// in here once there can be more than one). Thread-safe.
window_unregister :: proc(app: ^App, id: string) -> bool {
	sync.mutex_lock(&app.window_mutex)
	defer sync.mutex_unlock(&app.window_mutex)
	win, found := app.windows[id]
	if !found {
		return false
	}
	delete_key(&app.windows, id)
	free_window_record(app, win)
	return true
}

// Snapshot the public metadata of every registered window into `allocator` (a per-call temp arena
// by default), holding the mutex only for the copy — and never the native handle (prompt §5). The
// returned strings alias the app-owned record strings, which are freed only by unregister/teardown
// on the UI thread, so a snapshot taken during a synchronous UI-thread op cannot be freed mid-use
// (the same ownership contract as fs_auth_snapshot).
window_list :: proc(app: ^App, allocator := context.temp_allocator) -> []Window_Info {
	sync.mutex_lock(&app.window_mutex)
	defer sync.mutex_unlock(&app.window_mutex)
	out := make([]Window_Info, len(app.windows), allocator)
	i := 0
	for _, win in app.windows {
		out[i] = window_info(win)
		i += 1
	}
	return out
}

// The number of registered windows. The last-window exit decision (ticket 06, together with ticket
// 04's exits_on_last_window_close) reads this. Thread-safe.
window_count :: proc(app: ^App) -> int {
	sync.mutex_lock(&app.window_mutex)
	defer sync.mutex_unlock(&app.window_mutex)
	return len(app.windows)
}

// Project a window record to its public metadata; status is read atomically. Private: external
// callers snapshot the whole set through window_list (a smaller public surface, AGENTS.md).
// `visible` is DERIVED from the live status (Visible == shown) rather than read from a mutable
// config field, so show/hide (ticket 06) only ever flip the one atomic `status` — the reported
// visibility can never disagree with the state machine, and a background window_list reader
// races nothing (the config is written once at registration and then immutable).
@(private)
window_info :: proc(win: ^Window) -> Window_Info {
	status := sync.atomic_load(&win.status)
	return Window_Info {
		id                       = win.id,
		title                    = win.config.title,
		status                   = window_status_string(status),
		visible                  = status == .Visible,
		minimized                = win.config.minimized,
		participates_in_lifetime = win.config.participates_in_lifetime,
		route                    = win.config.route,
	}
}

// Free one window record's owned strings and the record itself. The native handle is NOT freed here
// (see window_unregister). config.id and win.id are the same clone, so the id is freed exactly once.
@(private)
free_window_record :: proc(app: ^App, win: ^Window) {
	// The per-window bridge (0.4.0 ticket 07) is a separate app.allocator cell; the window record
	// owns it and frees it here. nil for a never-wired record (headless window, nil view).
	if win.bridge != nil {
		free(win.bridge, app.allocator)
	}
	delete(win.config.id, app.allocator) // == win.id (same clone)
	delete(win.config.title, app.allocator)
	delete(win.config.route, app.allocator)
	free(win, app.allocator)
}

// Unregister, natively destroy, and free every window. Called from shutdown_windows during the
// deterministic shutdown sequence (lifecycle.odin), so afterwards the registry is empty and every
// window's native resource is gone. Each SECONDARY window's own native handle is torn down here
// (0.4.0 ticket 07: windows created after the main window carry their own webview.Instance); the
// MAIN window's handle is app.view, destroyed once, centrally, by destroy() — tearing it down here
// too would double-free it, so it is skipped (the same guard window_destroy_core uses). Leaves the
// map allocated but empty. Thread-safe.
window_close_all :: proc(app: ^App) {
	sync.mutex_lock(&app.window_mutex)
	defer sync.mutex_unlock(&app.window_mutex)
	for _, win in app.windows {
		if win.view != nil && win.view != app.view {
			webview.destroy(win.view) // secondary: its own destroy disconnects its native handlers
		} else if win.view != nil {
			webview.disconnect_close(win.view) // main window: handle lives on (destroy() frees it); drop its close handler before the bridge is freed
		}
		free_window_record(app, win)
	}
	clear(&app.windows)
}

// Free the registry: any remaining records plus the map. Called from free_app_memory; idempotent
// after window_close_all (which leaves the map empty). Mirrors fs_auth_free.
@(private)
window_registry_free :: proc(app: ^App) {
	for _, win in app.windows {
		free_window_record(app, win)
	}
	delete(app.windows)
}

// Map the implicit single-window App_Config into the new window model (prompt §22). Existing
// 0.3.0-alpha apps set only App_Config's window fields and never touch the registry API; create
// registers this derived main window for them, so they run unchanged while the registry becomes the
// single source of truth for "what windows exist". The main window gets the stable id "main" and
// participates_in_lifetime true — the 0.3.0 semantics (§22). Its close behavior comes from
// App_Config.main_window_close_behavior, whose zero value is .Destroy (0.3.0-compatible); an app
// opts into .Hide for the resident pattern (0.4.0 ticket 18) — hide-but-stay-registered on close.
//
// visible / minimized derive from the startup mode (0.4.0 ticket 17 landed the mechanics):
//   - Visible   -> shown (born Visible); the 0.3.0 default.
//   - Minimized -> mapped but iconified: born Visible (the window IS realised and restorable via
//     show/present) with the minimized flag set — the model has no distinct "minimized" status, so
//     the orthogonal minimized bool carries the iconified nuance while status stays Visible.
//   - Hidden    -> not mapped: visible=false, so the record is born Ready; apply_main_window_startup_mode
//     (window.odin) unmaps it and moves it to Hidden.
// Windowless never reaches here — create() does not open a main window in that mode.
main_window_config :: proc(cfg: App_Config) -> Window_Config {
	return Window_Config {
		id                       = MAIN_WINDOW_ID,
		title                    = cfg.title,
		width                    = cfg.width,
		height                   = cfg.height,
		visible                  = cfg.startup == .Visible || cfg.startup == .Minimized,
		minimized                = cfg.startup == .Minimized,
		resizable                = cfg.resizable,
		decorations              = true,
		close_behavior           = cfg.main_window_close_behavior,
		participates_in_lifetime = true,
		route                    = cfg.entry_path,
	}
}
