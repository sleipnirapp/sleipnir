package sleipnir

import "core:strings"
import "../generated"

// Embedded asset lookup for production builds. The asset table itself is
// generated from frontend/dist by tools/asset_generator; this file owns the
// resolution rules (normalisation, exact match, SPA fallback) that the
// sleipnir:// scheme handler in platform/webview drives.

Embedded_Asset :: generated.Embedded_Asset

// Adapter the platform scheme handler calls (see webview.Asset_Resolver). It
// keeps the runtime's resolution rules on this side of the seam — the handler
// only ever sees bytes + a content type, never the embedded table. `ok=false`
// means a genuine miss, which the handler turns into a not-found error.
resolve_asset :: proc(path: string, arg: rawptr) -> (data: []u8, content_type: string, ok: bool) {
	asset, found := find_asset(path)
	if !found {
		return nil, "", false
	}
	return asset.data, asset.content_type, true
}

// Resolve an asset by request path. Exact match wins; a miss whose last segment
// has no extension is treated as an application route and falls back to the SPA
// shell (index.html); a miss that looks like a static file (has an extension) is
// a genuine not-found. Rule locked in the embedded-asset-serving decision.
find_asset :: proc(path: string) -> (asset: Embedded_Asset, found: bool) {
	normalized := normalize_asset_path(path)
	for a in generated.ASSETS {
		if a.path == normalized {
			return a, true
		}
	}
	if !has_extension(normalized) {
		for a in generated.ASSETS {
			if a.path == "/index.html" {
				return a, true
			}
		}
	}
	return {}, false
}

// Normalise a request path to its embedded-asset key: the app root maps to the
// SPA shell, and "."/".." segments are collapsed so a crafted path can never
// address anything outside the flat, compiled-in table. The common case (an
// already-clean path) is returned without allocating.
normalize_asset_path :: proc(path: string) -> string {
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
