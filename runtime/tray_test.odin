package sleipnir

import "base:runtime"
import "core:os"
import "core:testing"
import "../archive"

// System tray model, validation and application-owned tray state (tray.odin, ticket 11). The pure,
// headless half of prompt §34 "Tray": a valid config, create, a duplicate tray, get, set
// tooltip/icon/visibility, a menu update, destroy, an op after destroy, mutation refused during
// shutdown, and the invariant that a tray does not change the lifetime policy (an Explicit_Exit app
// with a tray still does not exit on last window close). No native tray is created — app.tray.handle
// stays nil, so the ops store + index the model and skip the SNI backend, exactly like the menu and
// window-registry units. The native mount, icon materialisation and on-screen render are exercised by
// the Tray Monitor reference app (ticket 14).

// A headless App with an empty tray slot, allocating through the process heap (the same allocator
// install_tray clones against and tray_registry_free frees with). state defaults to Created, so tray
// ops are admitted until a test moves it to .Stopping.
@(private = "file")
new_tray_test_app :: proc() -> App {
	return App{allocator = runtime.default_context().allocator}
}

// A small, well-formed tray config: an asset icon, a tooltip and a one-submenu menu.
@(private = "file")
sample_tray :: proc() -> Tray_Config {
	children := make([]Menu_Item, 1, context.temp_allocator)
	children[0] = {id = "tray:quit", label = "Quit", kind = .Action, enabled = true}
	items := make([]Menu_Item, 1, context.temp_allocator)
	items[0] = {id = "tray", label = "Tray", kind = .Submenu, enabled = true, children = children}
	return Tray_Config {
		id = "main",
		icon = Tray_Asset_Icon{asset = "/icons/tray.png"},
		tooltip = "Sleipnir",
		menu = Menu{items = items},
		visible = true,
	}
}

// A valid config (asset icon, well-formed menu) passes validation; an absolute .svg file icon does too.
@(test)
tray_validate_accepts_valid_config :: proc(t: ^testing.T) {
	testing.expect(t, validate_tray_config(sample_tray()) == nil)

	file_icon := sample_tray()
	file_icon.icon = Tray_File_Icon{path = "/usr/share/icons/app.svg"}
	testing.expect(t, validate_tray_config(file_icon) == nil)
}

// An empty id fails INVALID_TRAY_CONFIG; a bad icon fails INVALID_TRAY_ICON; a malformed menu fails
// with the menu's own MENU_* code.
@(test)
tray_validate_rejects_bad_config :: proc(t: ^testing.T) {
	no_id := sample_tray()
	no_id.id = ""
	e1, is1 := validate_tray_config(no_id).?
	testing.expect(t, is1)
	testing.expect_value(t, e1.code, "INVALID_TRAY_CONFIG")

	empty_icon := sample_tray()
	empty_icon.icon = Tray_Asset_Icon{asset = ""}
	e2, is2 := validate_tray_config(empty_icon).?
	testing.expect(t, is2)
	testing.expect_value(t, e2.code, "INVALID_TRAY_ICON")

	bad_format := sample_tray()
	bad_format.icon = Tray_Asset_Icon{asset = "/icons/tray.ico"}
	e3, is3 := validate_tray_config(bad_format).?
	testing.expect(t, is3)
	testing.expect_value(t, e3.code, "INVALID_TRAY_ICON")

	relative_path := sample_tray()
	relative_path.icon = Tray_File_Icon{path = "icons/tray.png"}
	e4, is4 := validate_tray_config(relative_path).?
	testing.expect(t, is4)
	testing.expect_value(t, e4.code, "INVALID_TRAY_ICON")

	bad_menu := sample_tray()
	bad_menu.menu = Menu{items = {{label = "no id", kind = .Action}}}
	e5, is5 := validate_tray_config(bad_menu).?
	testing.expect(t, is5)
	testing.expect_value(t, e5.code, "INVALID_MENU")
}

