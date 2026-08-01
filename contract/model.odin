package contract

import "base:runtime"
import "core:strings"

// The contract type system (ticket C1/F2, docs/application-contract.md). One
// deliberately-limited model, walked from the `^Type_Info` the runtime captured at
// registration (req_info / res_info / payload_info). The walk runs ONLY here, in
// the generate binary — never on the dispatch path — so "no runtime reflection"
// holds for routing while the contract and the wire cannot desync (both derive from
// the same `json:"…"` tags and the same types).
//
// Supported: bool; i8..i32/u8..u32/f32/f64 -> number; i64/u64 -> number (>2^53
// caveat); string; enum -> named TS enum; struct -> interface (nested recurse);
// []T / [N]T -> T[]; Maybe(T) field -> optional; Bytes -> base64 string (see the
// Bytes note in typescript.odin); json.Value -> unknown (reserved runtime events).
//
// Rejected, naming Parent.field: raw pointers, procedures, maps, bare []u8 (use
// Bytes), arbitrary unions. The rejection message is what `sleipnir generate` prints
// before exiting non-zero.
//
// Self-referential struct types ARE supported: a field that reaches back to a struct
// still being registered (only legal in Odin through a slice or Maybe, never a bare
// embed) resolves to that struct's name, yielding a recursive TS interface — e.g. a
// menu item whose `children` are menu items. The walk stays finite because the outer
// frame owns the one registration; the inner reference only needs the name.

// Contract_Error carries a rejection message; "" means success. Distinct from the
// runtime's Command_Error — contract failures are CLI-level, not wire codes.
Contract_Error :: struct {
	message: string,
}

// A resolved struct field in the model: its wire name, its type descriptor, and
// whether it is optional (a Maybe field).
Field_Def :: struct {
	name:     string,
	type:     string, // "boolean" | "number" | "string" | "bytes" | "unknown" | <TypeName> | "<inner>[]"
	optional: bool,
}

Type_Def :: struct {
	name:   string,
	fields: [dynamic]Field_Def, // declaration order (offset order from Type_Info_Struct)
}

Enum_Member :: struct {
	name:  string,
	value: i64,
}

Enum_Def :: struct {
	name:    string,
	members: [dynamic]Enum_Member,
}

// The model accumulated by the walk: the deduplicated struct and enum tables shared
// across every command/capability/event/task. `building` guards against recursive
// types during the walk.
Model :: struct {
	types:     map[string]Type_Def,
	enums:     map[string]Enum_Def,
	building:  map[string]bool,
	allocator: runtime.Allocator,
}

model_make :: proc(allocator := context.allocator) -> Model {
	return Model {
		types = make(map[string]Type_Def, allocator),
		enums = make(map[string]Enum_Def, allocator),
		building = make(map[string]bool, allocator),
		allocator = allocator,
	}
}

model_destroy :: proc(m: ^Model) {
	for _, def in m.types {
		delete(def.fields)
	}
	for _, def in m.enums {
		delete(def.members)
	}
	delete(m.types)
	delete(m.enums)
	delete(m.building)
}

// resolve_payload describes a top-level request/response/event payload type. A
// struct with no fields (anonymous `struct {}` or a named Empty) is "no payload"
// (has_payload=false, name ""). A named struct with fields is registered and
// referenced by name. Anything else is an error.
resolve_payload :: proc(m: ^Model, ti: ^runtime.Type_Info) -> (name: string, has_payload: bool, err: Contract_Error) {
	tname, base, _ := named_of(ti)
	st, is_struct := base.variant.(runtime.Type_Info_Struct)
	if !is_struct {
		return "", false, Contract_Error{message = strings.concatenate({"top-level payload is not a struct: ", type_label(ti)}, m.allocator)}
	}
	if st.field_count == 0 {
		return "", false, {}
	}
	if tname == "" {
		return "", false, Contract_Error{message = "top-level payload struct must be a named type"}
	}
	if e := register_struct(m, tname, base, st); e.message != "" {
		return "", false, e
	}
	return tname, true, {}
}

