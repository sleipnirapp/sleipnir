package sleipnir

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import webview "../platform/webview"

// System tray model, validation and application-owned tray state (0.4.0 ticket 11, prompt
// §15/§16/§17/§27).
//
// The tray belongs to the APPLICATION, not a window: it can exist without any window, survives
// window destruction, and is torn down only by the shutdown sequence (shutdown_tray) — its presence
// never changes the lifetime policy (§15). There is ONE tray per application this release (§15); a
// second create is refused with TRAY_ALREADY_EXISTS. The tray reuses the ticket-10 menu model for
// its menu (a tray action emits the same typed sleipnir:menu:activated event with source
// "tray-menu", menu_events.odin) and the same GtkMenu builder behind the seam (platform tray.odin).
//
// Backend (spike 09, LOCKED): StatusNotifierItem via libayatana-appindicator3. A tray icon is only
// shown where a StatusNotifier host runs; where none does, the runtime surfaces TRAY_UNAVAILABLE and
// never fakes a tray or crashes (spike 09 checklist #6). The native handle stays private behind the
// webview seam; the runtime holds only the model + an id index for menu mutation.
//
// Creation is static this release: the application declares its tray in App_Config (like the main
// window, the runtime creates it — no tray.create capability is exposed to the frontend, §32). The
// frontend can inspect and mutate the existing tray (get / setTooltip / setIcon / setVisible /
// setMenu / destroy) through permission-gated reserved commands (tray_capabilities.odin). The
// model + validation + registry below are headless-testable; the native mount (tray_mount_native)
// runs only inside a live app with a display, and its on-screen render is first human-confirmed by
// the Tray Monitor reference app (ticket 14), like the in-window menubar (ticket 10).

// A tray icon source (prompt §16). Embedded assets are preferred and portable — the icon rides in
// the compiled-in archive and the generated contract records only its key, never a machine path
// (§16). A file path is a static-config convenience for a host image; it is NOT accepted from the
// frontend (the TS setIcon takes an asset key only), so a page can never point the tray at an
// arbitrary host path and thereby bypass filesystem permissions (§16/§32).
Tray_Icon :: union {
	Tray_Asset_Icon,
	Tray_File_Icon,
}

// An embedded-asset icon: `asset` is a key into the application's embedded archive (e.g.
// "/icons/tray.png"). Materialised to a temporary file for the tray's lifetime when the native tray
// is built (the SNI backend takes an icon name or a path, not in-memory bytes).
Tray_Asset_Icon :: struct {
	asset: string,
}

// A host-path icon: `path` is an absolute path to an image file, resolved directly by the backend.
// Static configuration only.
Tray_File_Icon :: struct {
	path: string,
}

// The public application-owned tray configuration (prompt §15/§16). Declared in App_Config; the
// runtime deep-clones it at create() so the caller keeps ownership of its own storage. `menu` reuses
// the ticket-10 menu model. `visible` false starts the tray hidden (SNI passive), true active.
Tray_Config :: struct {
	id:      string,
	icon:    Tray_Icon,
	tooltip: string,
	menu:    Menu,
	visible: bool,
}

// The public tray facts an inspector reads (prompt §17 sleipnir.tray.get). Carries no native handle
// (§33): identity, the current tooltip, whether it is visible, and whether the backend could
// actually show it on this desktop (false when no StatusNotifier host was found — TRAY_UNAVAILABLE).
Tray_Info :: struct {
	id:        string `json:"id"`,
	tooltip:   string `json:"tooltip"`,
	visible:   bool   `json:"visible"`,
	available: bool   `json:"available"`,
}

// The live application-owned tray. Owns deep clones of its id, icon, tooltip and menu (independent of
// the caller's config), an id index over the menu for O(1) item mutation, the native handle (nil
// until tray_mount_native builds it, and in every headless test), a tray-menu activation binding
// handed to the seam, the temp file an asset icon was materialised into (deleted on destroy), and
// two honesty flags: `unavailable` (the native mount found no SNI host) and `destroyed` (the tray
// was explicitly destroyed; further ops fail with TRAY_NOT_FOUND).
Tray :: struct {
	id:             string,
	icon:           Tray_Icon,
	tooltip:        string,
	menu:           Menu,
	menu_index:     map[string]^Menu_Item,
	visible:        bool,
	handle:         webview.Tray_Handle, // native AppIndicator holder; nil headless / before mount
	activation:     ^Menu_Activation,    // tray-menu activation binding; nil headless
	icon_temp_path: string,              // temp file an asset icon was written to; "" otherwise
	unavailable:    bool,                // native mount found no StatusNotifier host (TRAY_UNAVAILABLE)
	destroyed:      bool,                // destroy() was called; the tray is gone
}

