package config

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
