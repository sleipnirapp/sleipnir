package shell

import "core:os"
import "core:strings"
import "../../runtime"

// The safe external-URL capability (0.5.0 ticket 07, prompt §6, docs/native-capabilities.md).
// The FIRST 0.5.0 native capability through the shared descriptor (02), and deliberately the
// lowest-risk one, so it proves the whole pipeline end-to-end — descriptor → reserved command →
// authorize() → Odin handler → platform opener → contract → generated TS → tests — and later
// capabilities copy this proven shape.
//
// It exposes exactly ONE operation, sleipnir.shell.openExternal(url): open a validated external
// URL with the operating system's default handler. It is NOT generic shell access (AGENTS.md,
// prompt §6): there is no command execution, no shell script, no executable path, no argument or
// environment injection, and — critically — the URL is never assembled into a shell command. The
// OS opener (`xdg-open`) is invoked with the URL as a SEPARATE argv element, so no shell ever
// interprets the input.
//
// Security is layered: the runtime authorize() gate refuses the call unless the build granted
// shell.openExternal (deny-by-default), then the capability itself STRICTLY validates the URL —
// parse, normalize the scheme, reject anything but a permitted scheme, reject any character no
// valid URI may carry — BEFORE the opener is ever reached. Because a hand-typed
// sleipnir:shell:open-external hits the same dispatch()→authorize()→handler path as the generated
// wrapper, a raw RPC invoke cannot bypass either layer (prompt §6/§18 "raw RPC does not bypass
// validation"). Stdlib-only — no GTK/GLib link (the opener is a plain subprocess), exactly like
// the scoped filesystem capability.
//
// THREADING: the call runs synchronously on the UI thread through dispatch(); `xdg-open` execs the
// default handler and returns promptly (it does not wait for the browser), so the brief wait does
// not stall the loop.

// --- Wire contract (json tags = the TypeScript field names) -------------------

Open_External_Request :: struct {
	url: string `json:"url"`,
}

// A void response: the generated TypeScript resolves to Promise<void> (§19 "response": "Void").
Empty :: struct {}

// The permission authorize() checks for this capability (prompt §6). One boolean grant; the
// effective scheme allowlist is an orthogonal policy the handler enforces after the gate.
PERM_OPEN_EXTERNAL :: "shell.openExternal"

// Tested on Linux (xdg-open) and macOS (/usr/bin/open) — both open a validated URL through the OS opener
// as a separate argv element, with no shell (0.5.0 macOS port, ticket 06).
DESKTOP_TESTED :: runtime.Platform_Support {
	linux = .Tested,
	macos = .Tested,
}

// register installs the single external-URL capability on the app. Call it once, before run().
// Deny-by-default: with no capabilities.shell.openExternal grant declared in sleipnir.json every
// call fails the gate with CAPABILITY_DENIED.
register :: proc(app: ^runtime.App) {
	runtime.capability(app, "sleipnir:shell:open-external", PERM_OPEN_EXTERNAL, DESKTOP_TESTED, open_external_capability)
}

// --- Public operation ---------------------------------------------------------

// A pluggable OS URL opener. The one non-deterministic, environment-touching step is behind this
// seam so the validation — the security-critical part — is exercised in full without ever
// launching a browser: tests pass a fake opener that records the URL (and can be made to fail, to
// prove the OPEN_EXTERNAL_FAILED path), while production uses default_open_url. Returns false if
// the OS opener could not launch the URL.
Url_Opener :: proc(url: string) -> bool

// open_external validates `url` against the app's effective scheme allowlist and, only if it
// passes, hands it to `opener` (the real OS opener by default). The validation NEVER touches the
// opener, so a malformed or disallowed URL is refused before any external action. Returns the zero
// Command_Error on success.
open_external :: proc(app: ^runtime.App, url: string, opener: Url_Opener = default_open_url) -> runtime.Command_Error {
	schemes := runtime.effective_url_schemes(app.capability_config, context.temp_allocator)
	if err := validate_open_external(url, schemes); err.code != "" {
		return err
	}
	if !opener(url) {
		return runtime.runtime_error(.OPEN_EXTERNAL_FAILED, "the URL could not be opened by the system handler")
	}
	return {}
}

