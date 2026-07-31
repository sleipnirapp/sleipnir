package sleipnir

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:sync"
import webview "../platform/webview"

// Odin -> JavaScript events (ticket S3). Applications register TYPED events; the
// frontend consumes them through generated, type-safe wrappers. This is a third
// registry beside app.commands / app.capabilities — deliberately thinner (only the
// payload type). There is no second event system: emit still rides the same
// __sleipnir_receive channel it always has.
//
// Events travel the separate __sleipnir_receive channel: the runtime evaluates a
// call to the receiver the SDK installs, passing the serialised event message as
// its argument. This is distinct from the invoke request/response path.

// A registered event. Thinner than a command/capability entry: an event has no
// request/response, only its payload type, captured at registration (F2) so the
// generate walk can describe it and emit can enforce it.
Event_Entry :: struct {
	payload_info: ^runtime.Type_Info,
}

// Register a typed application event. Mirrors command()/capability(): Created-only,
// duplicate-name refused, and the reserved sleipnir: namespace is refused for
// application registrations (RESERVED_NAMESPACE). Events are a separate namespace —
// a name may be both a command and an event (different channels).
//
//	register_event(app, "notes:changed", Notes_Changed)
register_event :: proc(app: ^App, name: string, $Payload: typeid) {
	if sync.atomic_load(&app.state) != .Created {
		fmt.eprintfln("[sleipnir] event %q ignored: register events before run()", name)
		return
	}
	if !app.internal_registration && is_reserved_name(name) {
		fmt.eprintfln("[sleipnir] event %q ignored: RESERVED_NAMESPACE (the %q prefix is reserved)", name, RESERVED_PREFIX)
		return
	}
	if name in app.events {
		fmt.eprintfln("[sleipnir] event %q ignored: DUPLICATE_EVENT", name)
		return
	}
	app.events[name] = Event_Entry{payload_info = type_info_of(Payload)}
}

// Emit a registered event to the frontend with a typed payload the runtime
// marshals to JSON for you — `emit(app, "notes:changed", Notes_Changed{...})`.
// Enforced against the registry (S3): an unregistered name or a payload whose type
// differs from the registered one is dropped and logged (registered ≡ emitted ≡
// generated). Returns false when the event was dropped for any reason. Safe to call
// from any thread: webview.eval marshals the injection onto the run-loop thread.
emit :: proc(app: ^App, event: string, payload: $T) -> bool {
	// Post-shutdown guard: once the app is no longer Running its WebView is being
	// (or has been) torn down, so drop the event instead of injecting into a dead
	// page. Read atomically because emit may run on a background thread while the
	// UI thread transitions the state (this is the fix for the POC teardown race).
	//
	// Residual, accepted race (documented): a worker can pass this check, be
	// preempted, and have run() move to .Closing before the eval below. This is NOT
	// a WebView use-after-free — shutdown_tasks joins the worker, so an in-flight
	// eval completes before destroy() frees the WebView; it relies on the platform
	// webview.eval seam being a safe no-op after the run loop has exited. A teardown
	// handshake that blocks new evals is deferred as post-0.3.0 X6 hardening.
	if sync.atomic_load(&app.state) != .Running {
		return false
	}
	// Enforce the registry: the event must be declared, and its payload type must
	// match what was registered. This is what makes the generated wrapper's payload
	// type real rather than advisory. Cost is a map lookup + one pointer compare.
	entry, registered := app.events[event]
	if !registered {
		fmt.eprintfln("[sleipnir] dropped event %q: not registered (call register_event first)", event)
		return false
	}
	if type_info_of(T) != entry.payload_info {
		fmt.eprintfln("[sleipnir] dropped event %q: payload type does not match the registered type", event)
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
