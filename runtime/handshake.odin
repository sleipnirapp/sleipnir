package sleipnir

// The frontend/runtime handshake (ticket 07; brief "Protocol handshake", lines
// 457–476). At startup the frontend reads a small set of runtime facts — the
// protocol version it must speak, the runtime version, whether this build serves
// dev or embedded assets, and the target platform — so the SDK can confirm it is
// talking to a compatible runtime before it invokes anything else.
//
// It is exposed as a BUILT-IN COMMAND rather than a new bridge message: this
// reuses the ticket-06 invoke path (validation, versioning, structured errors)
// and adds no new JS-reachable surface. create registers it before any
// application command, so the reserved name is claimed first (a colliding app
// registration is refused by commands.odin).
//
// Detecting an incompatible protocol version needs no special code here: a
// handshake request that carries the wrong `protocol` version is rejected by
// parse_request with PROTOCOL_MISMATCH, exactly like any other invoke — that IS
// the "detect incompatible version and fail with a useful error" path. This
// deliberately stops short of capability negotiation (brief line 476).

// The runtime version, single source of truth. Bump on a release; unlike
// PROTOCOL_VERSION (which gates wire compatibility) this is informational — the
// frontend surfaces it, it does not switch behaviour on it.
RUNTIME_VERSION :: "0.1.0"

// The reserved name of the built-in handshake command. Namespaced so an
// application command can never shadow it; the ticket-08 SDK wraps this as
// runtimeInfo().
RUNTIME_INFO_COMMAND :: "sleipnir.runtimeInfo"

// Whether this build serves the Vite dev server or the compiled-in production
// assets, derived from the same compile-time switch the window uses (ASSET_MODE
// in window.odin). One binary, one mode — never a runtime field.
when ASSET_MODE == "dev" {
	RUNTIME_MODE :: "development"
} else {
	RUNTIME_MODE :: "embedded"
}

// The target platform, taken from the actual compile target so it stays honest as
// the platform seam grows. Only Linux is runtime-tested this effort (AGENTS.md
// platform states); the macOS/Windows arms are seam-ready, not validated.
when ODIN_OS == .Linux {
	PLATFORM :: "linux"
} else when ODIN_OS == .Darwin {
	PLATFORM :: "macos"
} else when ODIN_OS == .Windows {
	PLATFORM :: "windows"
} else {
	PLATFORM :: "unknown"
}

// The runtime facts the frontend reads at startup. The field names are the wire
// contract (camelCase via json tags, to match the SDK's RuntimeInfo type); the
// values are all compile-time constants, so this payload is a pure function of
// the build.
Runtime_Info :: struct {
	protocol_version: int    `json:"protocolVersion"`,
	runtime_version:  string `json:"runtimeVersion"`,
	mode:             string `json:"mode"`,
	platform:         string `json:"platform"`,
}

// The current build's runtime facts. Allocation-free and side-effect-free — a
// plain read of the compile-time constants — so it is cheap to call and trivial
// to test. The built-in command below is a thin wrapper over it.
runtime_info :: proc() -> Runtime_Info {
	return Runtime_Info {
		protocol_version = PROTOCOL_VERSION,
		runtime_version = RUNTIME_VERSION,
		mode = RUNTIME_MODE,
		platform = PLATFORM,
	}
}

// The built-in command handler. A typed command like any other (no request
// payload, a Runtime_Info response), so the runtime marshals its result through
// the ordinary ticket-04 pipeline.
@(private)
runtime_info_command :: proc(ctx: ^Command_Context, req: struct {}) -> (Runtime_Info, Command_Error) {
	return runtime_info(), {}
}

// Register the runtime's built-in commands on `app`. Called by create while the
// app is still Created, before application code registers anything, so a built-in
// name is always claimed first. Kept as one proc so the built-in surface is
// discoverable in a single place rather than scattered through create.
@(private)
register_builtins :: proc(app: ^App) {
	command(app, RUNTIME_INFO_COMMAND, runtime_info_command)
}
