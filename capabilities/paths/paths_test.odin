package paths

import "core:os"
import "core:path/filepath"
import "core:testing"
import "../../runtime"
import fs "../filesystem"

// Headless units for the application-directories capability (prompt §11/§27 "Application
// directories"). The XDG-derived data/config/cache roots are made deterministic by setting the
// absolute XDG_*_HOME overrides (which xdg_base prefers over $HOME), so the roots do not depend on
// where the test runs; the read-only resources root is injected through the Resources_Locator seam,
// so no test depends on the test binary's own location. The permission gate is exercised through
// the real runtime.authorize() over the registered entry.

// join is a thin wrapper discarding filepath.join's allocator error (immaterial on the temp arena),
// mirroring the capability's own path joining so an expected root is spelled the same way.
@(private = "file")
join :: proc(a, b: string) -> string {
	s, _ := filepath.join({a, b}, context.temp_allocator)
	return s
}

// --- resources locator seams (file-scoped, since Odin procs cannot capture) --------------------

@(private = "file")
fake_resources_root :: proc() -> (string, bool) {
	return "/opt/app/resources", true
}

@(private = "file")
failing_resources_root :: proc() -> (string, bool) {
	return "", false
}

// --- test app -----------------------------------------------------------------

@(private = "file")
test_app :: proc(identifier := "com.example.paths", granted: bool = true) -> ^runtime.App {
	app := new(runtime.App)
	app.allocator = context.allocator
	app.fs_auth = make(map[string]runtime.Fs_Auth_Entry)
	app.config.identifier = identifier
	app.capability_config = runtime.Capability_Config {
		paths_read = granted,
	}
	return app
}

@(private = "file")
free_test_app :: proc(app: ^runtime.App) {
	runtime.fs_auth_revoke_all(app)
	delete(app.fs_auth)
	free(app)
}

// --- the four logical roots ---------------------------------------------------

@(test)
returns_identifier_scoped_app_roots :: proc(t: ^testing.T) {
	// data/config/cache are the identifier-scoped $APP_* roots under the platform base directories — the
	// SAME mapping the filesystem capability derives (reused, not re-implemented). The mapping is
	// platform-specific, so this test asserts each platform's real contract.
	app := test_app(identifier = "com.example.paths")
	defer free_test_app(app)

	when ODIN_OS == .Darwin {
		// macOS ignores XDG and uses ~/Library — Application Support for data + config, Caches for cache
		// (0.5.0 port, ticket 06). Derived from the real $HOME so the test needs no env mutation (and so
		// never races the $HOME-reading tests in the parallel runner).
		home := os.get_env("HOME", context.temp_allocator)
		support := join(home, "Library/Application Support")
		caches := join(home, "Library/Caches")
		dirs, err := application_directories(app, fake_resources_root)
		testing.expect_value(t, err.code, "")
		testing.expect_value(t, dirs.data, join(support, "com.example.paths"))
		testing.expect_value(t, dirs.config, join(support, "com.example.paths"))
		testing.expect_value(t, dirs.cache, join(caches, "com.example.paths"))
		testing.expect_value(t, dirs.resources, "/opt/app/resources")
	} else {
		// Linux: the identifier-scoped XDG base directories. Setting absolute XDG_*_HOME overrides makes
		// them exact and independent of $HOME. This is the ONLY test that mutates the (process-global) XDG
		// env; the others rely on the $HOME fallback so the parallel runner never races two writers.
		os.set_env("XDG_DATA_HOME", "/tmp/slp-paths/data")
		os.set_env("XDG_CONFIG_HOME", "/tmp/slp-paths/config")
		os.set_env("XDG_CACHE_HOME", "/tmp/slp-paths/cache")
		defer {
			os.unset_env("XDG_DATA_HOME")
			os.unset_env("XDG_CONFIG_HOME")
			os.unset_env("XDG_CACHE_HOME")
		}
		dirs, err := application_directories(app, fake_resources_root)
		testing.expect_value(t, err.code, "")
		testing.expect_value(t, dirs.data, join("/tmp/slp-paths/data", "com.example.paths"))
		testing.expect_value(t, dirs.config, join("/tmp/slp-paths/config", "com.example.paths"))
		testing.expect_value(t, dirs.cache, join("/tmp/slp-paths/cache", "com.example.paths"))
		testing.expect_value(t, dirs.resources, "/opt/app/resources")
	}
}

