package sleipnir

import "base:runtime"
import "core:strings"
import "core:sync"

// Deep-link RECEPTION at the runtime level (0.5.0 ticket 13, prompt §7/§18/§24/§25).
//
// The boundary this file ships was drawn by research 06 (research/deep-link-registration-brief.md): the
// "string seam". Sleipnir can reliably do EVERYTHING AFTER it holds a deep-link URL string — parse it,
// validate its scheme against the app's configured allow-list, expose the launch link, and emit a typed
// event for links that arrive while running — and all of that is deterministic and headless-testable. It
// CANNOT yet reliably OBTAIN that string from the desktop environment in dev mode: binding a custom scheme
// to Sleipnir needs an installed `.desktop` (MimeType=x-scheme-handler/…) plus second-instance forwarding,
// which are install-time actions a packaging release (0.7.0) owns, not this one. So 0.5.0 ships and PROVES
// reception; OS registration is documented (docs/deep-links.md) but explicitly NOT claimed as validated.
//
// The single production path is accept_deep_link: it runs the exact parse→validate→store/emit chain for a
// raw URL string, whether that string came from `argv` at startup (deeplink_capture_initial, the only OS
// adapter this release) or, later, a 0.7.0 GApplication `open` handler. Tests and the Showcase (ticket 20)
// call it directly — "a URL in, as if from the OS" — so the whole capability is exercised with no display,
// no `.desktop`, and no compositor.
//
// Invariants (prompt §7, research 06 §4): NO implicit navigation — the runtime never loads a link into a
// WebView; it only stores it (getInitial) or emits the typed event, and the FRONTEND decides how to
// interpret the route. NO implicit window creation — a link arriving with no window just stores/emits.
// Application-scoped — a deep link is an app fact, broadcast to every window, never tied to one privileged
// window. Reception does NOT bypass window permissions — holding a link is not a capability escalation;
// getInitial is gated by deepLinks.read through the unchanged authorize() choke point, and any window op
// the frontend performs in response still passes its own gate.

// --- wire types ---------------------------------------------------------------

// A received deep link (prompt §7). `url` is the full link as received; `scheme` is its scheme,
// lower-cased. Handle-free (§18). This is BOTH the sleipnir:deep-links:opened event payload
// (deeplink_events.odin) and the inner type of the getInitial response below — one type, one source.
Deep_Link :: struct {
	url:    string `json:"url"`,
	scheme: string `json:"scheme"`,
}

// The getInitial response: the deep link the app was launched with, or none (prompt §7). The Maybe field
// maps to an optional TS property (`link?: DeepLink`); the SDK unwraps it to `DeepLink | null`. A launch
// with no deep-link argument (the normal case) leaves it nil — not an error.
Deep_Link_Initial :: struct {
	link: Maybe(Deep_Link) `json:"link"`,
}

// --- validation (pure, headless) ----------------------------------------------

