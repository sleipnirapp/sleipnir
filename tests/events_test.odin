package tests

import "core:testing"
import sleipnir "../runtime"

// Typed event registry units (events.odin, S3). The registration rules mirror
// commands/capabilities; the enforced-emit DROP paths (unregistered name, wrong
// payload type) are testable headless because emit returns false before it ever
// touches the WebView. The success path (which calls webview.eval) is covered by
// the hello example end-to-end, not here.

Alpha_Payload :: struct {
	value: int `json:"value"`,
}
Beta_Payload :: struct {
	other: string `json:"other"`,
}

@(private = "file")
new_event_app :: proc() -> sleipnir.App {
	return sleipnir.App{events = make(map[string]sleipnir.Event_Entry)}
}

@(test)
register_event_adds_a_typed_entry :: proc(t: ^testing.T) {
	app := new_event_app()
	defer delete(app.events)

	sleipnir.register_event(&app, "notes:changed", Alpha_Payload)
	entry, found := app.events["notes:changed"]
	testing.expect(t, found)
	testing.expect(t, entry.payload_info != nil)
}

@(test)
register_event_refuses_duplicate :: proc(t: ^testing.T) {
	app := new_event_app()
	defer delete(app.events)

	sleipnir.register_event(&app, "notes:changed", Alpha_Payload)
	sleipnir.register_event(&app, "notes:changed", Beta_Payload)
	testing.expect_value(t, len(app.events), 1)
}

@(test)
register_event_refuses_reserved_namespace :: proc(t: ^testing.T) {
	app := new_event_app()
	defer delete(app.events)

	sleipnir.register_event(&app, "sleipnir:task:started", Alpha_Payload)
	testing.expect_value(t, len(app.events), 0)
}

@(test)
emit_drops_an_unregistered_event :: proc(t: ^testing.T) {
	app := new_event_app()
	defer delete(app.events)
	// Running so the post-shutdown guard passes; the unregistered check then returns
	// false before any WebView call (view is nil).
	app.state = .Running

	testing.expect(t, !sleipnir.emit(&app, "notes:changed", Alpha_Payload{value = 1}))
}

@(test)
emit_drops_a_type_mismatch :: proc(t: ^testing.T) {
	app := new_event_app()
	defer delete(app.events)
	app.state = .Created
	sleipnir.register_event(&app, "notes:changed", Alpha_Payload)
	app.state = .Running

	// Registered as Alpha_Payload; emitting Beta_Payload is dropped before eval.
	testing.expect(t, !sleipnir.emit(&app, "notes:changed", Beta_Payload{other = "x"}))
}
