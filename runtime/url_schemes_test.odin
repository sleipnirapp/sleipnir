package sleipnir

import "core:slice"
import "core:testing"

// effective_url_schemes is the one projection the shell.openExternal handler and the contract
// generator share (0.5.0 ticket 07): the fixed defaults unioned with the app's configured extras,
// lowercased, de-duplicated and sorted. These units lock that contract so the enforced allowlist
// and the documented one can never disagree.

@(test)
effective_schemes_default_when_none_configured :: proc(t: ^testing.T) {
	got := effective_url_schemes(Capability_Config{shell_open_external = true}, context.temp_allocator)
	testing.expect(t, slice.equal(got, []string{"http", "https", "mailto"}))
}

@(test)
effective_schemes_union_and_sorted :: proc(t: ^testing.T) {
	// A configured extra is ADDED to the defaults and the whole set comes back sorted.
	cfg := Capability_Config{shell_open_external = true, url_schemes = {"tel"}}
	got := effective_url_schemes(cfg, context.temp_allocator)
	testing.expect(t, slice.equal(got, []string{"http", "https", "mailto", "tel"}))
}

@(test)
effective_schemes_lowercase_and_dedup :: proc(t: ^testing.T) {
	// A mixed-case duplicate of a default collapses to one lowercase entry — the defaults can
	// never be widened into two spellings, and a redundant config entry is harmless.
	cfg := Capability_Config{shell_open_external = true, url_schemes = {"HTTPS", "TEL", "tel"}}
	got := effective_url_schemes(cfg, context.temp_allocator)
	testing.expect(t, slice.equal(got, []string{"http", "https", "mailto", "tel"}))
}
