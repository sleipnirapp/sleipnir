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

// --- Parser (ticket 10): decode is the runtime-side read path for the format the
// encoder writes above. These share the archive package so the round-trip is one
// source of truth. ---

@(test)
decode_round_trips_encode :: proc(t: ^testing.T) {
	inputs := sample_inputs()
	packed, _, enc_err := encode(inputs)
	defer delete(packed)
	testing.expect_value(t, enc_err, Encode_Error.None)

	arc, dec_err := decode(packed)
	defer free_archive(&arc)
	testing.expect_value(t, dec_err, Decode_Error.None)
	testing.expect_value(t, len(arc.entries), len(inputs))

	// Every input path resolves and its bytes + metadata come back exactly.
	for in_asset in inputs {
		entry, ok := find(arc, in_asset.path)
		testing.expectf(t, ok, "decoded archive should contain %q", in_asset.path)
		testing.expect_value(t, entry.content_type, in_asset.content_type)
		testing.expect_value(t, entry.stored_size, u64(len(in_asset.data)))
		testing.expect_value(t, entry.original_size, u64(len(in_asset.data)))
		testing.expect_value(t, entry.compression, Compression.None)
		testing.expect(t, slice.equal(bytes(arc, entry), in_asset.data), "asset bytes must round-trip")
	}
}

@(test)
find_locates_and_misses :: proc(t: ^testing.T) {
	packed, _, _ := encode(sample_inputs())
	defer delete(packed)
	arc, _ := decode(packed)
	defer free_archive(&arc)

	_, hit := find(arc, "/assets/app.css")
	testing.expect(t, hit, "an existing path should be found")
	_, miss := find(arc, "/assets/missing.js")
	testing.expect(t, !miss, "a missing path should not be found")
}

@(test)
binary_bytes_are_preserved :: proc(t: ^testing.T) {
	// Bytes that are NUL, high-bit and control characters must survive the archive
	// unchanged — the format is byte-transparent, not text.
	raw := []u8{0x00, 0xFF, 0x80, 0x0A, 0x00, 0x7F, 0xC3, 0x28}
	inputs := []Pack_Input{{path = "/logo.bin", content_type = "application/octet-stream", data = raw}}
	packed, _, _ := encode(inputs)
	defer delete(packed)

	arc, err := decode(packed)
	defer free_archive(&arc)
	testing.expect_value(t, err, Decode_Error.None)
	entry, ok := find(arc, "/logo.bin")
	testing.expect(t, ok)
	testing.expect(t, slice.equal(bytes(arc, entry), raw), "binary bytes must be preserved exactly")
}

@(test)
decode_rejects_bad_magic :: proc(t: ^testing.T) {
	packed, _, _ := encode(sample_inputs())
	defer delete(packed)
	packed[0] = 'X' // corrupt the magic

	arc, err := decode(packed)
	defer free_archive(&arc)
	testing.expect_value(t, err, Decode_Error.Bad_Magic)
	testing.expect(t, arc.entries == nil, "a rejected decode allocates nothing")
}

@(test)
decode_rejects_unsupported_version :: proc(t: ^testing.T) {
	packed, _, _ := encode(sample_inputs())
	defer delete(packed)
	endian.put_u32(packed[8:12], .Little, FORMAT_VERSION + 1)

	arc, err := decode(packed)
	defer free_archive(&arc)
	testing.expect_value(t, err, Decode_Error.Unsupported_Version)
}

@(test)
decode_rejects_truncation :: proc(t: ^testing.T) {
	packed, _, _ := encode(sample_inputs())
	defer delete(packed)

	// Shorter than even a header: Truncated.
	short, short_err := decode(packed[:HEADER_SIZE - 1])
	free_archive(&short)
	testing.expect_value(t, short_err, Decode_Error.Truncated)

	// A header whose declared sections run past the (cut) blob: Truncated.
	cut, cut_err := decode(packed[:HEADER_SIZE + 1])
	free_archive(&cut)
	testing.expect_value(t, cut_err, Decode_Error.Truncated)
}

@(test)
decode_rejects_corrupt_offset :: proc(t: ^testing.T) {
	packed, _, _ := encode(sample_inputs())
	defer delete(packed)

	// Point the first record's data offset past the end of the archive.
	rec := packed[HEADER_SIZE:]
	endian.put_u64(rec[16:24], .Little, u64(len(packed)) + 1000)

	arc, err := decode(packed)
	defer free_archive(&arc)
	testing.expect_value(t, err, Decode_Error.Corrupt)
	testing.expect(t, arc.entries == nil, "a rejected decode allocates nothing")
}
