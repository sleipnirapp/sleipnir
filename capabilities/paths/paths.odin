package paths

import "core:os"
import "../../runtime"
import fs "../filesystem"

// The safe application-directories capability (0.5.0 ticket 08, prompt §11,
// docs/native-capabilities.md). The second 0.5.0 native capability through the shared descriptor
// (02) — it copies the authoring template ticket 07 (shell.openExternal) established: a new stdlib-
// only capabilities/ package, one reserved permission-gated command, registration through
// runtime.capability, and an injectable platform seam so the whole path is headless-testable.
//
// It exposes exactly ONE operation, sleipnir.paths.getApplicationDirectories(): return the app's
// logical directories — data, config, cache and the read-only resources root — as absolute path
// STRINGS. It is emphatically NOT filesystem access (AGENTS.md, prompt §11): obtaining a path and
// accessing it are SEPARATE operations. paths.read grants the strings only; reading or writing any
// of them still requires the scoped filesystem capability and its own declared scopes, so a path
// handed out here is inert until an fs.* grant covers it. There is no raw environment-variable
// dump and no arbitrary home-directory exposure — data/config/cache are the same identifier-scoped
// $APP_DATA / $APP_CONFIG / $APP_CACHE roots the filesystem capability already derives from the XDG
// base directories (reused here, not re-implemented), and resources is the running executable's own
// directory, never a caller-influenced path.
//
// Security is the standard two layers: the runtime authorize() gate refuses the call unless the
// build granted paths.read (deny-by-default), then the handler only ever returns the fixed logical
// roots — it takes no request input, so there is nothing to validate and nothing a raw
// sleipnir:paths:get-application-directories invoke could widen (the request carries no path).
// Stdlib-only — no GTK/GLib link, exactly like the shell and filesystem capabilities.
//
// THREADING: the call runs synchronously on the UI thread through dispatch(); it only reads
// environment/XDG facts and the executable path, so it returns promptly and never touches the
// WebView.

// --- Wire contract (json tags = the TypeScript field names) -------------------

// The logical application directories, all absolute paths. `data`, `config` and `cache` are the
// identifier-scoped $APP_* roots (writable where the fs capability grants a scope); `resources` is
// the app's read-only bundled-resource root (the running executable's directory). The generated
// TypeScript mirrors this as `ApplicationDirectories { data, config, cache, resources }` (§11).
Application_Directories :: struct {
	data:      string `json:"data"`,
	config:    string `json:"config"`,
	cache:     string `json:"cache"`,
	resources: string `json:"resources"`,
}

// The permission authorize() checks for this capability (prompt §11). One boolean grant that hands
// out the directory strings; it deliberately grants NO filesystem access (that is the fs
// capability's separate, scope-gated concern).
PERM_PATHS_READ :: "paths.read"

// Tested on Linux (XDG base directories) and macOS (~/Library — Application Support for data/config,
// Caches for cache), both identifier-scoped (0.5.0 macOS port, ticket 06).
DESKTOP_TESTED :: runtime.Platform_Support {
	linux = .Tested,
	macos = .Tested,
}

// register installs the single application-directories capability on the app. Call it once, before
// run(). Deny-by-default: with no capabilities.paths.read grant declared in sleipnir.json every
// call fails the gate with CAPABILITY_DENIED.
register :: proc(app: ^runtime.App) {
	runtime.capability(app, "sleipnir:paths:get-application-directories", PERM_PATHS_READ, DESKTOP_TESTED, get_application_directories_capability)
}

// --- Public operation ---------------------------------------------------------

// A pluggable locator for the read-only resources root. The one non-deterministic,
// environment-touching step (which directory the running executable lives in) is behind this seam
// so the whole operation is exercised headlessly without depending on where the test binary sits:
// tests inject a fake locator returning a known directory, while production uses
// default_resources_root. Returns ok=false when the executable directory cannot be resolved. The
// returned path is temp-allocated (consumed before the per-call arena is reclaimed, exactly like
// the $APP_* roots resolve_app_root returns).
Resources_Locator :: proc() -> (root: string, ok: bool)

// application_directories resolves the four logical roots. data/config/cache reuse the filesystem
// capability's identifier-scoped XDG resolution (the single source, not a copy), so an app with no
// identifier configured surfaces the same honest CAPABILITY_UNAVAILABLE the filesystem $APP_* paths
// do — never a silent home-directory fallback. resources comes from `resources` (the executable
// directory by default). It reads no request input, so there is nothing to validate: the only
// failure is an unresolvable root. All returned paths are temp-allocated.
application_directories :: proc(app: ^runtime.App, resources: Resources_Locator = default_resources_root) -> (Application_Directories, runtime.Command_Error) {
	data, derr := fs.resolve_app_root(app, .Data)
	if derr.code != "" {
		return {}, derr
	}
	config, cerr := fs.resolve_app_root(app, .Config)
	if cerr.code != "" {
		return {}, cerr
	}
	cache, caerr := fs.resolve_app_root(app, .Cache)
	if caerr.code != "" {
		return {}, caerr
	}
	res, ok := resources()
	if !ok {
		return {}, runtime.runtime_error(.CAPABILITY_UNAVAILABLE, "the application resources directory could not be resolved")
	}
	return Application_Directories{data = data, config = config, cache = cache, resources = res}, {}
}

// --- Platform locator ---------------------------------------------------------

// default_resources_root returns the read-only resources root: the directory of the running
// executable, canonicalized (symlinks resolved) so it is a real absolute path. This is the app's
// bundled-resource root — where read-only files ship alongside the binary — and it always exists
// (the binary is running from somewhere), satisfying "returned paths correspond to existing logical
// roots" (§11). It exposes no environment variable and no user home directory. Returns ok=false
// only if the executable path cannot be determined.
default_resources_root :: proc() -> (root: string, ok: bool) {
	dir, err := os.get_executable_directory(context.temp_allocator)
	if err != nil {
		return "", false
	}
	// Canonicalize to a real path (resolve any symlink in the install location); fall back to the
	// raw directory if realpath fails for an unexpected reason.
	if real, rerr := os.get_absolute_path(dir, context.temp_allocator); rerr == nil {
		return real, true
	}
	return dir, true
}

// --- Capability handler (thin wrapper over the op) ----------------------------

// The empty request struct produces a no-argument generated method,
// sleipnir.paths.getApplicationDirectories(): Promise<ApplicationDirectories> (like
// application.getInfo()): there is deliberately no path input to hand the runtime.
@(private)
get_application_directories_capability :: proc(ctx: ^runtime.Capability_Context, req: struct {}) -> (Application_Directories, runtime.Command_Error) {
	return application_directories(ctx.app)
}
