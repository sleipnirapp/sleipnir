package filesystem

import "core:encoding/base64"
import "core:os"
import "../../runtime"

// The scoped filesystem capability (ticket S4/S5/S6, docs/filesystem.md). Wraps
// filesystem access with the path authorization in paths.odin and exposes it two
// ways:
//
//   - as reserved, permission-gated `sleipnir:fs:*` capabilities the frontend calls
//     through the TypeScript `fs` API (register installs them);
//   - as ordinary Odin procedures (read_bytes, etc.) trusted app code — notably the
//     Notes import task running on a worker thread — calls directly, still subject
//     to the same scope + auth-store containment.
//
// It does NOT replace Odin's stdlib for trusted internal code (the Notes SQLite
// store opens its own database directly). Every wire struct's json tags are the
// field names the generated TypeScript sees.

// --- Wire contracts (json tags = the TypeScript field names) ------------------

Path_Request :: struct {
	path: string `json:"path"`,
}

Read_Text_Result :: struct {
	content: string `json:"content"`,
}

// Binary payloads ride the Bytes contract type: base64 on the wire, and a base64
// `string` in generated TypeScript for 0.3.0 (see runtime.Bytes for the deviation
// from the originally-planned Uint8Array).
Read_Bytes_Result :: struct {
	data: runtime.Bytes `json:"data"`,
}

Write_Text_Request :: struct {
	path:     string `json:"path"`,
	content:  string `json:"content"`,
	create:   bool   `json:"create"`,
	truncate: bool   `json:"truncate"`,
}

Write_Bytes_Request :: struct {
	path:     string        `json:"path"`,
	data:     runtime.Bytes `json:"data"`,
	create:   bool          `json:"create"`,
	truncate: bool          `json:"truncate"`,
}

Exists_Result :: struct {
	exists: bool `json:"exists"`,
}

Directory_Entry :: struct {
	name: string `json:"name"`,
	path: string `json:"path"`,
	kind: string `json:"kind"`, // "file" | "directory" | "symlink" | "other"
}

List_Directory_Result :: struct {
	entries: []Directory_Entry `json:"entries"`,
}

Authorize_Path_Request :: struct {
	path:   string `json:"path"`,
	access: string `json:"access"`, // "read" | "write" | "read-write"
}

Authorize_Path_Result :: struct {
	id:     string `json:"id"`,
	path:   string `json:"path"`,
	access: string `json:"access"`,
	kind:   string `json:"kind"`, // "file" | "directory"
}

Revoke_Path_Request :: struct {
	id: string `json:"id"`,
}

Empty :: struct {}

// Permissions each capability requires. Read/write are separate; the dynamic
// authorization pair is gated by a declared $USER_SELECTED scope (see
// permission_granted in runtime and the per-access refinement in the handler).
PERM_READ :: "filesystem.read"
PERM_WRITE :: "filesystem.write"
PERM_AUTHORIZE :: "filesystem.authorize"

LINUX_TESTED :: runtime.Platform_Support {
	linux = .Tested,
}

// register installs the ten reserved filesystem capabilities on the app. Call it
// once, before run(). Deny-by-default: with no filesystem scopes declared in
// sleipnir.json every call fails the gate with CAPABILITY_DENIED. Stdlib-only — no
// GTK link (unlike the dialog/clipboard capabilities package).
register :: proc(app: ^runtime.App) {
	runtime.capability(app, "sleipnir:fs:read-text", PERM_READ, LINUX_TESTED, read_text_capability)
	runtime.capability(app, "sleipnir:fs:read-bytes", PERM_READ, LINUX_TESTED, read_bytes_capability)
	runtime.capability(app, "sleipnir:fs:write-text", PERM_WRITE, LINUX_TESTED, write_text_capability)
	runtime.capability(app, "sleipnir:fs:write-bytes", PERM_WRITE, LINUX_TESTED, write_bytes_capability)
	runtime.capability(app, "sleipnir:fs:exists", PERM_READ, LINUX_TESTED, exists_capability)
	runtime.capability(app, "sleipnir:fs:list-directory", PERM_READ, LINUX_TESTED, list_directory_capability)
	runtime.capability(app, "sleipnir:fs:create-directory", PERM_WRITE, LINUX_TESTED, create_directory_capability)
	runtime.capability(app, "sleipnir:fs:remove-file", PERM_WRITE, LINUX_TESTED, remove_file_capability)
	runtime.capability(app, "sleipnir:fs:authorize-path", PERM_AUTHORIZE, LINUX_TESTED, authorize_path_capability)
	runtime.capability(app, "sleipnir:fs:revoke-path", PERM_AUTHORIZE, LINUX_TESTED, revoke_path_capability)
	// Filesystem watchers (0.5.0 ticket 12): the nested sleipnir.fs.watch.* commands, gated by
	// filesystem.watch. Registered here so they join the fs namespace and the deny-by-default gate.
	register_watch_capabilities(app)
}

