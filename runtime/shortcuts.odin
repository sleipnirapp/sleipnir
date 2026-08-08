package sleipnir

import "core:slice"
import "core:strings"
import "core:sync"
import webview "../platform/webview"

// Application-scoped global keyboard shortcuts (0.5.0 ticket 10, prompt §4/§16/§17/§24/§25).
//
// A global shortcut fires while the application is UNFOCUSED, so it belongs to the APPLICATION, not a
// window: the registry below is application-owned and mutex-guarded (never a global — two Apps never
// share it, prompt §16), holds stable application-scoped ids, degrades deterministically at shutdown,
// and refuses new registrations once shutdown has begun. The model + normalisation + registry are
// fully headless-testable; the native bind runs only inside a live app against the portal backend.
//
// Backend (spike 03/04, LOCKED): the XDG `org.freedesktop.portal.GlobalShortcuts` portal over GDBus
// (platform/webview/shortcuts.odin), gated by the `Registry.Register(app_id)` handshake with a matching
// installed `.desktop`. ZERO new dependencies (gio/glib already linked). The portal, not Sleipnir, owns
// the actual key grab, so a compositor may bind a DIFFERENT trigger than requested (Ctrl+Shift+Space →
// Super+Shift+Space on GNOME 50) — every report here surfaces the EFFECTIVE trigger the compositor
// assigned, never the requested one (spike 04). Where no portal backend, no matching `.desktop`, or no
// trigger is bound, availability is honest `unavailable` and registration fails with SHORTCUT_UNAVAILABLE
// — NEVER a fake grab (spike 04 availability rule).
//
// Security & threading (prompt §4/§18/§24): a shortcut activation NEVER invokes an arbitrary Odin
// procedure. Activating a shortcut emits ONE typed `sleipnir:shortcuts:activated` event carrying only
// the shortcut's identity and effective trigger (shortcut_events.odin); the application decides what to
// do. The portal delivers `Activated` on the UI thread (the session-bus connection's GMainContext owner
// — same rule as tray/menu, no marshalling), so the trampoline only emits.

// --- backend seam -------------------------------------------------------------

// The platform backend the registry binds through. A struct of proc pointers rather than a hard call
// into the webview package, so the registry logic is exercised in full headless: a fake backend records
// binds and returns an effective trigger (proving register/duplicate/conflict/activation/shutdown), while
// production wires the real portal backend (portal_shortcut_backend). A zero value — `available` nil —
// means "no backend": every registration is honest SHORTCUT_UNAVAILABLE.
Shortcut_Backend :: struct {
	// Whether the backend can bind global shortcuts right now (the portal session is open). nil ⇒ no
	// backend at all.
	available: proc(user_data: rawptr) -> bool,
	// Request the compositor bind `accelerator` for `id`. Returns the EFFECTIVE trigger the compositor
	// actually assigned (spike 04: may differ from the request). ok=false ⇒ the bind was rejected
	// outright (SHORTCUT_REGISTRATION_FAILED); ok=true with an empty effective ⇒ registered but no
	// trigger, the honest-unavailable state (SHORTCUT_UNAVAILABLE, never a fake grab).
	bind:      proc(user_data: rawptr, id: string, accelerator: string) -> (effective: string, ok: bool),
	// Release the compositor binding for `id`. Best-effort; a no-op on an unknown id.
	unbind:    proc(user_data: rawptr, id: string),
	user_data: rawptr,
}

// A live registered shortcut. Owns clones of its id, the NORMALISED requested accelerator (the key the
// registry deduplicates and detects conflicts on), and the compositor's EFFECTIVE trigger (what actually
// fires, reported by list() and the activated event). Independent of the caller's request strings.
Shortcut :: struct {
	id:          string,
	accelerator: string, // the normalised requested accelerator (conflict key)
	effective:   string, // the compositor's effective trigger (reported to the frontend)
}

// The public shortcut facts the frontend reads (register response + list element + the activated event
// share this shape, prompt §4). Carries no native handle (prompt §33): the stable id and the EFFECTIVE
// trigger that actually fires (spike 04) — never the requested accelerator, which the compositor may not
// have honoured.
Shortcut_Info :: struct {
	id:          string `json:"id"`,
	accelerator: string `json:"accelerator"`,
}

// --- registry ops -------------------------------------------------------------

