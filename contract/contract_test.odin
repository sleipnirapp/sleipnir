package contract

import "base:runtime"
import "core:strings"
import "core:testing"

// Contract type-system + JSON determinism units (prompt §24). The walk is exercised
// against real `type_info_of` inputs (F2's mechanism) and the JSON is asserted for
// content, stable ordering, and byte-identical regeneration.

Reason :: enum {
	Created,
	Updated,
	Imported,
}

Sample_Note :: struct {
	title:   string        `json:"title"`,
	content: string        `json:"content"`,
	pinned:  bool          `json:"pinned"`,
	order:   int           `json:"order"`,
	tags:    []string      `json:"tags"`,
	note:    Maybe(string) `json:"note"`,
	reason:  Reason        `json:"reason"`,
	blob:    Bytes         `json:"blob"`,
}

Bytes :: distinct string

Empty :: struct {}

Bad_Map :: struct {
	lookup: map[string]int `json:"lookup"`,
}

Bad_Bytes :: struct {
	raw: []u8 `json:"raw"`,
}

@(test)
walk_classifies_supported_types :: proc(t: ^testing.T) {
	m := model_make(context.temp_allocator)
	name, has, err := resolve_payload(&m, type_info_of(Sample_Note))
	testing.expect_value(t, err.message, "")
	testing.expect_value(t, has, true)
	testing.expect_value(t, name, "Sample_Note")

	def := m.types["Sample_Note"]
	// Declaration order is preserved.
	testing.expect_value(t, def.fields[0].name, "title")
	testing.expect_value(t, def.fields[0].type, "string")
	testing.expect_value(t, def.fields[2].type, "boolean")
	testing.expect_value(t, def.fields[3].type, "number")
	testing.expect_value(t, def.fields[4].type, "string[]")
	// Maybe -> optional.
	testing.expect_value(t, def.fields[5].name, "note")
	testing.expect_value(t, def.fields[5].optional, true)
	testing.expect_value(t, def.fields[5].type, "string")
	// enum -> named type + registered.
	testing.expect_value(t, def.fields[6].type, "Reason")
	testing.expect_value(t, def.fields[7].type, "bytes")

	enum_def, has_enum := m.enums["Reason"]
	testing.expect(t, has_enum)
	testing.expect_value(t, len(enum_def.members), 3)
	testing.expect_value(t, enum_def.members[2].name, "Imported")
	testing.expect_value(t, enum_def.members[2].value, i64(2))
}

@(test)
empty_struct_is_no_payload :: proc(t: ^testing.T) {
	m := model_make(context.temp_allocator)
	name, has, err := resolve_payload(&m, type_info_of(Empty))
	testing.expect_value(t, err.message, "")
	testing.expect_value(t, has, false)
	testing.expect_value(t, name, "")
}

@(test)
map_field_is_rejected :: proc(t: ^testing.T) {
	m := model_make(context.temp_allocator)
	_, _, err := resolve_payload(&m, type_info_of(Bad_Map))
	testing.expect(t, err.message != "")
	testing.expect(t, strings.contains(err.message, "Bad_Map.lookup"))
}

@(test)
bare_byte_slice_is_rejected :: proc(t: ^testing.T) {
	m := model_make(context.temp_allocator)
	_, _, err := resolve_payload(&m, type_info_of(Bad_Bytes))
	testing.expect(t, err.message != "")
	testing.expect(t, strings.contains(err.message, "Bad_Bytes.raw"))
}

// Representative spec fixtures. Kept as file-scope values so their slice fields do
// not live on a returning proc's stack frame.
@(private = "file")
SAMPLE_COMMANDS := []Command_Spec{{name = "notes:create", req_info = type_info_of(Sample_Note), res_info = type_info_of(Sample_Note)}}
@(private = "file")
SAMPLE_CAPS := []Capability_Spec {
	{
		command = "sleipnir:dialog:open-file",
		permission = "dialog.open",
		req_info = type_info_of(Empty),
		res_info = type_info_of(Sample_Note),
		platforms = {"tested", "planned", "planned"},
	},
}
@(private = "file")
SAMPLE_EVENTS := []Event_Spec{{name = "notes:changed", payload_info = type_info_of(Sample_Note), scope = "app"}}
@(private = "file")
SAMPLE_ERRORS := []string{"CAPABILITY_DENIED", "PATH_NOT_ALLOWED"}
@(private = "file")
SAMPLE_PERMS := []string{"dialog.open"}
@(private = "file")
SAMPLE_GRANTS := []Grant{{name = "dialog.open", enabled = true}}
@(private = "file")
SAMPLE_SCOPES := []Fs_Scope{{root = "$USER_SELECTED", mode = "read"}}

@(private = "file")
sample_spec :: proc() -> Spec {
	return Spec {
		app_name = "Sample",
		app_version = "0.3.0-alpha",
		app_identifier = "com.example.sample",
		runtime_version = "0.3.0-alpha",
		sdk_compatibility = "@sleipnir/runtime",
		protocol_version = 1,
		commands = SAMPLE_COMMANDS,
		capabilities = SAMPLE_CAPS,
		events = SAMPLE_EVENTS,
		errors = SAMPLE_ERRORS,
		permissions = SAMPLE_PERMS,
		grants = SAMPLE_GRANTS,
		fs_scopes = SAMPLE_SCOPES,
		platforms = {"tested", "planned", "planned"},
	}
}

