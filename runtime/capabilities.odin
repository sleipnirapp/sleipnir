package sleipnir

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "../contract"
import webview "../platform/webview"

// Native capabilities (ticket F1 / S1, docs/native-capabilities.md).
//
// A native capability is a trusted Odin operation the frontend may invoke ONLY
// through a reserved, permission-gated RPC command. Capabilities live in their own
// registry alongside app.commands: they carry metadata commands lack (permission,
// platform availability, contract types) and, unlike commands, every call is gated
// by authorize() before any native work runs.
//
// The invocation path:
//
//	TypeScript API -> typed request -> reserved sleipnir: RPC command
//	  -> authorize() permission check -> Odin capability handler
//	  -> platform adapter -> operating system
//
// Because a hand-typed `sleipnir:dialog:open-file` reaches the SAME dispatch() as
// the generated wrapper, raw invoke cannot bypass the gate (AGENTS.md security).

// Reserved RPC namespace. command() refuses any name under this prefix so an
// application command can never shadow a runtime capability; only capability() and
// the runtime's internal registration may mint names here.
RESERVED_PREFIX :: "sleipnir:"

// Whether a native capability is implemented and validated on a platform. Mirrors
// the AGENTS.md platform states (tested / compiles but not runtime-tested /
// planned). authorize() requires `.Tested` on the current host before any call.
Platform_State :: enum {
	Planned = 0, // seam-ready, not implemented
	Compiles,    // compiles but not runtime-tested
	Tested,      // implemented and runtime-tested
}

// Per-capability platform availability, inspectable and surfaced in the contract.
Platform_Support :: struct {
	linux:   Platform_State,
	macos:   Platform_State,
	windows: Platform_State,
}