// install_tray stores + indexes a valid tray; a second install is TRAY_ALREADY_EXISTS.
@(test)
tray_install_and_duplicate :: proc(t: ^testing.T) {
	app := new_tray_test_app()
	defer tray_registry_free(&app)

	testing.expect(t, install_tray(&app, sample_tray()) == nil)
	testing.expect(t, app.tray != nil)
	testing.expect_value(t, app.tray.id, "main")
	testing.expect_value(t, app.tray.tooltip, "Sleipnir")
	testing.expect_value(t, app.tray.visible, true)
	// The menu is indexed (tray, tray:quit).
	testing.expect_value(t, len(app.tray.menu_index), 2)
	_, has_quit := app.tray.menu_index["tray:quit"]
	testing.expect(t, has_quit)

	edup, is_dup := install_tray(&app, sample_tray()).?
	testing.expect(t, is_dup)
	testing.expect_value(t, edup.code, "TRAY_ALREADY_EXISTS")
}

// get_tray returns the facts; with no tray it is TRAY_NOT_FOUND.
@(test)
tray_get :: proc(t: ^testing.T) {
	app := new_tray_test_app()
	defer tray_registry_free(&app)

	_, none_err := get_tray(&app)
	_, is_err := none_err.?
	testing.expect(t, is_err)

	install_tray(&app, sample_tray())
	info, err := get_tray(&app)
	testing.expect(t, err == nil)
	testing.expect_value(t, info.id, "main")
	testing.expect_value(t, info.tooltip, "Sleipnir")
	testing.expect_value(t, info.visible, true)
	testing.expect_value(t, info.available, true) // no unavailable mount happened headless
}

// setTooltip / setIcon / setVisible / setMenu update the stored model in place.
@(test)
tray_set_updates_state :: proc(t: ^testing.T) {
	app := new_tray_test_app()
	defer tray_registry_free(&app)
	install_tray(&app, sample_tray())

	testing.expect(t, set_tray_tooltip(&app, "Renamed") == nil)
	testing.expect_value(t, app.tray.tooltip, "Renamed")

	testing.expect(t, set_tray_visible(&app, false) == nil)
	testing.expect_value(t, app.tray.visible, false)

	testing.expect(t, set_tray_icon(&app, Tray_Asset_Icon{asset = "/icons/other.svg"}) == nil)
	asset, is_asset := app.tray.icon.(Tray_Asset_Icon)
	testing.expect(t, is_asset)
	testing.expect_value(t, asset.asset, "/icons/other.svg")

	new_menu := Menu{items = {{id = "only", label = "Only", kind = .Action}}}
	testing.expect(t, set_tray_menu(&app, new_menu) == nil)
	testing.expect_value(t, len(app.tray.menu_index), 1)
	_, has_only := app.tray.menu_index["only"]
	testing.expect(t, has_only)
}

// setIcon rejects a malformed icon with INVALID_TRAY_ICON and leaves the stored icon untouched.
@(test)
tray_set_icon_rejects_bad :: proc(t: ^testing.T) {
	app := new_tray_test_app()
	defer tray_registry_free(&app)
	install_tray(&app, sample_tray())

	e, is_err := set_tray_icon(&app, Tray_Asset_Icon{asset = "/icons/tray.bmp"}).?
	testing.expect(t, is_err)
	testing.expect_value(t, e.code, "INVALID_TRAY_ICON")
	asset, _ := app.tray.icon.(Tray_Asset_Icon)
	testing.expect_value(t, asset.asset, "/icons/tray.png") // unchanged
}

