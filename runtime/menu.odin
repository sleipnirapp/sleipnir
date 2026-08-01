package sleipnir

import "core:strings"
import "core:sync"
import webview "../platform/webview"

// Native menu model, validation and per-window menu state (0.4.0 ticket 10, prompt §12/§13/§14).
//
// A menu is declared as DATA — a tree of Menu_Item — never as arbitrary platform callbacks
// (prompt §12: "no arbitrary callback pointers in public configuration"). A menu action carries
// only its id; activating it emits a typed sleipnir:menu:activated event (menu_events.odin), and
// the application decides what to do — an action can never invoke an arbitrary Odin procedure
// (prompt §14/§32). Platform handles stay private behind the webview seam (menu.odin there); the
// runtime holds only the model + an id index, never a GTK type (prompt §12 "platform handles
// remain private").
//
// The one dependable menu SURFACE on Linux is the in-window GtkMenuBar packed above a window's
// WebView (spike 09 checklist #7). Both menu operations mount such a menubar, differing only in
// which window hosts it and the event source they report:
//
//	setApplicationMenu(menu)      -> the main window's menubar; source "application-menu"
//	setWindowMenu(windowId, menu) -> that window's menubar;     source "window-menu"
//
// A global/shell application-menu bar (the macOS-style GMenu app-menu) is deliberately NOT built:
// GNOME removed it and it renders inconsistently (research/spike 09 locked it out of scope for
// this ticket). The tray menu (source "tray-menu") is ticket 11, which reuses this exact model and
// the shared GtkMenu builder behind the seam.
//
// Native lifetime is correct-by-construction: the seam owns every GTK widget it builds, and the
// menubar is a CHILD of its window, so the window's own destruction tears the menu down. The
// runtime never destroys a native menu — it frees only its own Odin memory (the cloned model, the
// index and a stable per-menu activation binding). Re-installing a window's menu just calls the
// seam again, which swaps the menubar in place (menu.odin there).

// The kinds of menu item supported reliably on Linux (prompt §12). Action fires an activation;
// Separator is a non-interactive divider (may be anonymous); Checkbox carries a toggled state;
// Submenu nests further items. The enum is the whole supported set — no universal desktop menu
// abstraction (prompt §12 "Do not attempt to create a universal desktop menu abstraction").
Menu_Item_Kind :: enum {
	Action,
	Separator,
	Checkbox,
	Submenu,
}

// A single menu item (prompt §12). id is required for every kind except Separator, which may be
// anonymous. children is non-empty only for Submenu. accelerator is an optional "Ctrl+O"-style
// shortcut, validated by validate_menu. No callback pointer lives here — activation is delivered
// as a typed event keyed by id.
Menu_Item :: struct {
	id:          string         `json:"id"`,
	label:       string         `json:"label"`,
	kind:        Menu_Item_Kind `json:"-"`,
	enabled:     bool           `json:"enabled"`,
	checked:     bool           `json:"checked"`,
	accelerator: string         `json:"accelerator"`,
	children:    []Menu_Item    `json:"children"`,
}

// A whole menu: an ordered list of top-level items (prompt §12). For an in-window menubar the
// top-level items are the bar entries (typically Submenus like "File").
Menu :: struct {
	items: []Menu_Item `json:"items"`,
}

// Which surface a menu activation came from (prompt §13 MenuActivatedEvent.source). The wire
// spelling is fixed by menu_source_string; "tray-menu" is produced by ticket 11.
Menu_Source :: enum {
	Application_Menu,
	Window_Menu,
	Tray_Menu,
}

// The wire string for a menu source (the MenuActivatedEvent.source values, prompt §13). A plain
// switch — the set is tiny and the strings are a stable contract, so they are spelled once here.
menu_source_string :: proc(s: Menu_Source) -> string {
	switch s {
	case .Application_Menu:
		return "application-menu"
	case .Window_Menu:
		return "window-menu"
	case .Tray_Menu:
		return "tray-menu"
	}
	return "application-menu"
}

// The wire string for a menu-item kind (the MenuItem.kind values, prompt §13). Matches the TS
// "action" | "separator" | "checkbox" | "submenu" union.
menu_kind_string :: proc(k: Menu_Item_Kind) -> string {
	switch k {
	case .Action:
		return "action"
	case .Separator:
		return "separator"
	case .Checkbox:
		return "checkbox"
	case .Submenu:
		return "submenu"
	}
	return "action"
}