// validate_deep_link is the pure validation core (no I/O), mirroring the shell capability's
// validate_open_external so every rejection path is unit-tested directly. It rejects, in order: an empty
// link, a link with no scheme, a malformed scheme, a link that is not of the scheme://… form, any
// character no valid URI may carry unencoded (whitespace / control / shell metacharacters), and finally a
// scheme not in the app's configured allow-list. `configured` is the deepLinks.schemes list. On success it
// returns a Deep_Link whose scheme is lower-cased; the returned strings BORROW `url` (the caller clones
// what it keeps). It runs on EVERY entry point — argv-captured initial links included — so an unconfigured
// scheme handed in on argv is rejected, never silently surfaced.
validate_deep_link :: proc(url: string, configured: []string) -> (Deep_Link, Maybe(Command_Error)) {
	if url == "" {
		return {}, runtime_error(.INVALID_DEEP_LINK, "the deep link is empty")
	}
	// The scheme is everything before the first ':'. A missing colon (a bare path or word) or an empty
	// scheme is not a deep link.
	colon := strings.index_byte(url, ':')
	if colon <= 0 {
		return {}, runtime_error(.INVALID_DEEP_LINK, "the deep link has no scheme")
	}
	scheme := url[:colon]
	if !deep_link_scheme_valid(scheme) {
		return {}, runtime_error(.INVALID_DEEP_LINK, "the deep link scheme is malformed")
	}
	// Deep links are the hierarchical scheme://authority/path form (prompt §7): require the "://" after the
	// scheme so a bare `scheme:opaque` (which carries no route the frontend can interpret) is refused.
	if len(url) < colon + 3 || url[colon + 1] != '/' || url[colon + 2] != '/' {
		return {}, runtime_error(.INVALID_DEEP_LINK, "the deep link is not of the scheme://… form")
	}
	// Every character must be one a valid URI may carry unencoded. Rejecting the rest refuses whitespace,
	// control characters and shell-metacharacter payloads, none of which appear in a well-formed link. This
	// is defence in depth — the runtime never assembles the link into a shell command — matching shell.07.
	for r in url {
		if !deep_link_char_valid(r) {
			return {}, runtime_error(.INVALID_DEEP_LINK, "the deep link contains characters that are not allowed")
		}
	}
	lowered := strings.to_lower(scheme, context.temp_allocator)
	for c in configured {
		if c == lowered {
			return Deep_Link{url = url, scheme = lowered}, nil
		}
	}
	return {}, runtime_error(.DEEP_LINK_SCHEME_DENIED, "the deep link scheme is not in the app's configured deepLinks.schemes")
}

// --- production path (the sole seam) ------------------------------------------

// accept_deep_link is the single production entry point for a raw deep-link string, and the sole target of
// every OS adapter (prompt §7, research 06 §3). `initial` distinguishes a launch-time link (feeds
// getInitial) from a later link (emits the event). It refuses links once shutdown has begun
// (DEEP_LINK_UNAVAILABLE — reception has stopped, §17), then runs the exact validate chain; on success it
// either records app.initial_deep_link (when `initial` and none captured yet — set-once) or broadcasts the
// typed sleipnir:deep-links:opened event to every window. It performs NO navigation and creates NO window
// (§7). Returns the structured error on a rejected link, nil on success. UI-thread-only: initial capture
// runs at run() startup and getInitial reads on the bridge thread, with no concurrent writer, so
// app.initial_deep_link needs no lock (it is set-once at startup, read-only thereafter, like the immutable
// command/event registries — AGENTS.md's locking rule).
accept_deep_link :: proc(app: ^App, raw_url: string, initial: bool) -> Maybe(Command_Error) {
	if sync.atomic_load(&app.state) >= .Stopping {
		return runtime_error(.DEEP_LINK_UNAVAILABLE, "the runtime is shutting down and no longer accepts deep links")
	}
	link, verr := validate_deep_link(raw_url, app.capability_config.deep_link_schemes)
	if verr != nil {
		return verr
	}
	if initial {
		// Set-once: a launch link is captured only if none has been yet, so a later argv entry (or a repeat
		// call) can never overwrite the link the app was launched with.
		if _, has := app.initial_deep_link.?; !has {
			app.initial_deep_link = Deep_Link {
				url    = strings.clone(link.url, app.allocator),
				scheme = strings.clone(link.scheme, app.allocator),
			}
		}
		return nil
	}
	// A later link is application-scoped: broadcast to every window (research 06 §4). emit_to_all_windows
	// clones into its own message, so passing the borrowed link is safe.
	emit_to_all_windows(app, EVENT_DEEP_LINK_OPENED, link)
	return nil
}

// deep_link_get_initial returns the launch-link response (prompt §7): the captured initial link, or none.
// A pure read of app.initial_deep_link. UI-thread-only (the reading side of the set-once field).
deep_link_get_initial :: proc(app: ^App) -> Deep_Link_Initial {
	return Deep_Link_Initial{link = app.initial_deep_link}
}

