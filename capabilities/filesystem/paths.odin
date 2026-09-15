package filesystem

import "core:os"
import "core:path/filepath"
import "core:strings"
import "../../runtime"

// Path security core for the scoped filesystem capability (ticket S4,
// docs/filesystem.md). Every filesystem operation runs the prompt-§8 resolution
// algorithm here BEFORE touching the disk:
//
//	1. parse the logical path
//	2. resolve the path variable to its root
//	3. clean / normalize (reject malformed)
//	4. identify the required access mode (read | write)
//	5. check declared scopes + the temporary-auth store
//	6. canonicalize the relevant boundary (realpath)
//	7. reject traversal and symlink escape
//	8. (the op runs)
//	9. return a structured result
//
// This is APPLICATION-LEVEL capability enforcement, not OS sandboxing (prompt
// §22). Traversal and symlink escape are rejected by realpath + component-wise
// prefix containment; the check->open TOCTOU window is accepted and documented,
// with the race-free openat walk deferred as post-0.3.0 hardening. The package is
// stdlib-only (no GTK) so its security units run headless with no native link.

// The access a concrete operation needs. Read ops (read/exists/list) require a
// read scope; write ops (write/create/remove) require a write scope; a watch (0.5.0
// ticket 12) requires a filesystem.watch scope. Kept separate from runtime.Fs_Access,
// which additionally has Read_Write for grants.
Mode :: enum {
	Read,
	Write,
	Watch,
}

// filepath.join / filepath.clean return an allocator error alongside the path;
// with the temp arena that error cannot meaningfully occur, so these thin wrappers
// discard it and keep the call sites readable.
@(private)
pjoin :: proc(elems: []string) -> string {
	s, _ := filepath.join(elems, context.temp_allocator)
	return s
}

@(private)
pclean :: proc(path: string) -> string {
	s, _ := filepath.clean(path, context.temp_allocator)
	return s
}

// Which $APP_* root a path variable resolves to.
App_Root :: enum {
	Data,
	Config,
	Cache,
}

// authorize_path_for_op runs the resolution algorithm for `logical_path` under
// `mode` and returns the concrete filesystem path the caller may operate on, or a
// structured error. The returned path is temp-allocated (consume it before the
// per-call arena is reclaimed). This is the single choke point both the capability
// handlers and the Notes import task go through.
authorize_path_for_op :: proc(
	app: ^runtime.App,
	logical_path: string,
	mode: Mode,
) -> (
	fs_path: string,
	err: runtime.Command_Error,
) {
	if logical_path == "" {
		return "", runtime.runtime_error(.INVALID_PATH, "the path is empty")
	}
	// Step 7 (early, blunt form): no legitimate use of `..` in these APIs, so reject
	// any parent-traversal component outright rather than relying on canonicalization
	// to catch it — this yields a precise PATH_TRAVERSAL code.
	if has_dotdot(logical_path) {
		return "", runtime.runtime_error(.PATH_TRAVERSAL, "the path contains a '..' component")
	}

	// Steps 1-3: resolve the path variable (or accept an absolute user path) into a
	// cleaned absolute candidate.
	candidate, cerr := resolve_candidate(app, logical_path)
	if cerr.code != "" {
		return "", cerr
	}

	// Steps 5-7: gather the authorized boundaries for this mode and test containment
	// on the symlink-resolved (real) forms, distinguishing a symlink escape from a
	// plainly out-of-scope path.
	roots := authorized_roots(app, mode)
	real_target, ok := canonicalize_writable(candidate)
	if !ok {
		return "", runtime.runtime_error(.INVALID_PATH, "the path could not be resolved")
	}

	for r in roots {
		real_root, root_ok := canonicalize_writable(r.root)
		if !root_ok {
			continue
		}
		if contained(real_root, real_target, r.kind) {
			return real_target, {}
		}
	}

	// Not allowed on the real forms. If it WOULD be contained lexically, a symlink
	// moved it out of bounds -> SYMLINK_ESCAPE; otherwise it is simply out of scope.
	for r in roots {
		lex_root := pclean(r.root)
		if contained(lex_root, candidate, r.kind) {
			return "", runtime.runtime_error(.SYMLINK_ESCAPE, "the path escapes its authorized root through a symlink")
		}
	}
	return "", runtime.runtime_error(.PATH_NOT_ALLOWED, "the path is not within any authorized scope")
}

// An authorized boundary: a canonical-ish root plus whether it is a single file
// (exact match only) or a directory subtree.
Scope_Root :: struct {
	root: string,
	kind: runtime.Fs_Kind,
}

