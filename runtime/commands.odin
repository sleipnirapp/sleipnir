package sleipnir

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:sync"

// Command registry: only explicitly registered commands may be invoked from
// JavaScript. See the "Security boundaries" section of SLEIPNIR_POC.md.
//
// Commands are TYPED. A handler is an ordinary Odin proc over its own request
// and response structs; Sleipnir owns the whole pipeline
//
//     JSON payload -> Req struct -> handler -> Res struct -> JSON response
//
// so application code never touches raw JSON. The registry stays a plain map by
// type-erasing each handler to a rawptr paired with a per-(Req, Res) adapter the
// compiler monomorphizes at registration (see `command`). There is no runtime
// reflection and no per-command generated file.

// Per-invocation context handed to every command handler. It deliberately holds
// no ^App: handlers cannot retain runtime state through it (the ticket-02
// ownership rule). Kept a struct so fields can be added later without changing
// every handler signature.
Command_Context :: struct {
	command:    string,
	user_state: rawptr, // application-owned state (F3); recover it with sleipnir.state(ctx, ^T)
	// The id of the window this invocation originated from (0.4.0 ticket 07, prompt §23). The
	// per-window bridge (bridge.odin) stamps it so a command can tell WHICH window called it;
	// recover it with command_window_id(ctx). Empty when the invocation has no originating
	// window (a headless/internal dispatch) — the runtime never assumes every command has one.
	// It is the window's stable id string, NEVER a native handle (§23: no raw platform handle).
	window_id:  string,
}

// The id of the window a command was invoked from (0.4.0 ticket 07, prompt §23:
// `command_window_id(ctx)`). ok=false when this invocation has no originating window — a
// command invoked outside any window (an internal or headless dispatch) is still valid, so
// callers branch on ok rather than assuming a window always exists. Only the stable id
// crosses here; a native handle never enters the command context (§23/§33).
command_window_id :: proc(ctx: ^Command_Context) -> (id: string, ok: bool) {
	return ctx.window_id, ctx.window_id != ""
}

// Structured error a command handler returns. A zero-value Command_Error (empty
// `code`) means success; any non-empty `code` is a failure surfaced to the
// frontend as `{ code, message, details? }`.
//
// `details` is optional machine-readable context (a field name, a validation
// list) the frontend can branch on — a nil `details` is simply omitted from the
// wire. It must never carry a stack trace or other internal implementation
// detail: the whole struct crosses to production JavaScript (AGENTS.md; brief
// line 376).
//
// Reserved wire codes the runtime itself raises — PROTOCOL_ERROR, UNKNOWN_COMMAND,
// SERIALIZATION_FAILED, INTERNAL_ERROR, plus the capability/fs/task codes — are the
// single-source Error_Code enum in errors.odin (X5). They let the frontend tell
// framework failures apart from an application's own codes. Application handlers
// should use their own codes and avoid the reserved Error_Code set.
Command_Error :: struct {
	code:    string,
	message: string,
	details: json.Value,
}

// Construct a command error: `return {}, command_error("INVALID_NAME", "...")`.
// Pass `details` for structured context the frontend can branch on; omit it (the
// common case) for a bare code/message.
command_error :: proc(code, message: string, details: json.Value = nil) -> Command_Error {
	return {code = code, message = message, details = details}
}

// Uniform adapter stored per command. It knows the handler's concrete Req/Res
// types (baked in at registration) but presents a single type independent of
// them, so the registry can be one homogeneous map.
Command_Adapter :: proc(handler: rawptr, ctx: ^Command_Context, payload: string) -> (result: string, err: Maybe(Command_Error))

