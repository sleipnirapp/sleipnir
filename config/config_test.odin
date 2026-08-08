package config

import "core:os"
import "core:path/filepath"
import "core:testing"

// Tests for the sleipnir.json loader. They drive `load_bytes` with in-memory
// JSON and a fixed base directory, so validation and relative-path resolution are
// exercised without any filesystem access (deterministic, no fixtures). One case
// hits `load` on a missing path to cover the read-failure branch. The config
// package has no native dependency, so `odin test config` needs no link flags.

VALID_CONFIG :: `{
  "productName": "Sleipnir Hello",
  "identifier": "dev.sleipnir.hello",
  "version": "0.1.0",
  "build": {
    "beforeDevCommand": "npm --prefix frontend run dev",
    "beforeBuildCommand": "npm --prefix frontend run build",
    "devUrl": "http://localhost:5173",
    "frontendDist": "./frontend/dist",
    "odinEntry": "./examples/hello"
  },
  "window": { "title": "Hi", "width": 1000, "height": 700, "resizable": false }
}`

@(test)
valid_config_loads_and_resolves_paths :: proc(t: ^testing.T) {
	c, e := load_bytes(transmute([]u8)string(VALID_CONFIG), "/project", "test.json")
	defer config_destroy(&c)

	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.product_name, "Sleipnir Hello")
	testing.expect_value(t, c.identifier, "dev.sleipnir.hello")
	testing.expect_value(t, c.version, "0.1.0")

	testing.expect_value(t, c.build.before_dev_command, "npm --prefix frontend run dev")
	testing.expect_value(t, c.build.before_build_command, "npm --prefix frontend run build")
	testing.expect_value(t, c.build.dev_url, "http://localhost:5173")

	// Relative build paths resolve against the config file's directory.
	testing.expect_value(t, c.build.frontend_dist, "/project/frontend/dist")
	testing.expect_value(t, c.build.odin_entry, "/project/examples/hello")
	// outputDir omitted -> default, still resolved from base_dir.
	testing.expect_value(t, c.build.output_dir, "/project/build")

	testing.expect_value(t, c.window.title, "Hi")
	testing.expect_value(t, c.window.width, 1000)
	testing.expect_value(t, c.window.height, 700)
	testing.expect_value(t, c.window.resizable, false)
}

@(test)
absolute_paths_are_kept_as_is :: proc(t: ^testing.T) {
	src := `{
	  "productName": "P", "identifier": "id",
	  "build": { "devUrl": "u", "frontendDist": "/abs/dist", "odinEntry": "./app" }
	}`
	c, e := load_bytes(transmute([]u8)src, "/project", "test.json")
	defer config_destroy(&c)

	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.build.frontend_dist, "/abs/dist")
	testing.expect_value(t, c.build.odin_entry, "/project/app")
}

@(test)
window_defaults_when_omitted :: proc(t: ^testing.T) {
	src := `{
	  "productName": "MyApp", "identifier": "id",
	  "build": { "devUrl": "u", "frontendDist": "d", "odinEntry": "e" }
	}`
	c, e := load_bytes(transmute([]u8)src, "/project", "test.json")
	defer config_destroy(&c)

	testing.expect_value(t, e.kind, Error_Kind.None)
	// title defaults to productName; geometry to the documented defaults.
	testing.expect_value(t, c.window.title, "MyApp")
	testing.expect_value(t, c.window.width, DEFAULT_WIDTH)
	testing.expect_value(t, c.window.height, DEFAULT_HEIGHT)
	testing.expect_value(t, c.window.resizable, true)
}

@(test)
invalid_json_fails :: proc(t: ^testing.T) {
	c, e := load_bytes(transmute([]u8)string("{ this is not json"), "/project", "broken.json")
	defer config_destroy(&c)
	defer delete(e.path)

	testing.expect_value(t, e.kind, Error_Kind.Invalid_Json)
	testing.expect_value(t, e.path, "broken.json")
}