// Register an application-scoped global shortcut (prompt §4). Validates + normalises the accelerator,
// enforces id uniqueness and accelerator non-conflict, then binds through the backend and records the
// EFFECTIVE trigger the compositor assigned. Returns the shortcut facts (id + effective trigger) on
// success. Errors, in order: INVALID_ACCELERATOR (empty/malformed/no key), RUNTIME_SHUTTING_DOWN (during
// shutdown), SHORTCUT_ALREADY_REGISTERED (duplicate id), SHORTCUT_CONFLICT (the normalised accelerator is
// already claimed), SHORTCUT_UNAVAILABLE (no backend, or the compositor bound no trigger — honest, never a
// fake grab), SHORTCUT_REGISTRATION_FAILED (the backend rejected the bind). UI-thread-only, where the
// portal session must be driven.
register_shortcut :: proc(app: ^App, id: string, accelerator: string) -> (Shortcut_Info, Maybe(Command_Error)) {
	if id == "" {
		return {}, runtime_error(.INVALID_ACCELERATOR, "a shortcut needs a non-empty id")
	}
	normalized, ok := normalize_accelerator(accelerator, context.temp_allocator)
	if !ok {
		return {}, runtime_error(.INVALID_ACCELERATOR, "the accelerator is empty, malformed, or names no key")
	}

	sync.mutex_lock(&app.shortcut_mutex)
	defer sync.mutex_unlock(&app.shortcut_mutex)

	if sync.atomic_load(&app.state) >= .Stopping {
		return {}, runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down")
	}
	if id in app.shortcuts {
		return {}, runtime_error(.SHORTCUT_ALREADY_REGISTERED, "a shortcut with this id is already registered")
	}
	for _, sc in app.shortcuts {
		if sc.accelerator == normalized {
			return {}, runtime_error(.SHORTCUT_CONFLICT, "the accelerator is already registered by another shortcut")
		}
	}
	if app.shortcut_backend.available == nil || !app.shortcut_backend.available(app.shortcut_backend.user_data) {
		return {}, runtime_error(.SHORTCUT_UNAVAILABLE, "global shortcuts are not available on this system")
	}

	effective, bound := app.shortcut_backend.bind(app.shortcut_backend.user_data, id, normalized)
	if !bound {
		return {}, runtime_error(.SHORTCUT_REGISTRATION_FAILED, "the global shortcut could not be registered")
	}
	// Registered but the compositor assigned NO trigger (spike 04: GNOME may register a shortcut inactive
	// for the user to assign later). That is honest `unavailable`, not a failure — release the dangling
	// binding and report it so the registry never holds a shortcut that cannot fire.
	if effective == "" {
		if app.shortcut_backend.unbind != nil {
			app.shortcut_backend.unbind(app.shortcut_backend.user_data, id)
		}
		return {}, runtime_error(.SHORTCUT_UNAVAILABLE, "the compositor assigned no trigger for the accelerator")
	}

	sc := new(Shortcut, app.allocator)
	sc.id = strings.clone(id, app.allocator)
	sc.accelerator = strings.clone(normalized, app.allocator)
	sc.effective = strings.clone(effective, app.allocator)
	app.shortcuts[sc.id] = sc
	return Shortcut_Info{id = sc.id, accelerator = sc.effective}, nil
}

// Unregister a global shortcut by id (prompt §4). Releases the compositor binding and frees the record.
// SHORTCUT_NOT_FOUND when no shortcut has that id (so a repeated unregister after the first fails
// clearly); RUNTIME_SHUTTING_DOWN during shutdown (the shutdown sequence unbinds everything itself).
// UI-thread-only.
unregister_shortcut :: proc(app: ^App, id: string) -> Maybe(Command_Error) {
	sync.mutex_lock(&app.shortcut_mutex)
	defer sync.mutex_unlock(&app.shortcut_mutex)

	if sync.atomic_load(&app.state) >= .Stopping {
		return runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down")
	}
	sc, found := app.shortcuts[id]
	if !found {
		return runtime_error(.SHORTCUT_NOT_FOUND, "no shortcut with this id is registered")
	}
	if app.shortcut_backend.unbind != nil {
		app.shortcut_backend.unbind(app.shortcut_backend.user_data, id)
	}
	delete_key(&app.shortcuts, id)
	free_shortcut(sc, app.allocator)
	return nil
}

