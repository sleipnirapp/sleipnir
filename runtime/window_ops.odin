package sleipnir

import "core:sync"
import webview "../platform/webview"

// Public window lifecycle operations & Odin window API (0.4.0 ticket 06, prompt §6/§9/§21).
// Ticket 05 gave the application a tested, headless window model + registry; this file adds the
// operations that DRIVE it: creating further windows, showing / hiding / focusing them, and the
// crisply distinct close / hide / destroy semantics (§21), plus the last-participating-window
// exit decision that consumes ticket 04's lifetime policy. Each operation enforces the window
// state machine (is_valid_window_transition, window_registry.odin) so an out-of-order effect
// fails clearly, emits the typed window event it causes (window_events.odin), and returns a
// structured Command_Error — never a raw native pointer, never a crash.
//
// The four terms are kept exactly distinct (prompt §21), in this file and its events/errors:
//
//   - Hide          window_hide / close with .Hide behavior — stays registered, WebView + frontend
//                   state alive, can be shown again.
//   - Close request window_close — follows the window's configured close_behavior; may hide or
//                   destroy; may begin application exit ONLY through the lifetime policy (§9).
//   - Destroy       window_destroy / close with .Destroy behavior — native resource gone, removed
//                   from the registry, no future event may target it.
//   - Application   exit — request_exit / begin_shutdown (lifecycle.odin), a global shutdown; a
//                   window close reaches it only via the last-participating-window rule below.
//
// Threading (prompt §29): these are UI-thread-only — they touch the WebView, which is not
// thread-safe. Registry mutation is mutex-guarded (via the window_registry helpers), but the
// native seam calls and event emits run OUTSIDE any lock (§29: "locks are not held while
// invoking frontend callbacks"). A ^Window obtained here stays valid for the whole op because
// only this UI thread ever frees a record (window_unregister below); background readers
// (window_list / window_count / window_participating_count) only ever copy under the lock.
//
// What ticket 06 deliberately does NOT do (it lands in ticket 07): loading a per-window frontend
// (dev vs embedded), binding a per-window RPC bridge, and generalising the native run loop so a
// secondary window can close without ending the whole loop, plus TARGETING an event at a
// specific window. In today's single-window runtime the one registered window is "main", whose
// native handle IS app.view; window_create mints the native window and registers it, and 07
// makes such windows actually load content and participate in the loop.

// Create a new application window (prompt §6 create_window). Validates the request before
// touching the platform seam (window_precheck) so an invalid id / duplicate / shutdown never
// leaks a native window, then opens the native window, registers it, and emits created → ready
// (→ shown when the window is visible). Returns the new window's public metadata, or a
// structured error. UI-thread-only.
//
// The exact frontend that loads into the window — and the per-window bridge — is ticket 07; here
// the window is created and tracked (its route recorded in the registry) so 07 has a registered
// window to load. Native handles never cross back out: the caller drives the window by its id.
create_window :: proc(app: ^App, config: Window_Config) -> (Window_Info, Maybe(Command_Error)) {
	if err := window_precheck(app, config.id); err != nil {
		return {}, err
	}
	// Resolve (and validate) the window's frontend route BEFORE touching the platform seam, so an
	// invalid route (INVALID_WINDOW_ROUTE) never leaks a native window (0.4.0 ticket 07, §10).
	url, route_err := resolve_window_url(app, config.route)
	if route_err != nil {
		return {}, route_err
	}
	inst, ok := webview.open(config.title, config.width, config.height, config.resizable, app.config.debug)
	if !ok {
		return {}, runtime_error(.WINDOW_CREATION_FAILED, "the native window could not be created")
	}
	win, rerr := window_register(app, config, inst)
	if rerr != nil {
		// Lost an admission race after precheck (only possible if a concurrent op mutated the
		// registry between the precheck and here — creation is UI-thread-only, so this is a
		// defensive path). Tear the just-opened native window down so nothing leaks.
		webview.destroy(inst)
		return {}, rerr
	}
	// Wire the window into the runtime BEFORE loading its frontend (0.4.0 ticket 07): bind the
	// per-window RPC bridge so the page's first invokes are tagged and answered on this view, and
	// intercept the native close so the toolkit never quits the shared loop or ignores the close
	// behavior. Then load the resolved route.
	wire_window(app, win)
	if lerr := load_window_content(app, win, url); lerr != nil {
		// Frontend load failed: tear down the native window and the record (which frees the bridge)
		// so a half-loaded window never lingers in the registry.
		webview.destroy(inst)
		window_unregister(app, win.id)
		return {}, lerr
	}
	emit_window_event(app, EVENT_WINDOW_CREATED, Window_Event{window_id = win.id})
	emit_window_event(app, EVENT_WINDOW_READY, Window_Event{window_id = win.id})
	if sync.atomic_load(&win.status) == .Visible {
		emit_window_event(app, EVENT_WINDOW_SHOWN, Window_Event{window_id = win.id})
	}
	return window_info(win), nil
}