// register_struct records a named struct's fields into the model (idempotent for a
// name already fully built). A field that refers back to a struct currently being
// built is a recursive reference: the outer frame is already registering that name,
// so the reference resolves to it (return success) rather than walking it again —
// this is what makes a self-referential type like Menu_Item_Request terminate.
@(private)
register_struct :: proc(m: ^Model, name: string, base: ^runtime.Type_Info, st: runtime.Type_Info_Struct) -> Contract_Error {
	if _, done := m.types[name]; done {
		return {}
	}
	if m.building[name] {
		return {}
	}
	m.building[name] = true

	def := Type_Def {
		name   = name,
		fields = make([dynamic]Field_Def, m.allocator),
	}
	names := st.names[:st.field_count]
	types := st.types[:st.field_count]
	tags := st.tags[:st.field_count]
	for fname, i in names {
		wire_name, skip := field_wire_name(fname, tags[i])
		if skip {
			continue
		}
		type_str, optional, ferr := field_type(m, types[i], name, wire_name)
		if ferr.message != "" {
			delete(def.fields)
			delete_key(&m.building, name)
			return ferr
		}
		append(&def.fields, Field_Def{name = wire_name, type = type_str, optional = optional})
	}

	m.types[name] = def
	m.building[name] = false
	return {}
}

// field_type describes a struct field's type and whether it is optional. A Maybe(T)
// field is optional with the inner type T; every other field is required.
@(private)
field_type :: proc(m: ^Model, ti: ^runtime.Type_Info, parent, field: string) -> (type_str: string, optional: bool, err: Contract_Error) {
	if inner, is_maybe := maybe_inner(ti); is_maybe {
		t, e := describe(m, inner, parent, field)
		return t, true, e
	}
	t, e := describe(m, ti, parent, field)
	return t, false, e
}

// describe returns the contract type descriptor for a type, registering nested
// structs/enums as it goes. parent/field name the site for error messages.
@(private)
describe :: proc(m: ^Model, ti: ^runtime.Type_Info, parent, field: string) -> (string, Contract_Error) {
	// Named types first: Bytes (distinct string), json.Value (unknown), and named
	// structs/enums keep their name; other named scalars fall through to their base.
	if named, base, is_named := named_of(ti); is_named {
		if named == "Bytes" {
			return "bytes", {}
		}
		if named == "Value" {
			// json.Value — an arbitrary tree; allowed only as "unknown" (reserved
			// runtime events carry it). It is deliberately not a first-class type.
			return "unknown", {}
		}
		#partial switch bv in base.variant {
		case runtime.Type_Info_Struct:
			if e := register_struct(m, named, base, bv); e.message != "" {
				return "", e
			}
			return named, {}
		case runtime.Type_Info_Enum:
			register_enum(m, named, bv)
			return named, {}
		}
		return describe(m, base, parent, field)
	}

	#partial switch v in ti.variant {
	case runtime.Type_Info_Boolean:
		return "boolean", {}
	case runtime.Type_Info_Integer, runtime.Type_Info_Float:
		return "number", {}
	case runtime.Type_Info_String:
		return "string", {}
	case runtime.Type_Info_Slice:
		return describe_elems(m, v.elem, parent, field)
	case runtime.Type_Info_Array:
		return describe_elems(m, v.elem, parent, field)
	case runtime.Type_Info_Dynamic_Array:
		return describe_elems(m, v.elem, parent, field)
	}
	return "", unsupported(m, parent, field, ti)
}

// describe_elems handles a []T / [N]T element type, rejecting a bare []u8 (which
// must ride the Bytes type rather than bloating into a JSON number array).
@(private)
describe_elems :: proc(m: ^Model, elem: ^runtime.Type_Info, parent, field: string) -> (string, Contract_Error) {
	if is_byte(elem) {
		return "", Contract_Error{message = strings.concatenate({"bare []u8 is not a contract type (use Bytes) at ", parent, ".", field}, m.allocator)}
	}
	inner, e := describe(m, elem, parent, field)
	if e.message != "" {
		return "", e
	}
	return strings.concatenate({inner, "[]"}, m.allocator), {}
}