// A tray asset icon resolves from the decoded asset archive and is MATERIALISED to a real file whose
// bytes match the archived asset (0.4.0 ticket 19). This is the resolution the dev-mode fix makes
// possible: once ensure_asset_archive has decoded the compiled-in bytes into app.assets — which now
// happens in dev builds too, not only when the sleipnir:// scheme is registered — resolve_tray_icon
// finds the icon and writes it out for the SNI backend. A missing asset fails cleanly (ok=false), so a
// dev build with no such asset degrades honestly rather than showing a fake icon. The on-screen pixels
// stay HITL (Tray Monitor, ticket 14); this locks the resolve + materialise contract headlessly.
@(test)
tray_asset_icon_materialises_from_archive :: proc(t: ^testing.T) {
	app := new_tray_test_app()
	defer tray_registry_free(&app)

	// Stand in for the compiled-in archive the dev fix decodes: a one-asset .slpassets blob holding
	// the tray icon. Marking assets_decoded makes ensure_asset_archive a no-op, so the test does not
	// depend on this build's own generated.ARCHIVE.
	icon_bytes := []u8{0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a}
	inputs := []archive.Pack_Input{{path = "/icons/tray.png", content_type = "image/png", data = icon_bytes}}
	blob, _, eerr := archive.encode(inputs, context.temp_allocator)
	testing.expect_value(t, eerr, archive.Encode_Error.None)
	arc, derr := archive.decode(blob, app.allocator)
	testing.expect_value(t, derr, archive.Decode_Error.None)
	app.assets = arc
	app.assets_decoded = true
	defer archive.free_archive(&app.assets, app.allocator)

	install_tray(&app, sample_tray()) // icon = Tray_Asset_Icon{"/icons/tray.png"}

	path, ok := resolve_tray_icon(&app, app.tray, app.tray.icon)
	testing.expect(t, ok)
	testing.expect(t, path != "")
	testing.expect(t, os.exists(path)) // materialised to a real file for the SNI backend
	written, _ := os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, string(written), string(icon_bytes)) // exact archived bytes

	// An asset that is not in the archive fails cleanly — honest degradation, no fake icon.
	_, missing_ok := resolve_tray_icon(&app, app.tray, Tray_Asset_Icon{asset = "/icons/missing.png"})
	testing.expect(t, !missing_ok)
}

// ensure_asset_archive is idempotent: once the archive is decoded it is a no-op and never re-decodes
// (which would leak the first archive). The dev fix and the embedded path share this guard.
@(test)
ensure_asset_archive_is_idempotent :: proc(t: ^testing.T) {
	app := new_tray_test_app()
	app.assets_decoded = true // pretend a prior decode already ran
	testing.expect_value(t, ensure_asset_archive(&app), Error.None)
	testing.expect(t, app.assets_decoded)
}

// An op on an app with no tray is TRAY_NOT_FOUND.
@(test)
tray_op_without_tray :: proc(t: ^testing.T) {
	app := new_tray_test_app()
	defer tray_registry_free(&app)

	e, is_err := set_tray_tooltip(&app, "x").?
	testing.expect(t, is_err)
	testing.expect_value(t, e.code, "TRAY_NOT_FOUND")
}

// destroy_tray removes the tray; a following get and any op are TRAY_NOT_FOUND (callback/op after
// destroy is ignored, prompt §34).
@(test)
tray_destroy :: proc(t: ^testing.T) {
	app := new_tray_test_app()
	defer tray_registry_free(&app)
	install_tray(&app, sample_tray())

	testing.expect(t, destroy_tray(&app) == nil)
	testing.expect(t, app.tray == nil)

	_, gone_err := get_tray(&app)
	_, is_gone := gone_err.?
	testing.expect(t, is_gone)

	e, is_err := set_tray_visible(&app, true).?
	testing.expect(t, is_err)
	testing.expect_value(t, e.code, "TRAY_NOT_FOUND")
}

// Tray mutation during shutdown fails (prompt §15/§17): once the app is >= Stopping, install and the
// setters return RUNTIME_SHUTTING_DOWN.
@(test)
tray_mutation_denied_during_shutdown :: proc(t: ^testing.T) {
	app := new_tray_test_app()
	defer tray_registry_free(&app)
	install_tray(&app, sample_tray())

	app.state = .Stopping
	ei, is_i := install_tray(&app, sample_tray()).?
	testing.expect(t, is_i)
	testing.expect_value(t, ei.code, "RUNTIME_SHUTTING_DOWN")

	es, is_s := set_tray_tooltip(&app, "x").?
	testing.expect(t, is_s)
	testing.expect_value(t, es.code, "RUNTIME_SHUTTING_DOWN")
}

// A tray does not change the lifetime policy (prompt §15): an Explicit_Exit app with a tray still
// does not exit when its last window closes, and a default-policy app with a tray still does. The
// tray never touches the exit decision.
@(test)
tray_does_not_change_lifetime :: proc(t: ^testing.T) {
	app := new_tray_test_app()
	defer tray_registry_free(&app)
	app.config.lifetime = .Explicit_Exit
	install_tray(&app, sample_tray())
	testing.expect_value(t, exits_on_last_window_close(&app), false)

	app.config.lifetime = .Exit_On_Last_Window_Close
	testing.expect_value(t, exits_on_last_window_close(&app), true)
}