// Supported tray icon file extensions (prompt §16 "unsupported formats fail validation"). PNG and
// SVG are the two the SNI backend renders dependably; anything else fails validation up front rather
// than silently showing nothing.
@(private)
tray_icon_extension_supported :: proc(source: string) -> bool {
	ext := strings.to_lower(filepath.ext(source), context.temp_allocator)
	return ext == ".png" || ext == ".svg"
}

// Validate a tray icon (prompt §16). An empty/missing source, an unsupported format, or a
// non-absolute file path fail clearly with INVALID_TRAY_ICON. Existence of the asset/file is checked
// later, at native mount (the archive is not present in headless builds); this is the pure,
// always-runnable shape check.
validate_tray_icon :: proc(icon: Tray_Icon) -> Maybe(Command_Error) {
	switch v in icon {
	case Tray_Asset_Icon:
		if v.asset == "" {
			return runtime_error(.INVALID_TRAY_ICON, "a tray asset icon needs a non-empty asset key")
		}
		if !tray_icon_extension_supported(v.asset) {
			return runtime_error(.INVALID_TRAY_ICON, "the tray icon format is not supported (use .png or .svg)")
		}
	case Tray_File_Icon:
		if v.path == "" {
			return runtime_error(.INVALID_TRAY_ICON, "a tray file icon needs a non-empty path")
		}
		if !filepath.is_abs(v.path) {
			return runtime_error(.INVALID_TRAY_ICON, "a tray file icon path must be absolute")
		}
		if !tray_icon_extension_supported(v.path) {
			return runtime_error(.INVALID_TRAY_ICON, "the tray icon format is not supported (use .png or .svg)")
		}
	case:
		return runtime_error(.INVALID_TRAY_ICON, "the tray config has no icon")
	}
	return nil
}

// Validate a whole tray config (prompt §15/§16). A non-empty id, a valid icon, and a well-formed
// menu are required; the first problem is returned as its structured code (INVALID_TRAY_CONFIG for
// the id, INVALID_TRAY_ICON for the icon, or the menu's own MENU_* code for a malformed tree).
validate_tray_config :: proc(config: Tray_Config) -> Maybe(Command_Error) {
	if config.id == "" {
		return runtime_error(.INVALID_TRAY_CONFIG, "a tray needs a non-empty id")
	}
	if err := validate_tray_icon(config.icon); err != nil {
		return err
	}
	if err := validate_menu(config.menu); err != nil {
		return err
	}
	return nil
}

// Install the application's tray from `config` (prompt §15). Validates, refuses a second tray
// (TRAY_ALREADY_EXISTS) and refuses during shutdown, then deep-clones the config into app-owned
// storage and indexes the menu. This stores the MODEL only; the native tray is built later by
// tray_mount_native (at run() startup) so the model is fully testable headless. Called by create()
// for the static App_Config tray. UI-thread-only.
install_tray :: proc(app: ^App, config: Tray_Config) -> Maybe(Command_Error) {
	if err := validate_tray_config(config); err != nil {
		return err
	}
	sync.mutex_lock(&app.tray_mutex)
	defer sync.mutex_unlock(&app.tray_mutex)
	if sync.atomic_load(&app.state) >= .Stopping {
		return runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down")
	}
	if app.tray != nil && !app.tray.destroyed {
		return runtime_error(.TRAY_ALREADY_EXISTS, "the application already has a tray (one per application)")
	}

	tray := new(Tray, app.allocator)
	tray.id = strings.clone(config.id, app.allocator)
	tray.icon = clone_tray_icon(config.icon, app.allocator)
	tray.tooltip = strings.clone(config.tooltip, app.allocator)
	tray.menu = clone_menu(config.menu, app.allocator)
	tray.menu_index = make(map[string]^Menu_Item, app.allocator)
	index_items(tray.menu.items, &tray.menu_index)
	tray.visible = config.visible
	app.tray = tray
	return nil
}