// authorized_roots collects the boundaries valid for `mode`: the static $APP_*
// (and absolute) scopes from the app's capability config, plus every temporary
// user-selected grant whose access covers the mode. $USER_SELECTED static scopes
// contribute no static root — they only gate dynamic authorization (see
// authorize_user_path).
@(private)
authorized_roots :: proc(app: ^runtime.App, mode: Mode) -> []Scope_Root {
	scopes: []string
	switch mode {
	case .Read:
		scopes = app.capability_config.fs_read
	case .Write:
		scopes = app.capability_config.fs_write
	case .Watch:
		scopes = app.capability_config.fs_watch
	}
	out := make([dynamic]Scope_Root, 0, len(scopes) + len(app.fs_auth), context.temp_allocator)

	for scope in scopes {
		root, ok := static_scope_root(app, scope)
		if ok {
			append(&out, Scope_Root{root = root, kind = .Directory})
		}
	}

	for entry in runtime.fs_auth_snapshot(app, context.temp_allocator) {
		if access_covers(entry.access, mode) {
			append(&out, Scope_Root{root = entry.canonical_root, kind = entry.kind})
		}
	}
	return out[:]
}

// static_scope_root turns a config scope glob into its concrete directory root, or
// ok=false when the scope contributes no static boundary ($USER_SELECTED, or an
// unresolvable $APP_* root). The trailing "/**" / "/*" glob suffix is stripped.
@(private)
static_scope_root :: proc(app: ^runtime.App, scope: string) -> (string, bool) {
	base := strings.trim_suffix(scope, "/**")
	base = strings.trim_suffix(base, "/*")

	switch {
	case base == "$USER_SELECTED":
		return "", false
	case strings.has_prefix(base, "$APP_DATA"):
		return app_scope_root(app, .Data, base, "$APP_DATA")
	case strings.has_prefix(base, "$APP_CONFIG"):
		return app_scope_root(app, .Config, base, "$APP_CONFIG")
	case strings.has_prefix(base, "$APP_CACHE"):
		return app_scope_root(app, .Cache, base, "$APP_CACHE")
	case filepath.is_abs(base):
		return base, true
	}
	return "", false
}

@(private)
app_scope_root :: proc(app: ^runtime.App, which: App_Root, base, prefix: string) -> (string, bool) {
	root, rerr := resolve_app_root(app, which)
	if rerr.code != "" {
		return "", false
	}
	rest := base[len(prefix):]
	if rest == "" {
		return root, true
	}
	return pjoin({root, rest}), true
}

// resolve_candidate maps a logical path to a cleaned absolute filesystem path:
// $APP_* variables resolve under the platform XDG roots + the app identifier; an
// absolute path is accepted verbatim (it becomes a candidate for the auth store /
// absolute scopes); anything else (relative path, unknown or $USER_SELECTED
// variable used as a path prefix) is INVALID_PATH.
@(private)
resolve_candidate :: proc(app: ^runtime.App, logical_path: string) -> (string, runtime.Command_Error) {
	resolve_under :: proc(app: ^runtime.App, which: App_Root, logical, prefix: string) -> (string, runtime.Command_Error) {
		root, rerr := resolve_app_root(app, which)
		if rerr.code != "" {
			return "", rerr
		}
		rest := logical[len(prefix):]
		joined := pjoin({root, rest})
		return pclean(joined), {}
	}

	switch {
	case strings.has_prefix(logical_path, "$APP_DATA"):
		return resolve_under(app, .Data, logical_path, "$APP_DATA")
	case strings.has_prefix(logical_path, "$APP_CONFIG"):
		return resolve_under(app, .Config, logical_path, "$APP_CONFIG")
	case strings.has_prefix(logical_path, "$APP_CACHE"):
		return resolve_under(app, .Cache, logical_path, "$APP_CACHE")
	case strings.has_prefix(logical_path, "$USER_SELECTED"):
		// $USER_SELECTED is a scope token, not a caller path prefix — callers pass the
		// real path the dialog returned, which is authorized through the auth store.
		return "", runtime.runtime_error(.INVALID_PATH, "$USER_SELECTED is not a usable path prefix; use the selected path directly")
	case strings.has_prefix(logical_path, "$"):
		return "", runtime.runtime_error(.INVALID_PATH, "unknown path variable")
	case filepath.is_abs(logical_path):
		return pclean(logical_path), {}
	}
	return "", runtime.runtime_error(.INVALID_PATH, "the path must be absolute or begin with a supported $APP_* variable")
}

// resolve_app_root maps an $APP_* variable to its absolute root: the platform XDG
// base directory joined with the application identifier. Requires an identifier
// (else CAPABILITY_UNAVAILABLE) and a resolvable base (else CAPABILITY_UNAVAILABLE
// when $HOME is unset — no silent fallback, prompt §8).
resolve_app_root :: proc(app: ^runtime.App, which: App_Root) -> (string, runtime.Command_Error) {
	if app.config.identifier == "" {
		return "", runtime.runtime_error(.CAPABILITY_UNAVAILABLE, "no application identifier is configured for $APP_* paths")
	}
	base, ok := app_base_dir(which)
	if !ok {
		return "", runtime.runtime_error(.CAPABILITY_UNAVAILABLE, "the home directory is not available")
	}
	return pjoin({base, app.config.identifier}), {}
}