// validate_open_external is the pure validation core (no I/O), so every rejection path is unit
// tested directly. It rejects, in order: an empty URL, a missing or malformed scheme, any
// character no valid URI may carry unencoded (which is how shell-metacharacter payloads — spaces,
// pipes, backticks, quotes — are refused), and finally a scheme outside `allowed`. `allowed` is
// the already-lowercased, deduplicated effective allowlist (runtime.effective_url_schemes).
validate_open_external :: proc(url: string, allowed: []string) -> runtime.Command_Error {
	if url == "" {
		return runtime.runtime_error(.INVALID_URL, "the URL is empty")
	}
	// The scheme is everything before the first ':'. A missing colon (a bare path or word), an
	// empty scheme, or a scheme not of the RFC 3986 form ALPHA *(ALPHA / DIGIT / "+" / "-" / ".")
	// is not a URL we will open — this is also what rejects an executable file path like
	// "/usr/bin/x" (no scheme) or "C:\evil" (the "\evil" remainder fails the character check).
	colon := strings.index_byte(url, ':')
	if colon <= 0 || colon == len(url) - 1 {
		return runtime.runtime_error(.INVALID_URL, "the URL has no scheme")
	}
	scheme := url[:colon]
	if !is_valid_scheme(scheme) {
		return runtime.runtime_error(.INVALID_URL, "the URL scheme is malformed")
	}
	// Every character must be one a valid URI may carry unencoded (RFC 3986 unreserved / reserved /
	// percent). Rejecting the rest refuses shell-metacharacter injection (space, quotes, backtick,
	// pipe, backslash, angle brackets, braces, control characters) and any non-ASCII byte, none of
	// which appear in a well-formed http/https/mailto URL. This is defence-in-depth: the opener
	// already receives the URL as a lone argv element, never a shell string.
	for r in url {
		if !is_uri_char(r) {
			return runtime.runtime_error(.INVALID_URL, "the URL contains characters that are not allowed")
		}
	}
	lowered := strings.to_lower(scheme, context.temp_allocator)
	for a in allowed {
		if a == lowered {
			return {}
		}
	}
	return runtime.runtime_error(.URL_SCHEME_DENIED, "the URL scheme is not in the allowed set")
}

// --- Platform opener ----------------------------------------------------------

// default_open_url launches the URL with the OS's default handler by exec'ing the platform opener —
// `xdg-open` on Linux, `/usr/bin/open` on macOS — with the URL as a SEPARATE argv element — no shell, so
// no metacharacter in the (already-validated) URL can be interpreted. Both openers return as soon as the
// handler is launched, so the wait does not block on the browser. Returns false on any launch failure
// (opener missing, non-zero exit), which the handler maps to OPEN_EXTERNAL_FAILED.
default_open_url :: proc(url: string) -> bool {
	opener := "xdg-open"
	when ODIN_OS == .Darwin {
		opener = "/usr/bin/open"
	}
	process, start_err := os.process_start(
		os.Process_Desc{command = {opener, url}, stdout = os.stdout, stderr = os.stderr, stdin = os.stdin},
	)
	if start_err != nil {
		return false
	}
	state, wait_err := os.process_wait(process)
	if wait_err != nil {
		return false
	}
	return state.exited && state.exit_code == 0
}

// --- Capability handler (thin wrapper over the op) ----------------------------

@(private)
open_external_capability :: proc(ctx: ^runtime.Capability_Context, req: Open_External_Request) -> (Empty, runtime.Command_Error) {
	return {}, open_external(ctx.app, req.url)
}

// --- helpers ------------------------------------------------------------------

// is_valid_scheme reports whether `s` is an RFC 3986 scheme: a leading ASCII letter followed by
// letters, digits, '+', '-' or '.'. (The allowlist comparison is done case-insensitively by the
// caller, so a mixed-case scheme like "HTTPS" is accepted here and normalized there.)
@(private)
is_valid_scheme :: proc(s: string) -> bool {
	if s == "" {
		return false
	}
	for r, i in s {
		is_alpha := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z')
		if i == 0 {
			if !is_alpha {
				return false
			}
			continue
		}
		is_digit := r >= '0' && r <= '9'
		if !is_alpha && !is_digit && r != '+' && r != '-' && r != '.' {
			return false
		}
	}
	return true
}

// is_uri_char reports whether `r` is a character a valid URI may carry unencoded: RFC 3986
// unreserved (ALPHA / DIGIT / "-" / "." / "_" / "~"), the gen-delims and sub-delims, and '%' for
// percent-encoding. Everything else — space, control characters, quotes, backtick, backslash,
// angle brackets, braces, pipe, caret, and any non-ASCII byte — is rejected.
@(private)
is_uri_char :: proc(r: rune) -> bool {
	switch {
	case r >= 'a' && r <= 'z':
		return true
	case r >= 'A' && r <= 'Z':
		return true
	case r >= '0' && r <= '9':
		return true
	}
	switch r {
	// unreserved
	case '-', '.', '_', '~':
		return true
	// gen-delims
	case ':', '/', '?', '#', '[', ']', '@':
		return true
	// sub-delims
	case '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=':
		return true
	// percent-encoding
	case '%':
		return true
	}
	return false
}
