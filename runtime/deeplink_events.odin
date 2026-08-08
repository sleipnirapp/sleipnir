package sleipnir

// Typed deep-link-opened event (0.5.0 ticket 13, prompt §7/§18/§24). A deep link arriving while the app
// runs NEVER invokes an arbitrary Odin procedure and NEVER navigates the WebView (prompt §7): the runtime
// emits a single typed event carrying the received link, and the application decides how to interpret the
// route. The event rides the same __sleipnir_receive channel and typed registry as the shortcut, menu,
// window and task events (events.odin) — no second event system. It is application-scoped (a deep link is
// not tied to a window), so it broadcasts to every live window, exactly like the shortcut/notification
// activation events. No generator change is needed — reserved events already flow through the contract.

// Reserved deep-link event name (prompt §7). The frontend subscribes through sleipnir.deepLinks.onOpen(cb).
EVENT_DEEP_LINK_OPENED :: "sleipnir:deep-links:opened"

// Register the reserved deep-link event. Called from register_builtins (handshake.odin) while the
// internal-registration flag is set, so the reserved sleipnir: name passes register_event's namespace
// guard, exactly like the shortcut, notification, menu, window and task events. The payload is Deep_Link
// (deeplinks.odin) — the same type getInitial returns, so link data has one wire shape.
@(private)
register_deep_link_events :: proc(app: ^App) {
	register_event(app, EVENT_DEEP_LINK_OPENED, Deep_Link)
}