// The configured capability grants an application declares in sleipnir.json
// (ticket X1, docs/capabilities.md). Deny-by-default: the zero value grants
// nothing, so a binary built without generated grants denies every capability.
// The runtime never parses sleipnir.json — grants are delivered as a value set on
// the App at create (the delivery mechanism is the CLI's concern, docs
// application-contract.md). Immutable after startup.
Capability_Config :: struct {
	dialog_open:     bool,
	dialog_save:     bool,
	dialog_message:  bool, // richer dialogs (0.5.0 ticket 15): sleipnir.dialog.message
	dialog_confirm:  bool, // richer dialogs (0.5.0 ticket 15): sleipnir.dialog.confirm
	clipboard_read:  bool,
	clipboard_write: bool,
	// Filesystem scope globs, separate per access mode (read/write never share a
	// scope). A "$USER_SELECTED" entry gates dynamic per-path authorization (S5);
	// containment against the concrete scopes is the filesystem capability's job.
	fs_read:         []string,
	fs_write:        []string,
	// Filesystem watch scope globs (0.5.0 ticket 12, prompt §8/§13). A separate scope list, like
	// read/write: filesystem.watch is granted when at least one scope is declared, and a concrete watch
	// path is checked against these (with symlink-escape prevention) by the filesystem capability. The
	// slice is static compiled-in storage (from generated), referenced, never freed.
	fs_watch:        []string,
	// Window & application control grants (0.4.0 ticket 08, prompt §8/§19/§32). The smallest
	// permission model that still draws meaningful boundaries: reading window/application metadata,
	// managing existing windows (show/hide/focus/close/destroy), creating windows, and asking the
	// application to exit. Deny-by-default like every grant above — the zero value permits nothing,
	// so a frontend can neither create a window nor exit the app unless the build declared it.
	// Static startup-window creation is governed by App_Config, NOT window_create (see §32): the
	// runtime opens the main window itself, bypassing this gate; only the frontend-driven
	// sleipnir:window:create command consults window_create.
	window_read:      bool,
	window_manage:    bool,
	window_create:    bool,
	application_read: bool,
	application_exit: bool,
	// Native menu control grants (0.4.0 ticket 10, prompt §14). menu_manage gates every menu
	// mutation (set-application/window/item-*); menu_read is declared for the menu inspection a
	// later ticket exposes (12/13). Deny-by-default like the rest.
	menu_read:        bool,
	menu_manage:      bool,
	// System tray control grants (0.4.0 ticket 11, prompt §17). tray_read gates the tray inspector
	// (get); tray_manage gates every tray mutation (set-tooltip/icon/visible/menu, destroy). The
	// tray is created by the runtime from static app config (like the main window, §32), so there is
	// no tray_create grant — the frontend inspects and mutates the existing tray, never mints one.
	// Deny-by-default like the rest.
	tray_read:        bool,
	tray_manage:      bool,
	// Safe external-URL grant (0.5.0 ticket 07, prompt §6/§13). shell_open_external gates
	// sleipnir:shell:open-external; url_schemes holds the ADDITIONAL schemes the app declared
	// beyond the always-allowed defaults (https/http/mailto). Deny-by-default like the rest: the
	// zero value denies openExternal outright, and even when granted the effective allowlist is
	// only DEFAULT_URL_SCHEMES ∪ url_schemes (see effective_url_schemes) — a raw invoke can never
	// widen it. The slice is static compiled-in storage (from generated), referenced, never freed.
	shell_open_external: bool,
	url_schemes:         []string,
	// Global shortcut grants (0.5.0 ticket 10, prompt §4/§16). shortcuts_manage gates register/
	// unregister; shortcuts_read gates list. Deny-by-default like the rest: the zero value denies
	// both, so a frontend can neither claim nor read a global shortcut unless the build declared it.
	// The grant is orthogonal to platform AVAILABILITY — even when granted, a bind the compositor
	// refuses (empty trigger) fails with SHORTCUT_UNAVAILABLE, never a fake grab (spike 04).
	shortcuts_manage:    bool,
	shortcuts_read:      bool,
	// Desktop-notifications grant (0.5.0 ticket 09, prompt §3). notifications_show gates show and the
	// availability query (isAvailable). Deny-by-default like the rest: the zero value denies both, so a
	// frontend cannot raise a notification unless the build declared it. The grant is orthogonal to
	// platform AVAILABILITY — even when granted, a show on a daemon-less desktop fails with
	// NOTIFICATIONS_UNAVAILABLE, never a fake notification.
	notifications_show:  bool,
	// Application-directories grant (0.5.0 ticket 08, prompt §11). paths_read gates
	// sleipnir:paths:get-application-directories — handing out the logical directory STRINGS
	// (data/config/cache/resources). Deny-by-default like the rest, and deliberately orthogonal to
	// the filesystem grants: it grants no filesystem access, so obtaining a path and accessing it
	// stay separate operations (a granted app still cannot read those paths without an fs scope).
	paths_read:          bool,
	// File drag-and-drop grant (0.5.0 ticket 11, prompt §5). drag_drop_files gates whether the native
	// file-drop target is installed on a window's WebView — a build that does not declare it receives no
	// drop events and authorizes no dropped path. Deny-by-default like the rest. Unlike every grant above
	// it does NOT gate an authorize() invoke (drag-drop is event-driven, prompt §5 "no custom native
	// commands"): it is checked once at mount (dragdrop_mount), never on a dispatch path. dragDrop.text is
	// deferred this release (only file drops are surfaced), so there is no text grant.
	drag_drop_files:     bool,
	// Deep-link schemes (0.5.0 ticket 13, prompt §7/§13). The schemes the app registers deep links for
	// (e.g. "myapp"); a link whose scheme is not in this list is DEEP_LINK_SCHEME_DENIED. The list IS the
	// grant: deepLinks.read is granted exactly when at least one scheme is declared (like the filesystem
	// scope lists — there is no default deep-link scheme, so an app that declares none has no deep-link
	// capability). The slice is static compiled-in storage (from generated), referenced, never freed.
	deep_link_schemes:   []string,
}