// app_base_dir returns the platform base directory for an application root, joined with the app
// identifier by resolve_app_root. macOS uses the ~/Library conventions; every other host uses the XDG
// base directories. The split is compile-time so each platform keeps exactly its own resolution.
@(private)
app_base_dir :: proc(which: App_Root) -> (string, bool) {
	when ODIN_OS == .Darwin {
		return macos_base(which)
	} else {
		return xdg_base(which)
	}
}

// macos_base returns the absolute macOS base directory for a root (Apple File System Programming Guide):
// data and config both live under ~/Library/Application Support, cache under ~/Library/Caches — the app
// identifier is appended by resolve_app_root. Unlike Linux, macOS does not use the XDG_*_HOME variables.
// ok=false when $HOME is unset or not absolute (no silent fallback, prompt §8).
@(private)
macos_base :: proc(which: App_Root) -> (string, bool) {
	home := os.get_env("HOME", context.temp_allocator)
	if home == "" || !filepath.is_abs(home) {
		return "", false
	}
	switch which {
	case .Data, .Config:
		return pjoin({home, "Library/Application Support"}), true
	case .Cache:
		return pjoin({home, "Library/Caches"}), true
	}
	return "", false
}

// xdg_base returns the absolute XDG base directory for a root, honouring the
// XDG_*_HOME environment variables ONLY when they are absolute (the security check
// core:os's own _xdg_lookup omits), and otherwise falling back to the well-known
// $HOME-relative directory. ok=false when $HOME is unset and no absolute override
// is present.
@(private)
xdg_base :: proc(which: App_Root) -> (string, bool) {
	env_key, fallback: string
	switch which {
	case .Data:
		env_key, fallback = "XDG_DATA_HOME", ".local/share"
	case .Config:
		env_key, fallback = "XDG_CONFIG_HOME", ".config"
	case .Cache:
		env_key, fallback = "XDG_CACHE_HOME", ".cache"
	}

	if override := os.get_env(env_key, context.temp_allocator); override != "" && filepath.is_abs(override) {
		return override, true
	}
	home := os.get_env("HOME", context.temp_allocator)
	if home == "" || !filepath.is_abs(home) {
		return "", false
	}
	return pjoin({home, fallback}), true
}

// canonicalize_writable resolves `path` to a real absolute path even when it does
// not exist yet (writes/creates): it canonicalizes the nearest EXISTING ancestor
// (a real, symlink-resolving realpath on Linux) and lexically re-appends the
// remaining leaf. For a fully existing path this resolves the whole chain,
// including a final symlink — which is exactly what the symlink-escape check
// needs. `..` in the remainder is impossible (rejected up front). ok=false only on
// an unexpected realpath failure.
@(private)
canonicalize_writable :: proc(path: string) -> (string, bool) {
	suffix := ""
	cur := path
	for {
		if os.exists(cur) {
			real, rerr := os.get_absolute_path(cur, context.temp_allocator)
			if rerr != nil {
				return "", false
			}
			if suffix == "" {
				return real, true
			}
			return pclean(pjoin({real, suffix})), true
		}
		parent := os.dir(cur)
		if parent == cur {
			// Reached the filesystem root without finding an existing ancestor. "/"
			// always exists, so this only happens for a malformed path.
			return "", false
		}
		leaf := os.base(cur)
		if suffix == "" {
			suffix = leaf
		} else {
			suffix = pjoin({leaf, suffix})
		}
		cur = parent
	}
}

// contained reports whether `target` is authorized by `root` under `kind`: a File
// root authorizes only its exact path (siblings denied); a Directory root
// authorizes the subtree rooted at it (the parent denied), via a component-wise
// prefix so "/data-evil" is not under "/data".
@(private)
contained :: proc(root, target: string, kind: runtime.Fs_Kind) -> bool {
	if kind == .File {
		return root == target
	}
	if root == target {
		return true
	}
	if root == "/" {
		return strings.has_prefix(target, "/") && len(target) > 1
	}
	return strings.has_prefix(target, root) && len(target) > len(root) && target[len(root)] == '/'
}

// access_covers reports whether a grant's access satisfies an operation's mode.
@(private)
access_covers :: proc(access: runtime.Fs_Access, mode: Mode) -> bool {
	switch mode {
	case .Read:
		return access == .Read || access == .Read_Write
	case .Write:
		return access == .Write || access == .Read_Write
	case .Watch:
		// Watching is authorized ONLY through the configured filesystem.watch scopes (prompt §8), never
		// through a temporary dialog/drop grant — so a temporary grant never extends to watching.
		return false
	}
	return false
}

// has_dotdot reports whether any '/'-separated component of the path is "..".
@(private)
has_dotdot :: proc(path: string) -> bool {
	rest := path
	for component in strings.split_by_byte_iterator(&rest, '/') {
		if component == ".." {
			return true
		}
	}
	return false
}

// has_user_selected reports whether a scope list declares the $USER_SELECTED token,
// which gates dynamic per-path authorization. Delegates to the runtime's single
// definition (shared so the two packages can't drift).
has_user_selected :: proc(scopes: []string) -> bool {
	return runtime.scopes_have_user_selected(scopes)
}