@(private)
register_enum :: proc(m: ^Model, name: string, e: runtime.Type_Info_Enum) {
	if _, done := m.enums[name]; done {
		return
	}
	def := Enum_Def {
		name    = name,
		members = make([dynamic]Enum_Member, m.allocator),
	}
	for member_name, i in e.names {
		append(&def.members, Enum_Member{name = member_name, value = i64(e.values[i])})
	}
	m.enums[name] = def
}

// --- Type_Info helpers --------------------------------------------------------

// named_of unwraps a Type_Info_Named, returning its name and base; for an unnamed
// type it returns ("", ti, false).
@(private)
named_of :: proc(ti: ^runtime.Type_Info) -> (name: string, base: ^runtime.Type_Info, is_named: bool) {
	if n, ok := ti.variant.(runtime.Type_Info_Named); ok {
		return n.name, n.base, true
	}
	return "", ti, false
}

// maybe_inner detects a Maybe(T) field — a union with a single variant that admits
// nil — and returns its inner type T.
@(private)
maybe_inner :: proc(ti: ^runtime.Type_Info) -> (^runtime.Type_Info, bool) {
	base := ti
	if n, ok := ti.variant.(runtime.Type_Info_Named); ok {
		base = n.base
	}
	if u, ok := base.variant.(runtime.Type_Info_Union); ok {
		if len(u.variants) == 1 && !u.no_nil {
			return u.variants[0], true
		}
	}
	return nil, false
}

// is_byte reports whether a type is u8 (so a []u8 can be rejected in favour of
// Bytes).
@(private)
is_byte :: proc(ti: ^runtime.Type_Info) -> bool {
	base := ti
	if n, ok := ti.variant.(runtime.Type_Info_Named); ok {
		base = n.base
	}
	if i, ok := base.variant.(runtime.Type_Info_Integer); ok {
		return base.size == 1 && !i.signed
	}
	return false
}

// field_wire_name resolves a field's wire name from its json tag (the part before
// any comma), falling back to the Odin field name; a `json:"-"` tag skips the field.
@(private)
field_wire_name :: proc(odin_name, tag: string) -> (name: string, skip: bool) {
	json_tag := tag_get(tag, "json")
	if json_tag == "-" {
		return "", true
	}
	if json_tag == "" {
		return odin_name, false
	}
	if comma := strings.index_byte(json_tag, ','); comma >= 0 {
		return json_tag[:comma], false
	}
	return json_tag, false
}

// tag_get extracts a `key:"value"` pair from a raw struct tag string. A tiny
// dependency-free parser (avoids reflect.struct_tag_get, which wants a distinct
// Struct_Tag type; the raw string is what Type_Info_Struct carries).
@(private)
tag_get :: proc(tag, key: string) -> string {
	rest := tag
	for len(rest) > 0 {
		// skip leading spaces
		for len(rest) > 0 && rest[0] == ' ' {
			rest = rest[1:]
		}
		colon := strings.index_byte(rest, ':')
		if colon < 0 {
			break
		}
		k := rest[:colon]
		rest = rest[colon + 1:]
		if len(rest) == 0 || rest[0] != '"' {
			break
		}
		rest = rest[1:]
		end := strings.index_byte(rest, '"')
		if end < 0 {
			break
		}
		v := rest[:end]
		rest = rest[end + 1:]
		if k == key {
			return v
		}
	}
	return ""
}

// type_label is a best-effort human name for a type in an error message.
@(private)
type_label :: proc(ti: ^runtime.Type_Info) -> string {
	if n, ok := ti.variant.(runtime.Type_Info_Named); ok {
		return n.name
	}
	return "<anonymous>"
}

@(private)
unsupported :: proc(m: ^Model, parent, field: string, ti: ^runtime.Type_Info) -> Contract_Error {
	return Contract_Error {
		message = strings.concatenate({"unsupported contract type at ", parent, ".", field, " (", type_label(ti), ")"}, m.allocator),
	}
}
