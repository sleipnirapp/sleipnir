package sleipnir

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import webview "../platform/webview"

// Application desktop notifications (0.5.0 ticket 09, prompt §3/§18/§24/§25).
//
// A notification belongs to the APPLICATION, not a window: it outlives the window that raised it and is
// addressed by a stable, application-scoped id. The registry below is application-owned and
// mutex-guarded (never a global — two Apps never share it), mints stable ids that are never reused for
// the runtime's lifetime, degrades honestly when no daemon is present, and refuses new notifications
// once shutdown has begun. The model + validation + registry are fully headless-testable through an
// injectable backend seam; the native D-Bus call runs only inside a live app.
//
// Backend (platform/webview/notifications.odin): the freedesktop `org.freedesktop.Notifications` D-Bus
// interface over GDBus — ZERO new dependencies (gio/glib already linked), chosen over libnotify per
// ticket 01's "fewest new deps" rule, and the interface whose `ActionInvoked` signal gives real
// activation events. Where no daemon runs, availability is honest `unavailable` and show() returns
// NOTIFICATIONS_UNAVAILABLE — never a fake notification (prompt §3).
//
// Security & threading (prompt §3/§18/§24): a notification activation NEVER invokes an arbitrary Odin
// procedure. The daemon reporting a click emits ONE typed `sleipnir:notifications:activated` event
// carrying only the notification's stable id (notification_events.odin); the application decides what to
// do. The icon is an EMBEDDED ASSET KEY only (never a host path from the bridge, §18): it is looked up
// in the compiled-in archive and materialised to a temp file, exactly like the tray icon. The daemon
// delivers signals on the UI thread (the session-bus GMainContext owner — same rule as tray/shortcuts),
// so the trampolines only emit / forget.

// --- backend seam -------------------------------------------------------------

// The platform backend the registry shows through. A struct of proc pointers (not a hard call into the
// webview package) so the registry logic is exercised in full headless: a fake backend records shows and
// returns a synthetic server id, while production wires the real D-Bus backend. A zero value —
// `available` nil — means "no backend": every show is honest NOTIFICATIONS_UNAVAILABLE.
Notification_Backend :: struct {
	// Whether the notification daemon is reachable right now (the session is open). nil ⇒ no backend.
	available: proc(user_data: rawptr) -> bool,
	// Show (or, when payload.replaces_id != 0, update) a notification. Returns the daemon's
	// server-assigned id. ok=false ⇒ the daemon refused (NOTIFICATION_FAILED).
	show:      proc(user_data: rawptr, payload: webview.Notification_Payload) -> (server_id: u32, ok: bool),
	// Close a shown notification by server id (best-effort; a no-op on an unknown id).
	close:     proc(user_data: rawptr, server_id: u32),
	user_data: rawptr,
}

// --- wire types ---------------------------------------------------------------

// The wire request for show (prompt §3). `title` is required; the rest are optional. `icon` is an
// EMBEDDED ASSET KEY (e.g. "/icons/alert.png") — never a host path (§18). `tag` collapses repeated
// notifications: a show with a tag already seen updates the daemon's existing notification in place
// (via replaces_id) instead of stacking a new banner. `silent` suppresses the daemon's sound.
Notifications_Show_Request :: struct {
	title:  string `json:"title"`,
	body:   string `json:"body"`,
	icon:   string `json:"icon"`,
	tag:    string `json:"tag"`,
	silent: bool   `json:"silent"`,
}

// The wire response for show: the stable application-scoped id assigned to this notification. Stable for
// the runtime's lifetime — never reused — so a later activation event can never be misattributed.
Notifications_Show_Response :: struct {
	id: string `json:"id"`,
}

// The wire response for isAvailable: whether the notification backend is reachable on this desktop right
// now (a daemon is running). Distinct from the permission grant (§2) — a granted app on a daemon-less
// desktop still reports available=false.
Notifications_Availability :: struct {
	available: bool `json:"available"`,
}

// --- validation ---------------------------------------------------------------

// Supported notification icon file extensions (mirrors the tray: PNG and SVG are the two every daemon
// renders dependably). An unsupported format fails validation up front rather than silently showing no
// icon.
@(private)
notification_icon_extension_supported :: proc(asset: string) -> bool {
	ext := strings.to_lower(filepath.ext(asset), context.temp_allocator)
	return ext == ".png" || ext == ".svg"
}

// Validate a show request (prompt §3), pure and always-runnable (no I/O). A missing title is
// INVALID_NOTIFICATION; a present-but-malformed icon (empty-after-trim or an unsupported format) is
// INVALID_NOTIFICATION_ICON. An absent icon ("") is fine. Existence of the asset is checked later, at
// materialisation (the archive is not present in headless builds).
validate_notification_request :: proc(req: Notifications_Show_Request) -> Maybe(Command_Error) {
	if req.title == "" {
		return runtime_error(.INVALID_NOTIFICATION, "a notification needs a non-empty title")
	}
	if req.icon != "" && !notification_icon_extension_supported(req.icon) {
		return runtime_error(.INVALID_NOTIFICATION_ICON, "the notification icon format is not supported (use .png or .svg)")
	}
	return nil
}