// A live menu mounted on one window (its in-window menubar). Owns a deep clone of the model so
// TypeScript state updates (setItemEnabled/Checked/Label) persist across rebuilds, plus an id
// index for O(1) mutation and lookup, and a stable activation binding handed to the seam on every
// (re)build (nil in headless builds and tests, where no window is opened). Keyed in app.menus by
// its window_id.
Installed_Menu :: struct {
	source:     Menu_Source, // how it was set — carried into every activation event from this menu
	window_id:  string, // the window whose menubar this is ("main" for the application menu)
	root:       Menu, // app-owned deep clone; setItem* mutate this in place
	index:      map[string]^Menu_Item, // id -> item within root; excludes anonymous separators
	activation: ^Menu_Activation, // app-owned; the seam hands it back on each item click. nil when headless
}

// Validate a menu tree (prompt §12 requirements). Returns nil on success or a structured
// Command_Error naming the first problem:
//
//   - a non-Separator item with an empty id, or a Submenu with no children, or a
//     non-Submenu carrying children -> INVALID_MENU (the tree is not well-formed);
//   - a repeated non-empty id anywhere in the tree -> DUPLICATE_MENU_ITEM;
//   - a malformed accelerator -> UNSUPPORTED_ACCELERATOR (fail clearly, prompt §12).
//
// Separators may be anonymous (empty id) and are excluded from the uniqueness check. The `seen`
// set is temp-allocated so the whole recursive walk shares one allocation.
validate_menu :: proc(menu: Menu) -> Maybe(Command_Error) {
	seen := make(map[string]bool, 0, context.temp_allocator)
	return validate_items(menu.items, &seen)
}

// Recursive worker for validate_menu. Walks `items` depth-first, threading the shared id set.
@(private)
validate_items :: proc(items: []Menu_Item, seen: ^map[string]bool) -> Maybe(Command_Error) {
	for item in items {
		if item.kind == .Separator {
			// A separator is a non-interactive divider: it may be anonymous and never nests.
			if len(item.children) > 0 {
				return runtime_error(.INVALID_MENU, "a separator cannot have children")
			}
			continue
		}
		if item.id == "" {
			return runtime_error(.INVALID_MENU, "every non-separator menu item needs a non-empty id")
		}
		if item.id in seen {
			return runtime_error(.DUPLICATE_MENU_ITEM, "menu item ids must be unique within a menu")
		}
		seen[item.id] = true
		if item.accelerator != "" && !accelerator_valid(item.accelerator) {
			return runtime_error(.UNSUPPORTED_ACCELERATOR, "menu accelerator is not a supported Modifier+Key form")
		}
		if item.kind == .Submenu {
			if len(item.children) == 0 {
				return runtime_error(.INVALID_MENU, "a submenu must have at least one child item")
			}
			if err := validate_items(item.children, seen); err != nil {
				return err
			}
		} else if len(item.children) > 0 {
			return runtime_error(.INVALID_MENU, "only a submenu may have children")
		}
	}
	return nil
}

// Whether an accelerator string is a supported "Modifier+…+Key" form (e.g. "Ctrl+O",
// "Ctrl+Shift+Q", "F5"). Deterministic and platform-neutral: the last token is the key and must be
// non-empty; every earlier token must be a recognised modifier. An unrecognised modifier or an
// empty token fails, so a malformed accelerator is caught at validation rather than silently
// dropped on the platform (prompt §12 "unsupported accelerators fail clearly").
@(private)
accelerator_valid :: proc(accel: string) -> bool {
	parts := strings.split(accel, "+", context.temp_allocator)
	if len(parts) == 0 {
		return false
	}
	for part, i in parts {
		if part == "" {
			return false
		}
		is_key := i == len(parts) - 1
		if !is_key && !is_modifier(part) {
			return false
		}
	}
	return true
}

// Whether `token` is a recognised accelerator modifier. The cross-platform set Sleipnir accepts;
// the Linux adapter maps these onto GDK modifiers when it wires the accelerator.
@(private)
is_modifier :: proc(token: string) -> bool {
	switch token {
	case "Ctrl", "Control", "Shift", "Alt", "Super", "Meta", "Cmd", "Command":
		return true
	}
	return false
}

// Resolve the native WebView handle of window `id`: ok=false when no such window is registered,
// ok=true with a possibly-nil view (a headless window record has none). Menu operations use this to
// find the window that hosts a menubar; a nil view means "store the model, skip the native mount",
// which is exactly what the headless unit tests exercise.
@(private)
window_view :: proc(app: ^App, id: string) -> (webview.Instance, bool) {
	win, found := window_lookup(app, id)
	if !found {
		return nil, false
	}
	return win.view, true
}