// A registered command, type-erased. `handler` is the application's typed proc
// stored as a rawptr; `adapter` is the monomorphized proc that (un)marshals for
// that handler's types. The rawptr round-trip of a proc value is well-defined in
// Odin — a proc value is a pointer — and is the single type-erasure in the
// pipeline; dispatch tests cover that a recovered handler is actually invoked.
// req_info/res_info are captured at registration (F2 type-source) so the headless
// generate walk can describe each command's wire types with no runtime reflection
// on the dispatch path. dispatch() itself only ever reads handler + adapter.
Command_Entry :: struct {
	handler:  rawptr,
	adapter:  Command_Adapter,
	req_info: ^runtime.Type_Info,
	res_info: ^runtime.Type_Info,
}

// Register a typed command handler under `name` on `app`.
//
// `command` is polymorphic over the handler's request ($Req) and response ($Res)
// types. The nested `adapter` literal captures those types from this scope, so
// the compiler emits one adapter per distinct (Req, Res) pair — that adapter, not
// the handler, is what the uniform registry stores. A command with no request or
// no response payload uses an empty struct for that side.
//
// Registration is only valid before run(): once the event loop starts the
// registry is frozen (it is read from the bridge callback without
// synchronisation), so a late register is refused and logged rather than racing
// dispatch. A duplicate name is likewise refused — commands never silently
// overwrite one another.
command :: proc(
	app: ^App,
	name: string,
	handler: proc(ctx: ^Command_Context, req: $Req) -> ($Res, Command_Error),
) {
	if sync.atomic_load(&app.state) != .Created {
		fmt.eprintfln("[sleipnir] command %q ignored: register commands before run()", name)
		return
	}
	// The reserved sleipnir: namespace belongs to runtime capabilities and internal
	// runtime commands; an application command may never claim it (RESERVED_NAMESPACE).
	// register_builtins toggles internal_registration to register the runtime's own
	// reserved names through this same path.
	if !app.internal_registration && is_reserved_name(name) {
		fmt.eprintfln("[sleipnir] command %q ignored: RESERVED_NAMESPACE (the %q prefix is reserved)", name, RESERVED_PREFIX)
		return
	}
	if name in app.commands {
		fmt.eprintfln("[sleipnir] command %q ignored: DUPLICATE_COMMAND", name)
		return
	}
	if name in app.capabilities {
		fmt.eprintfln("[sleipnir] command %q ignored: name already registered as a capability", name)
		return
	}

	// Monomorphized per (Req, Res): owns this command's (de)serialisation.
	adapter :: proc(h: rawptr, ctx: ^Command_Context, payload: string) -> (string, Maybe(Command_Error)) {
		typed := cast(proc(ctx: ^Command_Context, req: Req) -> (Res, Command_Error))(h)

		// The request struct is a transient value the runtime owns for the
		// duration of the handler call, so decode it into temp: its storage is
		// reclaimed with the per-invocation temp arena, never leaked (handlers
		// don't retain runtime state — the registry contract).
		req: Req
		if payload != "" {
			if err := json.unmarshal_string(payload, &req, allocator = context.temp_allocator); err != nil {
				return "", runtime_error(.PROTOCOL_ERROR, "could not decode the command request payload")
			}
		}

		res, cmd_err := typed(ctx, req)
		if cmd_err.code != "" {
			return "", cmd_err
		}

		data, marshal_err := json.marshal(res, allocator = context.temp_allocator)
		if marshal_err != nil {
			return "", runtime_error(.SERIALIZATION_FAILED, "could not encode the command response payload")
		}
		return string(data), nil
	}

	app.commands[name] = Command_Entry {
		handler  = rawptr(handler),
		adapter  = adapter,
		req_info = type_info_of(Req),
		res_info = type_info_of(Res),
	}
}