// A capability handler's privileged per-invocation context. Distinct from the
// restricted app Command_Context: capability handlers are trusted runtime code, so
// they get the native window (for dialogs/clipboard) and the application's own
// state pointer. Grows for later capabilities (fs scopes S4, auth store S5, task
// handle S2) without changing the app-facing Command_Context.
Capability_Context :: struct {
	command:    string,
	view:       webview.Instance, // native window for dialogs/clipboard
	user_state: rawptr,           // application-owned state (F3), nil until set
	// The owning application. Capability handlers are trusted runtime code, so the
	// filesystem capability reaches its declared scopes (app.capability_config), the
	// $APP_* identifier (app.config.identifier) and the temporary-auth store through
	// this. dialogs/clipboard ignore it and use `view`/`user_state`.
	app:        ^App,
}

// Uniform adapter stored per capability — parallel to Command_Adapter but over the
// privileged Capability_Context. Monomorphized per (Req, Res) at registration.
Capability_Adapter :: proc(handler: rawptr, ctx: ^Capability_Context, payload: string) -> (result: string, err: Maybe(Command_Error))

// A runtime availability probe (0.5.0 §2, availability model). A capability may be
// compiled and permitted yet still be *unavailable right now* because its platform
// backend is not reachable — the classic case being a system tray on a desktop with
// no StatusNotifier host. A probe answers "is the backend reachable on this system
// at this moment?"; nil means the capability has no such runtime dependency and its
// availability is purely the compile-time Platform_Support. The probe feeds the
// getCapability/listCapabilities inspection only — it is deliberately NOT consulted
// by authorize(), which stays the binary platform+permission gate; a capability
// whose backend is momentarily down still reaches its handler, which returns its own
// structured "backend unavailable" error (e.g. TRAY_UNAVAILABLE). The template is the
// tray's tray_available() GDBus probe (0.4.0 ticket 11).
Capability_Probe :: proc(app: ^App) -> bool

// A registered capability, type-erased like a command but carrying the metadata the
// gate, the availability model and the contract generator need — the one shared
// capability descriptor (0.5.0 §1): registration, contract generation, TypeScript
// generation and inspection all read THIS entry, never a parallel metadata struct.
//
//   - The entry's IDENTITY is its registry key, the reserved RPC `command`. The
//     stable public capability name (the dotted TypeScript path the SDK exposes and
//     getCapability("tray.get") keys on) is a pure projection of that command —
//     capability_public_name() — so the public name is never stored redundantly and
//     can never disagree with the command or the generated wrapper (§1 one source).
//   - `permission` is the grant authorize() checks; `platforms` the compile-time
//     availability; `probe` the runtime availability dependency (nil = none).
//   - req_info/res_info are captured at registration (F2 type-source) so the headless
//     generate walk can describe the wire types without any runtime reflection on the
//     dispatch path.
//
// `errors`, `events` and `side_effects` from the §1 conceptual descriptor are added
// to this entry additively by the first capability that declares them (the 0.4.0
// pattern) rather than sat empty here — the descriptor grows with real need.
Capability_Entry :: struct {
	handler:    rawptr,
	adapter:    Capability_Adapter,
	permission: string,
	platforms:  Platform_Support,
	probe:      Capability_Probe, // runtime availability probe (§2); nil ⇒ compile-time availability only
	req_info:   ^runtime.Type_Info,
	res_info:   ^runtime.Type_Info,
}

// The stable public (dotted TypeScript) name for a capability command — the single
// projection getCapability/listCapabilities and the SDK key on ("sleipnir:tray:get"
// -> "tray.get"). ok=false when the command does not map to a valid name. Kept a thin
// wrapper over the contract's canonical mapping so the runtime and the generator agree
// by construction.
capability_public_name :: proc(command: string, allocator := context.allocator) -> (string, bool) {
	return contract.capability_dotted(command, allocator)
}