@(test)
missing_required_field_reports_path :: proc(t: ^testing.T) {
	// build.devUrl is required and absent here.
	src := `{
	  "productName": "P", "identifier": "id",
	  "build": { "frontendDist": "d", "odinEntry": "e" }
	}`
	c, e := load_bytes(transmute([]u8)src, "/project", "test.json")
	defer config_destroy(&c)
	defer delete(e.path)

	testing.expect_value(t, e.kind, Error_Kind.Missing_Field)
	testing.expect_value(t, e.path, "build.devUrl")
}

@(test)
missing_top_level_field_reports_path :: proc(t: ^testing.T) {
	src := `{ "productName": "P", "build": { "devUrl": "u", "frontendDist": "d", "odinEntry": "e" } }`
	c, e := load_bytes(transmute([]u8)src, "/project", "test.json")
	defer config_destroy(&c)
	defer delete(e.path)

	testing.expect_value(t, e.kind, Error_Kind.Missing_Field)
	testing.expect_value(t, e.path, "identifier")
}

@(test)
wrong_field_type_reports_path :: proc(t: ^testing.T) {
	// window.width must be a number.
	src := `{
	  "productName": "P", "identifier": "id",
	  "build": { "devUrl": "u", "frontendDist": "d", "odinEntry": "e" },
	  "window": { "width": "wide" }
	}`
	c, e := load_bytes(transmute([]u8)src, "/project", "test.json")
	defer config_destroy(&c)
	defer delete(e.path)

	testing.expect_value(t, e.kind, Error_Kind.Wrong_Type)
	testing.expect_value(t, e.path, "window.width")
}

@(test)
unknown_field_is_surfaced :: proc(t: ^testing.T) {
	src := `{
	  "productName": "P", "identifier": "id",
	  "build": { "devUrl": "u", "frontendDist": "d", "odinEntry": "e", "bogus": 1 }
	}`
	c, e := load_bytes(transmute([]u8)src, "/project", "test.json")
	defer config_destroy(&c)
	defer delete(e.path)

	testing.expect_value(t, e.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e.path, "build.bogus")
}

@(test)
missing_file_fails_to_read :: proc(t: ^testing.T) {
	c, e := load("/no/such/sleipnir.json")
	defer config_destroy(&c)
	defer delete(e.path)

	testing.expect_value(t, e.kind, Error_Kind.Read_Failed)
	testing.expect_value(t, e.path, "/no/such/sleipnir.json")
}

// Regression: `load` on a real on-disk file must succeed and resolve relative
// paths against the file's own directory. The load_bytes tests never exercise
// `load`'s own body, where base_dir comes from filepath.dir — an interior slice
// of config_path that must not be freed (freeing it corrupts the caller's path
// string). This test drives that success path end to end so the double-free can
// never come back.
@(test)
load_from_real_file_resolves_from_its_dir :: proc(t: ^testing.T) {
	tmp_base, tb_err := os.temp_directory(context.temp_allocator)
	if tb_err != nil {
		tmp_base = "/tmp"
	}
	dir, mk_err := os.make_directory_temp(tmp_base, "slpcfg", context.temp_allocator)
	if !testing.expect(t, mk_err == nil, "could not create temp dir") {
		return
	}
	defer os.remove_all(dir)

	config_path, _ := filepath.join({dir, "sleipnir.json"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(config_path, VALID_CONFIG) == nil, "could not write temp config") {
		return
	}

	c, e := load(config_path)
	defer config_destroy(&c)

	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.product_name, "Sleipnir Hello")

	// Paths resolved against the config file's directory, and — crucially — the
	// returned strings are intact (a corrupted config_path would garble these).
	expected_dist, _ := filepath.join({dir, "frontend/dist"}, context.temp_allocator)
	expected_entry, _ := filepath.join({dir, "examples/hello"}, context.temp_allocator)
	expected_out, _ := filepath.join({dir, "build"}, context.temp_allocator)
	testing.expect_value(t, c.build.frontend_dist, expected_dist)
	testing.expect_value(t, c.build.odin_entry, expected_entry)
	testing.expect_value(t, c.build.output_dir, expected_out)
}

// --- capabilities + linkLibraries schema (X1 + X3) ----------------------------

