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
	// Richer dialogs (0.5.0 §10/§25). Seeded additively by the message/confirm dialog capability
	// (0.5.0 ticket 15), extending the 0.3.0 dialogs with the two common operations. DIALOG_FAILED
	// (above) covers a backend that could not present the dialog; INVALID_DIALOG_OPTIONS rejects a
	// malformed request — an unknown message level, or an owning windowId that names no live window —
	// before any native call. A confirm CANCELLATION is not an error (it resolves to `false`).
	INVALID_DIALOG_OPTIONS,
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
	// Filesystem watchers (0.5.0 §8/§25). Seeded additively by the filesystem-watch capability (0.5.0
	// ticket 12, backend = inotify). Watching is scoped through the SAME configured filesystem scopes as
	// read/write — a watch path outside the declared filesystem.watch scopes is WATCH_PATH_NOT_ALLOWED
	// (a symlink escaping its root still surfaces the shared SYMLINK_ESCAPE). The others cover the
	// watcher registry lifecycle: a missing id, a second stop of an already-stopped watcher, a native
	// inotify create that failed, and the per-application active-watcher ceiling.
	WATCHER_NOT_FOUND,       // no watcher with the given id was ever created (get/stop)
	WATCHER_ALREADY_STOPPED, // the watcher existed but has already been stopped (a repeated stop)
	WATCHER_CREATION_FAILED, // the native inotify watch could not be established at the seam
	WATCH_PATH_NOT_ALLOWED,  // the watch path is not within any declared filesystem.watch scope
	WATCH_LIMIT_REACHED,     // the per-application active-watcher limit was reached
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
	// Richer window controls (0.5.0 §9/§25). Seeded additively by the window-controls capability
	// (0.5.0 ticket 14), extending the 0.4.0 window subsystem with title/size/state controls on the
	// existing window.read/window.manage permissions. INVALID_WINDOW_GEOMETRY rejects a non-positive
	// or out-of-range setSize before it reaches the toolkit. WINDOW_OPERATION_UNAVAILABLE is the honest
	// degradation for a window operation that is genuinely not reliable on this platform — on
	// GNOME/Wayland the compositor owns window placement and stacking, so setPosition/getPosition and
	// setAlwaysOnTop return it rather than faking success (prompt §9 "unsupported operations return
	// unavailable, never fake success"); distinct from CAPABILITY_UNAVAILABLE, which the gate raises
	// when the WHOLE window capability is unavailable on a platform (a per-op vs per-capability axis).
	INVALID_WINDOW_GEOMETRY,      // a setSize geometry was non-positive or out of the sane range
	WINDOW_OPERATION_UNAVAILABLE, // this specific window operation is not reliable on this platform (e.g. setPosition on Wayland)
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
	// Safe external URLs (0.5.0 §6/§25). Seeded additively by the shell.openExternal capability
	// (0.5.0 ticket 07) — the first 0.5.0 native capability through the shared descriptor. The
	// capability validates the URL before ever touching the OS opener, so a malformed or
	// disallowed URL is refused here rather than handed to the platform (the gate's
	// CAPABILITY_DENIED still covers a missing grant).
	INVALID_URL,          // the URL is empty, has no scheme, or contains characters no valid URI may
	URL_SCHEME_DENIED,    // the URL's scheme is not in the app's allowed set (defaults + configured)
	OPEN_EXTERNAL_FAILED, // the OS URL opener could not launch the (already-validated) URL
	// Global shortcuts (0.5.0 §4/§16/§25). Seeded additively by the shortcuts capability (0.5.0 ticket
	// 10, backend LOCKED by spike 04 = the XDG GlobalShortcuts portal). Registration is application-
	// scoped and deny-by-default; the honest-degradation code SHORTCUT_UNAVAILABLE is surfaced (never a
	// fake grab) when the compositor binds no trigger, no portal backend is present, or the app has no
	// matching .desktop / app_id (spike 04's availability rule: available only on a non-empty
	// trigger_description).
	SHORTCUT_ALREADY_REGISTERED, // a shortcut with the given id is already registered (ids are unique)
	SHORTCUT_NOT_FOUND,          // no registered shortcut has the given id (unregister/lookup)
	SHORTCUT_CONFLICT,           // the (normalized) accelerator is already claimed by another registered shortcut
	INVALID_ACCELERATOR,         // the accelerator string is empty, malformed, or names no non-modifier key
	SHORTCUT_UNAVAILABLE,        // the platform bound no trigger (no portal backend / no .desktop / denied) — honest, never a fake grab
	SHORTCUT_REGISTRATION_FAILED, // the backend rejected the bind for a reason other than plain unavailability
	// Desktop notifications (0.5.0 §3/§25). Seeded additively by the notifications capability (0.5.0 ticket
	// 09, backend = the freedesktop org.freedesktop.Notifications D-Bus interface). The capability validates
	// the request before touching the daemon, and degrades honestly where no daemon runs (NOTIFICATIONS_-
	// UNAVAILABLE, never a fake notification); a daemon that refuses the call is NOTIFICATION_FAILED.
	INVALID_NOTIFICATION,       // the notification is malformed (empty title)
	INVALID_NOTIFICATION_ICON,  // the notification icon is malformed or could not be resolved from the embedded assets
	NOTIFICATIONS_UNAVAILABLE,  // no notification daemon runs on this desktop — honest, never a fake notification
	NOTIFICATION_FAILED,        // the daemon refused the (already-validated) notification
	// File drag-and-drop (0.5.0 §5/§25). Seeded additively by the drag-drop capability (0.5.0 ticket 11,
	// mechanism = a native GTK drag-dest on the WebView, spike 05). Drag-drop is event-driven, so these are
	// the capability's declared honest-failure catalog, surfaced in logs rather than a command response:
	// DRAG_DROP_UNAVAILABLE when the native drop target cannot be installed (no WebView widget) and
	// INVALID_DROPPED_PATH for a dropped path that cannot be resolved (skipped, never authorized).
	DRAG_DROP_UNAVAILABLE,      // the native drop target could not be installed on the window's WebView
	INVALID_DROPPED_PATH,       // a dropped path could not be canonicalized — skipped, never authorized
	// Deep links (0.5.0 §7/§25). Seeded additively by the deep-links capability (0.5.0 ticket 13,
	// boundary drawn by research 06 = the "string seam"). The capability validates and dispatches links
	// it is HANDED — it does not perform OS scheme registration this release (that is 0.7.0 packaging).
	// A malformed link is INVALID_DEEP_LINK; a link whose scheme is not in the app's configured
	// deepLinks.schemes is DEEP_LINK_SCHEME_DENIED; a link handed in once shutdown has begun is
	// DEEP_LINK_UNAVAILABLE (never a silent success). The gate's CAPABILITY_DENIED still covers a
	// missing deepLinks.read grant on getInitial.
	INVALID_DEEP_LINK,       // the deep link is empty, has no scheme, is not scheme://…, or carries a bad character
	DEEP_LINK_SCHEME_DENIED, // the deep link's scheme is not in the app's configured deepLinks.schemes
	DEEP_LINK_UNAVAILABLE,   // a deep link was handed in after shutdown began — reception has stopped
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
