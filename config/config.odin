package config

import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Loader for sleipnir.json — the project configuration the `sleipnir` CLI reads
// (tickets 12/13). This is an ordinary Odin package: a small typed struct and a
// `load` procedure, not a generic configuration framework (AGENTS.md > "Prefer
// the simplest implementation"). It is deliberately CLI-only and never imported
// by the runtime's public API — the runtime takes its settings through App_Config.
//
// The schema is the brief's documented config shape. Fields consumed by the CLI:
//
//   productName            output executable name / default window title (required)
//   identifier             application identifier (required)
//   version                informational version string (optional)
//   build.beforeDevCommand command run before `sleipnir dev`      (optional)
//   build.beforeBuildCommand command run before `sleipnir build`  (optional)
//   build.devUrl           dev server URL `sleipnir dev` waits for (required)
//   build.frontendDist     built frontend directory to embed      (required, path)
//   build.odinEntry        Odin package the CLI compiles           (required, path)
//   build.outputDir        directory for `sleipnir build` output   (optional, path,
//                          default "./build")
//   window.{title,width,height,resizable} passed to the launched app (optional)
//
// Path-valued build fields are resolved relative to the config file's own
// directory, so a config is portable regardless of the caller's working dir.

Config :: struct {
	product_name: string,
	identifier:   string,
	version:      string,
	build:        Build_Config,
	window:       Window_Config,
	capabilities: Capabilities_Config, // declared native-capability grants (X1)
}

Build_Config :: struct {
	before_dev_command:   string,
	before_build_command: string,
	dev_url:              string,
	frontend_dist:        string,   // resolved from the config file's directory
	odin_entry:           string,   // resolved from the config file's directory
	output_dir:           string,   // resolved from the config file's directory
	link_libraries:       []string, // pkg-config module names to link (X3), e.g. ["gtk+-3.0","sqlite3"]
}

// The application's declared native-capability grants (ticket X1,
// docs/capabilities.md). Deny-by-default: an empty value grants nothing. The CLI
// emits this into generated/capabilities.odin, which the runtime compiles in and
// the authorize() gate enforces. Read and write filesystem scopes are separate glob
// lists; a "$USER_SELECTED" entry gates dynamic per-path authorization.
Capabilities_Config :: struct {
	dialog_open:      bool,
	dialog_save:      bool,
	dialog_message:   bool,
	dialog_confirm:   bool,
	clipboard_read:   bool,
	clipboard_write:  bool,
	fs_read:          []string,
	fs_write:         []string,
	// Filesystem watch scope globs (0.5.0 ticket 12, prompt §8/§13). A separate scope list on the SAME
	// filesystem group, alongside read/write (never shared): a watch path must be contained by one of
	// these, checked with the same $APP_*/$USER_SELECTED/absolute rules and symlink-escape prevention.
	fs_watch:         []string,
	// Window & application control grants (0.4.0 ticket 08, prompt §8/§19). Deny-by-default like
	// the rest: an app declares `capabilities.window` / `capabilities.application` to let its
	// frontend read/manage/create windows or ask the app to exit; an unknown field under either
	// group fails validation (prompt §8 "unknown permission fields fail validation").
	window_read:      bool,
	window_manage:    bool,
	window_create:    bool,
	application_read: bool,
	application_exit: bool,
	// Native menu control grants (0.4.0 ticket 10, prompt §14). menu.manage lets the frontend set
	// and mutate menus; menu.read is reserved for the menu inspection a later ticket exposes. Deny-
	// by-default; an unknown field under `capabilities.menu` fails validation.
	menu_read:        bool,
	menu_manage:      bool,
	// System tray control grants (0.4.0 ticket 11, prompt §17). tray.manage lets the frontend mutate
	// the tray (tooltip/icon/visibility/menu, destroy); tray.read lets it read the tray facts. Deny-
	// by-default; an unknown field under `capabilities.tray` fails validation.
	tray_read:        bool,
	tray_manage:      bool,
	// Safe external-URL grant (0.5.0 ticket 07, prompt §6/§13). The presence of
	// `capabilities.shell.openExternal` grants the capability; `url_schemes` are the ADDITIONAL
	// schemes it declared beyond the always-allowed https/http/mailto defaults. Deny-by-default; an
	// unknown field under `capabilities.shell` / `.openExternal`, or a malformed scheme, fails
	// validation.
	shell_open_external: bool,
	url_schemes:         []string,
	// Global shortcut control grants (0.5.0 ticket 10, prompt §4/§16). `capabilities.shortcuts.manage`
	// lets the frontend register/unregister application-scoped global shortcuts; `.read` lets it list
	// them. Deny-by-default; an unknown field under `capabilities.shortcuts` fails validation.
	shortcuts_manage:    bool,
	shortcuts_read:      bool,
	// Desktop-notifications grant (0.5.0 ticket 09, prompt §3). The presence of
	// `capabilities.notifications.show` grants sleipnir.notifications.show / isAvailable. Deny-by-default;
	// an unknown field under `capabilities.notifications` fails validation.
	notifications_show:  bool,
	// Application-directories grant (0.5.0 ticket 08, prompt §11). The presence of
	// `capabilities.paths.read` grants sleipnir.paths.getApplicationDirectories — the logical
	// directory strings only, not filesystem access. Deny-by-default; an unknown field under
	// `capabilities.paths` fails validation.
	paths_read:          bool,
	// File drag-and-drop grant (0.5.0 ticket 11, prompt §5). The presence of `capabilities.dragDrop.files`
	// lets a window receive file-drop events and authorizes each dropped path as a temporary READ grant.
	// Deny-by-default; an unknown field under `capabilities.dragDrop` fails validation. dragDrop.text is
	// deferred this release (only file drops are surfaced), so `files` is the only field.
	drag_drop_files:     bool,
	// Deep-link schemes (0.5.0 ticket 13, prompt §7/§13). `capabilities.deepLinks.schemes` lists the URL
	// schemes the app receives deep links for (e.g. "myapp"); declaring at least one grants deepLinks.read.
	// A link whose scheme is not in this list is rejected at runtime. Deny-by-default; an unknown field
	// under `capabilities.deepLinks`, or a malformed scheme, fails validation.
	deep_link_schemes:   []string,
}