CAPS_CONFIG :: `{
  "productName": "Notes",
  "identifier": "dev.sleipnir.notes",
  "build": {
    "devUrl": "http://localhost:5173",
    "frontendDist": "./frontend/dist",
    "odinEntry": "./examples/notes",
    "linkLibraries": ["gtk+-3.0", "sqlite3"]
  },
  "capabilities": {
    "dialog": { "open": true, "save": true, "message": true, "confirm": true },
    "clipboard": { "writeText": true },
    "filesystem": { "read": ["$USER_SELECTED"], "write": ["$USER_SELECTED"] }
  }
}`

@(test)
capabilities_and_link_libraries_load :: proc(t: ^testing.T) {
	c, e := load_bytes(transmute([]u8)string(CAPS_CONFIG), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)

	testing.expect_value(t, len(c.build.link_libraries), 2)
	testing.expect_value(t, c.build.link_libraries[0], "gtk+-3.0")
	testing.expect_value(t, c.build.link_libraries[1], "sqlite3")

	testing.expect_value(t, c.capabilities.dialog_open, true)
	testing.expect_value(t, c.capabilities.dialog_save, true)
	testing.expect_value(t, c.capabilities.dialog_message, true)
	testing.expect_value(t, c.capabilities.dialog_confirm, true)
	testing.expect_value(t, c.capabilities.clipboard_read, false)
	testing.expect_value(t, c.capabilities.clipboard_write, true)
	testing.expect_value(t, len(c.capabilities.fs_read), 1)
	testing.expect_value(t, c.capabilities.fs_read[0], "$USER_SELECTED")
	testing.expect_value(t, len(c.capabilities.fs_write), 1)
}

@(test)
absent_capabilities_deny_all :: proc(t: ^testing.T) {
	c, e := load_bytes(transmute([]u8)string(VALID_CONFIG), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.capabilities.dialog_open, false)
	testing.expect_value(t, c.capabilities.dialog_message, false)
	testing.expect_value(t, c.capabilities.dialog_confirm, false)
	testing.expect_value(t, len(c.capabilities.fs_read), 0)
	testing.expect_value(t, len(c.build.link_libraries), 0)
}

@(test)
unknown_capability_group_is_rejected :: proc(t: ^testing.T) {
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "network": { "fetch": true } }
}`
	c, e := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e.path, "capabilities.network")
}

// The window & application permission groups load into their bool grants (0.4.0 ticket 08, §8/§19).
@(test)
window_and_application_capabilities_load :: proc(t: ^testing.T) {
	src := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": {
    "window": { "read": true, "create": true },
    "application": { "exit": true }
  }
}`
	c, e := load_bytes(transmute([]u8)string(src), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.capabilities.window_read, true)
	testing.expect_value(t, c.capabilities.window_manage, false)
	testing.expect_value(t, c.capabilities.window_create, true)
	testing.expect_value(t, c.capabilities.application_read, false)
	testing.expect_value(t, c.capabilities.application_exit, true)
}

// The shortcuts permission group loads into its two bool grants (0.5.0 ticket 10, §4). Deny-by-default,
// independent axes, and an unknown field under the group is surfaced.
@(test)
shortcut_capabilities_load :: proc(t: ^testing.T) {
	src := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": {
    "shortcuts": { "manage": true }
  }
}`
	c, e := load_bytes(transmute([]u8)string(src), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.capabilities.shortcuts_manage, true)
	testing.expect_value(t, c.capabilities.shortcuts_read, false) // independent of manage

	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "shortcuts": { "toggle": true } }
}`
	c2, e2 := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c2)
	testing.expect_value(t, e2.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e2.path, "capabilities.shortcuts.toggle")
}

