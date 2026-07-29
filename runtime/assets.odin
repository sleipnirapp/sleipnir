package sleipnir

import "../generated"

// Embedded asset lookup for production builds. The asset table itself is
// generated from frontend/dist by tools/asset_generator.
//
// SCAFFOLD: path normalisation and SPA fallback are TODO.

Embedded_Asset :: generated.Embedded_Asset

// Resolve an asset by request path, applying SPA fallback rules.
find_asset :: proc(path: string) -> (asset: Embedded_Asset, found: bool) {
	normalized := normalize_asset_path(path)
	for a in generated.ASSETS {
		if a.path == normalized {
			return a, true
		}
	}
	// TODO: SPA fallback to /index.html for application routes; a real
	// not-found result for genuinely missing static assets.
	return {}, false
}

// Normalise a request path to its embedded-asset key.
normalize_asset_path :: proc(path: string) -> string {
	// TODO: strip the scheme/host, map "/" -> "/index.html", collapse "..".
	return path
}
