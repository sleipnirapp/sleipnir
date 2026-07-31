package contract

import "core:strings"

// Namespace mapping between RPC wire names and TypeScript wrapper paths (C2's
// "safe namespace mapping", prompt §14). The wire name is split on ':'. Capability
// names drop the leading `sleipnir` segment; each remaining segment nests, and the
// final kebab segment becomes a camelCase leaf. App command names use the first
// segment as the group and the second as the leaf. A segment that is not a valid JS
// identifier after camelCasing fails generation (the caller surfaces the offender).

RESERVED_PREFIX :: "sleipnir:"

// capability_dotted maps a reserved capability command to its dotted TypeScript
// name: "sleipnir:dialog:open-file" -> "dialog.openFile". ok=false if a segment is
// empty or not a valid identifier after camelCasing.
capability_dotted :: proc(command: string, allocator := context.allocator) -> (string, bool) {
	segments := strings.split(command, ":", context.temp_allocator)
	if len(segments) < 2 || segments[0] != "sleipnir" {
		return "", false
	}
	parts := segments[1:]
	b := strings.builder_make(allocator)
	for seg, i in parts {
		camel := to_camel(seg, context.temp_allocator)
		if !is_ident(camel) {
			strings.builder_destroy(&b)
			return "", false
		}
		if i > 0 {
			strings.write_byte(&b, '.')
		}
		strings.write_string(&b, camel)
	}
	return strings.to_string(b), true
}

// command_group_leaf maps an application command to its group and camelCase leaf:
// "notes:create" -> ("notes","create") and a single-segment "greet" -> ("","greet")
// (an ungrouped top-level command). ok=false for zero or 3+ segments, or a segment
// that is not a valid identifier after camelCasing.
command_group_leaf :: proc(command: string, allocator := context.allocator) -> (group: string, leaf: string, ok: bool) {
	segments := strings.split(command, ":", context.temp_allocator)
	switch len(segments) {
	case 1:
		l := to_camel(segments[0], context.temp_allocator)
		if !is_ident(l) {
			return "", "", false
		}
		return "", strings.clone(l, allocator), true
	case 2:
		g := to_camel(segments[0], context.temp_allocator)
		l := to_camel(segments[1], context.temp_allocator)
		if !is_ident(g) || !is_ident(l) {
			return "", "", false
		}
		return strings.clone(g, allocator), strings.clone(l, allocator), true
	}
	return "", "", false
}

// to_camel converts a kebab-case segment to camelCase: "open-file" -> "openFile".
// A segment with no dashes is returned unchanged.
@(private)
to_camel :: proc(segment: string, allocator := context.allocator) -> string {
	if !strings.contains(segment, "-") {
		return strings.clone(segment, allocator)
	}
	b := strings.builder_make(allocator)
	upper_next := false
	for r in segment {
		if r == '-' {
			upper_next = true
			continue
		}
		if upper_next && r >= 'a' && r <= 'z' {
			strings.write_rune(&b, r - ('a' - 'A'))
		} else {
			strings.write_rune(&b, r)
		}
		upper_next = false
	}
	return strings.to_string(b)
}

// is_ident reports whether `s` is a valid JavaScript identifier (ASCII subset: a
// leading letter/underscore/$ then letters/digits/underscore/$). Enough for the
// generated wrapper names.
@(private)
is_ident :: proc(s: string) -> bool {
	if s == "" {
		return false
	}
	for r, i in s {
		is_alpha := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r == '_' || r == '$'
		is_digit := r >= '0' && r <= '9'
		if i == 0 {
			if !is_alpha {
				return false
			}
		} else if !is_alpha && !is_digit {
			return false
		}
	}
	return true
}
