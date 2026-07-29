package sleipnir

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
	command: string,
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
// Reserved codes the runtime itself raises — INVALID_MESSAGE, PROTOCOL_MISMATCH,
// UNKNOWN_COMMAND, INVALID_REQUEST, INTERNAL_ERROR — let the frontend distinguish
// framework failures from an application's own codes (see the six classes the SDK
// maps in frontend/src/sleipnir.ts). PROTOCOL_MISMATCH and INVALID_MESSAGE are the
// protocol-envelope failures raised in protocol.odin/bridge.odin. Application
// handlers should use their own codes and avoid the reserved set.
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
Command_Entry :: struct {
	handler: rawptr,
	adapter: Command_Adapter,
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
	if name in app.commands {
		fmt.eprintfln("[sleipnir] command %q ignored: already registered", name)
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
				return "", command_error("INVALID_REQUEST", "could not decode the command request payload")
			}
		}

		res, cmd_err := typed(ctx, req)
		if cmd_err.code != "" {
			return "", cmd_err
		}

		data, marshal_err := json.marshal(res, allocator = context.temp_allocator)
		if marshal_err != nil {
			return "", command_error("INTERNAL_ERROR", "could not encode the command response payload")
		}
		return string(data), nil
	}

	app.commands[name] = Command_Entry{handler = rawptr(handler), adapter = adapter}
}

// Dispatch a parsed request to its registered command. Unregistered commands
// return a structured UNKNOWN_COMMAND error; a handler's structured error is
// surfaced as an error response. Never panics — every path returns a Response.
dispatch :: proc(app: ^App, request: Request) -> Response {
	entry, found := app.commands[request.command]
	if !found {
		return error_response(
			request.id,
			command_error("UNKNOWN_COMMAND", fmt.tprintf("no command registered under %q", request.command)),
		)
	}

	ctx := Command_Context{command = request.command}
	result, cmd_err := entry.adapter(entry.handler, &ctx, request.payload)
	if err, is_err := cmd_err.?; is_err {
		return error_response(request.id, err)
	}
	return Response{id = request.id, type = "response", ok = true, payload = result}
}

// Build an error Response from a Command_Error, carrying its code, message and
// optional details. Ticket 06 owns the wire contract; this maps a Command_Error
// onto today's Protocol_Error shape without duplicating either.
@(private)
error_response :: proc(id: string, err: Command_Error) -> Response {
	return Response {
		id = id,
		type = "response",
		ok = false,
		error = Protocol_Error{code = err.code, message = err.message, details = err.details},
	}
}