// The paths permission group loads into its single bool grant (0.5.0 ticket 08, §11). Deny-by-default,
// and an unknown field under the group is surfaced.
@(test)
paths_capabilities_load :: proc(t: ^testing.T) {
	src := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": {
    "paths": { "read": true }
  }
}`
	c, e := load_bytes(transmute([]u8)string(src), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.capabilities.paths_read, true)

	// Absent group ⇒ deny-by-default.
	none := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": {}
}`
	c2, e2 := load_bytes(transmute([]u8)string(none), "/project", "test.json")
	defer config_destroy(&c2)
	testing.expect_value(t, e2.kind, Error_Kind.None)
	testing.expect_value(t, c2.capabilities.paths_read, false)

	// An unknown field under the group fails validation (permissions are a closed set).
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "paths": { "write": true } }
}`
	c3, e3 := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c3)
	testing.expect_value(t, e3.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e3.path, "capabilities.paths.write")
}

// The drag-drop permission group loads into its single bool grant (0.5.0 ticket 11, §5). Deny-by-default,
// and an unknown field under the group is surfaced (dragDrop.text is deferred, so only `files` is valid).
@(test)
dragdrop_capabilities_load :: proc(t: ^testing.T) {
	src := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": {
    "dragDrop": { "files": true }
  }
}`
	c, e := load_bytes(transmute([]u8)string(src), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.capabilities.drag_drop_files, true)

	// Absent group ⇒ deny-by-default.
	none := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": {}
}`
	c2, e2 := load_bytes(transmute([]u8)string(none), "/project", "test.json")
	defer config_destroy(&c2)
	testing.expect_value(t, e2.kind, Error_Kind.None)
	testing.expect_value(t, c2.capabilities.drag_drop_files, false)

	// dragDrop.text is deferred this release, so it is not a known field — it fails validation.
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "dragDrop": { "text": true } }
}`
	c3, e3 := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c3)
	testing.expect_value(t, e3.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e3.path, "capabilities.dragDrop.text")
}

// The deep-link permission group loads its scheme list (0.5.0 ticket 13, §7). The schemes ARE the grant;
// an unknown field under the group is surfaced, and a malformed scheme fails validation.
@(test)
deeplinks_capabilities_load :: proc(t: ^testing.T) {
	src := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": {
    "deepLinks": { "schemes": ["myapp", "myapp-beta"] }
  }
}`
	c, e := load_bytes(transmute([]u8)string(src), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, len(c.capabilities.deep_link_schemes), 2)
	testing.expect_value(t, c.capabilities.deep_link_schemes[0], "myapp")

	// Absent group ⇒ deny-by-default (no schemes).
	none := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": {}
}`
	c2, e2 := load_bytes(transmute([]u8)string(none), "/project", "test.json")
	defer config_destroy(&c2)
	testing.expect_value(t, e2.kind, Error_Kind.None)
	testing.expect_value(t, len(c2.capabilities.deep_link_schemes), 0)

	// An unknown field under deepLinks fails validation.
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "deepLinks": { "scheme": "myapp" } }
}`
	c3, e3 := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c3)
	testing.expect_value(t, e3.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e3.path, "capabilities.deepLinks.scheme")

	// A malformed scheme (a leading digit) fails validation, reusing the shell scheme check.
	bad2 := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "deepLinks": { "schemes": ["1bad"] } }
}`
	c4, e4 := load_bytes(transmute([]u8)string(bad2), "/project", "test.json")
	defer config_destroy(&c4)
	testing.expect_value(t, e4.kind, Error_Kind.Wrong_Type)
	testing.expect_value(t, e4.path, "capabilities.deepLinks.schemes")
}

// An unknown field under the window group fails validation — permissions are a closed set, not a
// generic policy language (prompt §8 "unknown permission fields fail validation").
@(test)
unknown_window_permission_is_rejected :: proc(t: ^testing.T) {
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "window": { "read": true, "resize": true } }
}`
	c, e := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e.path, "capabilities.window.resize")
}

// Likewise for the application group.
@(test)
unknown_application_permission_is_rejected :: proc(t: ^testing.T) {
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "application": { "restart": true } }
}`
	c, e := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e.path, "capabilities.application.restart")
}

