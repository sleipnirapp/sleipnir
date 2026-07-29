package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import archive "../../archive"

// Asset generator / packer: embeds frontend/dist into two outputs in the given
// generated/ directory —
//
//   odin run tools/asset_generator -- frontend/dist generated/assets_generated.odin
//
//   * frontend.slpassets      — the deterministic binary archive (see the archive
//                               package for the format); the real embed.
//   * assets_archive.odin     — a #load holder that pulls the archive into the
//                               executable as one byte array.
//   * assets_generated.odin   — the legacy #load source table (the second arg).
//
// The legacy table is transitional: the runtime still reads it, so it is kept
// here to keep the build green. Ticket 10 parses frontend.slpassets in the
// runtime and deletes both the legacy table and its emission below.
//
// It walks the dist directory, maps each file to a MIME type, sorts by request
// key for determinism, and packs the bytes. The lookup logic (SPA fallback, path
// normalisation) lives in runtime/assets.odin — generated code is a dumb data
// table (see AGENTS.md > Generated Code).

Asset :: struct {
	key:  string, // request path, e.g. "/assets/index-HASH.js"
	full: string, // absolute path on disk, used to compute the #load path
}

main :: proc() {
	if len(os.args) < 3 {
		fmt.eprintln("usage: asset_generator <dist_dir> <output_file>")
		os.exit(2)
	}

	dist_dir := os.args[1]
	output_file := os.args[2]

	if !os.is_dir(dist_dir) {
		fmt.eprintfln("error: dist directory does not exist: %s", dist_dir)
		fmt.eprintln("hint: run `npm --prefix frontend run build` first")
		os.exit(1)
	}

	assets: [dynamic]Asset
	if !collect_assets(dist_dir, "", &assets) {
		os.exit(1)
	}
	if len(assets) == 0 {
		fmt.eprintfln("error: no files found under %s", dist_dir)
		os.exit(1)
	}

	// Deterministic output: sort by request key so regenerating an unchanged
	// dist yields byte-identical source (clean diffs, reproducible builds).
	slice.sort_by(assets[:], proc(a, b: Asset) -> bool {
		return a.key < b.key
	})

	source, ok := emit(assets[:], output_file)
	if !ok {
		os.exit(1)
	}

	if os.write_entire_file(output_file, transmute([]u8)source) != nil {
		fmt.eprintfln("error: could not write %s", output_file)
		os.exit(1)
	}

	// The binary archive + its #load holder land beside the legacy table.
	output_dir := filepath.dir(output_file)
	pack_archive(assets[:], output_dir)

	fmt.printfln("generated %s (%d assets)", output_file, len(assets))
}

// pack_archive reads each asset's bytes, packs them into the deterministic
// frontend.slpassets archive, and writes the #load holder that embeds it.
pack_archive :: proc(assets: []Asset, output_dir: string) {
	inputs := make([]archive.Pack_Input, len(assets))
	defer delete(inputs)
	for a, i in assets {
		data, read_err := os.read_entire_file(a.full, context.allocator)
		if read_err != nil {
			fmt.eprintfln("error: could not read %s", a.full)
			os.exit(1)
		}
		inputs[i] = {path = a.key, content_type = mime_type(a.key), data = data}
	}

	packed, dup, err := archive.encode(inputs)
	if err == .Duplicate_Path {
		fmt.eprintfln("error: duplicate asset path %s", dup)
		os.exit(1)
	}

	archive_path, _ := filepath.join({output_dir, "frontend.slpassets"})
	if os.write_entire_file(archive_path, packed) != nil {
		fmt.eprintfln("error: could not write %s", archive_path)
		os.exit(1)
	}

	holder_path, _ := filepath.join({output_dir, "assets_archive.odin"})
	holder := "package generated\n\n" +
		"// GENERATED FILE — do not edit by hand.\n" +
		"//\n" +
		"// Produced by tools/asset_generator. Holds the embedded .slpassets archive\n" +
		"// as a single byte array pulled in at compile time with #load. The archive\n" +
		"// format and its parser live in the archive package; this file is just the\n" +
		"// embed point.\n\n" +
		"ARCHIVE := #load(\"frontend.slpassets\")\n"
	if os.write_entire_file(holder_path, transmute([]u8)holder) != nil {
		fmt.eprintfln("error: could not write %s", holder_path)
		os.exit(1)
	}
}