// Register a native capability under a reserved `sleipnir:` name. Mirrors
// command(): valid only before run() (the registry freezes once the loop starts),
// and a name already claimed by a command or another capability is refused — RPC
// names are unique across both registries so dispatch() has one owner per name.
//
// `permission` is the grant authorize() checks (e.g. "dialog.open"); `platforms`
// declares where the capability is implemented. `probe` (optional) is the runtime
// availability dependency (§2); omit it for a capability with no backend to probe.
// The handler is an ordinary typed Odin proc over the privileged Capability_Context.
//
// Registration enforces the §1 descriptor uniqueness invariants and fails clearly
// (logged, ignored) on any breach: a duplicate RPC command, a name already claimed
// by a command, a command that does not map to a valid public TypeScript name, or a
// duplicate public name (two distinct commands that would collide on one SDK path).
capability :: proc(
	app: ^App,
	name, permission: string,
	platforms: Platform_Support,
	handler: proc(ctx: ^Capability_Context, req: $Req) -> ($Res, Command_Error),
	probe: Capability_Probe = nil,
) {
	if sync.atomic_load(&app.state) != .Created {
		fmt.eprintfln("[sleipnir] capability %q ignored: register capabilities before run()", name)
		return
	}
	if name in app.capabilities {
		fmt.eprintfln("[sleipnir] capability %q ignored: DUPLICATE_CAPABILITY", name)
		return
	}
	if name in app.commands {
		fmt.eprintfln("[sleipnir] capability %q ignored: name already registered as a command", name)
		return
	}

	// Validate the derived public name from the command — the single source (command →
	// dotted TypeScript path), so the public name can never drift from the command or
	// the generated wrapper. A command that does not map to a valid name is an
	// unsupported capability and is refused clearly (§1 "unsupported capabilities fail
	// clearly"); two distinct commands that would collide on one public name are refused
	// as a duplicate TypeScript name (§1 "duplicate TypeScript names fail"). The name is
	// derived, never stored, so this validation allocates only in the temp arena.
	dotted, dotted_ok := capability_public_name(name, context.temp_allocator)
	if !dotted_ok {
		fmt.eprintfln("[sleipnir] capability %q ignored: does not map to a valid TypeScript name", name)
		return
	}
	for existing_command in app.capabilities {
		existing_name, _ := capability_public_name(existing_command, context.temp_allocator)
		if existing_name == dotted {
			fmt.eprintfln("[sleipnir] capability %q ignored: DUPLICATE_CAPABILITY_NAME (public name %q already registered)", name, dotted)
			return
		}
	}

	// Monomorphized per (Req, Res): owns this capability's (de)serialisation. The
	// shape mirrors the command adapter exactly, but takes the privileged context.
	adapter :: proc(h: rawptr, ctx: ^Capability_Context, payload: string) -> (string, Maybe(Command_Error)) {
		typed := cast(proc(ctx: ^Capability_Context, req: Req) -> (Res, Command_Error))(h)

		req: Req
		if payload != "" {
			if err := json.unmarshal_string(payload, &req, allocator = context.temp_allocator); err != nil {
				return "", runtime_error(.PROTOCOL_ERROR, "could not decode the capability request payload")
			}
		}

		res, cap_err := typed(ctx, req)
		if cap_err.code != "" {
			return "", cap_err
		}

		data, marshal_err := json.marshal(res, allocator = context.temp_allocator)
		if marshal_err != nil {
			return "", runtime_error(.SERIALIZATION_FAILED, "could not encode the capability response payload")
		}
		return string(data), nil
	}

	app.capabilities[name] = Capability_Entry {
		handler    = rawptr(handler),
		adapter    = adapter,
		permission = permission,
		platforms  = platforms,
		probe      = probe,
		req_info   = type_info_of(Req),
		res_info   = type_info_of(Res),
	}
}