// Look up a window's public metadata by id (prompt §6 get_window). found = false → the window
// command (ticket 08) raises WINDOW_NOT_FOUND. Never returns the native handle (§5). Thread-safe.
get_window :: proc(app: ^App, id: string) -> (info: Window_Info, found: bool) {
	win, ok := window_lookup(app, id)
	if !ok {
		return {}, false
	}
	return window_info(win), true
}

// Snapshot the public metadata of every registered window (prompt §6 list_windows). A thin alias
// over the registry snapshot so the public window API reads in the prompt's vocabulary; the
// allocator defaults to a per-call temp arena. Never returns native handles (§5). Thread-safe.
list_windows :: proc(app: ^App, allocator := context.temp_allocator) -> []Window_Info {
	return window_list(app, allocator)
}

// Show a window, restoring a hidden one (prompt §6 show_window / §21 Hide is reversible). Legal
// from Ready or Hidden; already-Visible is an idempotent success. Emits sleipnir:window:shown.
// UI-thread-only.
show_window :: proc(app: ^App, id: string) -> Maybe(Command_Error) {
	win, found := window_lookup(app, id)
	if !found {
		return runtime_error(.WINDOW_NOT_FOUND, "no window with this id is registered")
	}
	cur := sync.atomic_load(&win.status)
	if cur == .Destroyed {
		return runtime_error(.WINDOW_DESTROYED, "the window has been destroyed")
	}
	if cur == .Visible {
		return nil // already shown — idempotent
	}
	if !is_valid_window_transition(cur, .Visible) {
		return runtime_error(.WINDOW_OPERATION_FAILED, "the window cannot be shown from its current state")
	}
	if win.view != nil && !webview.show(win.view) {
		return runtime_error(.WINDOW_OPERATION_FAILED, "the native window could not be shown")
	}
	sync.atomic_store(&win.status, Window_Status.Visible)
	emit_window_event(app, EVENT_WINDOW_SHOWN, Window_Event{window_id = win.id})
	return nil
}

// Hide a window, keeping it registered and its WebView + frontend state alive (prompt §6
// hide_window / §21 Hide). Legal from Ready or Visible; already-Hidden is an idempotent success.
// Emits sleipnir:window:hidden. UI-thread-only.
hide_window :: proc(app: ^App, id: string) -> Maybe(Command_Error) {
	win, found := window_lookup(app, id)
	if !found {
		return runtime_error(.WINDOW_NOT_FOUND, "no window with this id is registered")
	}
	cur := sync.atomic_load(&win.status)
	if cur == .Destroyed {
		return runtime_error(.WINDOW_DESTROYED, "the window has been destroyed")
	}
	if cur == .Hidden {
		return nil // already hidden — idempotent
	}
	if !is_valid_window_transition(cur, .Hidden) {
		return runtime_error(.WINDOW_OPERATION_FAILED, "the window cannot be hidden from its current state")
	}
	if win.view != nil && !webview.hide(win.view) {
		return runtime_error(.WINDOW_OPERATION_FAILED, "the native window could not be hidden")
	}
	sync.atomic_store(&win.status, Window_Status.Hidden)
	emit_window_event(app, EVENT_WINDOW_HIDDEN, Window_Event{window_id = win.id})
	return nil
}

// Focus (raise + give keyboard focus to) a window (prompt §6 focus_window). Requires the window
// to exist and be visible: a hidden or not-yet-shown window is refused with WINDOW_NOT_READY
// (show it first) rather than silently shown. Emits sleipnir:window:focused. UI-thread-only.
focus_window :: proc(app: ^App, id: string) -> Maybe(Command_Error) {
	win, found := window_lookup(app, id)
	if !found {
		return runtime_error(.WINDOW_NOT_FOUND, "no window with this id is registered")
	}
	cur := sync.atomic_load(&win.status)
	if cur == .Destroyed {
		return runtime_error(.WINDOW_DESTROYED, "the window has been destroyed")
	}
	if cur != .Visible {
		return runtime_error(.WINDOW_NOT_READY, "the window must be visible to receive focus")
	}
	if win.view != nil && !webview.focus(win.view) {
		return runtime_error(.WINDOW_OPERATION_FAILED, "the native window could not be focused")
	}
	emit_window_event(app, EVENT_WINDOW_FOCUSED, Window_Event{window_id = win.id})
	return nil
}

// Request a normal window close (prompt §6 close_window / §21 Close request). Emits
// sleipnir:window:close-requested carrying the configured close_behavior, then follows that
// behavior: .Hide hides the window (it stays registered and alive), .Destroy destroys it. A
// close never cancels (prompt §9, no frontend veto this release) — the configured behavior
// decides. Destroying the last participating window may begin application exit, per the lifetime
// policy (see window_destroy_core). UI-thread-only.
close_window :: proc(app: ^App, id: string) -> Maybe(Command_Error) {
	win, found := window_lookup(app, id)
	if !found {
		return runtime_error(.WINDOW_NOT_FOUND, "no window with this id is registered")
	}
	if sync.atomic_load(&win.status) == .Destroyed {
		return runtime_error(.WINDOW_DESTROYED, "the window has been destroyed")
	}
	behavior := win.config.close_behavior
	emit_window_event(
		app,
		EVENT_WINDOW_CLOSE_REQUESTED,
		Window_Close_Requested_Event{window_id = win.id, close_behavior = close_behavior_string(behavior)},
	)
	switch behavior {
	case .Hide:
		// A close that hides keeps the window registered and alive; no exit can follow.
		return hide_window(app, id)
	case .Destroy:
		emit_window_event(app, EVENT_WINDOW_CLOSED, Window_Event{window_id = win.id})
		return window_destroy_core(app, win)
	}
	return nil
}