// Every registered shortcut's facts (id + effective trigger), sorted by id for a deterministic order
// (list must be stable across runs). The slice and its strings are allocated in `allocator`. Reports the
// EFFECTIVE trigger, never the requested accelerator (spike 04). UI-thread-safe (locks).
list_shortcuts :: proc(app: ^App, allocator := context.allocator) -> []Shortcut_Info {
	sync.mutex_lock(&app.shortcut_mutex)
	defer sync.mutex_unlock(&app.shortcut_mutex)
	out := make([dynamic]Shortcut_Info, 0, len(app.shortcuts), allocator)
	for _, sc in app.shortcuts {
		append(&out, Shortcut_Info{id = strings.clone(sc.id, allocator), accelerator = strings.clone(sc.effective, allocator)})
	}
	slice.sort_by(out[:], proc(a, b: Shortcut_Info) -> bool {return a.id < b.id})
	return out[:]
}

// --- accelerator normalisation ------------------------------------------------

// The canonical modifier order (prompt §4 "accelerators are normalised"): a fixed precedence so two
// requests that differ only in modifier order (Shift+Ctrl+A vs Ctrl+Shift+A) normalise to ONE string and
// so collide in the conflict check. Deliberately small — this is the smallest normaliser that draws a
// meaningful line, not a full hotkey grammar (AGENTS.md / prompt §4 "do not build a hotkey parser more
// complex than required").
@(private)
SHORTCUT_MODIFIER_ORDER := []string{"Ctrl", "Alt", "Shift", "Super"}

// normalize_accelerator parses an accelerator like "Ctrl+Shift+Space" into a canonical string
// ("Ctrl+Shift+SPACE"): modifier aliases folded (Control→Ctrl, Meta/Cmd/Command/Win/Super→Super,
// Option→Alt), modifiers de-duplicated and sorted into SHORTCUT_MODIFIER_ORDER, and the single
// non-modifier key upper-cased. ok=false when the string is empty, a token is empty, a modifier repeats a
// key, or there is not exactly one non-modifier key (zero, or two) — which is what INVALID_ACCELERATOR
// reports. A bare key with no modifier (a function/media key) is allowed. The result is allocated in
// `allocator`.
normalize_accelerator :: proc(accelerator: string, allocator := context.allocator) -> (string, bool) {
	tokens := strings.split(accelerator, "+", context.temp_allocator)
	if len(tokens) == 0 {
		return "", false
	}
	mods: [dynamic]string = make([dynamic]string, 0, len(tokens), context.temp_allocator)
	key := ""
	for raw in tokens {
		tok := strings.trim_space(raw)
		if tok == "" {
			return "", false // an empty token (leading/trailing/doubled '+') is malformed
		}
		if m, is_mod := canonical_modifier(tok); is_mod {
			// De-duplicate modifiers so "Ctrl+Ctrl+A" is not treated as distinct from "Ctrl+A".
			if !slice.contains(mods[:], m) {
				append(&mods, m)
			}
			continue
		}
		if key != "" {
			return "", false // two non-modifier keys — not a single accelerator
		}
		k, key_ok := canonical_key(tok, context.temp_allocator)
		if !key_ok {
			return "", false
		}
		key = k
	}
	if key == "" {
		return "", false // modifiers only, no key
	}
	slice.sort_by(mods[:], proc(a, b: string) -> bool {
		return modifier_rank(a) < modifier_rank(b)
	})
	b := strings.builder_make(allocator)
	for m in mods {
		strings.write_string(&b, m)
		strings.write_byte(&b, '+')
	}
	strings.write_string(&b, key)
	return strings.to_string(b), true
}

// canonical_modifier folds a modifier alias to its canonical spelling; is_mod=false when the token is not
// a modifier (so the caller treats it as the key). Case-insensitive.
@(private)
canonical_modifier :: proc(token: string) -> (canonical: string, is_mod: bool) {
	switch strings.to_lower(token, context.temp_allocator) {
	case "ctrl", "control":
		return "Ctrl", true
	case "alt", "option":
		return "Alt", true
	case "shift":
		return "Shift", true
	case "super", "meta", "cmd", "command", "win", "windows", "logo":
		return "Super", true
	}
	return "", false
}

// modifier_rank returns a modifier's position in SHORTCUT_MODIFIER_ORDER (for the canonical sort).
@(private)
modifier_rank :: proc(m: string) -> int {
	for name, i in SHORTCUT_MODIFIER_ORDER {
		if name == m {
			return i
		}
	}
	return len(SHORTCUT_MODIFIER_ORDER)
}