// The centralized permission check, run inside dispatch() BEFORE any native work.
// Returns a non-nil Command_Error to deny; nil to allow. Two independent gates:
//
//   - platform availability: the capability must be `.Tested` on this host, else
//     CAPABILITY_UNAVAILABLE (no fake success on unsupported platforms);
//   - permission grant: the configured capability grants must allow the entry's
//     required permission, else CAPABILITY_DENIED (deny-by-default).
//
// Filesystem scope containment is NOT decided here — authorize() only confirms the
// read/write mode is declared at all; the filesystem capability checks the
// concrete path against its scopes and the temporary auth store.
authorize :: proc(app: ^App, entry: Capability_Entry) -> Maybe(Command_Error) {
	if !platform_tested(entry.platforms) {
		return runtime_error(
			.CAPABILITY_UNAVAILABLE,
			fmt.tprintf("capability is not available on %s", PLATFORM),
		)
	}
	if !permission_granted(app.capability_config, entry.permission) {
		return runtime_error(
			.CAPABILITY_DENIED,
			fmt.tprintf("the %q capability permission is not granted", entry.permission),
		)
	}
	return nil
}

// Whether the capability is runtime-tested on the current build's platform.
@(private)
platform_tested :: proc(p: Platform_Support) -> bool {
	when PLATFORM == "linux" {
		return p.linux == .Tested
	} else when PLATFORM == "macos" {
		return p.macos == .Tested
	} else when PLATFORM == "windows" {
		return p.windows == .Tested
	} else {
		return false
	}
}

// Map a required permission string to the configured grant. Filesystem read/write
// are granted when at least one scope is declared for that mode (the concrete
// path is checked later by the filesystem capability). Unknown permission names
// are denied — a capability that names a permission the config model does not know
// can never be granted.
@(private)
permission_granted :: proc(cfg: Capability_Config, permission: string) -> bool {
	switch permission {
	case "dialog.open":
		return cfg.dialog_open
	case "dialog.save":
		return cfg.dialog_save
	case "dialog.message":
		return cfg.dialog_message
	case "dialog.confirm":
		return cfg.dialog_confirm
	case "clipboard.readText":
		return cfg.clipboard_read
	case "clipboard.writeText":
		return cfg.clipboard_write
	case "filesystem.read":
		return len(cfg.fs_read) > 0
	case "filesystem.write":
		return len(cfg.fs_write) > 0
	// Filesystem watchers (0.5.0 ticket 12, prompt §8/§13). Granted when at least one watch scope is
	// declared; the concrete watch path is checked against the fs_watch scopes by the filesystem
	// capability (like read/write, the gate only confirms the mode is declared at all).
	case "filesystem.watch":
		return len(cfg.fs_watch) > 0
	case "filesystem.authorize":
		// Coarse gate for the dynamic user-selected authorization pair: granted when
		// the app declares $USER_SELECTED for either mode. The handler refines this
		// per requested access (a read grant needs $USER_SELECTED in fs_read, etc.).
		return scopes_have_user_selected(cfg.fs_read) || scopes_have_user_selected(cfg.fs_write)
	// Window & application control (0.4.0 ticket 08, prompt §8/§19). Each maps to one bool grant.
	case "window.read":
		return cfg.window_read
	case "window.manage":
		return cfg.window_manage
	case "window.create":
		return cfg.window_create
	case "application.read":
		return cfg.application_read
	case "application.exit":
		return cfg.application_exit
	// Native menu control (0.4.0 ticket 10, prompt §14).
	case "menu.read":
		return cfg.menu_read
	case "menu.manage":
		return cfg.menu_manage
	// System tray control (0.4.0 ticket 11, prompt §17).
	case "tray.read":
		return cfg.tray_read
	case "tray.manage":
		return cfg.tray_manage
	// Safe external URLs (0.5.0 ticket 07, prompt §6). The single boolean grant — the effective
	// scheme allowlist is an orthogonal policy the capability enforces AFTER the gate (a granted
	// app still cannot open a scheme outside DEFAULT_URL_SCHEMES ∪ url_schemes).
	case "shell.openExternal":
		return cfg.shell_open_external
	// Global shortcuts (0.5.0 ticket 10, prompt §4). manage gates register/unregister; read gates
	// list. The grant is deny-by-default and independent of runtime availability (a granted bind the
	// compositor refuses still fails SHORTCUT_UNAVAILABLE).
	case "shortcuts.manage":
		return cfg.shortcuts_manage
	case "shortcuts.read":
		return cfg.shortcuts_read
	// Desktop notifications (0.5.0 ticket 09, prompt §3). The single grant covers show + isAvailable; it
	// is deny-by-default and independent of runtime availability (a granted show on a daemon-less desktop
	// still fails NOTIFICATIONS_UNAVAILABLE).
	case "notifications.show":
		return cfg.notifications_show
	// Application directories (0.5.0 ticket 08, prompt §11). The single boolean grant hands out the
	// directory strings only; it grants no filesystem access (that stays the fs capability's job).
	case "paths.read":
		return cfg.paths_read
	// Deep links (0.5.0 ticket 13, prompt §7). Granted when at least one scheme is declared (the scheme
	// list is the grant, like the filesystem scope lists); the concrete link's scheme is then checked
	// against that list by the capability. A build that declares no schemes has no deep-link capability.
	case "deepLinks.read":
		return len(cfg.deep_link_schemes) > 0
	}
	return false
}