// Destroy a window regardless of its configured close behavior (prompt §6 destroy_window / §21
// Destroy). The native resource is torn down, the record removed from the registry, and no
// future event may target the window. Destroying the last participating window applies the
// lifetime policy. UI-thread-only.
destroy_window :: proc(app: ^App, id: string) -> Maybe(Command_Error) {
	win, found := window_lookup(app, id)
	if !found {
		return runtime_error(.WINDOW_NOT_FOUND, "no window with this id is registered")
	}
	if sync.atomic_load(&win.status) == .Destroyed {
		return runtime_error(.WINDOW_DESTROYED, "the window has been destroyed")
	}
	return window_destroy_core(app, win)
}

// The shared teardown both destroy_window and a .Destroy-behavior close funnel through. Marks the
// window Closing → Destroyed, emits sleipnir:window:destroyed (terminal — the last event this
// window ever gets, while the record is still alive to name it), tears down the native resource,
// removes the record, and finally applies the last-participating-window exit rule.
//
// Native teardown is guarded so the single main window's handle — which IS app.view and is
// destroyed once, centrally, by destroy() — is never double-freed: only a window with its OWN
// distinct native handle (a secondary window, ticket 07) is torn down here (prompt §5's
// "destroyed windows are removed deterministically" without disturbing the app-owned view).
//
// Exit rule (prompt §2/§9/§14): after the record is gone, if it participated in the lifetime and
// no participating window remains and the policy exits on the last window, request application
// exit with Last_Window_Closed. request_exit is first-wins (lifecycle.odin), so it is a safe
// no-op if shutdown was already claimed, and it unblocks the loop only when a live one exists.
@(private)
window_destroy_core :: proc(app: ^App, win: ^Window) -> Maybe(Command_Error) {
	id := win.id
	view := win.view
	participated := win.config.participates_in_lifetime

	sync.atomic_store(&win.status, Window_Status.Closing)
	sync.atomic_store(&win.status, Window_Status.Destroyed)
	emit_window_event(app, EVENT_WINDOW_DESTROYED, Window_Event{window_id = id})

	// Only tear down a window's OWN native handle. The main window shares app.view (torn down by
	// destroy()); tearing it down here as well would double-free it. A secondary window's
	// webview.destroy disconnects its own native handlers (incl. the close interception); the main
	// window's handle LIVES ON, so its close handler must be disconnected explicitly here — before
	// window_unregister frees the per-window bridge the handler carries — or a later user close
	// would reach a freed pointer (0.4.0 ticket 07).
	if view != nil && view != app.view {
		webview.destroy(view)
	} else if view != nil {
		webview.disconnect_close(view)
	}
	window_unregister(app, id)

	if participated && exits_on_last_window_close(app) && window_participating_count(app) == 0 {
		request_exit(app, .Last_Window_Closed)
	}
	return nil
}

// The kebab-case wire spelling of a close behavior — the closeBehavior string in the window
// contract, the close-requested event, and the TS "destroy" | "hide" union (prompt §4/§7/§11).
// An explicit switch, like the window-status and exit-reason spellings, so the wire word is
// chosen deliberately and never allocates.
close_behavior_string :: proc(behavior: Window_Close_Behavior) -> string {
	switch behavior {
	case .Destroy: return "destroy"
	case .Hide:    return "hide"
	}
	return "destroy"
}

// The reserved command backing sleipnir.window.current() (0.4.0 ticket 07, prompt §7/§10). Under
// the reserved sleipnir: namespace so no application command can shadow it; registered in
// register_builtins. It maps the per-window bridge's stamped id (command_window_id) into the
// window's own identity — so "each WebView knows its own window id" without any URL parsing (§10).
WINDOW_CURRENT_COMMAND :: "sleipnir:window:current"

// The response of sleipnir:window:current — the id of the window that invoked it. Its json tag is
// the wire contract the TS SDK's CurrentWindow type surfaces.
Current_Window :: struct {
	id: string `json:"id"`,
}

// Built-in handler for sleipnir:window:current. Reads the originating window id off the command
// context (stamped by the per-window bridge). An invocation with no originating window — a
// context that never came through a window's bridge — is a WINDOW_NOT_FOUND, so the frontend gets
// a structured error rather than an empty id.
@(private)
current_window_command :: proc(ctx: ^Command_Context, req: struct {}) -> (Current_Window, Command_Error) {
	id, ok := command_window_id(ctx)
	if !ok {
		return {}, runtime_error(.WINDOW_NOT_FOUND, "this invocation has no originating window")
	}
	return Current_Window{id = id}, {}
}
