package main

// Wire-contract tests for the Notes command payloads. Type-checking proves the Odin
// structs compile, but it cannot prove their JSON field names match what the
// frontend sends and reads (frontend/src/api.ts). These focused units marshal each
// response and unmarshal each request, asserting the exact keys cross the bridge —
// the one integration a compile can't catch. They are pure (no store, no window),
// so they run headless; the package links GTK + SQLite only because the rest of the
// package does, not because these tests need them.

import "core:encoding/json"
import "core:strings"
import "core:testing"
import store "store"

// Marshal `value` and assert the JSON contains each expected `"key":` — the names
// the frontend depends on.
@(private = "file")
expect_keys :: proc(t: ^testing.T, value: any, keys: []string) {
	data, err := json.marshal(value, allocator = context.temp_allocator)
	testing.expect_value(t, err, nil)
	text := string(data)
	for key in keys {
		needle := strings.concatenate({"\"", key, "\":"}, context.temp_allocator)
		testing.expectf(t, strings.contains(text, needle), "expected key %q in %s", key, text)
	}
}

@(test)
summaries_response_wire_shape :: proc(t: ^testing.T) {
	res := Summaries_Response {
		notes = {{id = 1, title = "T", updated = 5, snippet = "s"}},
	}
	expect_keys(t, res, {"notes"})
	// Each summary row carries exactly the fields the list view reads.
	expect_keys(t, res.notes[0], {"id", "title", "updated", "snippet"})
}

@(test)
note_response_wire_shape :: proc(t: ^testing.T) {
	res := Note_Response {
		note = store.Note{id = 1, title = "T", body = "B", created = 2, updated = 3},
	}
	expect_keys(t, res, {"note"})
	expect_keys(t, res.note, {"id", "title", "body", "created", "updated"})
}

@(test)
export_response_wire_shape :: proc(t: ^testing.T) {
	// Export is data-only now: a JSON string the frontend writes via fs.writeText.
	expect_keys(t, Export_Response{content = "[]"}, {"content"})
	expect_keys(t, Export_Item{title = "T", content = "B"}, {"title", "content"})
}

@(test)
import_report_wire_shape :: proc(t: ^testing.T) {
	res := Import_Report {
		added     = 2,
		skipped   = 1,
		warnings  = {{source = "entry 3", code = .Invalid_Entry, message = "bad"}},
		cancelled = false,
	}
	expect_keys(t, res, {"added", "skipped", "warnings", "cancelled"})
	expect_keys(t, res.warnings[0], {"source", "code", "message"})
}

@(test)
import_request_decodes_from_frontend_json :: proc(t: ^testing.T) {
	// The discriminated request the frontend sends via tasks.start("notes:import").
	// Import_Source is an enum: its numeric wire value maps to the generated TS enum.
	req: Import_Request
	testing.expect_value(
		t,
		json.unmarshal_string(`{"source":1,"path":"/tmp/notes","authId":"auth-1"}`, &req, allocator = context.temp_allocator),
		nil,
	)
	testing.expect_value(t, req.source, Import_Source.Markdown_Directory)
	testing.expect_value(t, req.path, "/tmp/notes")
	testing.expect_value(t, req.auth_id, "auth-1")
}

@(test)
requests_decode_from_frontend_json :: proc(t: ^testing.T) {
	// The exact payload shapes frontend/src/api.ts sends.
	id: Id_Request
	testing.expect_value(t, json.unmarshal_string(`{"id":42}`, &id, allocator = context.temp_allocator), nil)
	testing.expect_value(t, id.id, i64(42))

	content: Content_Request
	testing.expect_value(
		t,
		json.unmarshal_string(`{"title":"A","body":"B"}`, &content, allocator = context.temp_allocator),
		nil,
	)
	testing.expect_value(t, content.title, "A")
	testing.expect_value(t, content.body, "B")

	upd: Update_Request
	testing.expect_value(
		t,
		json.unmarshal_string(`{"id":7,"title":"A","body":"B"}`, &upd, allocator = context.temp_allocator),
		nil,
	)
	testing.expect_value(t, upd.id, i64(7))

	q: Search_Request
	testing.expect_value(
		t,
		json.unmarshal_string(`{"query":"milk"}`, &q, allocator = context.temp_allocator),
		nil,
	)
	testing.expect_value(t, q.query, "milk")
}
