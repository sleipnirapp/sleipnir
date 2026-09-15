package filesystem

import "../../runtime"

// The filesystem-watch capability surface (0.5.0 ticket 12, prompt §8/§16/§24). Watching is authorized
// and controlled here, in the scoped filesystem package, because a watch path must pass the SAME scope +
// symlink-escape checks as read/write (paths.odin) before any native watch is established; the watcher
// registry, the background inotify reader thread and the change event itself live in the runtime package
// (watch.odin / watch_inotify.odin / watch_events.odin), reached through ordinary runtime procedures.
//
// The four reserved commands map to the nested `sleipnir.fs.watch.*` TypeScript API:
//
//	sleipnir:fs:watch:start  → fs.watch.start(path, { recursive?, events? })  → FileWatcher
//	sleipnir:fs:watch:get    → fs.watch.get(id)                                → FileWatcher
//	sleipnir:fs:watch:list   → fs.watch.list()                                 → FileWatcher[]
//	sleipnir:fs:watch:stop   → fs.watch.stop(id)                               → void
//
// All four are gated by the single `filesystem.watch` permission through the same authorize() choke
// point as every other capability, so a hand-typed reserved command cannot bypass the gate (§18). The
// handlers are thin: authorize the path (start only), then delegate to the tested runtime ops.

// The permission every fs.watch command requires. Separate from filesystem.read/write: an app declares
// `capabilities.filesystem.watch` scopes to permit watching, independent of what it may read or write.
PERM_WATCH :: "filesystem.watch"

// --- wire contracts (json tags = the TypeScript field names) ------------------

// Start a watcher. `recursive` watches the whole subtree; `events` optionally narrows which change kinds
// to report ("created" | "modified" | "removed" | "renamed") — omitted or empty reports every kind.
Watch_Start_Request :: struct {
	path:      string   `json:"path"`,
	recursive: bool     `json:"recursive"`,
	events:    []string `json:"events"`,
}

// Address one watcher by its stable id (get / stop).
Watch_Id_Request :: struct {
	id: string `json:"id"`,
}

// The list response: every active watcher's facts, sorted by id.
Watch_List_Result :: struct {
	watchers: []runtime.File_Watcher `json:"watchers"`,
}

// --- public operations (also callable from trusted app code) ------------------

// start_watch authorizes `logical_path` for watching (the configured filesystem.watch scopes + symlink-
// escape prevention, identical to read/write) and, only if it passes, establishes the watcher. Returns
// the watcher facts (id + canonical path + recursive). A path outside the watch scopes is
// WATCH_PATH_NOT_ALLOWED; a symlink escaping its root is SYMLINK_ESCAPE (the shared filesystem code);
// backend/limit failures come from the runtime op. UI-thread-only.
start_watch :: proc(app: ^runtime.App, logical_path: string, recursive: bool, events: []string) -> (runtime.File_Watcher, runtime.Command_Error) {
	canonical, aerr := authorize_path_for_op(app, logical_path, .Watch)
	if aerr.code != "" {
		return {}, watch_map_auth_error(aerr)
	}
	fw, werr := runtime.watch_start(app, canonical, recursive, runtime.watch_kinds_from_strings(events))
	if e, is_err := werr.?; is_err {
		return {}, e
	}
	return fw, {}
}

// watch_map_auth_error re-labels the generic "not in any scope" result as the watch-specific
// WATCH_PATH_NOT_ALLOWED so a frontend can tell a scope miss apart from the other path failures. Every
// other authorization error (SYMLINK_ESCAPE, PATH_TRAVERSAL, INVALID_PATH, CAPABILITY_UNAVAILABLE) is
// already precise and passes through unchanged.
@(private)
watch_map_auth_error :: proc(e: runtime.Command_Error) -> runtime.Command_Error {
	if e.code == runtime.error_code_string(.PATH_NOT_ALLOWED) {
		return runtime.runtime_error(.WATCH_PATH_NOT_ALLOWED, "the watch path is not within any authorized filesystem.watch scope")
	}
	return e
}

// --- capability handlers (thin wrappers over the ops) -------------------------

@(private)
watch_start_capability :: proc(ctx: ^runtime.Capability_Context, req: Watch_Start_Request) -> (runtime.File_Watcher, runtime.Command_Error) {
	return start_watch(ctx.app, req.path, req.recursive, req.events)
}

@(private)
watch_get_capability :: proc(ctx: ^runtime.Capability_Context, req: Watch_Id_Request) -> (runtime.File_Watcher, runtime.Command_Error) {
	fw, err := runtime.watch_get(ctx.app, req.id)
	if e, is_err := err.?; is_err {
		return {}, e
	}
	return fw, {}
}

@(private)
watch_list_capability :: proc(ctx: ^runtime.Capability_Context, req: struct {}) -> (Watch_List_Result, runtime.Command_Error) {
	return Watch_List_Result{watchers = runtime.watch_list(ctx.app, context.temp_allocator)}, {}
}

@(private)
watch_stop_capability :: proc(ctx: ^runtime.Capability_Context, req: Watch_Id_Request) -> (Empty, runtime.Command_Error) {
	if e, is_err := runtime.watch_stop(ctx.app, req.id).?; is_err {
		return {}, e
	}
	return {}, {}
}

// Filesystem watching is tested on Linux (inotify) and macOS (FSEvents, 0.5.0 port ticket 09) — the
// watcher has a real backend on both behind the shared Watch_Backend seam. (Kept separate from the
// filesystem package's LINUX_TESTED, which the read/write capabilities use: those are not claimed on macOS
// this release.)
WATCH_TESTED :: runtime.Platform_Support {
	linux = .Tested,
	macos = .Tested,
}

// register_watch_capabilities installs the four reserved fs.watch capabilities. Called from register
// (filesystem.odin) alongside the other filesystem capabilities. Deny-by-default: with no
// capabilities.filesystem.watch scope declared, authorize() refuses every call with CAPABILITY_DENIED.
@(private)
register_watch_capabilities :: proc(app: ^runtime.App) {
	runtime.capability(app, "sleipnir:fs:watch:start", PERM_WATCH, WATCH_TESTED, watch_start_capability)
	runtime.capability(app, "sleipnir:fs:watch:get", PERM_WATCH, WATCH_TESTED, watch_get_capability)
	runtime.capability(app, "sleipnir:fs:watch:list", PERM_WATCH, WATCH_TESTED, watch_list_capability)
	runtime.capability(app, "sleipnir:fs:watch:stop", PERM_WATCH, WATCH_TESTED, watch_stop_capability)
}
