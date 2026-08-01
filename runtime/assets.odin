package sleipnir

import "core:strings"
import "../archive"

// Embedded asset lookup for production builds. The asset bytes ride in the
// compiled-in `.slpassets` archive (see the archive package for the format and its
// parser); this file owns the *resolution rules* — URL normalisation, path-traversal
// rejection, exact match, and SPA fallback — that the sleipnir:// scheme handler in
// platform/webview drives. The parsed archive is owned by the ^App and reaches the
// handler through its resolver `arg` (no hidden global state; AGENTS.md).

// resolve_asset is the webview.Asset_Resolver the scheme handler calls once per
// request. `arg` is the ^archive.Archive the runtime parsed when it prepared the
// embedded assets (ensure_embedded_assets, window.odin).
// It keeps the resolution rules on this side of the seam — the handler only sees
// bytes + a content type, never the archive. `ok=false` is a genuine miss, which
// the handler turns into a not-found error. The returned bytes slice into the
// program-lifetime archive blob, so the handler may stream them without a copy.
resolve_asset :: proc(path: string, arg: rawptr) -> (data: []u8, content_type: string, ok: bool) {
	arc := (^archive.Archive)(arg)
	entry, found := find_asset(arc^, path)
	if !found {
		return nil, "", false
	}
	return archive.bytes(arc^, entry), entry.content_type, true
}

// find_asset resolves a request path against the parsed archive. Exact match wins;
// a miss whose last segment has no extension is treated as an application route and
// falls back to the SPA shell (index.html); a miss that looks like a static file
// (has an extension) is a genuine not-found. Rule locked in the embedded-asset-
// serving decision. Lookup is a binary search over the sorted archive index, so it
// does not scan the whole table per request.
find_asset :: proc(arc: archive.Archive, path: string) -> (entry: archive.Asset_Entry, found: bool) {
	normalized := normalize_asset_path(path)
	if e, ok := archive.find(arc, normalized); ok {
		return e, true
	}
	if !has_extension(normalized) {
		if e, ok := archive.find(arc, "/index.html"); ok {
			return e, true
		}
	}
	return {}, false
}

// Normalise a request path to its archive key. A URL carries more than the path:
// the query string and fragment are dropped, and %XX escapes are decoded, before
// any matching — so `/settings?tab=1`, `/app#x` and `/my%20file.js` resolve like
// their plain forms. Percent-decoding happens BEFORE the "."/".." collapse so an
// encoded `%2e%2e` traversal is caught by the same guard: "." and ".." segments are
// collapsed, bounded at the root, so a crafted path can never address anything
// outside the flat, compiled-in table. The app root maps to the SPA shell. The
// common case (an already-clean path) is returned without allocating.
normalize_asset_path :: proc(path: string) -> string {
	path := path
	if i := strings.index_byte(path, '?'); i >= 0 {
		path = path[:i]
	}
	if i := strings.index_byte(path, '#'); i >= 0 {
		path = path[:i]
	}
	path = percent_decode(path)

	if path == "" || path == "/" {
		return "/index.html"
	}
	if !strings.contains(path, "..") && !strings.contains(path, "/.") && !strings.contains(path, "//") {
		return path
	}
	// Rebuild from segments, dropping "" (from // or a leading /) and ".", and
	// popping the parent on "..", bounded at the root so ".." can never escape.
	parts := strings.split(path, "/", context.temp_allocator)
	clean := make([dynamic]string, 0, len(parts), context.temp_allocator)
	for part in parts {
		switch part {
		case "", ".":
		// skip empty and current-directory segments
		case "..":
			if len(clean) > 0 {
				pop(&clean)
			}
		case:
			append(&clean, part)
		}
	}
	if len(clean) == 0 {
		return "/index.html"
	}
	joined := strings.join(clean[:], "/", context.temp_allocator)
	return strings.concatenate({"/", joined}, context.temp_allocator)
}

// Whether the path's last segment carries a file extension (a "." after the last
// "/"). Drives the SPA-fallback vs genuine-404 decision in find_asset.
has_extension :: proc(path: string) -> bool {
	segment := path
	if i := strings.last_index_byte(path, '/'); i >= 0 {
		segment = path[i + 1:]
	}
	return strings.index_byte(segment, '.') >= 0
}

// percent_decode expands %XX escapes in a URL path component. An invalid or
// truncated escape is left literal (defensive — a malformed URL still resolves to a
// defined, in-table key or a clean miss). '+' is left as-is: it means space only in
// a query string, never in a path segment. Returns the input unchanged, without
// allocating, when it contains no '%' — the common case.
@(private = "file")
percent_decode :: proc(s: string) -> string {
	if !strings.contains(s, "%") {
		return s
	}
	b := strings.builder_make(context.temp_allocator)
	i := 0
	for i < len(s) {
		if s[i] == '%' && i + 2 < len(s) {
			hi, ok_hi := hex_nibble(s[i + 1])
			lo, ok_lo := hex_nibble(s[i + 2])
			if ok_hi && ok_lo {
				strings.write_byte(&b, hi << 4 | lo)
				i += 3
				continue
			}
		}
		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.to_string(b)
}

@(private = "file")
hex_nibble :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9':
		return c - '0', true
	case 'a' ..= 'f':
		return c - 'a' + 10, true
	case 'A' ..= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}