// The schemes that safe external-URL opening always permits when the capability is granted
// (0.5.0 §6). An app may ADD to this set through capabilities.shell.openExternal.schemes but can
// never remove one — https/http/mailto are the baseline the prompt fixes. Kept in the runtime
// package (not the shell capability) so both the capability handler and the contract generator
// read one source through effective_url_schemes; the list is sorted so the result is deterministic.
@(private)
DEFAULT_URL_SCHEMES := []string{"http", "https", "mailto"}

// effective_url_schemes is the full allowlist a granted shell.openExternal enforces: the fixed
// defaults unioned with the app's configured extra schemes, lowercased and de-duplicated, in
// deterministic (sorted) order. Both the capability's validation and the generated contract's
// urlSchemes policy read this one projection, so the enforced set and the documented set can
// never disagree. Allocates the result in `allocator` (temp at the call sites).
effective_url_schemes :: proc(cfg: Capability_Config, allocator := context.allocator) -> []string {
	seen := make(map[string]bool, context.temp_allocator)
	out := make([dynamic]string, 0, len(DEFAULT_URL_SCHEMES) + len(cfg.url_schemes), allocator)
	// Lowercase into the temp arena for the dedup comparison, but clone the kept scheme into
	// `allocator` so the returned slice owns its strings (build_spec keeps them past a temp reset).
	add :: proc(out: ^[dynamic]string, seen: ^map[string]bool, scheme: string, allocator: runtime.Allocator) {
		lower := strings.to_lower(scheme, context.temp_allocator)
		if lower == "" || seen[lower] {
			return
		}
		seen[lower] = true
		append(out, strings.clone(lower, allocator))
	}
	for s in DEFAULT_URL_SCHEMES {
		add(&out, &seen, s, allocator)
	}
	for s in cfg.url_schemes {
		add(&out, &seen, s, allocator)
	}
	slice.sort(out[:])
	return out[:]
}

// Whether a scope list declares the $USER_SELECTED token (with or without a
// trailing glob suffix), which gates dynamic per-path authorization (S5). Exported
// so the filesystem capability shares this one definition (it cannot be imported the
// other way — runtime must not depend on capabilities).
scopes_have_user_selected :: proc(scopes: []string) -> bool {
	for scope in scopes {
		base := strings.trim_suffix(scope, "/**")
		base = strings.trim_suffix(base, "/*")
		if base == "$USER_SELECTED" {
			return true
		}
	}
	return false
}

// Whether `name` is under the reserved runtime namespace. command() uses this to
// refuse application registrations that would shadow a runtime capability.
@(private)
is_reserved_name :: proc(name: string) -> bool {
	return strings.has_prefix(name, RESERVED_PREFIX)
}