// --- Public operations (also callable from a trusted task body) ---------------

// read_text authorizes `logical_path` for reading and returns its UTF-8 contents.
// The result is temp-allocated (consume before the per-call arena is reclaimed).
read_text :: proc(app: ^runtime.App, logical_path: string) -> (string, runtime.Command_Error) {
	data, err := read_bytes_raw(app, logical_path)
	if err.code != "" {
		return "", err
	}
	return string(data), {}
}

// read_bytes authorizes `logical_path` for reading and returns its raw bytes.
read_bytes :: proc(app: ^runtime.App, logical_path: string) -> ([]u8, runtime.Command_Error) {
	return read_bytes_raw(app, logical_path)
}

@(private)
read_bytes_raw :: proc(app: ^runtime.App, logical_path: string) -> ([]u8, runtime.Command_Error) {
	p, err := authorize_path_for_op(app, logical_path, .Read)
	if err.code != "" {
		return nil, err
	}
	if !os.exists(p) {
		return nil, runtime.runtime_error(.PATH_NOT_FOUND, "the file does not exist")
	}
	data, rerr := os.read_entire_file(p, context.temp_allocator)
	if rerr != nil {
		return nil, runtime.runtime_error(.READ_FAILED, "the file could not be read")
	}
	return data, {}
}

// write_text authorizes `logical_path` for writing and writes `content`. `create`
// (default true) permits creating a new file; `truncate` (default true) replaces
// existing contents.
write_text :: proc(app: ^runtime.App, logical_path, content: string, create := true, truncate := true) -> runtime.Command_Error {
	return write_bytes_raw(app, logical_path, transmute([]u8)content, create, truncate)
}

// write_bytes authorizes `logical_path` for writing and writes `data`.
write_bytes :: proc(app: ^runtime.App, logical_path: string, data: []u8, create := true, truncate := true) -> runtime.Command_Error {
	return write_bytes_raw(app, logical_path, data, create, truncate)
}

@(private)
write_bytes_raw :: proc(app: ^runtime.App, logical_path: string, data: []u8, create, truncate: bool) -> runtime.Command_Error {
	p, err := authorize_path_for_op(app, logical_path, .Write)
	if err.code != "" {
		return err
	}
	if !create && !os.exists(p) {
		return runtime.runtime_error(.WRITE_FAILED, "the file does not exist and create is disabled")
	}
	if werr := os.write_entire_file_from_bytes(p, data, truncate = truncate); werr != nil {
		return runtime.runtime_error(.WRITE_FAILED, "the file could not be written")
	}
	return {}
}

// exists authorizes `logical_path` for reading and reports whether it exists. A
// non-existent authorized path is not an error (it returns false), distinct from an
// unauthorized path (CAPABILITY/scope error).
exists :: proc(app: ^runtime.App, logical_path: string) -> (bool, runtime.Command_Error) {
	p, err := authorize_path_for_op(app, logical_path, .Read)
	if err.code != "" {
		return false, err
	}
	return os.exists(p), {}
}

