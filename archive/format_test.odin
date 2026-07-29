package archive

import "core:encoding/endian"
import "core:slice"
import "core:testing"

// Tests for the .slpassets packer. They run headless in the archive package's own
// `package archive` (no native dependency), so `odin test archive` needs no link
// flags — unlike the runtime suite. The runtime-side parser and routing are
// ticket 10; the minimal reader below is test scaffolding for asserting the
// encoder's output, not the shipped parser.

sample_inputs :: proc() -> []Pack_Input {
	// Intentionally unsorted so the determinism/ordering guarantees are exercised.
	// Cloned into the temp allocator so the slice outlives this stack frame.
	arr := [?]Pack_Input {
		{path = "/index.html", content_type = "text/html", data = transmute([]u8)string("<!doctype html>")},
		{path = "/assets/app.js", content_type = "text/javascript", data = transmute([]u8)string("console.log(1)")},
		{path = "/assets/app.css", content_type = "text/css", data = transmute([]u8)string("body{}")},
		{path = "/empty.txt", content_type = "text/plain", data = {}},
	}
	return slice.clone(arr[:], context.temp_allocator)
}

@(test)
encode_is_deterministic :: proc(t: ^testing.T) {
	inputs := sample_inputs()

	a, _, err_a := encode(inputs)
	defer delete(a)
	b, _, err_b := encode(inputs)
	defer delete(b)

	testing.expect_value(t, err_a, Encode_Error.None)
	testing.expect_value(t, err_b, Encode_Error.None)
	testing.expect(t, slice.equal(a, b), "encoding the same inputs twice must be byte-identical")
}

@(test)
input_order_does_not_change_output :: proc(t: ^testing.T) {
	// A different input order must still produce the same archive: layout is fixed
	// by the sorted paths, not by the caller's ordering.
	forward := sample_inputs()
	reversed := sample_inputs()
	slice.reverse(reversed)

	a, _, _ := encode(forward)
	defer delete(a)
	b, _, _ := encode(reversed)
	defer delete(b)

	testing.expect(t, slice.equal(a, b), "archive must not depend on input order")
}

@(test)
duplicate_path_is_rejected :: proc(t: ^testing.T) {
	inputs := []Pack_Input {
		{path = "/dup", content_type = "text/plain", data = transmute([]u8)string("first")},
		{path = "/ok", content_type = "text/plain", data = transmute([]u8)string("x")},
		{path = "/dup", content_type = "text/plain", data = transmute([]u8)string("second")},
	}

	packed, dup, err := encode(inputs)
	defer delete(packed)

	testing.expect_value(t, err, Encode_Error.Duplicate_Path)
	testing.expect_value(t, dup, "/dup")
	testing.expect(t, packed == nil, "a rejected pack must return no archive")
}

@(test)
header_and_entries_round_trip :: proc(t: ^testing.T) {
	inputs := sample_inputs()
	packed, _, err := encode(inputs)
	defer delete(packed)
	testing.expect_value(t, err, Encode_Error.None)

	// Header.
	testing.expect(t, string(packed[0:MAGIC_SIZE]) == MAGIC, "magic")
	version, _ := endian.get_u32(packed[8:12], .Little)
	count, _ := endian.get_u32(packed[12:16], .Little)
	string_size, _ := endian.get_u32(packed[16:20], .Little)
	testing.expect_value(t, version, FORMAT_VERSION)
	testing.expect_value(t, count, u32(len(inputs)))

	string_start := u64(HEADER_SIZE) + u64(count) * u64(RECORD_SIZE)

	// A lookup from the original inputs by path, to check each decoded record.
	by_path := make(map[string]Pack_Input, context.temp_allocator)
	for e in inputs {
		by_path[e.path] = e
	}

	prev_path: string
	for i in 0 ..< int(count) {
		r := packed[u64(HEADER_SIZE) + u64(i) * u64(RECORD_SIZE):]
		path_off, _ := endian.get_u32(r[0:4], .Little)
		path_len, _ := endian.get_u32(r[4:8], .Little)
		ctype_off, _ := endian.get_u32(r[8:12], .Little)
		ctype_len, _ := endian.get_u32(r[12:16], .Little)
		data_off, _ := endian.get_u64(r[16:24], .Little)
		stored, _ := endian.get_u64(r[24:32], .Little)
		original, _ := endian.get_u64(r[32:40], .Little)
		compression := r[40]

		ps := string_start + u64(path_off)
		cs := string_start + u64(ctype_off)
		path := string(packed[ps:ps + u64(path_len)])
		ctype := string(packed[cs:cs + u64(ctype_len)])
		data := packed[data_off:data_off + stored]

		// Sorted, ascending, no duplicates.
		if i > 0 {
			testing.expect(t, prev_path < path, "entries must be sorted by path")
		}
		prev_path = path

		orig, found := by_path[path]
		testing.expectf(t, found, "decoded unexpected path %q", path)
		testing.expect_value(t, ctype, orig.content_type)
		testing.expect(t, slice.equal(data, orig.data), "asset bytes must round-trip")
		testing.expect_value(t, stored, u64(len(orig.data)))
		testing.expect_value(t, original, u64(len(orig.data)))
		testing.expect_value(t, compression, u8(Compression.None))

		// Offsets and sizes stay inside the archive.
		testing.expect(t, u64(ps) + u64(path_len) <= string_start + u64(string_size), "path span in bounds")
		testing.expect(t, u64(cs) + u64(ctype_len) <= string_start + u64(string_size), "ctype span in bounds")
		testing.expect(t, data_off + stored <= u64(len(packed)), "data span in bounds")
	}
}

@(test)
empty_input_is_a_valid_archive :: proc(t: ^testing.T) {
	packed, _, err := encode({})
	defer delete(packed)

	testing.expect_value(t, err, Encode_Error.None)
	testing.expect_value(t, len(packed), HEADER_SIZE)
	testing.expect(t, string(packed[0:MAGIC_SIZE]) == MAGIC, "magic")
	count, _ := endian.get_u32(packed[12:16], .Little)
	testing.expect_value(t, count, u32(0))
}