// Install (or replace) the menu mounted on window `window_id`, with the given source. Validates the
// tree, refuses during shutdown, deep-clones the model into app-owned storage, rebuilds the id
// index, and — when a native window backs it — (re)builds the in-window menubar through the seam.
// Replacing a window's menu frees the previous clone first; the seam swaps the native menubar in
// place, so there is exactly one menubar per window and nothing leaks. Returns a structured
// Command_Error on any failure; the stored state is only replaced once validation and the native
// build succeed. UI-thread-only when a native window is involved (it drives the GTK seam).
install_menu :: proc(app: ^App, window_id: string, source: Menu_Source, menu: Menu) -> Maybe(Command_Error) {
	if err := validate_menu(menu); err != nil {
		return err
	}
	sync.mutex_lock(&app.menu_mutex)
	defer sync.mutex_unlock(&app.menu_mutex)
	if sync.atomic_load(&app.state) >= .Stopping {
		return runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down")
	}

	// Resolve the hosting window up front so a missing target fails before any state is replaced.
	// A headless app (no window opened) has a nil view: the menu is still stored and indexed —
	// only the native mount is skipped — so the model logic is fully testable.
	view, view_ok := window_view(app, window_id)
	if !view_ok {
		return runtime_error(.MENU_OPERATION_FAILED, "no window with this id can host a menu")
	}

	installed := new(Installed_Menu, app.allocator)
	installed.source = source
	installed.window_id = strings.clone(window_id, app.allocator)
	installed.root = clone_menu(menu, app.allocator)
	installed.index = make(map[string]^Menu_Item, app.allocator)
	index_items(installed.root.items, &installed.index)

	if view != nil {
		installed.activation = new(Menu_Activation, app.allocator)
		installed.activation.app = app
		installed.activation.source = source
		installed.activation.window_id = installed.window_id
		if !mount_native(app, installed) {
			free_installed_menu(installed, app.allocator)
			return runtime_error(.MENU_OPERATION_FAILED, "the native menu could not be built")
		}
	}

	// Replace any existing menu on this window. Remove the old map entry FIRST — its key aliases
	// prev.window_id, which free_installed_menu frees — then free prev, then insert the new record.
	// Freeing prev before removing the entry would leave the map keyed by freed memory.
	if prev, had := app.menus[installed.window_id]; had {
		delete_key(&app.menus, installed.window_id)
		free_installed_menu(prev, app.allocator)
	}
	app.menus[installed.window_id] = installed
	return nil
}

// The field a set_menu_item call touches. The three TypeScript setters (setItemEnabled/Checked/
// Label) share one runtime path because they differ only in this.
Menu_Item_Field :: enum {
	Enabled,
	Checked,
	Label,
}

// Set the enabled / checked state or label of the item with id `item_id`, wherever it appears
// across the installed menus, then rebuild the affected menus so the change shows. Returns
// MENU_NOT_FOUND when no menu is installed at all, MENU_ITEM_NOT_FOUND when the id matches no item,
// or RUNTIME_SHUTTING_DOWN during shutdown (prompt §14 "menu mutation during shutdown fails").
set_menu_item :: proc(app: ^App, item_id: string, field: Menu_Item_Field, flag: bool, label: string) -> Maybe(Command_Error) {
	sync.mutex_lock(&app.menu_mutex)
	defer sync.mutex_unlock(&app.menu_mutex)
	if sync.atomic_load(&app.state) >= .Stopping {
		return runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down")
	}
	if len(app.menus) == 0 {
		return runtime_error(.MENU_NOT_FOUND, "no menu is installed")
	}
	found := false
	for _, installed in app.menus {
		item, ok := installed.index[item_id]
		if !ok {
			continue
		}
		found = true
		switch field {
		case .Enabled:
			item.enabled = flag
		case .Checked:
			item.checked = flag
		case .Label:
			delete(item.label, app.allocator)
			item.label = strings.clone(label, app.allocator)
		}
		// Rebuild this menu's native menubar so the mutation is visible. Rebuild-on-change keeps
		// the model the single source of truth and avoids per-item native-handle bookkeeping
		// (prompt §13 "avoid unsafe dynamic replacement"). A headless menu (no activation) just
		// keeps its updated model.
		if installed.activation != nil {
			mount_native(app, installed)
		}
	}
	if !found {
		return runtime_error(.MENU_ITEM_NOT_FOUND, "no menu item with this id is installed")
	}
	return nil
}