// Recursively collect every file under `dir`. `rel` is the path from the dist
// root to `dir` ("" at the top). Request keys use forward slashes and a leading
// "/" so they match the URLs the WebView asks for.
collect_assets :: proc(dir, rel: string, out: ^[dynamic]Asset) -> bool {
	handle, open_err := os.open(dir)
	if open_err != nil {
		fmt.eprintfln("error: could not open directory %s", dir)
		return false
	}
	defer os.close(handle)

	infos, read_err := os.read_dir(handle, -1, context.allocator)
	if read_err != nil {
		fmt.eprintfln("error: could not read directory %s", dir)
		return false
	}
	defer os.file_info_slice_delete(infos, context.allocator)

	for info in infos {
		child_rel := info.name if rel == "" else strings.concatenate({rel, "/", info.name})
		if info.type == .Directory {
			if !collect_assets(info.fullpath, child_rel, out) {
				return false
			}
		} else {
			// Resolve to an absolute path now: read_dir's fullpath is relative
			// and its backing memory is freed when this frame returns, while abs
			// both absolutises (needed by filepath.rel below) and copies.
			full, abs_err := filepath.abs(info.fullpath)
			if abs_err != nil {
				fmt.eprintfln("error: could not resolve %s", info.fullpath)
				return false
			}
			append(out, Asset{key = strings.concatenate({"/", child_rel}), full = full})
		}
	}
	return true
}

// Emit the generated Odin source for the collected assets.
emit :: proc(assets: []Asset, output_file: string) -> (string, bool) {
	output_dir, dir_err := filepath.abs(filepath.dir(output_file))
	if dir_err != nil {
		fmt.eprintfln("error: could not resolve output directory for %s", output_file)
		return "", false
	}

	b := strings.builder_make()
	strings.write_string(&b, "package generated\n\n")
	strings.write_string(&b, "// GENERATED FILE — do not edit by hand.\n")
	strings.write_string(&b, "//\n")
	strings.write_string(&b, "// Produced by tools/asset_generator from the Vite dist directory. The bytes\n")
	strings.write_string(&b, "// are pulled in at compile time with #load; regenerate by re-running the tool.\n\n")
	strings.write_string(&b, "Embedded_Asset :: struct {\n")
	strings.write_string(&b, "\tpath:         string,\n")
	strings.write_string(&b, "\tcontent_type: string,\n")
	strings.write_string(&b, "\tdata:         []u8,\n")
	strings.write_string(&b, "}\n\n")
	strings.write_string(&b, "ASSETS := []Embedded_Asset{\n")

	for a in assets {
		// #load resolves relative to the generated file, so express each asset's
		// path relative to the output directory (portable across checkouts).
		load_path, rel_err := filepath.rel(output_dir, a.full)
		if rel_err != .None {
			fmt.eprintfln("error: could not compute a relative path to %s", a.full)
			return "", false
		}

		fmt.sbprintf(&b, "\t{{\n")
		fmt.sbprintf(&b, "\t\tpath         = \"%s\",\n", escape(a.key))
		fmt.sbprintf(&b, "\t\tcontent_type = \"%s\",\n", mime_type(a.key))
		fmt.sbprintf(&b, "\t\tdata         = #load(\"%s\"),\n", escape(load_path))
		fmt.sbprintf(&b, "\t}},\n")
	}

	strings.write_string(&b, "}\n")
	return strings.to_string(b), true
}

// mime_type maps a file path to a content type from the brief's supported set,
// falling back to application/octet-stream for anything unrecognised.
mime_type :: proc(path: string) -> string {
	ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
	switch ext {
	case ".html":
		return "text/html"
	case ".js", ".mjs":
		return "text/javascript"
	case ".css":
		return "text/css"
	case ".json", ".map":
		return "application/json"
	case ".svg":
		return "image/svg+xml"
	case ".png":
		return "image/png"
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".webp":
		return "image/webp"
	case ".ico":
		return "image/x-icon"
	case ".woff":
		return "font/woff"
	case ".woff2":
		return "font/woff2"
	case ".ttf":
		return "font/ttf"
	case:
		return "application/octet-stream"
	}
}

// escape makes `s` safe inside an Odin double-quoted string literal. Vite output
// names never contain quotes or backslashes, but generated code must never be
// corruptible by an unexpected filename.
escape :: proc(s: string) -> string {
	if !strings.contains(s, "\"") && !strings.contains(s, "\\") {
		return s
	}
	b := strings.builder_make()
	for r in s {
		if r == '"' || r == '\\' {
			strings.write_rune(&b, '\\')
		}
		strings.write_rune(&b, r)
	}
	return strings.to_string(b)
}
