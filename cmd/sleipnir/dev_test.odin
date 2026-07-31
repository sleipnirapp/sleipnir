package main

import "core:slice"
import "core:testing"

// Focused unit tests for the pure `dev` helpers. The supervised steps (dev
// server, readiness probe, watch/rebuild loop, teardown) are exercised by an
// end-to-end `sleipnir dev` run, not here; these cover the two pieces of string
// logic most likely to break silently: the dev compile invocation and the
// devUrl -> host:port reduction the readiness probe depends on.

@(test)
dev_build_args_is_dev_unoptimized :: proc(t: ^testing.T) {
	args := dev_build_args("./examples/hello", "/proj", "./build/sleipnir-hello-dev", "-lwebkit2gtk-4.1 -lstdc++")
	defer delete_command(args)

	testing.expect(t, len(args) >= 2 && args[0] == "odin" && args[1] == "build", "invokes `odin build`")
	testing.expect(t, slice.contains(args, "./examples/hello"), "compiles the configured entry")
	testing.expect(
		t,
		slice.contains(args, "-define:SLEIPNIR_ASSET_MODE=dev"),
		"selects the dev asset mode",
	)
	testing.expect(t, !slice.contains(args, "-o:speed"), "does not optimise — dev builds stay fast")
	testing.expect(
		t,
		slice.contains(args, "-out:./build/sleipnir-hello-dev"),
		"outputs to the resolved dev executable path",
	)
	testing.expect(
		t,
		slice.contains(args, "-extra-linker-flags:-lwebkit2gtk-4.1 -lstdc++"),
		"passes the resolved link flags as one argument",
	)
}

@(test)
dev_build_args_omits_empty_link_flags :: proc(t: ^testing.T) {
	args := dev_build_args("./examples/hello", "/proj", "./build/app-dev", "")
	defer delete_command(args)
	for a in args {
		testing.expect(t, a != "-extra-linker-flags:", "no empty link-flags argument is emitted")
	}
}

@(test)
parse_dev_target_reduces_to_host_port :: proc(t: ^testing.T) {
	cases := []struct {
		input:    string,
		expected: string,
		ok:       bool,
	} {
		{"http://localhost:5173", "localhost:5173", true},
		{"http://127.0.0.1:3000/", "127.0.0.1:3000", true},
		{"https://localhost:8443/app?x=1", "localhost:8443", true},
		{"localhost:5173", "localhost:5173", true},
		{"http://localhost", "localhost:80", true}, // scheme default port supplied
		{"https://example.dev", "example.dev:443", true},
		{"http://", "", false}, // no host after the scheme
		{"", "", false},
	}
	for tc in cases {
		got, ok := parse_dev_target(tc.input)
		defer if ok {
			delete(got)
		}
		testing.expectf(t, ok == tc.ok, "parse_dev_target(%q) ok = %v, want %v", tc.input, ok, tc.ok)
		if tc.ok {
			testing.expectf(
				t,
				got == tc.expected,
				"parse_dev_target(%q) = %q, want %q",
				tc.input,
				got,
				tc.expected,
			)
		}
	}
}