// The menu permission group loads into its bool grants (0.4.0 ticket 10, §14).
@(test)
menu_capabilities_load :: proc(t: ^testing.T) {
	src := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "menu": { "manage": true } }
}`
	c, e := load_bytes(transmute([]u8)string(src), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.capabilities.menu_read, false)
	testing.expect_value(t, c.capabilities.menu_manage, true)
}

// An unknown field under the menu group fails validation (prompt §14).
@(test)
unknown_menu_permission_is_rejected :: proc(t: ^testing.T) {
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "menu": { "manage": true, "rebuild": true } }
}`
	c, e := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e.path, "capabilities.menu.rebuild")
}

// The tray permission group loads into its bool grants (0.4.0 ticket 11, §17).
@(test)
tray_capabilities_load :: proc(t: ^testing.T) {
	src := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "tray": { "read": true, "manage": true } }
}`
	c, e := load_bytes(transmute([]u8)string(src), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.capabilities.tray_read, true)
	testing.expect_value(t, c.capabilities.tray_manage, true)
}

// An unknown field under the tray group fails validation (prompt §17).
@(test)
unknown_tray_permission_is_rejected :: proc(t: ^testing.T) {
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "tray": { "manage": true, "blink": true } }
}`
	c, e := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e.path, "capabilities.tray.blink")
}

@(test)
unknown_dialog_field_is_rejected :: proc(t: ^testing.T) {
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "dialog": { "openFolder": true } }
}`
	c, e := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e.path, "capabilities.dialog.openFolder")
}

@(test)
malformed_scope_array_is_rejected :: proc(t: ^testing.T) {
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "filesystem": { "read": [123] } }
}`
	c, e := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.Wrong_Type)
}

@(test)
malformed_filesystem_scope_is_rejected :: proc(t: ^testing.T) {
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "filesystem": { "read": ["relative/not/allowed"] } }
}`
	c, e := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.Wrong_Type)
	testing.expect_value(t, e.path, "capabilities.filesystem.read")
}

// --- shell.openExternal capability (0.5.0 ticket 07, prompt §6/§13) ------------

// A declared openExternal grants the capability; its schemes load as the additional allowed set.
@(test)
shell_open_external_loads_with_schemes :: proc(t: ^testing.T) {
	src := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "shell": { "openExternal": { "schemes": ["tel", "https"] } } }
}`
	c, e := load_bytes(transmute([]u8)string(src), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.capabilities.shell_open_external, true)
	testing.expect_value(t, len(c.capabilities.url_schemes), 2)
	testing.expect_value(t, c.capabilities.url_schemes[0], "tel")
	testing.expect_value(t, c.capabilities.url_schemes[1], "https")
}

// openExternal with no schemes still grants the capability (defaults-only allowlist at runtime).
@(test)
shell_open_external_without_schemes_grants :: proc(t: ^testing.T) {
	src := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "shell": { "openExternal": {} } }
}`
	c, e := load_bytes(transmute([]u8)string(src), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.capabilities.shell_open_external, true)
	testing.expect_value(t, len(c.capabilities.url_schemes), 0)
}

// `shell` declared without openExternal grants nothing (deny-by-default).
@(test)
shell_without_open_external_denies :: proc(t: ^testing.T) {
	src := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "shell": {} }
}`
	c, e := load_bytes(transmute([]u8)string(src), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.None)
	testing.expect_value(t, c.capabilities.shell_open_external, false)
}

@(test)
shell_unknown_field_is_rejected :: proc(t: ^testing.T) {
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "shell": { "openExternal": { "allowAll": true } } }
}`
	c, e := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.Unknown_Field)
	testing.expect_value(t, e.path, "capabilities.shell.openExternal.allowAll")
}

@(test)
shell_malformed_scheme_is_rejected :: proc(t: ^testing.T) {
	bad := `{
  "productName": "X", "identifier": "x",
  "build": { "devUrl": "http://x", "frontendDist": "./d", "odinEntry": "./e" },
  "capabilities": { "shell": { "openExternal": { "schemes": ["ht tp"] } } }
}`
	c, e := load_bytes(transmute([]u8)string(bad), "/project", "test.json")
	defer config_destroy(&c)
	testing.expect_value(t, e.kind, Error_Kind.Wrong_Type)
	testing.expect_value(t, e.path, "capabilities.shell.openExternal.schemes")
}
