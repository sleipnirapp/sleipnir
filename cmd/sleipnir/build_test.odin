package main

import "core:slice"
import "core:testing"

// Focused unit tests for the pure build helpers. The subprocess-driven steps
// (frontend build, packing, compilation) are exercised by an end-to-end
// `sleipnir build`, not here; these cover the string logic most likely to break
// silently: the executable-name derivation and the exact compile invocation.

@(test)
executable_name_slugifies :: proc(t: ^testing.T) {
	cases := []struct {
		input:    string,
		expected: string,
	} {
		{"Sleipnir Notes", "sleipnir-notes"},
		{"Sleipnir Hello", "sleipnir-hello"},
		{"already-slug", "already-slug"},
		{"Mixed   Spacing", "mixed-spacing"},
		{"Trailing! ", "trailing"},
		{"  Leading", "leading"},
		{"weird/name:v2", "weird-name-v2"},
		{"keep_under.score", "keep_under.score"},
		{"", "app"},
		{"***", "app"},
	}
	for tc in cases {
		got := executable_name(tc.input)
		defer delete(got)
		testing.expectf(
			t,
			got == tc.expected,
			"executable_name(%q) = %q, want %q",
			tc.input,
			got,
			tc.expected,
		)
	}
}

@(test)
build_args_is_release_embedded :: proc(t: ^testing.T) {
	args := build_args("./examples/hello", "/proj", "./build/sleipnir-hello", "-lwebkit2gtk-4.1 -lstdc++")
	defer delete_command(args)

	testing.expect(t, len(args) >= 2 && args[0] == "odin" && args[1] == "build", "invokes `odin build`")
	testing.expect(t, slice.contains(args, "./examples/hello"), "compiles the configured entry")
	testing.expect(
		t,
		slice.contains(args, "-define:SLEIPNIR_ASSET_MODE=embedded"),
		"selects embedded assets",
	)
	testing.expect(t, slice.contains(args, "-o:speed"), "compiles in release mode")
	testing.expect(
		t,
		slice.contains(args, "-out:./build/sleipnir-hello"),
		"outputs to the resolved executable path",
	)
	testing.expect(
		t,
		slice.contains(args, "-extra-linker-flags:-lwebkit2gtk-4.1 -lstdc++"),
		"passes the resolved link flags as one argument",
	)
}

@(test)
build_args_omits_empty_link_flags :: proc(t: ^testing.T) {
	args := build_args("./examples/hello", "/proj", "./build/app", "")
	defer delete_command(args)
	for a in args {
		testing.expect(t, a != "-extra-linker-flags:", "no empty link-flags argument is emitted")
	}
}
