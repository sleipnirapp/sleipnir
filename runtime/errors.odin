package sleipnir

import "core:encoding/json"
import "core:reflect"

// The single source of truth for the runtime's WIRE-TIER error codes (ticket X5,
// docs/error-model.md). Declaring them once as an Odin enum lets the headless
// `generate` walk reflect the members into the TypeScript `SleipnirErrorCode`
// union and the contract's `"errors"` list — the enum member name IS the wire
// code, so TS is derived and can never drift from what the runtime emits.
//
// Only these WIRE codes cross the RPC boundary (they can appear in a JS `catch`).
// Two other tiers live elsewhere and deliberately never enter this enum, so every
// member of the generated union stays reachable:
//
//   - registration/startup codes (DUPLICATE_COMMAND, RESERVED_NAMESPACE, …) are
//     raised before the WebView exists and are logged/refused at registration;
//   - generate/CLI codes (UNSUPPORTED_CONTRACT_TYPE, …) are CLI non-zero exits.
//
// The member names are spelled EXACTLY as the wire strings; error_code_string
// returns the reflected member name, so there is no second literal to maintain.
Error_Code :: enum {
	// Capability gate (F1)
	CAPABILITY_DENIED,
	CAPABILITY_UNAVAILABLE,
	UNKNOWN_CAPABILITY,
	// Dialog / clipboard (S1)
	DIALOG_FAILED,
	CLIPBOARD_READ_FAILED,
	CLIPBOARD_WRITE_FAILED,
	// Filesystem (S4/S5)
	PATH_NOT_ALLOWED,
	PATH_TRAVERSAL,
	PATH_NOT_FOUND,
	INVALID_PATH,
	SYMLINK_ESCAPE,
	READ_FAILED,
	WRITE_FAILED,
	DIRECTORY_READ_FAILED,
	DIRECTORY_CREATE_FAILED,
	REMOVE_FAILED,
	// Tasks (S2)
	TASK_NOT_FOUND,
	TASK_ALREADY_FINISHED,
	TASK_CANCELLED,
	TASK_FAILED,
	INVALID_TASK_REQUEST,
	// Lifecycle (X6)
	RUNTIME_SHUTTING_DOWN,
	// Transport / generic (X5 — the granular parse/version/decode codes collapse
	// into PROTOCOL_ERROR; the specific failure is carried in details.reason)
	PROTOCOL_ERROR,
	SERIALIZATION_FAILED,
	UNKNOWN_COMMAND,
	INTERNAL_ERROR,
}

// The wire string for a code: its enum member name, resolved by reflection. The
// name is a static string in the binary's type table, so this neither allocates
// nor can desynchronise from the enum declaration.
error_code_string :: proc(code: Error_Code) -> string {
	name, ok := reflect.enum_name_from_value(code)
	if !ok {
		return "INTERNAL_ERROR"
	}
	return name
}

// Build a Command_Error carrying a wire Error_Code. The convenience path for
// runtime-raised failures (the capability gate, dialogs, filesystem, tasks) so
// call sites name the enum member, not a stringly-typed code.
runtime_error :: proc(code: Error_Code, message: string, details: json.Value = nil) -> Command_Error {
	return Command_Error{code = error_code_string(code), message = message, details = details}
}
