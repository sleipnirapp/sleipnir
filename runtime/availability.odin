package sleipnir

import "core:encoding/json"
import "core:fmt"
import "core:slice"

// Capability availability model (0.5.0 §2). A capability's runtime status is a
// richer, read-only view of the SAME metadata authorize() gates on, plus the
// optional runtime probe. It answers the frontend's "can I use this right now, and
// if not, why?" without attempting the call. Availability and permission are kept
// deliberately DISTINCT (§2): an enabled grant never implies the platform backend is
// present, and an unsupported capability never silently succeeds.
//
// The status is computed here for inspection only. The dispatch-time gate stays
// exactly authorize() (platform + permission); this model layers the runtime probe
// on top for reporting, so the reported status can be strictly more informative than
// a bare allow/deny without changing what actually runs.

// The four availability states a capability can be in (§2). Precedence, most to
// least fundamental: a capability the current platform does not implement is
// `Unsupported`; one implemented but whose backend is unreachable now is
// `Unavailable`; one available but not granted by the build is `Permission_Denied`;
// otherwise `Available`. This order is what keeps the states distinct — permission is
// only ever considered once platform support and backend reachability are settled.
Capability_Status :: enum {
	Available = 0,
	Unavailable,
	Unsupported,
	Permission_Denied,
}

// The wire spelling of a status (§2's four literals). The dotted-then-kebab form
// "permission-denied" matches the TypeScript CapabilityInfo["status"] union.
capability_status_string :: proc(s: Capability_Status) -> string {
	switch s {
	case .Available:
		return "available"
	case .Unavailable:
		return "unavailable"
	case .Unsupported:
		return "unsupported"
	case .Permission_Denied:
		return "permission-denied"
	}
	return "unsupported"
}

// The inspectable facts about one capability (§2 CapabilityInfo). `available` is the
// single-boolean summary (status == available); `enabled` is the permission grant
// ALONE, independent of availability — the two are reported separately precisely so a
// frontend can tell "granted but unavailable" apart from "available but not granted".
// `reason` is a short, user-safe explanation for a non-available status ("" when
// available); it never carries a machine path, a handle, or any internal detail (§2).
Capability_Info :: struct {
	name:      string `json:"name"`,
	available: bool   `json:"available"`,
	enabled:   bool   `json:"enabled"`,
	platform:  string `json:"platform"`,
	status:    string `json:"status"`,
	reason:    string `json:"reason"`,
}

// Compute a capability's runtime status and a user-safe reason. The precedence is the
// enum's declared order (see Capability_Status): platform support, then backend
// reachability (the probe), then the permission grant. `name` is the capability's
// public name (for the message); reasons are generic on purpose — enough to act on,
// nothing that leaks how the runtime is built or configured. The reason is allocated
// in `allocator`.
capability_status :: proc(app: ^App, entry: Capability_Entry, name: string, allocator := context.temp_allocator) -> (Capability_Status, string) {
	if !platform_tested(entry.platforms) {
		return .Unsupported, fmt.aprintf("the %q capability is not implemented on %s", name, PLATFORM, allocator = allocator)
	}
	if entry.probe != nil && !entry.probe(app) {
		return .Unavailable, fmt.aprintf("the %q capability backend is not available on this system", name, allocator = allocator)
	}
	if !permission_granted(app.capability_config, entry.permission) {
		return .Permission_Denied, fmt.aprintf("the %q capability permission is not granted", entry.permission, allocator = allocator)
	}
	return .Available, ""
}

// Build the full CapabilityInfo for one entry. `command` is the entry's registry key,
// from which the public name is derived. `enabled` reads the grant directly (not the
// status) so it stays the independent permission axis §2 requires. The returned Info's
// strings (name, reason) are allocated in `allocator`.
capability_info_for :: proc(app: ^App, command: string, entry: Capability_Entry, allocator := context.temp_allocator) -> Capability_Info {
	name, _ := capability_public_name(command, allocator)
	status, reason := capability_status(app, entry, name, allocator)
	return Capability_Info {
		name      = name,
		available = status == .Available,
		enabled   = permission_granted(app.capability_config, entry.permission),
		platform  = PLATFORM,
		status    = capability_status_string(status),
		reason    = reason,
	}
}