// --- registry ops -------------------------------------------------------------

// Show (or update) an application notification (prompt §3). Validates, refuses during shutdown, refuses
// when no daemon is available, materialises the icon (if any), resolves the tag to a replaces-id, shows
// through the backend, and records the server→stable-id mapping. Returns the stable id on success.
// Errors: INVALID_NOTIFICATION / INVALID_NOTIFICATION_ICON (validation), RUNTIME_SHUTTING_DOWN,
// NOTIFICATIONS_UNAVAILABLE (no daemon), NOTIFICATION_FAILED (the daemon refused). UI-thread-only.
show_notification :: proc(app: ^App, req: Notifications_Show_Request) -> (Notifications_Show_Response, Maybe(Command_Error)) {
	if err := validate_notification_request(req); err != nil {
		return {}, err
	}

	sync.mutex_lock(&app.notification_mutex)
	defer sync.mutex_unlock(&app.notification_mutex)

	if sync.atomic_load(&app.state) >= .Stopping {
		return {}, runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down")
	}
	if app.notification_backend.available == nil || !app.notification_backend.available(app.notification_backend.user_data) {
		return {}, runtime_error(.NOTIFICATIONS_UNAVAILABLE, "desktop notifications are not available on this system")
	}

	icon_path := ""
	if req.icon != "" {
		p, ok := resolve_notification_icon(app, req.icon)
		if !ok {
			return {}, runtime_error(.INVALID_NOTIFICATION_ICON, "the notification icon could not be resolved from the embedded assets")
		}
		icon_path = p
	}

	// A tag already seen updates the daemon's existing notification in place (freedesktop replaces_id),
	// so repeated shows of the same tag do not stack. A fresh tag (or none) is a new notification (0).
	replaces_id: u32 = 0
	if req.tag != "" {
		if sid, has := app.notification_tags[req.tag]; has {
			replaces_id = sid
		}
	}

	server_id, ok := app.notification_backend.show(
		app.notification_backend.user_data,
		webview.Notification_Payload {
			summary = req.title,
			body = req.body,
			icon = icon_path,
			replaces_id = replaces_id,
			silent = req.silent,
		},
	)
	if !ok {
		return {}, runtime_error(.NOTIFICATION_FAILED, "the desktop notification could not be shown")
	}

	// Mint a fresh stable id (monotonic, never reused — "stable for the runtime lifecycle", §3), then
	// index it by the daemon's server id so a later activation/closure resolves back to it.
	app.notification_seq += 1
	id := strings.clone(itoa(app.notification_seq), app.allocator)

	// If the daemon reused the server id (an in-place update), free the id it previously pointed at.
	if old, had := app.notification_by_server[server_id]; had {
		delete(old, app.allocator)
	}
	app.notification_by_server[server_id] = id
	if req.tag != "" {
		if _, had := app.notification_tags[req.tag]; had {
			app.notification_tags[req.tag] = server_id // key already owned
		} else {
			app.notification_tags[strings.clone(req.tag, app.allocator)] = server_id
		}
	}

	return Notifications_Show_Response{id = id}, nil
}

// Whether the notification backend is reachable right now (a daemon is running). UI-thread-safe (locks).
notification_available :: proc(app: ^App) -> bool {
	sync.mutex_lock(&app.notification_mutex)
	defer sync.mutex_unlock(&app.notification_mutex)
	return app.notification_backend.available != nil && app.notification_backend.available(app.notification_backend.user_data)
}

// The capability availability probe (§2): reachable exactly when the backend is. Feeds
// getCapability/listCapabilities inspection only — never authorize() (a momentarily-down daemon still
// reaches the handler, which returns NOTIFICATIONS_UNAVAILABLE).
notification_probe :: proc(app: ^App) -> bool {
	return notification_available(app)
}

// --- icon materialisation -----------------------------------------------------

// Resolve an embedded asset key to the concrete file path the daemon reads, materialising it to a temp
// file that lives for the app's lifetime. Deduplicated per asset key (a repeated icon reuses one temp
// file). ok=false when the asset is missing from the archive — a missing icon fails clearly, never a
// fake. Held under app.notification_mutex. Mirrors the tray's asset-icon materialisation.
@(private)
resolve_notification_icon :: proc(app: ^App, asset: string) -> (string, bool) {
	if p, has := app.notification_icons[asset]; has {
		return p, true
	}
	// The icon comes from the compiled-in asset archive. In a DEV build the WebView loads from the Vite
	// dev server so the archive was never touched — decode it now (idempotent) so a dev notification can
	// still carry its icon, exactly as the tray does (0.4.0 ticket 19).
	ensure_asset_archive(app)
	data, _, found := resolve_asset(asset, &app.assets)
	if !found {
		return "", false
	}
	path, ok := notification_icon_temp_path(asset)
	if !ok {
		return "", false
	}
	if werr := os.write_entire_file(path, data); werr != nil {
		return "", false
	}
	stored := strings.clone(path, app.allocator)
	app.notification_icons[strings.clone(asset, app.allocator)] = stored
	return stored, true
}

