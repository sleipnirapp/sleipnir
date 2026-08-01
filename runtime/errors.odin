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
	// Application lifecycle (0.4.0 §20/§31). Seeded by the lifecycle ticket (03) so the
	// enum — and the TypeScript SleipnirErrorCode union derived from it — already carries
	// the application-tier codes; the TypeScript exit command (ticket 08/19) routes its
	// structured failures through them. Each later subsystem extends this enum the same
	// additive way (window/menu/tray codes follow in their own tickets).
	APPLICATION_NOT_RUNNING,     // an exit/lifecycle op was asked of an app that is not Running
	APPLICATION_ALREADY_STOPPING, // exit requested again after shutdown already began (first reason wins)
	APPLICATION_STOPPED,         // an op was asked of an app whose loop has already stopped
	APPLICATION_EXIT_DENIED,     // the capability gate refused a frontend-initiated exit
	// Window model & registry (0.4.0 §5/§31). Seeded additively by the window registry ticket (05),
	// like the application-tier codes above: the registry raises WINDOW_ALREADY_EXISTS /
	// INVALID_WINDOW_CONFIG today, and the frontend-facing window commands (tickets 06/08) route
	// their WINDOW_NOT_FOUND / WINDOW_DESTROYED / creation / operation failures through the rest.
	WINDOW_NOT_FOUND,         // no registered window has the given id
	WINDOW_ALREADY_EXISTS,    // a window with that id is already registered (duplicate rejection)
	WINDOW_DESTROYED,         // an op was asked of a window whose native handle is already destroyed
	WINDOW_CREATION_FAILED,   // the native window could not be created
	WINDOW_OPERATION_FAILED,  // a window operation (title/size/show/hide/close) failed at the seam
	WINDOW_NOT_READY,         // an op needs the window shown but it is not yet visible (e.g. focus a hidden window)
	INVALID_WINDOW_CONFIG,    // the Window_Config was rejected (e.g. empty id)
	INVALID_WINDOW_ROUTE,     // the window's frontend route was rejected (a full URL, a `..` traversal segment): 0.4.0 ticket 07 §10/§31
	// Native menus (0.4.0 §12/§14/§31). Seeded additively by the menu ticket (10), like every
	// subsystem before it: the menu commands raise these when a menu tree is malformed, an
	// addressed menu/item is missing, or the native adapter fails. MENU_OPERATION_FAILED also
	// covers "no window can host this menu" (a menu op named a window that is not open).
	MENU_NOT_FOUND,          // a menu-addressed op ran but no menu is installed
	MENU_ITEM_NOT_FOUND,     // no installed menu item has the given id
	DUPLICATE_MENU_ITEM,     // a menu tree repeats an item id (ids are unique within a menu)
	INVALID_MENU,            // the menu tree is not well-formed (empty id, bad nesting, separator with children)
	MENU_OPERATION_FAILED,   // a menu operation failed at the seam, or named a window that cannot host it
	UNSUPPORTED_ACCELERATOR, // a menu accelerator is not a supported Modifier+Key form
	// System tray (0.4.0 §15/§16/§31). Seeded additively by the tray ticket (11), like every
	// subsystem before it. The tray is application-owned (one per app this release): create/get/set
	// operations raise these when a tray is missing or already exists, its config or icon is
	// malformed, or the native SNI backend is unavailable or fails. TRAY_UNAVAILABLE is the honest
	// "no StatusNotifier host on this desktop" degradation (spike 09 checklist #6): the runtime
	// surfaces it, never a fake tray and never a crash.
	TRAY_NOT_FOUND,        // a tray op ran but no tray exists (never created, or already destroyed)
	TRAY_ALREADY_EXISTS,   // a second tray was requested (one tray per application this release)
	TRAY_UNAVAILABLE,      // no StatusNotifier host runs on this desktop, so a tray cannot be shown
	TRAY_CREATION_FAILED,  // the native tray/indicator could not be created at the seam
	TRAY_OPERATION_FAILED, // a tray operation (tooltip/icon/visibility/menu) failed at the seam
	INVALID_TRAY_CONFIG,   // the Tray_Config was rejected (e.g. empty id, malformed menu)
	INVALID_TRAY_ICON,     // the tray icon was rejected (empty/missing source, unsupported format)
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