// deeplink_capture_initial is the ONLY OS adapter this release (research 06 §3): it scans the process's
// launch arguments for a deep link. The OS launches a scheme handler as `<binary> <url>` (a `.desktop`
// Exec=… %u), so it feeds each argument through accept_deep_link(initial=true) and stops at the first that
// validates against a configured scheme. A bare non-URL argument (the normal launch) validates against
// nothing and is silently skipped — not an error — so getInitial then returns none. Called from run() at
// startup on the UI thread; a headless test calls it directly with a synthetic argument slice. `args`
// is os.args[1:] in production (the arguments after the binary name).
deeplink_capture_initial :: proc(app: ^App, args: []string) {
	for arg in args {
		if accept_deep_link(app, arg, true) == nil {
			return // the first valid, configured link is the launch link; ignore any later arguments
		}
	}
}

// deeplink_accept_os is the macOS OS adapter's entry point (0.5.0 ticket 15): the platform Apple Event
// (`GURL`) handler forwards every delivered URL here. Unlike Linux's argv reader, macOS delivers BOTH the
// launch link and later links through the same event with no cold/warm marker — so this uses
// app.frontend_connected as that marker: a URL delivered BEFORE any frontend has completed its handshake is
// the launch link (captured for getInitial, initial=true), one delivered AFTER is a live link (broadcast as
// the opened event, initial=false). This is exactly the distinction Linux gets for free (argv is only the
// launch command line): a cold-launch `GURL` arrives while the frontend is still loading, so getInitial
// returns it; a warm click arrives once the frontend is listening, so onOpen fires — and an app launched
// WITHOUT a link never mis-captures a later warm link as its launch link. Errors (an unconfigured/denied
// scheme) are intentionally swallowed — an OS-delivered link the app is not configured for is not an
// application error, exactly as an unconfigured argv link is silently skipped. Runs on the UI thread (Apple
// Events dispatch on the main run loop, where dispatch also sets the flag).
deeplink_accept_os :: proc(app: ^App, raw_url: string) {
	accept_deep_link(app, raw_url, !app.frontend_connected)
}

// deeplink_os_trampoline is the C-ABI seam the platform Apple Event handler calls (webview.Deep_Link_Callback
// shape). It re-establishes an Odin context (the native caller has none) and forwards to deeplink_accept_os.
// `user_data` is the ^App the runtime handed to webview.deeplink_install.
deeplink_os_trampoline :: proc "c" (url: cstring, user_data: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	app := (^App)(user_data)
	if app == nil {
		return
	}
	deeplink_accept_os(app, string(url))
}

// --- helpers ------------------------------------------------------------------

// deep_link_scheme_valid reports whether `s` is an RFC 3986 scheme: a leading ASCII letter then letters,
// digits, '+', '-' or '.'. Runtime-local (the runtime must not import the capabilities packages, so it
// cannot reuse shell's identical check — config.odin likewise carries its own copy for the same boundary
// reason). The allow-list comparison is case-insensitive, so a mixed-case scheme is accepted here and
// lower-cased by the caller.
@(private)
deep_link_scheme_valid :: proc(s: string) -> bool {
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

// deep_link_char_valid reports whether `r` is a character a valid URI may carry unencoded: RFC 3986
// unreserved / gen-delims / sub-delims and '%' for percent-encoding. Everything else — space, control
// characters, quotes, backtick, backslash, angle brackets, braces, pipe, and any non-ASCII byte — is
// rejected. Mirrors shell.07's is_uri_char (runtime-local for the same package-boundary reason as above).
@(private)
deep_link_char_valid :: proc(r: rune) -> bool {
	switch {
	case r >= 'a' && r <= 'z':
		return true
	case r >= 'A' && r <= 'Z':
		return true
	case r >= '0' && r <= '9':
		return true
	}
	switch r {
	case '-', '.', '_', '~': // unreserved
		return true
	case ':', '/', '?', '#', '[', ']', '@': // gen-delims
		return true
	case '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=': // sub-delims
		return true
	case '%': // percent-encoding
		return true
	}
	return false
}
