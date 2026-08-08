package shell

import "core:testing"
import "../../runtime"

// Headless units for the safe external-URL capability (prompt §6/§27 "External URLs"). The
// validation core is exercised directly (no browser is ever launched); the OS opener is replaced
// by a recording fake through the Url_Opener seam, so the success and backend-failure paths are
// deterministic. The permission gate is exercised through the real runtime.authorize() over the
// registered entry.

DEFAULTS := []string{"http", "https", "mailto"}

// --- opener seams (each test owns distinct file-scoped state so the parallel test runner never
// races two tests on one global; Odin procs cannot capture, hence the per-test globals) ---------

@(private = "file")
ok_url: string

@(private = "file")
ok_opener :: proc(url: string) -> bool {
	ok_url = url
	return true
}

@(private = "file")
fail_reached: bool

@(private = "file")
fail_opener :: proc(url: string) -> bool {
	fail_reached = true
	return false // reports it could not launch
}

@(private = "file")
tripwire_reached: bool

@(private = "file")
tripwire_opener :: proc(url: string) -> bool {
	tripwire_reached = true
	return true
}

// --- test app -----------------------------------------------------------------

@(private = "file")
test_app :: proc(granted: bool = true, extra_schemes: []string = nil) -> ^runtime.App {
	app := new(runtime.App)
	app.allocator = context.allocator
	app.capability_config = runtime.Capability_Config {
		shell_open_external = granted,
		url_schemes         = extra_schemes,
	}
	return app
}

@(private = "file")
free_test_app :: proc(app: ^runtime.App) {
	free(app)
}

// --- validation core ----------------------------------------------------------

@(test)
validate_accepts_https :: proc(t: ^testing.T) {
	err := validate_open_external("https://example.com/path?a=1&b=2", DEFAULTS)
	testing.expect_value(t, err.code, "")
}

@(test)
validate_accepts_http :: proc(t: ^testing.T) {
	err := validate_open_external("http://example.com", DEFAULTS)
	testing.expect_value(t, err.code, "")
}

@(test)
validate_accepts_mailto :: proc(t: ^testing.T) {
	err := validate_open_external("mailto:person@example.com", DEFAULTS)
	testing.expect_value(t, err.code, "")
}

@(test)
validate_is_scheme_case_insensitive :: proc(t: ^testing.T) {
	// A mixed-case scheme is normalized before the allowlist check (RFC 3986 schemes are
	// case-insensitive), so HTTPS is accepted exactly like https.
	err := validate_open_external("HTTPS://example.com", DEFAULTS)
	testing.expect_value(t, err.code, "")
}

@(test)
validate_rejects_empty :: proc(t: ^testing.T) {
	err := validate_open_external("", DEFAULTS)
	testing.expect_value(t, err.code, runtime.error_code_string(.INVALID_URL))
}

@(test)
validate_rejects_missing_scheme :: proc(t: ^testing.T) {
	// A bare word / relative path has no scheme.
	err := validate_open_external("example.com/path", DEFAULTS)
	testing.expect_value(t, err.code, runtime.error_code_string(.INVALID_URL))
}

@(test)
validate_rejects_executable_path :: proc(t: ^testing.T) {
	// An absolute executable path is not a URL (no scheme) — refused as INVALID_URL, never opened.
	err := validate_open_external("/usr/bin/malware", DEFAULTS)
	testing.expect_value(t, err.code, runtime.error_code_string(.INVALID_URL))
}

@(test)
validate_rejects_malformed_scheme :: proc(t: ^testing.T) {
	// A leading ':' means an empty scheme.
	err := validate_open_external("://example.com", DEFAULTS)
	testing.expect_value(t, err.code, runtime.error_code_string(.INVALID_URL))
}

@(test)
validate_rejects_bad_scheme_chars :: proc(t: ^testing.T) {
	// '!' is not a legal scheme character.
	err := validate_open_external("ht!tp://example.com", DEFAULTS)
	testing.expect_value(t, err.code, runtime.error_code_string(.INVALID_URL))
}

