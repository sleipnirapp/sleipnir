package main

import "core:testing"

// MIME-detection unit for the asset generator. `_test.odin` is not a special
// suffix in Odin, so these @(test) procs live in the tool's own `package main`
// (they coexist with `main`) and run with `odin test tools/asset_generator`.
// The generator has no native dependencies, so this needs no link flags — unlike
// the sibling `tests/` package that imports the runtime.

Mime_Case :: struct {
	path:     string,
	expected: string,
}

@(test)
mime_type_covers_the_brief_table :: proc(t: ^testing.T) {
	cases := []Mime_Case {
		{"/index.html", "text/html"},
		{"/assets/app.js", "text/javascript"},
		{"/assets/app.mjs", "text/javascript"},
		{"/assets/app.css", "text/css"},
		{"/data.json", "application/json"},
		{"/assets/app.js.map", "application/json"},
		{"/logo.svg", "image/svg+xml"},
		{"/logo.png", "image/png"},
		{"/photo.jpg", "image/jpeg"},
		{"/photo.jpeg", "image/jpeg"},
		{"/photo.webp", "image/webp"},
		{"/favicon.ico", "image/x-icon"},
		{"/font.woff", "font/woff"},
		{"/font.woff2", "font/woff2"},
		{"/font.ttf", "font/ttf"},
	}

	for c in cases {
		testing.expectf(t, mime_type(c.path) == c.expected, "mime_type(%q) should be %q", c.path, c.expected)
	}
}

@(test)
mime_type_is_case_insensitive :: proc(t: ^testing.T) {
	testing.expect_value(t, mime_type("/LOGO.PNG"), "image/png")
	testing.expect_value(t, mime_type("/App.CSS"), "text/css")
}

@(test)
mime_type_falls_back_to_octet_stream :: proc(t: ^testing.T) {
	// An unknown extension and a name with no extension both fall back, so an
	// unexpected asset is still served with a defined content type.
	testing.expect_value(t, mime_type("/archive.tar.zst"), "application/octet-stream")
	testing.expect_value(t, mime_type("/LICENSE"), "application/octet-stream")
}