Window_Config :: struct {
	title:     string,
	width:     int,
	height:    int,
	resizable: bool,
}

Error_Kind :: enum {
	None = 0,
	Read_Failed,
	Invalid_Json,
	Missing_Field,
	Wrong_Type,
	Unknown_Field,
}

// A configuration error. The zero value (kind == .None) means success, matching
// the runtime's Command_Error convention. `path` is the exact location of the
// problem — a dotted JSON field path such as "build.devUrl" for field errors, or
// the config file path for Read_Failed / Invalid_Json — and is allocated in the
// `allocator` passed to load; free it with `delete` (or use a temp/arena
// allocator). `message` is a static description of the kind.
Config_Error :: struct {
	kind:    Error_Kind,
	path:    string,
	message: string,
}

// Default window geometry when the config omits the field. Kept small and
// explicit; the example config sets its own values.
DEFAULT_WIDTH :: 800
DEFAULT_HEIGHT :: 600
DEFAULT_OUTPUT_DIR :: "./build"

// load reads and validates the config file at `config_path`. On success the
// returned Config owns its strings in `allocator` — release them with
// config_destroy. On failure the returned Config is zero and the Config_Error
// carries the exact location (see Config_Error).
load :: proc(config_path: string, allocator := context.allocator) -> (Config, Config_Error) {
	data, read_err := os.read_entire_file(config_path, context.temp_allocator)
	if read_err != nil {
		return {}, err(.Read_Failed, config_path, "could not read config file", allocator)
	}
	// filepath.dir returns an interior slice of config_path (borrowed, not a
	// fresh allocation), so it must not be freed — load_bytes only reads it and
	// clones what it keeps.
	base_dir := filepath.dir(config_path)
	return load_bytes(data, base_dir, config_path, allocator)
}

// load_bytes validates already-read config bytes. `base_dir` is the directory
// relative paths resolve against; `source` labels the input in error paths for
// document-level errors (invalid JSON). Split out from `load` so tests can drive
// validation and path resolution without touching the filesystem.
load_bytes :: proc(
	data: []u8,
	base_dir: string,
	source: string,
	allocator := context.allocator,
) -> (
	Config,
	Config_Error,
) {
	value, parse_err := json.parse(data, allocator = context.temp_allocator)
	if parse_err != nil {
		return {}, err(.Invalid_Json, source, "invalid JSON", allocator)
	}

	root, is_obj := value.(json.Object)
	if !is_obj {
		return {}, err(.Wrong_Type, source, "config root must be a JSON object", allocator)
	}

	// Unknown top-level fields are surfaced, never ignored.
	if key, found := first_unknown(root, {"productName", "identifier", "version", "build", "window", "capabilities"});
	   found {
		return {}, err(.Unknown_Field, key, "unknown field", allocator)
	}

	c: Config
	verr: Config_Error

	if c.product_name, verr = require_string(root, "productName", "productName", allocator);
	   verr.kind != .None {
		return {}, verr
	}
	if c.identifier, verr = require_string(root, "identifier", "identifier", allocator);
	   verr.kind != .None {
		delete_config(&c, allocator)
		return {}, verr
	}
	if c.version, verr = optional_string(root, "version", "version", "", allocator);
	   verr.kind != .None {
		delete_config(&c, allocator)
		return {}, verr
	}

	if c.build, verr = load_build(root, base_dir, allocator); verr.kind != .None {
		delete_config(&c, allocator)
		return {}, verr
	}

	if c.window, verr = load_window(root, c.product_name, allocator); verr.kind != .None {
		delete_config(&c, allocator)
		return {}, verr
	}

	if c.capabilities, verr = load_capabilities(root, allocator); verr.kind != .None {
		delete_config(&c, allocator)
		return {}, verr
	}

	return c, {}
}

// config_destroy frees the strings a successful load allocated in `allocator`.
config_destroy :: proc(c: ^Config, allocator := context.allocator) {
	delete_config(c, allocator)
}

@(private)
delete_config :: proc(c: ^Config, allocator: runtime.Allocator) {
	delete(c.product_name, allocator)
	delete(c.identifier, allocator)
	delete(c.version, allocator)
	delete(c.build.before_dev_command, allocator)
	delete(c.build.before_build_command, allocator)
	delete(c.build.dev_url, allocator)
	delete(c.build.frontend_dist, allocator)
	delete(c.build.odin_entry, allocator)
	delete(c.build.output_dir, allocator)
	delete_string_slice(c.build.link_libraries, allocator)
	delete(c.window.title, allocator)
	delete_string_slice(c.capabilities.fs_read, allocator)
	delete_string_slice(c.capabilities.fs_write, allocator)
	delete_string_slice(c.capabilities.fs_watch, allocator)
	delete_string_slice(c.capabilities.url_schemes, allocator)
	delete_string_slice(c.capabilities.deep_link_schemes, allocator)
	c^ = {}
}