@(test)
validate_rejects_shell_metacharacters :: proc(t: ^testing.T) {
	// A classic injection payload: the space (and the rest) are characters no valid URI carries
	// unencoded, so it is refused as INVALID_URL before the opener is ever considered.
	err := validate_open_external("https://example.com; rm -rf /", DEFAULTS)
	testing.expect_value(t, err.code, runtime.error_code_string(.INVALID_URL))
}

@(test)
validate_rejects_backtick_and_pipe :: proc(t: ^testing.T) {
	testing.expect_value(t, validate_open_external("https://x.com/`whoami`", DEFAULTS).code, runtime.error_code_string(.INVALID_URL))
	testing.expect_value(t, validate_open_external("https://x.com|cat", DEFAULTS).code, runtime.error_code_string(.INVALID_URL))
}

@(test)
validate_denies_unlisted_scheme :: proc(t: ^testing.T) {
	// A well-formed but unlisted scheme is a scheme denial, distinct from a malformed URL.
	err := validate_open_external("ftp://example.com/file", DEFAULTS)
	testing.expect_value(t, err.code, runtime.error_code_string(.URL_SCHEME_DENIED))
}

@(test)
validate_denies_file_scheme :: proc(t: ^testing.T) {
	// file:// is well-formed but not in the default allowlist — denied, never opened.
	err := validate_open_external("file:///etc/passwd", DEFAULTS)
	testing.expect_value(t, err.code, runtime.error_code_string(.URL_SCHEME_DENIED))
}

// --- configured schemes extend, never replace, the defaults -------------------

@(test)
configured_scheme_is_allowed :: proc(t: ^testing.T) {
	app := test_app(granted = true, extra_schemes = {"tel"})
	defer free_test_app(app)
	schemes := runtime.effective_url_schemes(app.capability_config, context.temp_allocator)
	// The configured extra scheme is now accepted...
	testing.expect_value(t, validate_open_external("tel:+15551234567", schemes).code, "")
	// ...and the defaults are still present (union, not replacement).
	testing.expect_value(t, validate_open_external("https://example.com", schemes).code, "")
}

// --- opener seam: success and backend failure ---------------------------------

@(test)
open_external_calls_opener_on_valid_url :: proc(t: ^testing.T) {
	app := test_app(granted = true)
	defer free_test_app(app)
	err := open_external(app, "https://example.com", ok_opener)
	testing.expect_value(t, err.code, "")
	testing.expect_value(t, ok_url, "https://example.com")
}

@(test)
open_external_maps_backend_failure :: proc(t: ^testing.T) {
	app := test_app(granted = true)
	defer free_test_app(app)
	err := open_external(app, "https://example.com", fail_opener)
	testing.expect_value(t, err.code, runtime.error_code_string(.OPEN_EXTERNAL_FAILED))
	testing.expect(t, fail_reached) // validation passed, so the opener WAS reached
}

@(test)
open_external_never_reaches_opener_on_invalid_url :: proc(t: ^testing.T) {
	app := test_app(granted = true)
	defer free_test_app(app)
	err := open_external(app, "https://example.com; rm -rf /", tripwire_opener)
	testing.expect_value(t, err.code, runtime.error_code_string(.INVALID_URL))
	testing.expect(t, !tripwire_reached) // refused before any external action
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
	entry := app.capabilities["sleipnir:shell:open-external"]

	// Deny-by-default: no grant declared.
	app.capability_config = runtime.Capability_Config{shell_open_external = false}
	denied := runtime.authorize(app, entry)
	err, is_err := denied.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, runtime.error_code_string(.CAPABILITY_DENIED))

	// Granted: the gate allows the call through to the handler.
	app.capability_config = runtime.Capability_Config{shell_open_external = true}
	allowed := runtime.authorize(app, entry)
	_, still_err := allowed.?
	testing.expect(t, !still_err)
}