@(test)
resources_comes_from_the_locator_seam :: proc(t: ^testing.T) {
	// resources is whatever the locator returns — the executable directory in production, an injected
	// path here — never an environment variable, so it exposes no arbitrary env. (data/config/cache
	// resolve via the $HOME fallback; this test asserts only on resources.)
	app := test_app()
	defer free_test_app(app)

	dirs, err := application_directories(app, fake_resources_root)
	testing.expect_value(t, err.code, "")
	testing.expect_value(t, dirs.resources, "/opt/app/resources")
}

// --- honest failure, never a silent fallback ----------------------------------

@(test)
missing_identifier_is_unavailable :: proc(t: ^testing.T) {
	// No identifier means $APP_* roots cannot be derived — the same honest CAPABILITY_UNAVAILABLE the
	// filesystem capability surfaces, never a silent home-directory fallback (prompt §11 "no arbitrary
	// user home directory exposure").
	app := test_app(identifier = "")
	defer free_test_app(app)

	_, err := application_directories(app, fake_resources_root)
	testing.expect_value(t, err.code, runtime.error_code_string(.CAPABILITY_UNAVAILABLE))
}

@(test)
unresolvable_resources_is_unavailable :: proc(t: ^testing.T) {
	// If the resources root cannot be resolved the call fails honestly rather than returning a
	// half-filled result.
	app := test_app()
	defer free_test_app(app)

	_, err := application_directories(app, failing_resources_root)
	testing.expect_value(t, err.code, runtime.error_code_string(.CAPABILITY_UNAVAILABLE))
}

// --- obtaining a path is NOT filesystem access (the §11 keystone invariant) ---

@(test)
obtaining_a_path_grants_no_filesystem_access :: proc(t: ^testing.T) {
	// The critical invariant: paths.read hands out the directory STRING but grants no filesystem
	// permission. An app granted paths.read (and NO fs scope) gets its data directory — yet a
	// filesystem operation on that very path is still refused, because access is a separate,
	// separately-granted operation.
	app := test_app() // paths_read granted; fs_read / fs_write empty
	defer free_test_app(app)

	dirs, err := application_directories(app, fake_resources_root)
	testing.expect_value(t, err.code, "")

	// The path is known, but reading it is denied: no fs scope covers it.
	_, fs_err := fs.authorize_path_for_op(app, dirs.data, .Read)
	testing.expect_value(t, fs_err.code, runtime.error_code_string(.PATH_NOT_ALLOWED))
}

// --- permission gate (the real runtime.authorize over the registered entry) ---

@(test)
gate_denies_without_grant :: proc(t: ^testing.T) {
	app := new(runtime.App)
	defer free(app)
	app.allocator = context.allocator
	app.capabilities = make(map[string]runtime.Capability_Entry)
	defer delete(app.capabilities)
	register(app)
	entry := app.capabilities["sleipnir:paths:get-application-directories"]

	// Deny-by-default: no grant declared.
	app.capability_config = runtime.Capability_Config{paths_read = false}
	denied := runtime.authorize(app, entry)
	err, is_err := denied.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, runtime.error_code_string(.CAPABILITY_DENIED))

	// Granted: the gate allows the call through to the handler.
	app.capability_config = runtime.Capability_Config{paths_read = true}
	allowed := runtime.authorize(app, entry)
	_, still_err := allowed.?
	testing.expect(t, !still_err)
}
