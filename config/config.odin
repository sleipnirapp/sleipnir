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
}

Build_Config :: struct {
	before_dev_command:   string,
	before_build_command: string,
	dev_url:              string,
	frontend_dist:        string, // resolved from the config file's directory
	odin_entry:           string, // resolved from the config file's directory
	output_dir:           string, // resolved from the config file's directory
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
	if key, found := first_unknown(root, {"productName", "identifier", "version", "build", "window"});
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
	delete(c.window.title, allocator)
	c^ = {}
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
	b^ = {}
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
