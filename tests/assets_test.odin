package tests

import "core:testing"
import sleipnir "../runtime"

// Milestone 6 asset-resolution rules (locked in the embedded-asset-serving
// decision): exact match, root -> shell, ".." collapse, SPA fallback for app
// routes, and a genuine not-found for a missing static file. Assertions avoid
// the hashed /assets/* filenames so a frontend rebuild does not break the suite;
// only the stable /index.html key and synthetic paths are used.

@(test)
root_maps_to_shell :: proc(t: ^testing.T) {
	for path in ([]string{"", "/"}) {
		asset, found := sleipnir.find_asset(path)
		testing.expectf(t, found, "root %q should resolve", path)
		testing.expect_value(t, asset.path, "/index.html")
	}
}

@(test)
exact_match_wins :: proc(t: ^testing.T) {
	asset, found := sleipnir.find_asset("/index.html")
	testing.expect(t, found)
	testing.expect_value(t, asset.path, "/index.html")
	testing.expect_value(t, asset.content_type, "text/html")
}

@(test)
dotdot_is_collapsed :: proc(t: ^testing.T) {
	// A crafted parent-traversal path can never address anything but the flat,
	// compiled-in table; here it normalises back onto the shell.
	testing.expect_value(t, sleipnir.normalize_asset_path("/foo/../index.html"), "/index.html")
	testing.expect_value(t, sleipnir.normalize_asset_path("/../../index.html"), "/index.html")
	asset, found := sleipnir.find_asset("/a/b/../../index.html")
	testing.expect(t, found)
	testing.expect_value(t, asset.path, "/index.html")
}

@(test)
app_route_falls_back_to_shell :: proc(t: ^testing.T) {
	// An extension-less miss is an SPA route -> serve the index.html shell.
	asset, found := sleipnir.find_asset("/settings")
	testing.expect(t, found)
	testing.expect_value(t, asset.path, "/index.html")
}

@(test)
missing_static_file_is_not_found :: proc(t: ^testing.T) {
	// A miss that looks like a static file (has an extension) is a genuine 404,
	// which drives the scheme handler's finish_error.
	_, found := sleipnir.find_asset("/assets/does-not-exist.js")
	testing.expect(t, !found)
}
