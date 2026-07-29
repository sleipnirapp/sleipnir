package main

import "core:fmt"
import "core:os"

// Asset generator: embeds frontend/dist into generated/assets_generated.odin.
//
//   odin run tools/asset_generator -- frontend/dist generated/assets_generated.odin
//
// SCAFFOLD: argument handling is in place; the directory walk + code emission
// are TODO (see the "Production asset embedding" section of SLEIPNIR_POC.md).

main :: proc() {
	if len(os.args) < 3 {
		fmt.eprintln("usage: asset_generator <dist_dir> <output_file>")
		os.exit(2)
	}

	dist_dir := os.args[1]
	output_file := os.args[2]

	if !os.exists(dist_dir) {
		fmt.eprintfln("error: dist directory does not exist: %s", dist_dir)
		os.exit(1)
	}

	// TODO: walk dist_dir recursively, determine MIME types, emit valid Odin
	// source with an ASSETS table using #load, preserving relative paths.
	fmt.eprintfln(
		"asset_generator is not yet implemented (dist=%s output=%s)",
		dist_dir,
		output_file,
	)
	os.exit(1)
}