// Look up one capability by its public (dotted) name — the key getCapability uses.
// ok=false when no registered capability carries that name. The returned Info borrows
// `allocator` for its strings.
get_capability :: proc(app: ^App, name: string, allocator := context.temp_allocator) -> (Capability_Info, bool) {
	for command, entry in app.capabilities {
		public, ok := capability_public_name(command, context.temp_allocator)
		if ok && public == name {
			return capability_info_for(app, command, entry, allocator), true
		}
	}
	return {}, false
}

// Every registered capability's info, sorted by public name for a deterministic order
// (listCapabilities must be stable across runs). The slice and every Info string are
// allocated in `allocator`.
list_capabilities :: proc(app: ^App, allocator := context.allocator) -> []Capability_Info {
	out := make([dynamic]Capability_Info, 0, len(app.capabilities), allocator)
	for command, entry in app.capabilities {
		append(&out, capability_info_for(app, command, entry, allocator))
	}
	slice.sort_by(out[:], proc(a, b: Capability_Info) -> bool {return a.name < b.name})
	return out[:]
}

// --- reserved introspection commands (§2 runtime API) -------------------------
//
// getCapability / listCapabilities are reserved `sleipnir:runtime:*` commands. Like
// the task-control commands they need the ^App (to read the capability registry and
// the grant config), so dispatch() routes them here directly rather than through the
// type-erased command registry. They are deliberately NOT permission-gated:
// introspection is always allowed — a frontend must be able to discover WHY a
// capability is denied without first holding a grant — and they mutate nothing, so
// they are answered even during shutdown. Routing them through dispatch() still means
// a hand-typed request reaches the same choke point (validation, structured errors) as
// any other invoke; the hand-written SDK wraps them as sleipnir.runtime.getCapability
// / listCapabilities.

RUNTIME_GET_CAPABILITY_COMMAND :: "sleipnir:runtime:get-capability"
RUNTIME_LIST_CAPABILITIES_COMMAND :: "sleipnir:runtime:list-capabilities"

// The get-capability request: the public capability name to inspect.
Get_Capability_Request :: struct {
	name: string `json:"name"`,
}

// Whether `command` is one of the reserved capability-introspection commands.
@(private)
is_capability_introspection :: proc(command: string) -> bool {
	return command == RUNTIME_GET_CAPABILITY_COMMAND || command == RUNTIME_LIST_CAPABILITIES_COMMAND
}

// Answer a capability-introspection request. Never panics — every path returns a
// Response, matching dispatch()'s contract.
@(private)
handle_capability_introspection :: proc(app: ^App, request: Request) -> Response {
	switch request.command {
	case RUNTIME_GET_CAPABILITY_COMMAND:
		req: Get_Capability_Request
		if request.payload != "" {
			if err := json.unmarshal_string(request.payload, &req, allocator = context.temp_allocator); err != nil {
				return error_response(request.id, request.command, runtime_error(.PROTOCOL_ERROR, "could not decode the get-capability request payload"))
			}
		}
		info, found := get_capability(app, req.name)
		if !found {
			return error_response(request.id, request.command, runtime_error(.UNKNOWN_CAPABILITY, fmt.tprintf("no capability named %q", req.name)))
		}
		return introspection_ok(request.id, request.command, info)
	case RUNTIME_LIST_CAPABILITIES_COMMAND:
		infos := list_capabilities(app, context.temp_allocator)
		return introspection_ok(request.id, request.command, infos)
	}
	return error_response(request.id, request.command, runtime_error(.UNKNOWN_COMMAND, "unknown introspection command"))
}

// Marshal an introspection result into a success Response, or a structured
// SERIALIZATION_FAILED error if it cannot be encoded.
@(private)
introspection_ok :: proc(id, command: string, value: $T) -> Response {
	data, merr := json.marshal(value, allocator = context.temp_allocator)
	if merr != nil {
		return error_response(id, command, runtime_error(.SERIALIZATION_FAILED, "could not encode the introspection response payload"))
	}
	return Response{id = id, type = "response", ok = true, payload = string(data)}
}
