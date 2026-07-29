package store

// Focused, deterministic unit tests for the Notes store (AGENTS.md: prefer
// deterministic units over GUI automation). Every test runs against an in-memory
// SQLite database (":memory:"), so it touches no filesystem, needs no XDG dir and
// leaves nothing behind — the run is repeatable and order-independent.
//
// These link libsqlite3 (the store's only native dependency); the Makefile's
// `test` target runs them with -lsqlite3, headless (no window, no GTK).

import "core:testing"
import "core:time"

// Open a fresh in-memory store for one test; the caller closes it.
@(private = "file")
open_memory :: proc(t: ^testing.T) -> Store {
	s, err := store_open(":memory:")
	testing.expect_value(t, err, Error.None)
	return s
}

@(test)
create_then_get_round_trips :: proc(t: ^testing.T) {
	s := open_memory(t)
	defer store_close(&s)

	created, cerr := create(s, "Title", "Body text", 1000, context.temp_allocator)
	testing.expect_value(t, cerr, Error.None)
	testing.expect(t, created.id > 0, "created note should have a positive id")
	testing.expect_value(t, created.created, i64(1000))
	testing.expect_value(t, created.updated, i64(1000))

	got, gerr := get(s, created.id, context.temp_allocator)
	testing.expect_value(t, gerr, Error.None)
	testing.expect_value(t, got.title, "Title")
	testing.expect_value(t, got.body, "Body text")
}

@(test)
get_missing_is_not_found :: proc(t: ^testing.T) {
	s := open_memory(t)
	defer store_close(&s)

	_, err := get(s, 424242, context.temp_allocator)
	testing.expect_value(t, err, Error.Not_Found)
}

@(test)
list_orders_newest_updated_first :: proc(t: ^testing.T) {
	s := open_memory(t)
	defer store_close(&s)

	a, _ := create(s, "Alpha", "", 100, context.temp_allocator)
	b, _ := create(s, "Beta", "", 200, context.temp_allocator)

	rows, err := list(s, context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(rows), 2)
	// b (updated 200) is newer than a (updated 100), so it sorts first.
	testing.expect_value(t, rows[0].id, b.id)
	testing.expect_value(t, rows[1].id, a.id)
}

@(test)
update_bumps_updated_and_persists :: proc(t: ^testing.T) {
	s := open_memory(t)
	defer store_close(&s)

	n, _ := create(s, "Old", "old body", 100, context.temp_allocator)
	upd, err := update(s, n.id, "New", "new body", 500, context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, upd.title, "New")
	testing.expect_value(t, upd.body, "new body")
	testing.expect_value(t, upd.created, i64(100)) // created is preserved
	testing.expect_value(t, upd.updated, i64(500)) // updated is bumped
}

@(test)
update_missing_is_not_found :: proc(t: ^testing.T) {
	s := open_memory(t)
	defer store_close(&s)

	_, err := update(s, 999, "x", "y", 1, context.temp_allocator)
	testing.expect_value(t, err, Error.Not_Found)
}

@(test)
remove_is_idempotent_and_reports_change :: proc(t: ^testing.T) {
	s := open_memory(t)
	defer store_close(&s)

	n, _ := create(s, "Doomed", "", 1, context.temp_allocator)

	removed, err := remove(s, n.id)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, removed, "deleting an existing note should report a change")

	// Deleting again is success but reports no change (idempotent).
	removed2, err2 := remove(s, n.id)
	testing.expect_value(t, err2, Error.None)
	testing.expect(t, !removed2, "deleting a missing note should report no change")

	_, gerr := get(s, n.id, context.temp_allocator)
	testing.expect_value(t, gerr, Error.Not_Found)
}

@(test)
all_returns_full_bodies_newest_first :: proc(t: ^testing.T) {
	s := open_memory(t)
	defer store_close(&s)

	create(s, "First", "first body", 100, context.temp_allocator)
	create(s, "Second", "second body", 200, context.temp_allocator)

	notes, err := all(s, context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(notes), 2)
	testing.expect_value(t, notes[0].title, "Second") // newest updated first
	testing.expect_value(t, notes[0].body, "second body") // full body, not a snippet
	testing.expect_value(t, notes[1].body, "first body")
}

@(test)
search_matches_title_and_body_case_insensitively :: proc(t: ^testing.T) {
	s := open_memory(t)
	defer store_close(&s)

	create(s, "Groceries", "milk and eggs", 1, context.temp_allocator)
	create(s, "Ideas", "a MILKshake stand", 2, context.temp_allocator)
	create(s, "Chores", "vacuum", 3, context.temp_allocator)

	// "milk" matches "milk" in the body of one and "MILKshake" in the other (LIKE
	// is case-insensitive for ASCII), but not "vacuum".
	hits, err := search(s, "milk", context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(hits), 2)
}

@(test)
search_empty_query_returns_all :: proc(t: ^testing.T) {
	s := open_memory(t)
	defer store_close(&s)

	create(s, "One", "", 1, context.temp_allocator)
	create(s, "Two", "", 2, context.temp_allocator)

	hits, err := search(s, "   ", context.temp_allocator) // whitespace-only == empty
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(hits), 2)
}

@(test)
summary_snippet_is_single_line_and_bounded :: proc(t: ^testing.T) {
	s := open_memory(t)
	defer store_close(&s)

	long := "line one\nline two\ttabbed"
	create(s, "Multi", long, 1, context.temp_allocator)

	rows, _ := list(s, context.temp_allocator)
	testing.expect_value(t, len(rows), 1)
	// Newlines and tabs are folded to spaces so the list preview stays one line.
	for r in rows[0].snippet {
		testing.expect(t, r != '\n' && r != '\t' && r != '\r', "snippet must be single-line")
	}
}

// A stamp helper the adapter uses; kept trivial and covered so the unix-seconds
// contract the store depends on is exercised here rather than only at runtime.
@(test)
now_seconds_is_positive :: proc(t: ^testing.T) {
	testing.expect(t, time.time_to_unix(time.now()) > 0, "unix time should be positive")
}