// Compute the temp-file path an asset icon is materialised into: a per-asset name under the OS temp dir.
// Temp-allocated (the caller clones it into app storage on success).
@(private)
notification_icon_temp_path :: proc(asset: string) -> (string, bool) {
	dir, derr := os.temp_dir(context.temp_allocator)
	if derr != nil {
		return "", false
	}
	name := strings.concatenate({"sleipnir-notify-", filepath.base(asset)}, context.temp_allocator)
	path, jerr := filepath.join({dir, name}, context.temp_allocator)
	if jerr != nil {
		return "", false
	}
	return path, true
}

// --- lifecycle: mount / teardown ----------------------------------------------

// Open the native notification session for a live application. Called at run() startup on the UI thread,
// after GTK exists. A no-op when no backend is wired (the headless generate build) or the session is
// already open; where no daemon/session bus is present the session stays nil and the capability degrades
// honestly (later shows return NOTIFICATIONS_UNAVAILABLE). Held under app.notification_mutex.
notification_mount_native :: proc(app: ^App) {
	sync.mutex_lock(&app.notification_mutex)
	defer sync.mutex_unlock(&app.notification_mutex)
	if app.notification_backend.available == nil { // no backend wired (headless / generate build)
		return
	}
	if app.notification_session != nil {
		return
	}
	app.notification_session = webview.notification_session_open(
		app.config.identifier,
		notification_activate_trampoline,
		notification_closed_trampoline,
		app,
	)
}

// Forget one server id: drop its stable-id mapping (freeing the id) and any tag that pointed at it.
// Shared by the closed trampoline and teardown. Held under app.notification_mutex.
@(private)
notification_forget_server :: proc(app: ^App, server_id: u32) {
	if id, found := app.notification_by_server[server_id]; found {
		delete(id, app.allocator)
		delete_key(&app.notification_by_server, server_id)
	}
	// At most one tag maps to a given server id; find it, then delete after the range (no delete during
	// iteration).
	tag_to_drop := ""
	for tag, sid in app.notification_tags {
		if sid == server_id {
			tag_to_drop = tag
			break
		}
	}
	if tag_to_drop != "" {
		delete_key(&app.notification_tags, tag_to_drop)
		delete(tag_to_drop, app.allocator)
	}
}

// Free the notification registry: forget every mapping, remove materialised icon temp files, and close
// the native session. Shared by the shutdown hook (shutdown_notifications) and free_app_memory's no-run()
// teardown, mirroring shortcut_registry_free. Idempotent — the maps are cleared and the session nil'd, so
// a second call is a no-op. Held under app.notification_mutex.
@(private)
notification_registry_free :: proc(app: ^App) {
	sync.mutex_lock(&app.notification_mutex)
	defer sync.mutex_unlock(&app.notification_mutex)
	for _, id in app.notification_by_server {
		delete(id, app.allocator)
	}
	clear(&app.notification_by_server)
	for tag in app.notification_tags {
		delete(tag, app.allocator)
	}
	clear(&app.notification_tags)
	for asset, path in app.notification_icons {
		os.remove(path)
		delete(asset, app.allocator)
		delete(path, app.allocator)
	}
	clear(&app.notification_icons)
	if app.notification_session != nil {
		webview.notification_session_close(app.notification_session)
		app.notification_session = nil
	}
}

// --- production backend (the freedesktop Notifications daemon) -----------------

// Build the production notification backend: the D-Bus daemon reached through the App's opened session
// (platform/webview/notifications.odin). `user_data` is the ^App so the procs read app.notification_session
// (opened by notification_mount_native). Availability is "the session is open" — the session opens only
// when a daemon answered GetCapabilities, so a nil session is exactly the honest-unavailable case. The
// procs are plain and non-capturing (they take user_data), matching the codebase's C-callback style.
@(private)
notification_backend_production :: proc(app: ^App) -> Notification_Backend {
	return Notification_Backend {
		available = proc(user_data: rawptr) -> bool {
			a := (^App)(user_data)
			return a.notification_session != nil
		},
		show = proc(user_data: rawptr, payload: webview.Notification_Payload) -> (u32, bool) {
			a := (^App)(user_data)
			return webview.notification_notify(a.notification_session, payload)
		},
		close = proc(user_data: rawptr, server_id: u32) {
			a := (^App)(user_data)
			webview.notification_close(a.notification_session, server_id)
		},
		user_data = app,
	}
}

// --- helper -------------------------------------------------------------------

// A minimal int → decimal string for stable ids, temp-allocated (the caller clones it into app storage).
@(private)
itoa :: proc(n: int) -> string {
	return fmt.tprintf("%d", n)
}