// list_directory authorizes `logical_path` for reading and returns its entries.
list_directory :: proc(app: ^runtime.App, logical_path: string) -> ([]Directory_Entry, runtime.Command_Error) {
	p, err := authorize_path_for_op(app, logical_path, .Read)
	if err.code != "" {
		return nil, err
	}
	if !os.exists(p) {
		return nil, runtime.runtime_error(.PATH_NOT_FOUND, "the directory does not exist")
	}
	infos, derr := os.read_all_directory_by_path(p, context.temp_allocator)
	if derr != nil {
		return nil, runtime.runtime_error(.DIRECTORY_READ_FAILED, "the directory could not be read")
	}
	entries := make([]Directory_Entry, len(infos), context.temp_allocator)
	for info, i in infos {
		entries[i] = Directory_Entry {
			name = info.name,
			path = info.fullpath,
			kind = entry_kind(info.type),
		}
	}
	return entries, {}
}

// create_directory authorizes `logical_path` for writing and creates it (and any
// missing parents within scope).
create_directory :: proc(app: ^runtime.App, logical_path: string) -> runtime.Command_Error {
	p, err := authorize_path_for_op(app, logical_path, .Write)
	if err.code != "" {
		return err
	}
	if merr := os.make_directory_all(p); merr != nil && !os.is_dir(p) {
		return runtime.runtime_error(.DIRECTORY_CREATE_FAILED, "the directory could not be created")
	}
	return {}
}

// remove_file authorizes `logical_path` for writing and removes it.
remove_file :: proc(app: ^runtime.App, logical_path: string) -> runtime.Command_Error {
	p, err := authorize_path_for_op(app, logical_path, .Write)
	if err.code != "" {
		return err
	}
	if !os.exists(p) {
		return runtime.runtime_error(.PATH_NOT_FOUND, "the file does not exist")
	}
	if rerr := os.remove(p); rerr != nil {
		return runtime.runtime_error(.REMOVE_FAILED, "the file could not be removed")
	}
	return {}
}

// authorize_user_path mints a temporary authorization for a dialog-selected path.
// It refines the coarse `filesystem.authorize` gate per requested access: the app
// must have declared $USER_SELECTED for that mode, else CAPABILITY_DENIED. The
// path is canonicalized at grant time; a file grant authorizes only its exact
// path, a directory grant its subtree.
authorize_user_path :: proc(app: ^runtime.App, path, access_str: string) -> (Authorize_Path_Result, runtime.Command_Error) {
	access, access_ok := parse_access(access_str)
	if !access_ok {
		return {}, runtime.runtime_error(.INVALID_PATH, "access must be \"read\", \"write\" or \"read-write\"")
	}
	if !access_declared(app, access) {
		return {}, runtime.runtime_error(.CAPABILITY_DENIED, "the app does not declare a $USER_SELECTED scope for this access")
	}
	if path == "" || !os.is_absolute_path(path) || has_dotdot(path) {
		return {}, runtime.runtime_error(.INVALID_PATH, "the selected path must be absolute and free of '..'")
	}
	canonical, ok := canonicalize_writable(pclean(path))
	if !ok {
		return {}, runtime.runtime_error(.INVALID_PATH, "the selected path could not be resolved")
	}
	kind := runtime.Fs_Kind.File
	if os.is_dir(canonical) {
		kind = .Directory
	}
	id := runtime.fs_auth_add(app, canonical, access, kind)
	return Authorize_Path_Result{id = id, path = path, access = access_str, kind = kind_string(kind)}, {}
}

// revoke_user_path revokes a temporary authorization by id. Idempotent: an unknown
// id is a safe no-op (no error).
revoke_user_path :: proc(app: ^runtime.App, id: string) -> runtime.Command_Error {
	runtime.fs_auth_remove(app, id)
	return {}
}

// --- Capability handlers (thin wrappers over the ops above) -------------------

@(private)
read_text_capability :: proc(ctx: ^runtime.Capability_Context, req: Path_Request) -> (Read_Text_Result, runtime.Command_Error) {
	content, err := read_text(ctx.app, req.path)
	if err.code != "" {
		return {}, err
	}
	return Read_Text_Result{content = content}, {}
}