// (Re)build the in-window menubar for `installed` through the webview seam, wiring every leaf's
// activation to menu_activate_trampoline so a click emits sleipnir:menu:activated. The seam swaps
// the window's menubar in place and owns every GTK widget (the menubar is a child of the window),
// so this is safe to call on both the initial install and every setItem* rebuild. Returns false
// when the window cannot host a native menu. Only called when a native window backs the menu.
@(private)
mount_native :: proc(app: ^App, installed: ^Installed_Menu) -> bool {
	view, ok := window_view(app, installed.window_id)
	if !ok || view == nil {
		return false
	}
	nodes := to_seam_nodes(installed.root.items, context.temp_allocator)
	return webview.set_window_menu(view, nodes, menu_activate_trampoline, installed.activation)
}

// Convert the runtime menu model into the seam's plain node tree (webview.Menu_Node), which carries
// no runtime type across the platform boundary. Allocated in `allocator` (a temp allocator at the
// call sites), since the seam copies what it needs while building the GTK widgets.
@(private)
to_seam_nodes :: proc(items: []Menu_Item, allocator := context.allocator) -> []webview.Menu_Node {
	nodes := make([]webview.Menu_Node, len(items), allocator)
	for item, i in items {
		nodes[i] = webview.Menu_Node {
			id       = item.id,
			label    = item.label,
			kind     = webview.Menu_Kind(item.kind),
			enabled  = item.enabled,
			checked  = item.checked,
			children = to_seam_nodes(item.children, allocator),
		}
	}
	return nodes
}

// Deep-clone a menu into `allocator`, so the stored Installed_Menu owns its strings and slices
// independently of the caller's request buffer. free_installed_menu frees the mirror image.
@(private)
clone_menu :: proc(menu: Menu, allocator := context.allocator) -> Menu {
	return Menu{items = clone_items(menu.items, allocator)}
}

@(private)
clone_items :: proc(items: []Menu_Item, allocator := context.allocator) -> []Menu_Item {
	out := make([]Menu_Item, len(items), allocator)
	for item, i in items {
		out[i] = Menu_Item {
			id          = strings.clone(item.id, allocator),
			label       = strings.clone(item.label, allocator),
			kind        = item.kind,
			enabled     = item.enabled,
			checked     = item.checked,
			accelerator = strings.clone(item.accelerator, allocator),
			children    = clone_items(item.children, allocator),
		}
	}
	return out
}

// Index every non-separator item (recursively) by id into `index`, so setItem* is O(1) and item
// lookups never re-walk the tree. Pointers reference the cloned slice, which install_menu never
// reallocates, so they stay valid for the Installed_Menu's lifetime.
@(private)
index_items :: proc(items: []Menu_Item, index: ^map[string]^Menu_Item) {
	for i in 0 ..< len(items) {
		item := &items[i]
		if item.kind != .Separator && item.id != "" {
			index[item.id] = item
		}
		index_items(item.children, index)
	}
}

// Free an Installed_Menu's Odin memory: the cloned model, the id index, the activation binding, the
// window-id string and the record itself, all with the app allocator install_menu cloned against.
// The native menubar is NOT touched here — it is a child of its window and is destroyed with the
// window (or swapped by the seam on re-install), so freeing it here would double-free.
@(private)
free_installed_menu :: proc(installed: ^Installed_Menu, allocator := context.allocator) {
	if installed.activation != nil {
		free(installed.activation, allocator)
	}
	free_items(installed.root.items, allocator)
	delete(installed.root.items, allocator)
	delete(installed.index)
	delete(installed.window_id, allocator)
	free(installed, allocator)
}

@(private)
free_items :: proc(items: []Menu_Item, allocator := context.allocator) {
	for item in items {
		delete(item.id, allocator)
		delete(item.label, allocator)
		delete(item.accelerator, allocator)
		free_items(item.children, allocator)
		delete(item.children, allocator)
	}
}

// Free every installed menu record and the app.menus map. Called from the shutdown sequence's menu
// hook and from free_app_memory's no-run() teardown, mirroring window_registry_free. Native menubar
// widgets are freed by their windows' destruction, not here.
@(private)
menu_registry_free :: proc(app: ^App) {
	for _, installed in app.menus {
		free_installed_menu(installed, app.allocator)
	}
	delete(app.menus)
	app.menus = nil
}
