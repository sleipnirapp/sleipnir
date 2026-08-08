package sleipnir

import "core:encoding/json"
import "core:fmt"
import "core:sync"
import webview "../platform/webview"

// Typed window lifecycle events (0.4.0 ticket 06, prompt §11 event list). Windows are
// first-class now, so each window operation that the runtime DRIVES emits a typed runtime
// event the frontend can react to. They ride the same __sleipnir_receive channel and typed
// event registry as the task and application-lifecycle events (events.odin / lifecycle.odin) —
// no second event system (prompt §11: "extend the current typed event system").
//
// Only the events the platform adapter can observe RELIABLY are implemented (prompt §11
// "avoid pretending to support events that the platform adapter cannot observe correctly").
// Every event below is produced BY the Odin operation that causes it (window_show emits
// `shown`, window_close emits `close-requested`, …), so it is genuinely observable. The one
// listed-but-omitted event is `sleipnir:window:blurred`: a spontaneous window-manager focus
// loss is not driven by any runtime op and needs GTK focus-out signal wiring to observe
// honestly; it is intentionally not registered this release rather than faked. Cross-window
// event TARGETING (delivering to a specific window rather than the current one) is ticket 07;
// today's single-window runtime delivers these on the one live window like every other emit.

// Reserved window event names (prompt §11). `focused` is emitted when a runtime op focuses a
// window; `blurred` is deliberately absent (see the file comment). `closed` marks a close
// request that resolved by destruction; `destroyed` is terminal — no event targets a window
// after it (prompt §11 "destroyed is terminal").
EVENT_WINDOW_CREATED :: "sleipnir:window:created"
EVENT_WINDOW_READY :: "sleipnir:window:ready"
EVENT_WINDOW_SHOWN :: "sleipnir:window:shown"
EVENT_WINDOW_HIDDEN :: "sleipnir:window:hidden"
EVENT_WINDOW_FOCUSED :: "sleipnir:window:focused"
EVENT_WINDOW_CLOSE_REQUESTED :: "sleipnir:window:close-requested"
EVENT_WINDOW_CLOSED :: "sleipnir:window:closed"
EVENT_WINDOW_DESTROYED :: "sleipnir:window:destroyed"
// Richer-window-control events (0.5.0 ticket 14, prompt §9/§11/§15). Each is produced BY the control
// op that causes it (set_window_size emits `resized`, minimize_window emits `minimized`, …), so it is
// genuinely observable — the same "emit only what the op drives" rule as shown/hidden. The listed
// `sleipnir:window:moved` is deliberately ABSENT (like `blurred`): setPosition is unavailable on
// Wayland and a spontaneous compositor-driven move needs GTK configure-event wiring to observe
// honestly, so it is not registered this release rather than faked (prompt §11).
EVENT_WINDOW_RESIZED :: "sleipnir:window:resized"
EVENT_WINDOW_MINIMIZED :: "sleipnir:window:minimized"
EVENT_WINDOW_MAXIMIZED :: "sleipnir:window:maximized"
EVENT_WINDOW_RESTORED :: "sleipnir:window:restored"

// Payload carried by every window event except close-requested: just the window it concerns
// (prompt §11 WindowEvent). The camelCase json tag is the wire contract the TS/contract
// tickets (08/12) surface.
Window_Event :: struct {
	window_id: string `json:"windowId"`,
}

// Payload for resized (0.5.0 ticket 14, prompt §11): which window, and the new logical size it was
// resized to. Emitted by set_window_size, so the size carried is the size the op applied. minimized /
// maximized / restored carry no extra data, so they reuse the plain Window_Event above.
Window_Resized_Event :: struct {
	window_id: string `json:"windowId"`,
	width:     int    `json:"width"`,
	height:    int    `json:"height"`,
}

// Payload for close-requested (prompt §11 WindowCloseRequestedEvent): which window, and what
// its configured close behavior will do (`destroy` or `hide`), so the frontend can react
// before the effect lands. Frontend CANCELLATION of the close is explicitly out of scope this
// release (prompt §9) — the configured behavior decides the outcome.
Window_Close_Requested_Event :: struct {
	window_id:      string `json:"windowId"`,
	close_behavior: string `json:"closeBehavior"`,
}

// Register the reserved window events. Called from register_builtins (handshake.odin) while
// the internal-registration flag is set, so the reserved sleipnir: names pass register_event's
// namespace guard, exactly like the task and lifecycle events.
@(private)
register_window_events :: proc(app: ^App) {
	register_event(app, EVENT_WINDOW_CREATED, Window_Event)
	register_event(app, EVENT_WINDOW_READY, Window_Event)
	register_event(app, EVENT_WINDOW_SHOWN, Window_Event)
	register_event(app, EVENT_WINDOW_HIDDEN, Window_Event)
	register_event(app, EVENT_WINDOW_FOCUSED, Window_Event)
	register_event(app, EVENT_WINDOW_CLOSE_REQUESTED, Window_Close_Requested_Event)
	register_event(app, EVENT_WINDOW_CLOSED, Window_Event)
	register_event(app, EVENT_WINDOW_DESTROYED, Window_Event)
	// Richer-window-control events (0.5.0 ticket 14). `moved` is intentionally not registered (see the
	// event-name block above) — the runtime does not fake an event it cannot observe honestly on Wayland.
	register_event(app, EVENT_WINDOW_RESIZED, Window_Resized_Event)
	register_event(app, EVENT_WINDOW_MINIMIZED, Window_Event)
	register_event(app, EVENT_WINDOW_MAXIMIZED, Window_Event)
	register_event(app, EVENT_WINDOW_RESTORED, Window_Event)
}

// Emit a window event on the same __sleipnir_receive channel as emit(), driven by the window
// op that causes it. Like emit_lifecycle it is best-effort and self-silencing: it no-ops when
// there is no live delivery target (nil WebView, or the app is not Running — the headless unit
// tests and the pre/post-loop windows), so an op's state + registry effects always run while
// delivery simply drops when nobody can receive it. This mirrors emit()'s Running guard
// (events.odin) — a window event only makes sense to a live page — without emit()'s log noise
// on the expected headless drops. Native handles never appear in the payload (prompt §5/§33).
@(private)
emit_window_event :: proc(app: ^App, event: string, payload: $T) {
	if app.view == nil || sync.atomic_load(&app.state) != .Running {
		return
	}
	data, marshal_err := json.marshal(payload, allocator = context.temp_allocator)
	if marshal_err != nil {
		return
	}
	message, ok := serialize_event(event, string(data))
	if !ok {
		return
	}
	webview.eval(app.view, fmt.tprintf("window.__sleipnir_receive(%s)", message))
}
