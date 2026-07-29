package tests

import "core:testing"
import "../archive"
import "../generated"
import sleipnir "../runtime"

// Milestone 6 asset-routing rules, exercised against the *real* embedded archive
// (parsed from generated.ARCHIVE, the same blob the production build serves):
// exact match, root -> shell, ".." collapse, SPA fallback for app routes, a genuine
// not-found for a missing static file, and URL concerns (query string, fragment,
// percent-decoding). Assertions avoid the hashed /assets/* filenames so a frontend
// rebuild does not break the suite; only the stable /index.html key and synthetic
// paths are used.

// Decode the compiled-in archive once per test; the caller frees it. A decode
// failure here means the committed archive is broken, so it fails the test loudly.
@(private = "file")
embedded :: proc(t: ^testing.T) -> archive.Archive {
	arc, err := archive.decode(generated.ARCHIVE)
	testing.expectf(t, err == .None, "embedded archive should decode, got %v", err)
	return arc
}

@(test)
root_maps_to_shell :: proc(t: ^testing.T) {
	arc := embedded(t)
	defer archive.free_archive(&arc)
	for path in ([]string{"", "/"}) {
		asset, found := sleipnir.find_asset(arc, path)
		testing.expectf(t, found, "root %q should resolve", path)
		testing.expect_value(t, asset.path, "/index.html")
	}
}

@(test)
exact_match_wins :: proc(t: ^testing.T) {
	arc := embedded(t)
	defer archive.free_archive(&arc)
	asset, found := sleipnir.find_asset(arc, "/index.html")
	testing.expect(t, found)
	testing.expect_value(t, asset.path, "/index.html")
	testing.expect_value(t, asset.content_type, "text/html")
}

@(test)
dotdot_is_collapsed :: proc(t: ^testing.T) {
	arc := embedded(t)
	defer archive.free_archive(&arc)
	// A crafted parent-traversal path can never address anything but the flat,
	// compiled-in table; here it normalises back onto the shell.
	testing.expect_value(t, sleipnir.normalize_asset_path("/foo/../index.html"), "/index.html")
	testing.expect_value(t, sleipnir.normalize_asset_path("/../../index.html"), "/index.html")
	asset, found := sleipnir.find_asset(arc, "/a/b/../../index.html")
	testing.expect(t, found)
	testing.expect_value(t, asset.path, "/index.html")
}

@(test)
app_route_falls_back_to_shell :: proc(t: ^testing.T) {
	arc := embedded(t)
	defer archive.free_archive(&arc)
	// An extension-less miss is an SPA route -> serve the index.html shell.
	asset, found := sleipnir.find_asset(arc, "/settings")
	testing.expect(t, found)
	testing.expect_value(t, asset.path, "/index.html")
	// A nested SPA route resolves the same way.
	nested, nested_found := sleipnir.find_asset(arc, "/settings/profile")
	testing.expect(t, nested_found)
	testing.expect_value(t, nested.path, "/index.html")
}

@(test)
missing_static_file_is_not_found :: proc(t: ^testing.T) {
	arc := embedded(t)
	defer archive.free_archive(&arc)
	// A miss that looks like a static file (has an extension) is a genuine 404,
	// which drives the scheme handler's finish_error.
	_, found := sleipnir.find_asset(arc, "/assets/does-not-exist.js")
	testing.expect(t, !found)
}

@(test)
query_string_and_fragment_are_ignored :: proc(t: ^testing.T) {
	arc := embedded(t)
	defer archive.free_archive(&arc)
	// The scheme handler is asked for the path; a query string or fragment must not
	// change which asset resolves.
	testing.expect_value(t, sleipnir.normalize_asset_path("/index.html?v=2"), "/index.html")
	testing.expect_value(t, sleipnir.normalize_asset_path("/settings?tab=profile#top"), "/settings")
	asset, found := sleipnir.find_asset(arc, "/settings?tab=1")
	testing.expect(t, found)
	testing.expect_value(t, asset.path, "/index.html")
}

@(test)
percent_escapes_are_decoded :: proc(t: ^testing.T) {
	arc := embedded(t)
	defer archive.free_archive(&arc)
	// %XX escapes are decoded before matching, so an encoded path resolves like its
	// plain form.
	testing.expect_value(t, sleipnir.normalize_asset_path("/my%20file.js"), "/my file.js")
	testing.expect_value(t, sleipnir.normalize_asset_path("/index%2ehtml"), "/index.html")
	// Decoding happens before the ".." collapse, so an encoded traversal is caught
	// by the same guard rather than escaping the table.
	testing.expect_value(t, sleipnir.normalize_asset_path("/foo/%2e%2e/index.html"), "/index.html")
	asset, found := sleipnir.find_asset(arc, "/index%2ehtml")
	testing.expect(t, found)
	testing.expect_value(t, asset.path, "/index.html")
}