// Dispatch a parsed request to its registered command. Unregistered commands
// return a structured UNKNOWN_COMMAND error; a handler's structured error is
// surfaced as an error response. Never panics — every path returns a Response.
// `window_id` is the id of the window this request came from (0.4.0 ticket 07). The
// per-window bridge passes it; internal and headless callers omit it (defaulting to ""),
// so a command dispatched without a window still runs — command_window_id then reports
// ok=false. It is stamped onto Command_Context so window-scoped commands (prompt §23) can
// read it; it never reaches the capability path's native view (§23: no raw handle).
dispatch :: proc(app: ^App, request: Request, window_id: string = "") -> Response {
	// Mark the frontend as connected on its reserved handshake (0.5.0 ticket 15). This is the cold/warm
	// marker the macOS deep-link OS adapter reads: a URL delivered before this is a launch link, one after is
	// a live link. Set here (not in the handshake handler) because dispatch has the ^App the handler lacks;
	// UI-thread-only, so no lock. Harmless on Linux (the adapter is a no-op there).
	if request.command == RUNTIME_INFO_COMMAND {
		app.frontend_connected = true
	}

	// Reserved task-control commands are routed first: unlike an app command handler
	// they need the ^App (task registry + worker threads), so they are handled here
	// rather than through the type-erased command registry. They are not
	// permission-gated (tasks are not in the capability config).
	if is_task_command(request.command) {
		return handle_task_command(app, request)
	}

	// Reserved capability-introspection commands (getCapability / listCapabilities,
	// 0.5.0 §2) are routed next, like the task commands: they need the ^App to read the
	// capability registry and are ungated introspection, so they answer regardless of
	// grants and even during shutdown (they mutate nothing).
	if is_capability_introspection(request.command) {
		return handle_capability_introspection(app, request)
	}

	// Capabilities are checked first: they share the RPC name space with commands
	// (a name is unique across both registries), and every capability call funnels
	// through this one choke point, so raw invoke cannot bypass the gate.
	if cap_entry, is_cap := app.capabilities[request.command]; is_cap {
		if deny, denied := authorize(app, cap_entry).?; denied {
			return error_response(request.id, request.command, deny)
		}
		ctx := Capability_Context {
			command    = request.command,
			view       = app.view,
			user_state = app.user_state,
			app        = app,
		}
		result, cap_err := cap_entry.adapter(cap_entry.handler, &ctx, request.payload)
		if err, is_err := cap_err.?; is_err {
			return error_response(request.id, request.command, err)
		}
		return Response{id = request.id, type = "response", ok = true, payload = result}
	}

	// A frontend command arriving after shutdown has begun must not run against an application
	// that is being torn down (prompt §30/§34 "frontend command during stopping"). The reserved
	// capabilities and task-control commands handled above already carry their own shutdown-aware
	// semantics (window/tray/menu ops and task.start → RUNTIME_SHUTTING_DOWN; application.exit →
	// idempotent already-stopping), so this guards the one remaining surface: APPLICATION-registered
	// command handlers. Once state is >= .Stopping they get a structured RUNTIME_SHUTTING_DOWN rather
	// than executing against half-freed state. `>= .Stopping` is the same ordinal shutting-down check
	// the registration/start sites use.
	if sync.atomic_load(&app.state) >= .Stopping {
		return error_response(request.id, request.command, runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down"))
	}

	entry, found := app.commands[request.command]
	if !found {
		return error_response(
			request.id,
			request.command,
			runtime_error(.UNKNOWN_COMMAND, fmt.tprintf("no command registered under %q", request.command)),
		)
	}

	ctx := Command_Context{command = request.command, user_state = app.user_state, window_id = window_id}
	result, cmd_err := entry.adapter(entry.handler, &ctx, request.payload)
	if err, is_err := cmd_err.?; is_err {
		return error_response(request.id, request.command, err)
	}
	return Response{id = request.id, type = "response", ok = true, payload = result}
}

// Build an error Response from a Command_Error, stamping the `operation` (the
// command/capability name) centrally here so every dispatched error carries it
// with zero handler effort (X5). Maps a Command_Error onto the wire Protocol_Error
// shape without duplicating either.
@(private)
error_response :: proc(id, operation: string, err: Command_Error) -> Response {
	return Response {
		id = id,
		type = "response",
		ok = false,
		error = Protocol_Error {
			code = err.code,
			message = err.message,
			operation = operation,
			details = err.details,
		},
	}
}