@(test)
json_contains_mapped_names :: proc(t: ^testing.T) {
	spec := sample_spec()
	r, err := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	testing.expect_value(t, err.message, "")

	json := emit_json(spec, &r, context.temp_allocator)
	// Capability wire name is mapped to its dotted TS name.
	testing.expect(t, strings.contains(json, "\"dialog.openFile\""))
	testing.expect(t, strings.contains(json, "\"command\": \"sleipnir:dialog:open-file\""))
	testing.expect(t, strings.contains(json, "\"implementedBy\": \"odin\""))
	testing.expect(t, strings.contains(json, "\"schemaVersion\": 1"))
	testing.expect(t, strings.contains(json, "\"reason\": {\"type\": \"Reason\""))
	testing.expect(t, strings.contains(json, "\"note\": {\"type\": \"string\", \"optional\": true}"))
	// Enum listed with member names in order.
	testing.expect(t, strings.contains(json, "\"Reason\": [\"Created\", \"Updated\", \"Imported\"]"))
}

@(test)
json_regeneration_is_byte_identical :: proc(t: ^testing.T) {
	spec := sample_spec()
	r1, _ := build(spec, context.temp_allocator)
	j1 := emit_json(spec, &r1, context.temp_allocator)
	resolved_destroy(&r1)
	r2, _ := build(spec, context.temp_allocator)
	j2 := emit_json(spec, &r2, context.temp_allocator)
	resolved_destroy(&r2)
	testing.expect_value(t, j1, j2)
	// No timestamp/path leakage.
	testing.expect(t, !strings.contains(j1, "/home/"))
}

@(test)
duplicate_wrapper_path_fails :: proc(t: ^testing.T) {
	// Two capabilities mapping to the same dotted name abort generation.
	spec := Spec {
		capabilities = {
			{command = "sleipnir:dialog:open-file", permission = "dialog.open", req_info = type_info_of(Empty), res_info = type_info_of(Empty), platforms = {"tested", "planned", "planned"}},
			{command = "sleipnir:dialog:open-file", permission = "dialog.open", req_info = type_info_of(Empty), res_info = type_info_of(Empty), platforms = {"tested", "planned", "planned"}},
		},
	}
	r, err := build(spec, context.temp_allocator)
	resolved_destroy(&r)
	testing.expect(t, err.message != "")
	testing.expect(t, strings.contains(err.message, "same wrapper path"))
}

@(test)
capability_namespace_mapping :: proc(t: ^testing.T) {
	d1, ok1 := capability_dotted("sleipnir:dialog:open-file", context.temp_allocator)
	testing.expect(t, ok1)
	testing.expect_value(t, d1, "dialog.openFile")
	d2, ok2 := capability_dotted("sleipnir:fs:read-text", context.temp_allocator)
	testing.expect(t, ok2)
	testing.expect_value(t, d2, "fs.readText")

	g, l, ok3 := command_group_leaf("notes:create", context.temp_allocator)
	testing.expect(t, ok3)
	testing.expect_value(t, g, "notes")
	testing.expect_value(t, l, "create")
}

// runtime import kept meaningful for type_info_of usage.
_ :: runtime.Type_Info

@(test)
ts_contract_emits_types_and_enums :: proc(t: ^testing.T) {
	spec := sample_spec()
	r, _ := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	ts := emit_app_contract_ts(&r, context.temp_allocator)
	testing.expect(t, strings.contains(ts, "// Code generated by `sleipnir generate`. DO NOT EDIT."))
	testing.expect(t, strings.contains(ts, "export interface Sample_Note {"))
	// Bytes -> base64 string; enum -> named numeric enum; Maybe -> optional prop.
	testing.expect(t, strings.contains(ts, "blob: string;"))
	testing.expect(t, strings.contains(ts, "note?: string;"))
	testing.expect(t, strings.contains(ts, "reason: Reason;"))
	testing.expect(t, strings.contains(ts, "export enum Reason {"))
	testing.expect(t, strings.contains(ts, "Imported = 2,"))
}

@(test)
ts_api_emits_command_wrappers :: proc(t: ^testing.T) {
	spec := sample_spec()
	r, _ := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	ts := emit_app_api_ts(&r, context.temp_allocator)
	testing.expect(t, strings.contains(ts, "import { invoke, listen } from \"@sleipnir/runtime\";"))
	testing.expect(t, strings.contains(ts, "export const commands = {"))
	testing.expect(t, strings.contains(ts, "create(request: t.Sample_Note): Promise<t.Sample_Note>"))
	testing.expect(t, strings.contains(ts, "return invoke(\"notes:create\", request);"))
	testing.expect(t, strings.contains(ts, "changed(handler: (payload: t.Sample_Note) => void)"))
}

@(test)
ts_runtime_api_emits_capability_groups :: proc(t: ^testing.T) {
	spec := sample_spec()
	r, _ := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	ts := emit_runtime_api_ts(&r, context.temp_allocator)
	testing.expect(t, strings.contains(ts, "import { invoke } from \"../invoke.ts\";"))
	testing.expect(t, strings.contains(ts, "export const dialog = {"))
	// An empty (Empty struct) request maps to a no-argument method.
	testing.expect(t, strings.contains(ts, "openFile(): Promise<t.Sample_Note>"))
	testing.expect(t, strings.contains(ts, "return invoke(\"sleipnir:dialog:open-file\");"))

	cts := emit_runtime_contract_ts(spec, &r, context.temp_allocator)
	testing.expect(t, strings.contains(cts, "export type SleipnirErrorCode ="))
	testing.expect(t, strings.contains(cts, "| \"CAPABILITY_DENIED\""))
}