// canonical_key upper-cases and validates the non-modifier key: a non-empty run of ASCII letters/digits
// ("a"→"A", "space"→"SPACE", "f1"→"F1"). ok=false for an empty key or one carrying any other character —
// enough to name a key without admitting a full grammar (AGENTS.md "no parser more complex than required").
@(private)
canonical_key :: proc(token: string, allocator := context.allocator) -> (string, bool) {
	if token == "" {
		return "", false
	}
	for r in token {
		is_alpha := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z')
		is_digit := r >= '0' && r <= '9'
		if !is_alpha && !is_digit {
			return "", false
		}
	}
	return strings.to_upper(token, allocator), true
}

// --- lifecycle: mount / teardown ----------------------------------------------

// Open the native global-shortcut portal session for a live application (prompt §4, spike 04). Called at
// run() startup on the UI thread, after GTK exists. A no-op when no backend is wired (the headless
// generate build); otherwise it opens the portal session keyed by the application identifier (the app_id
// the compositor matches against the installed `.desktop`) and subscribes activations to the trampoline.
// Where no portal backend runs, or no matching `.desktop`/app_id is present, the session stays nil and the
// capability degrades honestly (later registrations return SHORTCUT_UNAVAILABLE) — never a crash, never a
// fake grab (spike 04). Held under app.shortcut_mutex.
shortcut_mount_native :: proc(app: ^App) {
	sync.mutex_lock(&app.shortcut_mutex)
	defer sync.mutex_unlock(&app.shortcut_mutex)
	if app.shortcut_backend.available == nil { // no backend wired (headless / generate build)
		return
	}
	if app.shortcut_session != nil {
		return
	}
	app.shortcut_session = webview.shortcut_session_open(app.config.identifier, shortcut_activate_trampoline, app)
}

// Free the global-shortcut registry: unbind every shortcut, close the native portal session, and free the
// Odin records. Shared by the shutdown hook (shutdown_shortcuts) and free_app_memory's no-run() teardown,
// mirroring tray_registry_free. Idempotent — the map is cleared and the session nil'd, so a second call is
// a no-op. Held under app.shortcut_mutex.
@(private)
shortcut_registry_free :: proc(app: ^App) {
	sync.mutex_lock(&app.shortcut_mutex)
	defer sync.mutex_unlock(&app.shortcut_mutex)
	for id, sc in app.shortcuts {
		if app.shortcut_backend.unbind != nil {
			app.shortcut_backend.unbind(app.shortcut_backend.user_data, id)
		}
		free_shortcut(sc, app.allocator)
	}
	clear(&app.shortcuts)
	if app.shortcut_session != nil {
		webview.shortcut_session_close(app.shortcut_session)
		app.shortcut_session = nil
	}
}

// Free one shortcut record's owned strings and the record itself.
@(private)
free_shortcut :: proc(sc: ^Shortcut, allocator := context.allocator) {
	delete(sc.id, allocator)
	delete(sc.accelerator, allocator)
	delete(sc.effective, allocator)
	free(sc, allocator)
}

// --- production backend (the XDG GlobalShortcuts portal) ----------------------

// Build the production global-shortcut backend: the XDG GlobalShortcuts portal (platform/webview/
// shortcuts.odin), reached through the App's opened portal session. `user_data` is the ^App so the backend
// procs read app.shortcut_session (opened by shortcut_mount_native). Availability is simply "the session is
// open" — the session opens only when the portal backend + matching `.desktop`/app_id are present (spike
// 04), so a nil session is exactly the honest-unavailable case. The procs are plain and non-capturing (they
// take user_data), matching the codebase's C-callback style.
@(private)
portal_shortcut_backend :: proc(app: ^App) -> Shortcut_Backend {
	return Shortcut_Backend {
		available = proc(user_data: rawptr) -> bool {
			a := (^App)(user_data)
			return a.shortcut_session != nil
		},
		bind = proc(user_data: rawptr, id: string, accelerator: string) -> (string, bool) {
			a := (^App)(user_data)
			return webview.shortcut_bind(a.shortcut_session, id, accelerator)
		},
		unbind = proc(user_data: rawptr, id: string) {
			a := (^App)(user_data)
			webview.shortcut_unbind(a.shortcut_session, id)
		},
		user_data = app,
	}
}
