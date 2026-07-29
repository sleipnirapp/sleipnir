package archive

import "core:encoding/endian"
import "core:slice"

// Binary layout of a `.slpassets` archive — the deterministic asset embed
// produced by tools/asset_generator and (from ticket 10) parsed by the runtime.
// This package is the single source of truth for the format: the packer and the
// parser share these constants and this struct, so the wire layout is defined in
// exactly one place (AGENTS.md > "Do not duplicate the same source of truth").
//
// File layout (every integer little-endian):
//
//   magic            [8]u8   "SLPASSET"
//   format_version   u32
//   entry_count      u32
//   string_size      u32     bytes in the string table
//   index            entry_count records of RECORD_SIZE bytes each:
//                      path_off      u32   offset into the string table
//                      path_len      u32
//                      ctype_off     u32   offset into the string table
//                      ctype_len     u32
//                      data_off      u64   absolute offset into the archive
//                      stored_size   u64   bytes as stored (== original; see below)
//                      original_size u64
//                      compression   u8
//   string table     string_size bytes — paths then content types, UTF-8
//   data section     concatenated asset bytes
//
// Entries are sorted by path, so an archive is byte-identical for identical input
// (clean diffs, reproducible builds). Compression is optional per the brief; this
// milestone stores every asset uncompressed (Compression.None, stored_size ==
// original_size). The reserved field lets a single simple algorithm be added
// later without a format break.

MAGIC :: "SLPASSET"
MAGIC_SIZE :: 8
FORMAT_VERSION :: u32(1)

// Fixed header: magic + format_version + entry_count + string_size.
HEADER_SIZE :: MAGIC_SIZE + 4 + 4 + 4 // 20

// One index record: four u32 + three u64 + one u8.
RECORD_SIZE :: 4 + 4 + 4 + 4 + 8 + 8 + 8 + 1 // 41

Compression :: enum u8 {
	None = 0,
}

// The in-memory form of one index record, produced by the parser (ticket 10).
// `offset` is an absolute offset into the archive where the stored bytes begin;
// with Compression.None, stored_size == original_size.
Asset_Entry :: struct {
	path:          string,
	content_type:  string,
	offset:        u64,
	stored_size:   u64,
	original_size: u64,
	compression:   Compression,
}

// One file handed to the packer. `path` is the request key, already normalised by
// the caller (leading "/", forward slashes).
Pack_Input :: struct {
	path:         string,
	content_type: string,
	data:         []u8,
}

Encode_Error :: enum {
	None,
	Duplicate_Path,
}

// encode packs `inputs` into a deterministic `.slpassets` archive. Inputs are
// sorted by path; a repeated path is rejected (Duplicate_Path) rather than
// silently shadowed, so a packaging mistake surfaces at build time. On error the
// returned slice is nil and `dup` names the offending path. The caller owns the
// returned slice and frees it with `delete`.
encode :: proc(
	inputs: []Pack_Input,
	allocator := context.allocator,
) -> (
	packed: []u8,
	dup: string,
	err: Encode_Error,
) {
	sorted := slice.clone(inputs, context.temp_allocator)
	slice.sort_by(sorted, proc(a, b: Pack_Input) -> bool {
		return a.path < b.path
	})
	for i in 1 ..< len(sorted) {
		if sorted[i].path == sorted[i - 1].path {
			return nil, sorted[i].path, .Duplicate_Path
		}
	}

	n := len(sorted)

	// String table (paths then content types, in entry order); record each span
	// as an offset into the table so the index can point at it.
	Span :: struct {
		off, len: u32,
	}
	path_spans := make([]Span, n, context.temp_allocator)
	ctype_spans := make([]Span, n, context.temp_allocator)
	strtab: [dynamic]u8
	strtab.allocator = context.temp_allocator
	for e, i in sorted {
		path_spans[i] = {u32(len(strtab)), u32(len(e.path))}
		append(&strtab, ..transmute([]u8)e.path)
		ctype_spans[i] = {u32(len(strtab)), u32(len(e.content_type))}
		append(&strtab, ..transmute([]u8)e.content_type)
	}
	string_size := u32(len(strtab))

	index_start := u64(HEADER_SIZE)
	string_start := index_start + u64(n) * u64(RECORD_SIZE)
	data_start := string_start + u64(string_size)

	total := int(data_start)
	for e in sorted {
		total += len(e.data)
	}

	buf := make([]u8, total, allocator)

	copy(buf[0:MAGIC_SIZE], transmute([]u8)string(MAGIC))
	endian.put_u32(buf[8:], .Little, FORMAT_VERSION)
	endian.put_u32(buf[12:], .Little, u32(n))
	endian.put_u32(buf[16:], .Little, string_size)

	copy(buf[string_start:], strtab[:])

	data_cursor := data_start
	for e, i in sorted {
		r := buf[index_start + u64(i) * u64(RECORD_SIZE):]
		endian.put_u32(r[0:], .Little, path_spans[i].off)
		endian.put_u32(r[4:], .Little, path_spans[i].len)
		endian.put_u32(r[8:], .Little, ctype_spans[i].off)
		endian.put_u32(r[12:], .Little, ctype_spans[i].len)
		endian.put_u64(r[16:], .Little, data_cursor)
		endian.put_u64(r[24:], .Little, u64(len(e.data))) // stored_size
		endian.put_u64(r[32:], .Little, u64(len(e.data))) // original_size (uncompressed)
		r[40] = u8(Compression.None)

		copy(buf[data_cursor:], e.data)
		data_cursor += u64(len(e.data))
	}

	return buf, "", .None
}