@(private)
delete_string_slice :: proc(s: []string, allocator: runtime.Allocator) {
	for item in s {
		delete(item, allocator)
	}
	delete(s, allocator)
}

@(private)
load_build :: proc(
	root: json.Object,
	base_dir: string,
	allocator: runtime.Allocator,
) -> (
	Build_Config,
	Config_Error,
) {
	raw, has := root["build"]
	if !has {
		return {}, err(.Missing_Field, "build", "missing required field", allocator)
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return {}, err(.Wrong_Type, "build", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(
		obj,
		{
			"beforeDevCommand",
			"beforeBuildCommand",
			"devUrl",
			"frontendDist",
			"odinEntry",
			"outputDir",
			"linkLibraries",
		},
	); found {
		return {}, err(
			.Unknown_Field,
			join_path("build", key, context.temp_allocator),
			"unknown field",
			allocator,
		)
	}

	b: Build_Config
	verr: Config_Error

	if b.before_dev_command, verr = optional_string(
		obj,
		"beforeDevCommand",
		"build.beforeDevCommand",
		"",
		allocator,
	); verr.kind != .None {
		return {}, verr
	}
	if b.before_build_command, verr = optional_string(
		obj,
		"beforeBuildCommand",
		"build.beforeBuildCommand",
		"",
		allocator,
	); verr.kind != .None {
		delete_build(&b, allocator)
		return {}, verr
	}
	if b.dev_url, verr = require_string(obj, "devUrl", "build.devUrl", allocator);
	   verr.kind != .None {
		delete_build(&b, allocator)
		return {}, verr
	}

	// Path-valued fields: required frontendDist / odinEntry, optional outputDir.
	dist, dist_err := require_raw_string(obj, "frontendDist", "build.frontendDist")
	if dist_err.kind != .None {
		delete_build(&b, allocator)
		return {}, clone_err(dist_err, allocator)
	}
	entry, entry_err := require_raw_string(obj, "odinEntry", "build.odinEntry")
	if entry_err.kind != .None {
		delete_build(&b, allocator)
		return {}, clone_err(entry_err, allocator)
	}
	out, out_err := optional_raw_string(obj, "outputDir", "build.outputDir", DEFAULT_OUTPUT_DIR)
	if out_err.kind != .None {
		delete_build(&b, allocator)
		return {}, clone_err(out_err, allocator)
	}

	b.frontend_dist = resolve_path(base_dir, dist, allocator)
	b.odin_entry = resolve_path(base_dir, entry, allocator)
	b.output_dir = resolve_path(base_dir, out, allocator)

	// linkLibraries: an optional array of pkg-config module names (X3). Absent -> nil.
	if libs, libs_err := load_string_array(obj, "linkLibraries", "build.linkLibraries", allocator);
	   libs_err.kind != .None {
		delete_build(&b, allocator)
		return {}, libs_err
	} else {
		b.link_libraries = libs
	}
	return b, {}
}

@(private)
delete_build :: proc(b: ^Build_Config, allocator: runtime.Allocator) {
	delete(b.before_dev_command, allocator)
	delete(b.before_build_command, allocator)
	delete(b.dev_url, allocator)
	delete(b.frontend_dist, allocator)
	delete(b.odin_entry, allocator)
	delete(b.output_dir, allocator)
	delete_string_slice(b.link_libraries, allocator)
	b^ = {}
}

// load_capabilities parses the optional top-level `capabilities` block (X1). Absent
// means deny-all. Unknown groups/fields and malformed scopes fail validation.
@(private)
load_capabilities :: proc(root: json.Object, allocator: runtime.Allocator) -> (Capabilities_Config, Config_Error) {
	c: Capabilities_Config
	raw, has := root["capabilities"]
	if !has {
		return c, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return {}, err(.Wrong_Type, "capabilities", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"dialog", "clipboard", "filesystem", "window", "application", "menu", "tray", "shell", "shortcuts", "notifications", "paths", "dragDrop", "deepLinks"});
	   found {
		return {}, err(.Unknown_Field, join_path("capabilities", key, context.temp_allocator), "unknown field", allocator)
	}

	verr: Config_Error
	if c.dialog_open, c.dialog_save, c.dialog_message, c.dialog_confirm, verr = load_dialog_caps(obj, allocator); verr.kind != .None {
		return {}, verr
	}
	if c.clipboard_read, c.clipboard_write, verr = load_clipboard_caps(obj, allocator); verr.kind != .None {
		return {}, verr
	}
	if c.fs_read, c.fs_write, c.fs_watch, verr = load_filesystem_caps(obj, allocator); verr.kind != .None {
		delete_string_slice(c.fs_read, allocator)
		return {}, verr
	}
	if c.window_read, c.window_manage, c.window_create, verr = load_window_caps(obj, allocator);
	   verr.kind != .None {
		delete_string_slice(c.fs_read, allocator)
		delete_string_slice(c.fs_write, allocator)
		delete_string_slice(c.fs_watch, allocator)
		return {}, verr
	}
	if c.application_read, c.application_exit, verr = load_application_caps(obj, allocator);
	   verr.kind != .None {
		delete_string_slice(c.fs_read, allocator)
		delete_string_slice(c.fs_write, allocator)
		delete_string_slice(c.fs_watch, allocator)
		return {}, verr
	}
	if c.menu_read, c.menu_manage, verr = load_menu_caps(obj, allocator); verr.kind != .None {
		delete_string_slice(c.fs_read, allocator)
		delete_string_slice(c.fs_write, allocator)
		delete_string_slice(c.fs_watch, allocator)
		return {}, verr
	}
	if c.tray_read, c.tray_manage, verr = load_tray_caps(obj, allocator); verr.kind != .None {
		delete_string_slice(c.fs_read, allocator)
		delete_string_slice(c.fs_write, allocator)
		delete_string_slice(c.fs_watch, allocator)
		return {}, verr
	}
	if c.shell_open_external, c.url_schemes, verr = load_shell_caps(obj, allocator); verr.kind != .None {
		delete_string_slice(c.fs_read, allocator)
		delete_string_slice(c.fs_write, allocator)
		delete_string_slice(c.fs_watch, allocator)
		return {}, verr
	}
	if c.shortcuts_manage, c.shortcuts_read, verr = load_shortcut_caps(obj, allocator); verr.kind != .None {
		delete_string_slice(c.fs_read, allocator)
		delete_string_slice(c.fs_write, allocator)
		delete_string_slice(c.fs_watch, allocator)
		delete_string_slice(c.url_schemes, allocator)
		return {}, verr
	}
	if c.notifications_show, verr = load_notification_caps(obj, allocator); verr.kind != .None {
		delete_string_slice(c.fs_read, allocator)
		delete_string_slice(c.fs_write, allocator)
		delete_string_slice(c.fs_watch, allocator)
		delete_string_slice(c.url_schemes, allocator)
		return {}, verr
	}
	if c.paths_read, verr = load_paths_caps(obj, allocator); verr.kind != .None {
		delete_string_slice(c.fs_read, allocator)
		delete_string_slice(c.fs_write, allocator)
		delete_string_slice(c.fs_watch, allocator)
		delete_string_slice(c.url_schemes, allocator)
		return {}, verr
	}
	if c.drag_drop_files, verr = load_dragdrop_caps(obj, allocator); verr.kind != .None {
		delete_string_slice(c.fs_read, allocator)
		delete_string_slice(c.fs_write, allocator)
		delete_string_slice(c.fs_watch, allocator)
		delete_string_slice(c.url_schemes, allocator)
		return {}, verr
	}
	if c.deep_link_schemes, verr = load_deeplink_caps(obj, allocator); verr.kind != .None {
		delete_string_slice(c.fs_read, allocator)
		delete_string_slice(c.fs_write, allocator)
		delete_string_slice(c.fs_watch, allocator)
		delete_string_slice(c.url_schemes, allocator)
		return {}, verr
	}
	return c, {}
}

// load_deeplink_caps parses the optional `capabilities.deepLinks` group (0.5.0 ticket 13, prompt §7/§13):
// a `schemes` array of the URL schemes the app receives deep links for. Declaring at least one scheme
// grants deepLinks.read; the schemes ARE the grant (like the filesystem scope lists — there is no default
// deep-link scheme). Absent means deny-all; an unknown field under `deepLinks`, or a malformed scheme,
// fails validation (prompt §13 "invalid schemes fail"), reusing the same RFC-3986 check as shell schemes.
@(private)
load_deeplink_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (schemes: []string, cerr: Config_Error) {
	raw, has := caps["deepLinks"]
	if !has {
		return nil, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return nil, err(.Wrong_Type, "capabilities.deepLinks", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"schemes"}); found {
		return nil, err(.Unknown_Field, join_path("capabilities.deepLinks", key, context.temp_allocator), "unknown field", allocator)
	}
	list, list_err := load_string_array(obj, "schemes", "capabilities.deepLinks.schemes", allocator)
	if list_err.kind != .None {
		return nil, list_err
	}
	if bad, ok := first_malformed_scheme(list); !ok {
		delete_string_slice(list, allocator)
		return nil, err(.Wrong_Type, "capabilities.deepLinks.schemes", strings.concatenate({"malformed scheme: ", bad}, context.temp_allocator), allocator)
	}
	return list, {}
}

// load_dragdrop_caps parses the optional `capabilities.dragDrop` group (0.5.0 ticket 11, prompt §5): a
// single `files` flag granting file-drop reception + per-drop temporary authorization. Absent means
// deny-all; an unknown field under `dragDrop` fails validation. dragDrop.text is deferred this release
// (only file drops are surfaced), so `files` is the only accepted field.
@(private)
load_dragdrop_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (files: bool, cerr: Config_Error) {
	raw, has := caps["dragDrop"]
	if !has {
		return false, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return false, err(.Wrong_Type, "capabilities.dragDrop", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"files"}); found {
		return false, err(.Unknown_Field, join_path("capabilities.dragDrop", key, context.temp_allocator), "unknown field", allocator)
	}
	if files, cerr = optional_bool(obj, "files", "capabilities.dragDrop.files", false); cerr.kind != .None {
		return false, clone_err(cerr, allocator)
	}
	return files, {}
}

// load_paths_caps parses the optional `capabilities.paths` group (0.5.0 ticket 08, prompt §11): a
// single `read` flag granting sleipnir.paths.getApplicationDirectories. Absent means deny-all; an
// unknown field under `paths` fails validation.
@(private)
load_paths_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (read: bool, cerr: Config_Error) {
	raw, has := caps["paths"]
	if !has {
		return false, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return false, err(.Wrong_Type, "capabilities.paths", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"read"}); found {
		return false, err(.Unknown_Field, join_path("capabilities.paths", key, context.temp_allocator), "unknown field", allocator)
	}
	if read, cerr = optional_bool(obj, "read", "capabilities.paths.read", false); cerr.kind != .None {
		return false, clone_err(cerr, allocator)
	}
	return read, {}
}

// load_notification_caps parses the optional `capabilities.notifications` group (0.5.0 ticket 09, prompt
// §3): a single `show` flag granting sleipnir.notifications.show / isAvailable. Absent means deny-all; an
// unknown field under `notifications` fails validation.
@(private)
load_notification_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (show: bool, cerr: Config_Error) {
	raw, has := caps["notifications"]
	if !has {
		return false, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return false, err(.Wrong_Type, "capabilities.notifications", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"show"}); found {
		return false, err(.Unknown_Field, join_path("capabilities.notifications", key, context.temp_allocator), "unknown field", allocator)
	}
	if show, cerr = optional_bool(obj, "show", "capabilities.notifications.show", false); cerr.kind != .None {
		return false, clone_err(cerr, allocator)
	}
	return show, {}
}

// load_shortcut_caps parses the optional `capabilities.shortcuts` group (0.5.0 ticket 10, prompt
// §4/§16): manage (register/unregister global shortcuts) and read (list them). Absent means deny-all;
// an unknown field fails validation.
@(private)
load_shortcut_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (manage: bool, read: bool, cerr: Config_Error) {
	raw, has := caps["shortcuts"]
	if !has {
		return false, false, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return false, false, err(.Wrong_Type, "capabilities.shortcuts", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"manage", "read"}); found {
		return false, false, err(.Unknown_Field, join_path("capabilities.shortcuts", key, context.temp_allocator), "unknown field", allocator)
	}
	if manage, cerr = optional_bool(obj, "manage", "capabilities.shortcuts.manage", false); cerr.kind != .None {
		return false, false, clone_err(cerr, allocator)
	}
	if read, cerr = optional_bool(obj, "read", "capabilities.shortcuts.read", false); cerr.kind != .None {
		return false, false, clone_err(cerr, allocator)
	}
	return manage, read, {}
}

// load_shell_caps parses the optional `capabilities.shell` group (0.5.0 ticket 07, prompt §6/§13).
// The presence of `openExternal` grants safe external-URL opening; its optional `schemes` array
// lists ADDITIONAL allowed schemes beyond the fixed https/http/mailto defaults. Absent means
// deny-all; an unknown field (under `shell` or `openExternal`) or a malformed scheme fails
// validation.
@(private)
load_shell_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (open_external: bool, schemes: []string, cerr: Config_Error) {
	raw, has := caps["shell"]
	if !has {
		return false, nil, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return false, nil, err(.Wrong_Type, "capabilities.shell", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"openExternal"}); found {
		return false, nil, err(.Unknown_Field, join_path("capabilities.shell", key, context.temp_allocator), "unknown field", allocator)
	}
	oe_raw, oe_has := obj["openExternal"]
	if !oe_has {
		// `shell` declared but not `openExternal`: nothing is granted.
		return false, nil, {}
	}
	oe_obj, oe_is_obj := oe_raw.(json.Object)
	if !oe_is_obj {
		return false, nil, err(.Wrong_Type, "capabilities.shell.openExternal", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(oe_obj, {"schemes"}); found {
		return false, nil, err(.Unknown_Field, join_path("capabilities.shell.openExternal", key, context.temp_allocator), "unknown field", allocator)
	}
	list, list_err := load_string_array(oe_obj, "schemes", "capabilities.shell.openExternal.schemes", allocator)
	if list_err.kind != .None {
		return false, nil, list_err
	}
	// A configured scheme must be a syntactically valid URL scheme (RFC 3986: ALPHA then
	// ALPHA/DIGIT/+/-/.); a malformed scheme fails validation (prompt §13 "invalid URL schemes
	// fail") rather than being silently accepted and then rejected at runtime.
	if bad, ok := first_malformed_scheme(list); !ok {
		delete_string_slice(list, allocator)
		return false, nil, err(.Wrong_Type, "capabilities.shell.openExternal.schemes", strings.concatenate({"malformed scheme: ", bad}, context.temp_allocator), allocator)
	}
	return true, list, {}
}

// first_malformed_scheme returns the first entry that is not a syntactically valid URL scheme;
// ok=true when every entry is valid. Kept config-local (a tiny check) rather than importing a
// capability package, matching first_malformed_scope for filesystem globs.
@(private)
first_malformed_scheme :: proc(schemes: []string) -> (bad: string, ok: bool) {
	for scheme in schemes {
		if scheme == "" {
			return scheme, false
		}
		for r, i in scheme {
			is_alpha := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z')
			is_digit := r >= '0' && r <= '9'
			if i == 0 {
				if !is_alpha {
					return scheme, false
				}
			} else if !is_alpha && !is_digit && r != '+' && r != '-' && r != '.' {
				return scheme, false
			}
		}
	}
	return "", true
}

// load_tray_caps parses the optional `capabilities.tray` group (0.4.0 ticket 11, prompt §17): read
// (tray inspection) and manage (mutate/destroy the tray). Absent means deny-all; an unknown field
// fails validation.
@(private)
load_tray_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (read: bool, manage: bool, cerr: Config_Error) {
	raw, has := caps["tray"]
	if !has {
		return false, false, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return false, false, err(.Wrong_Type, "capabilities.tray", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"read", "manage"}); found {
		return false, false, err(.Unknown_Field, join_path("capabilities.tray", key, context.temp_allocator), "unknown field", allocator)
	}
	if read, cerr = optional_bool(obj, "read", "capabilities.tray.read", false); cerr.kind != .None {
		return false, false, clone_err(cerr, allocator)
	}
	if manage, cerr = optional_bool(obj, "manage", "capabilities.tray.manage", false); cerr.kind != .None {
		return false, false, clone_err(cerr, allocator)
	}
	return read, manage, {}
}

// load_menu_caps parses the optional `capabilities.menu` group (0.4.0 ticket 10, prompt §14): read
// (menu inspection) and manage (set/mutate menus). Absent means deny-all; an unknown field fails
// validation.
@(private)
load_menu_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (read: bool, manage: bool, cerr: Config_Error) {
	raw, has := caps["menu"]
	if !has {
		return false, false, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return false, false, err(.Wrong_Type, "capabilities.menu", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"read", "manage"}); found {
		return false, false, err(.Unknown_Field, join_path("capabilities.menu", key, context.temp_allocator), "unknown field", allocator)
	}
	if read, cerr = optional_bool(obj, "read", "capabilities.menu.read", false); cerr.kind != .None {
		return false, false, clone_err(cerr, allocator)
	}
	if manage, cerr = optional_bool(obj, "manage", "capabilities.menu.manage", false); cerr.kind != .None {
		return false, false, clone_err(cerr, allocator)
	}
	return read, manage, {}
}

// load_window_caps parses the optional `capabilities.window` group (0.4.0 ticket 08, prompt §8):
// read (get/list), manage (show/hide/focus/close/destroy) and create. Absent means deny-all;
// an unknown field fails validation.
@(private)
load_window_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (read: bool, manage: bool, create: bool, cerr: Config_Error) {
	raw, has := caps["window"]
	if !has {
		return false, false, false, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return false, false, false, err(.Wrong_Type, "capabilities.window", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"read", "manage", "create"}); found {
		return false, false, false, err(.Unknown_Field, join_path("capabilities.window", key, context.temp_allocator), "unknown field", allocator)
	}
	if read, cerr = optional_bool(obj, "read", "capabilities.window.read", false); cerr.kind != .None {
		return false, false, false, clone_err(cerr, allocator)
	}
	if manage, cerr = optional_bool(obj, "manage", "capabilities.window.manage", false); cerr.kind != .None {
		return false, false, false, clone_err(cerr, allocator)
	}
	if create, cerr = optional_bool(obj, "create", "capabilities.window.create", false); cerr.kind != .None {
		return false, false, false, clone_err(cerr, allocator)
	}
	return read, manage, create, {}
}

// load_application_caps parses the optional `capabilities.application` group (0.4.0 ticket 08,
// prompt §19): read (get-info) and exit. Absent means deny-all; an unknown field fails validation.
@(private)
load_application_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (read: bool, exit: bool, cerr: Config_Error) {
	raw, has := caps["application"]
	if !has {
		return false, false, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return false, false, err(.Wrong_Type, "capabilities.application", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"read", "exit"}); found {
		return false, false, err(.Unknown_Field, join_path("capabilities.application", key, context.temp_allocator), "unknown field", allocator)
	}
	if read, cerr = optional_bool(obj, "read", "capabilities.application.read", false); cerr.kind != .None {
		return false, false, clone_err(cerr, allocator)
	}
	if exit, cerr = optional_bool(obj, "exit", "capabilities.application.exit", false); cerr.kind != .None {
		return false, false, clone_err(cerr, allocator)
	}
	return read, exit, {}
}

@(private)
load_dialog_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (open: bool, save: bool, message: bool, confirm: bool, cerr: Config_Error) {
	raw, has := caps["dialog"]
	if !has {
		return false, false, false, false, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return false, false, false, false, err(.Wrong_Type, "capabilities.dialog", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"open", "save", "message", "confirm"}); found {
		return false, false, false, false, err(.Unknown_Field, join_path("capabilities.dialog", key, context.temp_allocator), "unknown field", allocator)
	}
	if open, cerr = optional_bool(obj, "open", "capabilities.dialog.open", false); cerr.kind != .None {
		return false, false, false, false, clone_err(cerr, allocator)
	}
	if save, cerr = optional_bool(obj, "save", "capabilities.dialog.save", false); cerr.kind != .None {
		return false, false, false, false, clone_err(cerr, allocator)
	}
	if message, cerr = optional_bool(obj, "message", "capabilities.dialog.message", false); cerr.kind != .None {
		return false, false, false, false, clone_err(cerr, allocator)
	}
	if confirm, cerr = optional_bool(obj, "confirm", "capabilities.dialog.confirm", false); cerr.kind != .None {
		return false, false, false, false, clone_err(cerr, allocator)
	}
	return open, save, message, confirm, {}
}

@(private)
load_clipboard_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (read: bool, write: bool, cerr: Config_Error) {
	raw, has := caps["clipboard"]
	if !has {
		return false, false, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return false, false, err(.Wrong_Type, "capabilities.clipboard", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"readText", "writeText"}); found {
		return false, false, err(.Unknown_Field, join_path("capabilities.clipboard", key, context.temp_allocator), "unknown field", allocator)
	}
	if read, cerr = optional_bool(obj, "readText", "capabilities.clipboard.readText", false); cerr.kind != .None {
		return false, false, clone_err(cerr, allocator)
	}
	if write, cerr = optional_bool(obj, "writeText", "capabilities.clipboard.writeText", false); cerr.kind != .None {
		return false, false, clone_err(cerr, allocator)
	}
	return read, write, {}
}

@(private)
load_filesystem_caps :: proc(caps: json.Object, allocator: runtime.Allocator) -> (read: []string, write: []string, watch: []string, cerr: Config_Error) {
	raw, has := caps["filesystem"]
	if !has {
		return nil, nil, nil, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return nil, nil, nil, err(.Wrong_Type, "capabilities.filesystem", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"read", "write", "watch"}); found {
		return nil, nil, nil, err(.Unknown_Field, join_path("capabilities.filesystem", key, context.temp_allocator), "unknown field", allocator)
	}
	if read, cerr = load_string_array(obj, "read", "capabilities.filesystem.read", allocator); cerr.kind != .None {
		return nil, nil, nil, cerr
	}
	if write, cerr = load_string_array(obj, "write", "capabilities.filesystem.write", allocator); cerr.kind != .None {
		delete_string_slice(read, allocator)
		return nil, nil, nil, cerr
	}
	if watch, cerr = load_string_array(obj, "watch", "capabilities.filesystem.watch", allocator); cerr.kind != .None {
		delete_string_slice(read, allocator)
		delete_string_slice(write, allocator)
		return nil, nil, nil, cerr
	}
	// A scope must be a supported path variable ($APP_DATA/$APP_CONFIG/$APP_CACHE/
	// $USER_SELECTED) or an absolute path; a malformed scope fails validation (§4)
	// rather than being silently dropped by the filesystem capability.
	if bad, ok := first_malformed_scope(read); !ok {
		delete_string_slice(read, allocator)
		delete_string_slice(write, allocator)
		delete_string_slice(watch, allocator)
		return nil, nil, nil, err(.Wrong_Type, "capabilities.filesystem.read", strings.concatenate({"malformed scope: ", bad}, context.temp_allocator), allocator)
	}
	if bad, ok := first_malformed_scope(write); !ok {
		delete_string_slice(read, allocator)
		delete_string_slice(write, allocator)
		delete_string_slice(watch, allocator)
		return nil, nil, nil, err(.Wrong_Type, "capabilities.filesystem.write", strings.concatenate({"malformed scope: ", bad}, context.temp_allocator), allocator)
	}
	if bad, ok := first_malformed_scope(watch); !ok {
		delete_string_slice(read, allocator)
		delete_string_slice(write, allocator)
		delete_string_slice(watch, allocator)
		return nil, nil, nil, err(.Wrong_Type, "capabilities.filesystem.watch", strings.concatenate({"malformed scope: ", bad}, context.temp_allocator), allocator)
	}
	return read, write, watch, {}
}

// first_malformed_scope returns the first scope that is neither a supported $APP_*/
// $USER_SELECTED variable nor an absolute path; ok=true when every scope is valid.
@(private)
first_malformed_scope :: proc(scopes: []string) -> (bad: string, ok: bool) {
	for scope in scopes {
		base := strings.trim_suffix(scope, "/**")
		base = strings.trim_suffix(base, "/*")
		switch {
		case base == "$USER_SELECTED":
		case strings.has_prefix(base, "$APP_DATA"):
		case strings.has_prefix(base, "$APP_CONFIG"):
		case strings.has_prefix(base, "$APP_CACHE"):
		case filepath.is_abs(base):
		case:
			return scope, false
		}
	}
	return "", true
}

// load_string_array reads an optional array-of-strings field, cloning each element
// into `allocator`. Absent -> nil; a non-array or a non-string element fails.
@(private)
load_string_array :: proc(obj: json.Object, key, path: string, allocator: runtime.Allocator) -> ([]string, Config_Error) {
	raw, has := obj[key]
	if !has {
		return nil, {}
	}
	arr, is_arr := raw.(json.Array)
	if !is_arr {
		return nil, err(.Wrong_Type, path, "field must be an array of strings", allocator)
	}
	out := make([dynamic]string, 0, len(arr), allocator)
	for item in arr {
		s, is_string := item.(json.String)
		if !is_string {
			for existing in out {
				delete(existing, allocator)
			}
			delete(out)
			return nil, err(.Wrong_Type, path, "array must contain only strings", allocator)
		}
		append(&out, strings.clone(s, allocator))
	}
	return out[:], {}
}

@(private)
load_window :: proc(
	root: json.Object,
	product_name: string,
	allocator: runtime.Allocator,
) -> (
	Window_Config,
	Config_Error,
) {
	// window is optional; absent means all defaults.
	w := Window_Config {
		title     = strings.clone(product_name, allocator),
		width     = DEFAULT_WIDTH,
		height    = DEFAULT_HEIGHT,
		resizable = true,
	}

	raw, has := root["window"]
	if !has {
		return w, {}
	}
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		delete(w.title, allocator)
		return {}, err(.Wrong_Type, "window", "field must be a JSON object", allocator)
	}
	if key, found := first_unknown(obj, {"title", "width", "height", "resizable"}); found {
		delete(w.title, allocator)
		return {}, err(
			.Unknown_Field,
			join_path("window", key, context.temp_allocator),
			"unknown field",
			allocator,
		)
	}

	if title, title_err := optional_raw_string(obj, "title", "window.title", product_name);
	   title_err.kind != .None {
		delete(w.title, allocator)
		return {}, clone_err(title_err, allocator)
	} else {
		delete(w.title, allocator)
		w.title = strings.clone(title, allocator)
	}

	width, w_err := optional_int(obj, "width", "window.width", DEFAULT_WIDTH)
	if w_err.kind != .None {
		delete(w.title, allocator)
		return {}, clone_err(w_err, allocator)
	}
	height, h_err := optional_int(obj, "height", "window.height", DEFAULT_HEIGHT)
	if h_err.kind != .None {
		delete(w.title, allocator)
		return {}, clone_err(h_err, allocator)
	}
	resizable, r_err := optional_bool(obj, "resizable", "window.resizable", true)
	if r_err.kind != .None {
		delete(w.title, allocator)
		return {}, clone_err(r_err, allocator)
	}

	w.width = width
	w.height = height
	w.resizable = resizable
	return w, {}
}

// --- field extraction helpers ---------------------------------------------
//
// The *_raw_* helpers borrow strings from the parse tree (temp-allocated) and
// return errors whose `path` is a static literal — the caller clones both the
// value it keeps and, on error, the error path into the target allocator. The
// non-raw wrappers clone the value directly and are used where no post-processing
// (like path resolution) is needed.

@(private)
require_string :: proc(
	obj: json.Object,
	key, path: string,
	allocator: runtime.Allocator,
) -> (
	string,
	Config_Error,
) {
	s, e := require_raw_string(obj, key, path)
	if e.kind != .None {
		return "", clone_err(e, allocator)
	}
	return strings.clone(s, allocator), {}
}

@(private)
optional_string :: proc(
	obj: json.Object,
	key, path, fallback: string,
	allocator: runtime.Allocator,
) -> (
	string,
	Config_Error,
) {
	s, e := optional_raw_string(obj, key, path, fallback)
	if e.kind != .None {
		return "", clone_err(e, allocator)
	}
	return strings.clone(s, allocator), {}
}

@(private)
require_raw_string :: proc(obj: json.Object, key, path: string) -> (string, Config_Error) {
	v, has := obj[key]
	if !has {
		return "", Config_Error{kind = .Missing_Field, path = path, message = "missing required field"}
	}
	s, is_string := v.(json.String)
	if !is_string {
		return "", Config_Error{kind = .Wrong_Type, path = path, message = "field must be a string"}
	}
	return s, {}
}

@(private)
optional_raw_string :: proc(
	obj: json.Object,
	key, path, fallback: string,
) -> (
	string,
	Config_Error,
) {
	v, has := obj[key]
	if !has {
		return fallback, {}
	}
	s, is_string := v.(json.String)
	if !is_string {
		return "", Config_Error{kind = .Wrong_Type, path = path, message = "field must be a string"}
	}
	return s, {}
}

@(private)
optional_int :: proc(obj: json.Object, key, path: string, fallback: int) -> (int, Config_Error) {
	v, has := obj[key]
	if !has {
		return fallback, {}
	}
	#partial switch n in v {
	case json.Integer:
		return int(n), {}
	case json.Float:
		return int(n), {}
	}
	return 0, Config_Error{kind = .Wrong_Type, path = path, message = "field must be a number"}
}

@(private)
optional_bool :: proc(obj: json.Object, key, path: string, fallback: bool) -> (bool, Config_Error) {
	v, has := obj[key]
	if !has {
		return fallback, {}
	}
	b, is_bool := v.(json.Boolean)
	if !is_bool {
		return false, Config_Error{kind = .Wrong_Type, path = path, message = "field must be a boolean"}
	}
	return bool(b), {}
}

// first_unknown returns the first key present in `obj` that is not in `allowed`,
// so an unsupported field is reported rather than silently dropped.
@(private)
first_unknown :: proc(obj: json.Object, allowed: []string) -> (string, bool) {
	for key in obj {
		known := false
		for a in allowed {
			if key == a {
				known = true
				break
			}
		}
		if !known {
			return key, true
		}
	}
	return "", false
}

// resolve_path roots a relative path at the config file's directory; an absolute
// path is kept as-is. The result is always freshly allocated in `allocator`.
@(private)
resolve_path :: proc(base_dir, p: string, allocator: runtime.Allocator) -> string {
	if p == "" {
		return strings.clone("", allocator)
	}
	if filepath.is_abs(p) {
		return strings.clone(p, allocator)
	}
	joined, _ := filepath.join({base_dir, p}, allocator)
	return joined
}

// join_path builds a dotted field path ("build" + "typo" -> "build.typo") in
// `allocator` — used for unknown-field paths, whose leaf key is dynamic.
@(private)
join_path :: proc(prefix, key: string, allocator: runtime.Allocator) -> string {
	return strings.concatenate({prefix, ".", key}, allocator)
}

// err builds a Config_Error with its `path` cloned into `allocator`, so every
// returned error owns its path uniformly regardless of whether the source path
// was a literal or dynamic.
@(private)
err :: proc(kind: Error_Kind, path, message: string, allocator: runtime.Allocator) -> Config_Error {
	return Config_Error{kind = kind, path = strings.clone(path, allocator), message = message}
}

// clone_err copies a borrowed-path error (from the *_raw_* helpers) so its path
// is owned by `allocator`.
@(private)
clone_err :: proc(e: Config_Error, allocator: runtime.Allocator) -> Config_Error {
	return Config_Error{kind = e.kind, path = strings.clone(e.path, allocator), message = e.message}
}