// Read the current tray facts (prompt §17 sleipnir.tray.get). TRAY_NOT_FOUND when there is no tray
// or it was destroyed. `available` reflects whether the native backend could show it (false after an
// unavailable native mount), so a frontend can react honestly to a host-less desktop.
get_tray :: proc(app: ^App) -> (Tray_Info, Maybe(Command_Error)) {
	sync.mutex_lock(&app.tray_mutex)
	defer sync.mutex_unlock(&app.tray_mutex)
	if app.tray == nil || app.tray.destroyed {
		return {}, runtime_error(.TRAY_NOT_FOUND, "the application has no tray")
	}
	t := app.tray
	return Tray_Info{id = t.id, tooltip = t.tooltip, visible = t.visible, available = !t.unavailable}, nil
}

// Replace the tray tooltip (prompt §17). Updates the model and, when a native tray is mounted, the
// SNI title. TRAY_NOT_FOUND with no tray; RUNTIME_SHUTTING_DOWN during shutdown.
set_tray_tooltip :: proc(app: ^App, tooltip: string) -> Maybe(Command_Error) {
	sync.mutex_lock(&app.tray_mutex)
	defer sync.mutex_unlock(&app.tray_mutex)
	if err := tray_op_guard(app); err != nil {
		return err
	}
	t := app.tray
	delete(t.tooltip, app.allocator)
	t.tooltip = strings.clone(tooltip, app.allocator)
	if t.handle != nil {
		webview.tray_set_tooltip(t.handle, t.tooltip)
	}
	return nil
}

// Replace the tray icon (prompt §16/§17). Validates the new icon, updates the model, and — when a
// native tray is mounted — re-materialises and applies it (the old temp file is removed). The
// frontend only ever supplies an asset icon (tray_capabilities.odin), so no host path crosses the
// bridge. TRAY_NOT_FOUND with no tray; INVALID_TRAY_ICON for a bad icon; RUNTIME_SHUTTING_DOWN during
// shutdown; TRAY_OPERATION_FAILED if the native icon cannot be resolved/applied.
set_tray_icon :: proc(app: ^App, icon: Tray_Icon) -> Maybe(Command_Error) {
	if err := validate_tray_icon(icon); err != nil {
		return err
	}
	sync.mutex_lock(&app.tray_mutex)
	defer sync.mutex_unlock(&app.tray_mutex)
	if err := tray_op_guard(app); err != nil {
		return err
	}
	t := app.tray
	new_icon := clone_tray_icon(icon, app.allocator)
	if t.handle != nil {
		icon_str, ok := resolve_tray_icon(app, t, new_icon)
		if !ok {
			free_tray_icon(new_icon, app.allocator)
			return runtime_error(.TRAY_OPERATION_FAILED, "the tray icon could not be applied")
		}
		webview.tray_set_icon(t.handle, icon_str)
	}
	free_tray_icon(t.icon, app.allocator)
	t.icon = new_icon
	return nil
}

// Show or hide the tray (prompt §17). Updates the model and, when mounted, the SNI status
// (active/passive). TRAY_NOT_FOUND with no tray; RUNTIME_SHUTTING_DOWN during shutdown.
set_tray_visible :: proc(app: ^App, visible: bool) -> Maybe(Command_Error) {
	sync.mutex_lock(&app.tray_mutex)
	defer sync.mutex_unlock(&app.tray_mutex)
	if err := tray_op_guard(app); err != nil {
		return err
	}
	t := app.tray
	t.visible = visible
	if t.handle != nil {
		webview.tray_set_visible(t.handle, visible)
	}
	return nil
}

// Replace the tray menu (prompt §15/§17). Validates the tree, updates the model + id index, and —
// when mounted — rebuilds the native GtkMenu behind the seam (reusing the ticket-10 builder).
// TRAY_NOT_FOUND with no tray; the menu's own MENU_* code for a malformed tree; RUNTIME_SHUTTING_DOWN
// during shutdown.
set_tray_menu :: proc(app: ^App, menu: Menu) -> Maybe(Command_Error) {
	if err := validate_menu(menu); err != nil {
		return err
	}
	sync.mutex_lock(&app.tray_mutex)
	defer sync.mutex_unlock(&app.tray_mutex)
	if err := tray_op_guard(app); err != nil {
		return err
	}
	t := app.tray
	free_items(t.menu.items, app.allocator)
	delete(t.menu.items, app.allocator)
	delete(t.menu_index)
	t.menu = clone_menu(menu, app.allocator)
	t.menu_index = make(map[string]^Menu_Item, app.allocator)
	index_items(t.menu.items, &t.menu_index)
	if t.handle != nil {
		tray_mount_menu(app, t)
	}
	return nil
}

