package sleipnir

import "core:fmt"
import webview "../platform/webview"

// Odin -> JavaScript events. Proves runtime-initiated communication that is
// independent of command responses (e.g. the counter:tick demo event).
//
// Events travel the separate __sleipnir_receive channel decided in ticket 03:
// the runtime evaluates a call to the receiver the SDK installs, passing the
// serialised event message as its argument. This is distinct from the invoke
// request/response path, which rides a bound native function.

// Emit an event to the frontend. `payload` is raw JSON text — an event owns the
// marshalling of its own payload type, mirroring command handlers. Returns false
// (and logs) when the payload is not valid JSON, so a malformed event is dropped
// rather than injected into the page. Safe to call from any thread: webview.eval
// marshals the injection onto the run-loop thread.
emit :: proc(app: ^App, event: string, payload: string) -> bool {
	message, ok := serialize_event(event, payload)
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