@(private)
read_bytes_capability :: proc(ctx: ^runtime.Capability_Context, req: Path_Request) -> (Read_Bytes_Result, runtime.Command_Error) {
	data, err := read_bytes(ctx.app, req.path)
	if err.code != "" {
		return {}, err
	}
	encoded, _ := base64.encode(data, allocator = context.temp_allocator)
	return Read_Bytes_Result{data = runtime.Bytes(encoded)}, {}
}

@(private)
write_text_capability :: proc(ctx: ^runtime.Capability_Context, req: Write_Text_Request) -> (Empty, runtime.Command_Error) {
	return {}, write_text(ctx.app, req.path, req.content, req.create, req.truncate)
}

@(private)
write_bytes_capability :: proc(ctx: ^runtime.Capability_Context, req: Write_Bytes_Request) -> (Empty, runtime.Command_Error) {
	data, derr := base64.decode(string(req.data), allocator = context.temp_allocator)
	if derr != nil {
		return {}, runtime.runtime_error(.INVALID_PATH, "the data field is not valid base64")
	}
	return {}, write_bytes(ctx.app, req.path, data, req.create, req.truncate)
}

@(private)
exists_capability :: proc(ctx: ^runtime.Capability_Context, req: Path_Request) -> (Exists_Result, runtime.Command_Error) {
	found, err := exists(ctx.app, req.path)
	if err.code != "" {
		return {}, err
	}
	return Exists_Result{exists = found}, {}
}

@(private)
list_directory_capability :: proc(ctx: ^runtime.Capability_Context, req: Path_Request) -> (List_Directory_Result, runtime.Command_Error) {
	entries, err := list_directory(ctx.app, req.path)
	if err.code != "" {
		return {}, err
	}
	return List_Directory_Result{entries = entries}, {}
}

@(private)
create_directory_capability :: proc(ctx: ^runtime.Capability_Context, req: Path_Request) -> (Empty, runtime.Command_Error) {
	return {}, create_directory(ctx.app, req.path)
}

@(private)
remove_file_capability :: proc(ctx: ^runtime.Capability_Context, req: Path_Request) -> (Empty, runtime.Command_Error) {
	return {}, remove_file(ctx.app, req.path)
}

@(private)
authorize_path_capability :: proc(ctx: ^runtime.Capability_Context, req: Authorize_Path_Request) -> (Authorize_Path_Result, runtime.Command_Error) {
	return authorize_user_path(ctx.app, req.path, req.access)
}

@(private)
revoke_path_capability :: proc(ctx: ^runtime.Capability_Context, req: Revoke_Path_Request) -> (Empty, runtime.Command_Error) {
	return {}, revoke_user_path(ctx.app, req.id)
}

// --- helpers ------------------------------------------------------------------

@(private)
parse_access :: proc(s: string) -> (runtime.Fs_Access, bool) {
	switch s {
	case "read":
		return .Read, true
	case "write":
		return .Write, true
	case "read-write":
		return .Read_Write, true
	}
	return .Read, false
}

// access_declared refines the coarse filesystem.authorize gate: the requested mode
// must have a $USER_SELECTED scope declared for it.
@(private)
access_declared :: proc(app: ^runtime.App, access: runtime.Fs_Access) -> bool {
	read_ok := has_user_selected(app.capability_config.fs_read)
	write_ok := has_user_selected(app.capability_config.fs_write)
	switch access {
	case .Read:
		return read_ok
	case .Write:
		return write_ok
	case .Read_Write:
		return read_ok && write_ok
	}
	return false
}

@(private)
kind_string :: proc(kind: runtime.Fs_Kind) -> string {
	return kind == .Directory ? "directory" : "file"
}

@(private)
entry_kind :: proc(t: os.File_Type) -> string {
	#partial switch t {
	case .Regular:
		return "file"
	case .Directory:
		return "directory"
	case .Symlink:
		return "symlink"
	}
	return "other"
}