// Destroy the tray (prompt §17). Tears down the native handle, frees the tray's Odin memory, and
// clears app.tray so a later op returns TRAY_NOT_FOUND and a late native callback finds nothing.
// TRAY_NOT_FOUND when there is no tray; RUNTIME_SHUTTING_DOWN during shutdown (the shutdown sequence
// destroys the tray itself). Idempotent against a second frontend destroy (the second is
// TRAY_NOT_FOUND).
destroy_tray :: proc(app: ^App) -> Maybe(Command_Error) {
	sync.mutex_lock(&app.tray_mutex)
	defer sync.mutex_unlock(&app.tray_mutex)
	if err := tray_op_guard(app); err != nil {
		return err
	}
	tray_teardown(app)
	return nil
}

// The shared op guard for the mutating tray ops: refuse during shutdown, then require a live tray.
// Held under app.tray_mutex by every caller.
@(private)
tray_op_guard :: proc(app: ^App) -> Maybe(Command_Error) {
	if sync.atomic_load(&app.state) >= .Stopping {
		return runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down")
	}
	if app.tray == nil || app.tray.destroyed {
		return runtime_error(.TRAY_NOT_FOUND, "the application has no tray")
	}
	return nil
}

// Build the native tray for a live application (prompt §15/§27). Called at run() startup on the UI
// thread, after the window (and thus GTK) exists. If no StatusNotifier host runs on this desktop the
// tray degrades honestly: `unavailable` is set, a clear line is logged, and NO fake tray is shown
// (spike 09 checklist #6). Otherwise it resolves the icon (materialising an embedded asset to a temp
// file), creates the indicator, mounts the menu and applies the initial visibility. A no-op when
// there is no configured tray. Failures leave `unavailable`/no handle set rather than crashing.
tray_mount_native :: proc(app: ^App) {
	sync.mutex_lock(&app.tray_mutex)
	defer sync.mutex_unlock(&app.tray_mutex)
	t := app.tray
	if t == nil || t.destroyed || t.handle != nil {
		return
	}
	if !webview.tray_available() {
		t.unavailable = true
		fmt.eprintfln("[sleipnir] tray %q not shown: no StatusNotifier host on this desktop (TRAY_UNAVAILABLE)", t.id)
		return
	}
	icon_str, icon_ok := resolve_tray_icon(app, t, t.icon)
	if !icon_ok {
		t.unavailable = true
		fmt.eprintfln("[sleipnir] tray %q not shown: its icon could not be resolved", t.id)
		return
	}
	handle := webview.tray_create(t.id, icon_str, t.tooltip)
	if handle == nil {
		t.unavailable = true
		fmt.eprintfln("[sleipnir] tray %q not shown: the native indicator could not be created", t.id)
		return
	}
	t.handle = handle
	tray_mount_menu(app, t)
	webview.tray_set_visible(handle, t.visible)
}

// (Re)build the native tray menu behind the seam, wiring every leaf's activation to the shared menu
// trampoline with source Tray_Menu (so a tray action emits sleipnir:menu:activated / "tray-menu").
// Allocates the activation binding on first mount and reuses it thereafter. Held under app.tray_mutex.
@(private)
tray_mount_menu :: proc(app: ^App, t: ^Tray) {
	if t.activation == nil {
		t.activation = new(Menu_Activation, app.allocator)
		t.activation.app = app
		t.activation.source = .Tray_Menu
		t.activation.window_id = t.id // the tray id names the menu surface in the activation event
	}
	nodes := to_seam_nodes(t.menu.items, context.temp_allocator)
	webview.tray_set_menu(t.handle, nodes, menu_activate_trampoline, t.activation)
}

// Resolve a tray icon to the concrete string the SNI backend takes (an icon name or a filesystem
// path). A file icon passes its path straight through. An asset icon is looked up in the embedded
// archive and materialised to a temp file that lives for the tray's lifetime — a new temp file
// replaces any previous one, whose file is removed. ok=false when the asset is missing from the
// archive (INVALID_TRAY_ICON territory) — a missing icon fails clearly, never a fake. Held under
// app.tray_mutex.
@(private)
resolve_tray_icon :: proc(app: ^App, t: ^Tray, icon: Tray_Icon) -> (string, bool) {
	switch v in icon {
	case Tray_File_Icon:
		return v.path, true
	case Tray_Asset_Icon:
		// The icon comes from the compiled-in asset archive. In an embedded build a window already
		// decoded it (and registered the sleipnir:// scheme); in a DEV build the WebView loads from the
		// Vite dev server so the archive was never touched — decode it now, without the scheme, so a dev
		// tray still shows its icon (0.4.0 ticket 19). Idempotent and a no-op once the archive is
		// decoded. A decode failure or an empty dev archive leaves app.assets without the icon, and the
		// lookup below fails honestly (tray reports unavailable, no fake icon).
		ensure_asset_archive(app)
		data, _, found := resolve_asset(v.asset, &app.assets)
		if !found {
			return "", false
		}
		path, ok := tray_icon_temp_path(app, t, v.asset)
		if !ok {
			return "", false
		}
		if werr := os.write_entire_file(path, data); werr != nil {
			return "", false
		}
		// The materialised file lives for the tray lifetime; remove any previous one it supersedes.
		tray_remove_icon_temp(t, app.allocator)
		t.icon_temp_path = strings.clone(path, app.allocator)
		return path, true
	}
	return "", false
}

