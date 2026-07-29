package sleipnir

import "core:encoding/json"
import "core:fmt"
import "core:sync"
import webview "../platform/webview"

// Odin -> JavaScript events. Proves runtime-initiated communication that is
// independent of command responses (e.g. the counter:tick demo event).
//
// Events travel the separate __sleipnir_receive channel decided in ticket 03:
// the runtime evaluates a call to the receiver the SDK installs, passing the
// serialised event message as its argument. This is distinct from the invoke
// request/response path, which rides a bound native function.

// Emit an event to the frontend with a typed payload the runtime marshals to JSON
// for you — `emit(app, "counter:tick", Tick{count = 1})`. This mirrors the typed
// command path: application code hands over an ordinary Odin value, not hand-rolled
// JSON. Returns false (and logs) when the payload cannot be marshalled, so a bad
// event is dropped rather than injected into the page. Safe to call from any
// thread: webview.eval marshals the injection onto the run-loop thread.
emit :: proc(app: ^App, event: string, payload: $T) -> bool {
	// Post-shutdown guard: once the app is no longer Running its WebView is being
	// (or has been) torn down, so drop the event instead of injecting into a dead
	// page. Read atomically because emit may run on a background thread while the
	// UI thread transitions the state (this is the fix for the POC teardown race).
	if sync.atomic_load(&app.state) != .Running {
		return false
	}
	data, marshal_err := json.marshal(payload, allocator = context.temp_allocator)
	if marshal_err != nil {
		fmt.eprintfln("[sleipnir] dropped event %q: could not marshal payload (%v)", event, marshal_err)
		return false
	}
	message, ok := serialize_event(event, string(data))
	if !ok {
		fmt.eprintfln("[sleipnir] dropped event %q: payload is not valid JSON", event)
		return false
	}
	// JSON is a subset of JavaScript expression syntax, so the serialised message
	// doubles as the object-literal argument to the SDK's receiver.
	js := fmt.tprintf("window.__sleipnir_receive(%s)", message)
	webview.eval(app.view, js)
	return true
}
