package sleipnir

// Odin -> JavaScript events. Proves runtime-initiated communication that is
// independent of command responses (e.g. the counter:tick demo event).
//
// SCAFFOLD: not yet implemented.

// Emit an event with a JSON payload to the frontend.
emit :: proc(app: ^App, event: string, payload: string) {
	// TODO: serialise an event message and inject it into the WebView.
}