// Compute the temp-file path an asset icon is materialised into: a per-application, per-asset name
// under the OS temp dir so two apps (or two icons) never collide. The path is temp-allocated (the
// caller clones it into app storage on success).
@(private)
tray_icon_temp_path :: proc(app: ^App, t: ^Tray, asset: string) -> (string, bool) {
	dir, derr := os.temp_dir(context.temp_allocator)
	if derr != nil {
		return "", false
	}
	base := filepath.base(asset)
	name := strings.concatenate({"sleipnir-tray-", t.id, "-", base}, context.temp_allocator)
	path, jerr := filepath.join({dir, name}, context.temp_allocator)
	if jerr != nil {
		return "", false
	}
	return path, true
}

// Remove the tray's materialised icon temp file (if any) and free the stored path. Best-effort on
// the file removal — a leftover temp file is harmless; the goal is not to accumulate them.
@(private)
tray_remove_icon_temp :: proc(t: ^Tray, allocator := context.allocator) {
	if t.icon_temp_path == "" {
		return
	}
	os.remove(t.icon_temp_path)
	delete(t.icon_temp_path, allocator)
	t.icon_temp_path = ""
}

// Destroy the native tray, free the tray's Odin memory, and clear app.tray. Shared by the frontend
// destroy op and the shutdown hook. Held under app.tray_mutex. The activation binding is freed AFTER
// the native menu is destroyed (the seam frees its own per-leaf bindings via GTK destroy-notify), so
// no late callback dereferences freed memory.
@(private)
tray_teardown :: proc(app: ^App) {
	t := app.tray
	if t == nil {
		return
	}
	if t.handle != nil {
		webview.tray_destroy(t.handle)
		t.handle = nil
	}
	free_tray(t, app.allocator)
	app.tray = nil
}

// Free a Tray's Odin memory: id, icon, tooltip, cloned menu, id index, activation binding and the
// materialised icon temp file. The native handle must already be destroyed (tray_teardown does that
// first). Mirrors free_installed_menu.
@(private)
free_tray :: proc(t: ^Tray, allocator := context.allocator) {
	if t.activation != nil {
		free(t.activation, allocator)
	}
	tray_remove_icon_temp(t, allocator)
	delete(t.id, allocator)
	free_tray_icon(t.icon, allocator)
	delete(t.tooltip, allocator)
	free_items(t.menu.items, allocator)
	delete(t.menu.items, allocator)
	delete(t.menu_index)
	free(t, allocator)
}

// Deep-clone a tray icon into `allocator` so the Tray owns its strings independently of the caller.
@(private)
clone_tray_icon :: proc(icon: Tray_Icon, allocator := context.allocator) -> Tray_Icon {
	switch v in icon {
	case Tray_Asset_Icon:
		return Tray_Asset_Icon{asset = strings.clone(v.asset, allocator)}
	case Tray_File_Icon:
		return Tray_File_Icon{path = strings.clone(v.path, allocator)}
	}
	return nil
}

// Free a cloned tray icon's owned string.
@(private)
free_tray_icon :: proc(icon: Tray_Icon, allocator := context.allocator) {
	switch v in icon {
	case Tray_Asset_Icon:
		delete(v.asset, allocator)
	case Tray_File_Icon:
		delete(v.path, allocator)
	}
}

// Free the application's tray, if any. Called from the shutdown tray hook (shutdown_tray) and from
// free_app_memory's no-run() teardown, mirroring menu_registry_free / window_registry_free. Destroys
// the native handle first, then frees Odin memory, then no-ops on a second call (app.tray is nil).
@(private)
tray_registry_free :: proc(app: ^App) {
	sync.mutex_lock(&app.tray_mutex)
	defer sync.mutex_unlock(&app.tray_mutex)
	tray_teardown(app)
}
