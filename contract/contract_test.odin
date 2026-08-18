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

// Reserved-namespace request/response fixtures (0.4.0 ticket 12): stand-ins for the runtime's
// window/menu/tray/application capability payloads, used to prove the runtime TS slice emits those
// namespaces from the registry.
Sample_Window_Ref :: struct {
	id: string `json:"id"`,
}
Sample_Window_Info :: struct {
	id:    string `json:"id"`,
	title: string `json:"title"`,
}

// A self-referential type — a tree node whose children are tree nodes — modelling the shape of the
// menu payload (Menu_Item_Request.children). It must resolve to a recursive interface, not reject.
Sample_Tree :: struct {
	label:    string        `json:"label"`,
	children: []Sample_Tree `json:"children"`,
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
SAMPLE_WINDOWS := []Window_Decl {
	{id = "main", initial = true, close_behavior = "destroy", participates_in_lifetime = true, route = "/index.html"},
}
// Reserved window/menu/tray/application capabilities, as the runtime registry serves them (0.4.0
// ticket 12). Used to prove the generated runtime TS slice carries these namespaces.
@(private = "file")
NS_CAPS := []Capability_Spec {
	{command = "sleipnir:window:create", permission = "window.create", req_info = type_info_of(Sample_Window_Ref), res_info = type_info_of(Sample_Window_Info), platforms = {"tested", "planned", "planned"}},
	{command = "sleipnir:window:show", permission = "window.manage", req_info = type_info_of(Sample_Window_Ref), res_info = type_info_of(Empty), platforms = {"tested", "planned", "planned"}},
	{command = "sleipnir:menu:set-application", permission = "menu.manage", req_info = type_info_of(Empty), res_info = type_info_of(Empty), platforms = {"tested", "planned", "planned"}},
	{command = "sleipnir:tray:set-tooltip", permission = "tray.manage", req_info = type_info_of(Empty), res_info = type_info_of(Empty), platforms = {"tested", "planned", "planned"}},
	{command = "sleipnir:application:exit", permission = "application.exit", req_info = type_info_of(Empty), res_info = type_info_of(Empty), platforms = {"tested", "planned", "planned"}},
}

@(private = "file")
sample_spec :: proc() -> Spec {
	return Spec {
		app_name = "Sample",
		app_version = "0.5.0-alpha",
		app_identifier = "com.example.sample",
		runtime_version = "0.5.0-alpha",
		sdk_compatibility = "@sleipnir/runtime",
		protocol_version = 1,
		lifetime = "exit-on-last-window-close",
		startup = "visible",
		windows = SAMPLE_WINDOWS,
		default_window = "main",
		tray = {enabled = false, id = ""},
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
json_emits_url_schemes_policy :: proc(t: ^testing.T) {
	// The configured safe-external-URL allowlist (0.5.0 §6/§19) is recorded as a top-level policy
	// list, mirroring filesystemScopes. An app that grants shell.openExternal carries its effective
	// schemes; one that does not emits an empty array.
	spec := sample_spec()
	spec.url_schemes = []string{"http", "https", "mailto"}
	r, err := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	testing.expect_value(t, err.message, "")
	json := emit_json(spec, &r, context.temp_allocator)
	testing.expect(t, strings.contains(json, "\"urlSchemes\": [\"http\", \"https\", \"mailto\"]"))

	spec.url_schemes = nil
	r2, _ := build(spec, context.temp_allocator)
	defer resolved_destroy(&r2)
	json2 := emit_json(spec, &r2, context.temp_allocator)
	testing.expect(t, strings.contains(json2, "\"urlSchemes\": []"))
}

@(test)
json_emits_deep_link_schemes_policy :: proc(t: ^testing.T) {
	// The configured deep-link scheme allowlist (0.5.0 §7/§19) is recorded as a top-level policy list,
	// mirroring urlSchemes. An app that declares deep-link schemes carries them in declared order; one
	// that declares none emits an empty array.
	spec := sample_spec()
	spec.deep_link_schemes = []string{"myapp", "sleipnir"}
	r, err := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	testing.expect_value(t, err.message, "")
	json := emit_json(spec, &r, context.temp_allocator)
	testing.expect(t, strings.contains(json, "\"deepLinkSchemes\": [\"myapp\", \"sleipnir\"]"))

	spec.deep_link_schemes = nil
	r2, _ := build(spec, context.temp_allocator)
	defer resolved_destroy(&r2)
	json2 := emit_json(spec, &r2, context.temp_allocator)
	testing.expect(t, strings.contains(json2, "\"deepLinkSchemes\": []"))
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
ts_api_omits_unused_imports_when_app_has_no_commands_or_events :: proc(t: ^testing.T) {
	// An app that uses only reserved built-in capabilities (e.g. the capability showcase)
	// registers no commands of its own and declares no events, so the per-app api file must
	// import neither `invoke` nor `listen` — a strict `tsc` (noUnusedLocals) rejects an unused
	// import, which would break the production build. Regression for the 0.5.0 release-hardening
	// showcase build.
	spec := Spec {
		runtime_version = "0.5.0-alpha",
	}
	r, _ := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	ts := emit_app_api_ts(&r, context.temp_allocator)
	testing.expect(t, !strings.contains(ts, "invoke"))
	testing.expect(t, !strings.contains(ts, "listen"))
	testing.expect(t, !strings.contains(ts, "import {"))
}

@(test)
ts_api_imports_only_invoke_when_app_has_commands_but_no_events :: proc(t: ^testing.T) {
	// Commands without events → `invoke` is used, `listen` is not, so only `invoke` is imported.
	spec := Spec {
		runtime_version = "0.5.0-alpha",
		commands        = SAMPLE_COMMANDS,
	}
	r, _ := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	ts := emit_app_api_ts(&r, context.temp_allocator)
	testing.expect(t, strings.contains(ts, "import { invoke } from \"@sleipnir/runtime\";"))
	testing.expect(t, !strings.contains(ts, "listen"))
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

// --- 0.4.0 ticket 12: declarative metadata + reserved-namespace generation -----

@(test)
json_includes_declarative_metadata :: proc(t: ^testing.T) {
	spec := sample_spec()
	r, err := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	testing.expect_value(t, err.message, "")

	json := emit_json(spec, &r, context.temp_allocator)
	// Lifetime + startup ride inside the application object (prompt §24).
	testing.expect(t, strings.contains(json, "\"lifetime\": \"exit-on-last-window-close\""))
	testing.expect(t, strings.contains(json, "\"startup\": \"visible\""))
	// Declared windows, keyed by id, with the fixed field order.
	testing.expect(t, strings.contains(json, "\"main\": {\"initial\": true, \"closeBehavior\": \"destroy\", \"participatesInLifetime\": true, \"route\": \"/index.html\"}"))
	testing.expect(t, strings.contains(json, "\"defaultWindow\": \"main\""))
	// Static tray declaration (disabled in this fixture).
	testing.expect(t, strings.contains(json, "\"tray\": {\"enabled\": false, \"id\": \"\"}"))
}

@(test)
json_tray_enabled_records_id :: proc(t: ^testing.T) {
	spec := sample_spec()
	spec.tray = {enabled = true, id = "main"}
	r, _ := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	json := emit_json(spec, &r, context.temp_allocator)
	testing.expect(t, strings.contains(json, "\"tray\": {\"enabled\": true, \"id\": \"main\"}"))
}

// A pre-0.4 spec (no lifetime spelling) omits the lifetime/startup keys, keeping the older
// application shape byte-stable; the structural windows/tray sections stay present-but-empty.
@(test)
json_omits_lifetime_for_pre_0_4_spec :: proc(t: ^testing.T) {
	spec := sample_spec()
	spec.lifetime = ""
	spec.startup = ""
	spec.windows = {}
	spec.default_window = ""
	r, _ := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	json := emit_json(spec, &r, context.temp_allocator)
	testing.expect(t, !strings.contains(json, "\"lifetime\":"))
	testing.expect(t, !strings.contains(json, "\"startup\":"))
	testing.expect(t, strings.contains(json, "\"windows\": {}"))
	testing.expect(t, strings.contains(json, "\"defaultWindow\": \"\""))
}

@(test)
recursive_type_resolves_to_self_reference :: proc(t: ^testing.T) {
	spec := Spec {
		commands = {{name = "tree:set", req_info = type_info_of(Sample_Tree), res_info = type_info_of(Empty)}},
	}
	r, err := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	testing.expect_value(t, err.message, "")
	// The field carries the self type; the walk terminated instead of erroring or looping.
	def := r.model.types["Sample_Tree"]
	testing.expect_value(t, def.fields[1].name, "children")
	testing.expect_value(t, def.fields[1].type, "Sample_Tree[]")
	// The generated TS is a valid recursive interface.
	ts := emit_app_contract_ts(&r, context.temp_allocator)
	testing.expect(t, strings.contains(ts, "export interface Sample_Tree {"))
	testing.expect(t, strings.contains(ts, "children: Sample_Tree[];"))
}

@(test)
ts_runtime_api_emits_reserved_namespaces :: proc(t: ^testing.T) {
	// A spec carrying the window/menu/tray/application capabilities exactly as the runtime registry
	// serves them: the generated universal slice must expose each as its own namespace object
	// (prompt §25), with the wire name and typed payloads wired through.
	spec := Spec {
		runtime_version = "0.5.0-alpha",
		capabilities    = NS_CAPS,
		errors          = SAMPLE_ERRORS,
	}
	r, err := build(spec, context.temp_allocator)
	defer resolved_destroy(&r)
	testing.expect_value(t, err.message, "")

	api := emit_runtime_api_ts(&r, context.temp_allocator)
	testing.expect(t, strings.contains(api, "export const window = {"))
	testing.expect(t, strings.contains(api, "export const menu = {"))
	testing.expect(t, strings.contains(api, "export const tray = {"))
	testing.expect(t, strings.contains(api, "export const application = {"))
	// A window method wraps its wire command with its typed request/response.
	testing.expect(t, strings.contains(api, "create(request: t.Sample_Window_Ref): Promise<t.Sample_Window_Info>"))
	testing.expect(t, strings.contains(api, "return invoke(\"sleipnir:window:create\", request);"))
	// An empty-request/empty-response capability becomes a no-arg method resolving to void.
	testing.expect(t, strings.contains(api, "setTooltip(): Promise<void>"))
	testing.expect(t, strings.contains(api, "return invoke(\"sleipnir:tray:set-tooltip\");"))

	// The contract slice carries the window payload types + the error-code union.
	cts := emit_runtime_contract_ts(spec, &r, context.temp_allocator)
	testing.expect(t, strings.contains(cts, "export interface Sample_Window_Info {"))
	testing.expect(t, strings.contains(cts, "export type SleipnirErrorCode ="))
}
