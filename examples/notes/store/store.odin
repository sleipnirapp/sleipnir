package store

// The Notes example's persistence layer: pure domain types plus a thin, explicit
// SQLite binding. This package is deliberately self-contained — it imports NO
// Sleipnir runtime, protocol or capability package (AGENTS.md strict example
// separation): it knows about notes and SQLite, nothing about commands, JSON, the
// bridge or the WebView. main.odin is the only adapter that bridges these domain
// operations to typed Sleipnir commands.
//
// SQLite is an example-only dependency (brief line 848): the runtime core stays
// SQLite-free. We bind the handful of C functions the store needs via a `system:`
// foreign import — the same small-native-binding approach the platform seams use —
// rather than pulling in a wrapper library (AGENTS.md dependency rule).
//
// THREADING: one connection, opened in main() and used only from the UI thread
// (every command handler runs there). No SQLite thread-safety configuration and no
// locking is needed because the store is never touched off the UI thread — the same
// rule the dialogs and clipboard capabilities document.

import "base:runtime"
import "core:c"
import "core:strings"

// A note as stored. Times are unix seconds. Strings returned to a caller are
// heap-allocated in the allocator passed to the query (see each proc); the caller
// owns them.
Note :: struct {
	id:      i64,
	title:   string,
	body:    string,
	created: i64,
	updated: i64,
}

// A note without its body, for list/search rows. `snippet` is a short single-line
// preview of the body so the list view needs no second round-trip for context.
Note_Summary :: struct {
	id:      i64,
	title:   string,
	updated: i64,
	snippet: string,
}

// The open database handle. A zero value is a closed store; store_open fills it.
Store :: struct {
	db: rawptr, // sqlite3*
}

// Structured store failures. The zero value (.None) is success, matching the
// runtime's Command_Error / Config_Error convention. main.odin maps these onto the
// example's application error codes — the store itself knows no wire codes.
Error :: enum {
	None = 0,
	Open_Failed, // the database file could not be opened / the schema created
	Query_Failed, // a statement failed to prepare, bind or step
	Not_Found, // get/update targeted an id that does not exist
}

// Number of leading body characters kept in a list/search snippet.
SNIPPET_RUNES :: 80

// --- SQLite binding -------------------------------------------------------
//
// Only the symbols the store actually calls are declared. Link name is the shared
// library soname (libsqlite3.so -> `sqlite3`); the Makefile's notes target adds the
// `-lsqlite3` flag for the app that embeds this package.

foreign import sqlite "system:sqlite3"

SQLITE_OK :: 0
SQLITE_ROW :: 100
SQLITE_DONE :: 101

// SQLITE_TRANSIENT ((void*)-1) tells sqlite3_bind_text to copy the bound bytes, so
// the source cstring need not outlive the call — we bind temp-allocator cstrings.
@(private)
SQLITE_TRANSIENT := transmute(rawptr)(~uintptr(0))

@(default_calling_convention = "c")
foreign sqlite {
	sqlite3_open :: proc(filename: cstring, db: ^rawptr) -> c.int ---
	sqlite3_close :: proc(db: rawptr) -> c.int ---
	sqlite3_exec :: proc(db: rawptr, sql: cstring, cb: rawptr, arg: rawptr, errmsg: ^cstring) -> c.int ---
	sqlite3_prepare_v2 :: proc(db: rawptr, sql: cstring, n: c.int, stmt: ^rawptr, tail: ^cstring) -> c.int ---
	sqlite3_step :: proc(stmt: rawptr) -> c.int ---
	sqlite3_finalize :: proc(stmt: rawptr) -> c.int ---
	sqlite3_bind_text :: proc(stmt: rawptr, idx: c.int, text: cstring, n: c.int, destroy: rawptr) -> c.int ---
	sqlite3_bind_int64 :: proc(stmt: rawptr, idx: c.int, value: i64) -> c.int ---
	sqlite3_column_int64 :: proc(stmt: rawptr, col: c.int) -> i64 ---
	sqlite3_column_text :: proc(stmt: rawptr, col: c.int) -> cstring ---
	sqlite3_last_insert_rowid :: proc(db: rawptr) -> i64 ---
	sqlite3_changes :: proc(db: rawptr) -> c.int ---
}

// --- lifecycle ------------------------------------------------------------

// Open (creating if absent) the SQLite database at `path` and ensure the notes
// table exists. `path` may be ":memory:" for an ephemeral database (used by the
// tests). On failure the handle is closed again so a failed open leaks nothing.
store_open :: proc(path: string) -> (Store, Error) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	db: rawptr
	if sqlite3_open(cpath, &db) != SQLITE_OK {
		if db != nil {
			sqlite3_close(db)
		}
		return {}, .Open_Failed
	}

	schema: cstring = "CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL, created INTEGER NOT NULL, updated INTEGER NOT NULL);"
	if sqlite3_exec(db, schema, nil, nil, nil) != SQLITE_OK {
		sqlite3_close(db)
		return {}, .Open_Failed
	}
	return Store{db = db}, .None
}

// Close the database handle. Idempotent: a zero (already closed) store is a no-op.
store_close :: proc(s: ^Store) {
	if s.db != nil {
		sqlite3_close(s.db)
		s.db = nil
	}
}

// --- queries --------------------------------------------------------------

// All notes as summaries, newest-updated first. Returned slice and its strings are
// allocated in `allocator`.
list :: proc(s: Store, allocator := context.allocator) -> ([]Note_Summary, Error) {
	return query_summaries(s, "SELECT id, title, body, updated FROM notes ORDER BY updated DESC, id DESC;", "", allocator)
}

// Notes whose title or body contains `query` (case-insensitive LIKE), newest
// first. An empty query returns every note, so the list view and the search box
// share one path. LIKE wildcards in `query` are treated literally-enough for an
// example (no escaping of % / _); documented here rather than silently.
search :: proc(s: Store, query: string, allocator := context.allocator) -> ([]Note_Summary, Error) {
	if strings.trim_space(query) == "" {
		return list(s, allocator)
	}
	sql := "SELECT id, title, body, updated FROM notes WHERE title LIKE ?1 OR body LIKE ?1 ORDER BY updated DESC, id DESC;"
	pattern := strings.concatenate({"%", query, "%"}, context.temp_allocator)
	return query_summaries(s, sql, pattern, allocator)
}

// Every note in full (bodies included), newest-updated first. Used by the export
// command, which needs the whole body, not a summary. Slice and strings are
// allocated in `allocator`.
all :: proc(s: Store, allocator := context.allocator) -> ([]Note, Error) {
	stmt, err := prepare(s, "SELECT id, title, body, created, updated FROM notes ORDER BY updated DESC, id DESC;")
	if err != .None {
		return nil, err
	}
	defer sqlite3_finalize(stmt)

	out := make([dynamic]Note, allocator)
	for {
		step := sqlite3_step(stmt)
		if step == SQLITE_DONE {
			break
		}
		if step != SQLITE_ROW {
			delete(out)
			return nil, .Query_Failed
		}
		append(&out, scan_note(stmt, allocator))
	}
	return out[:], .None
}

// One full note by id, or .Not_Found if no such row. Strings allocated in `allocator`.
get :: proc(s: Store, id: i64, allocator := context.allocator) -> (Note, Error) {
	stmt, err := prepare(s, "SELECT id, title, body, created, updated FROM notes WHERE id = ?1;")
	if err != .None {
		return {}, err
	}
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, id)

	step := sqlite3_step(stmt)
	if step == SQLITE_DONE {
		return {}, .Not_Found
	}
	if step != SQLITE_ROW {
		return {}, .Query_Failed
	}
	return scan_note(stmt, allocator), .None
}

// Insert a new note stamped `now` (unix seconds) for both created and updated, and
// return it (with its assigned id). Caller has already validated the title.
create :: proc(s: Store, title, body: string, now: i64, allocator := context.allocator) -> (Note, Error) {
	stmt, err := prepare(s, "INSERT INTO notes (title, body, created, updated) VALUES (?1, ?2, ?3, ?3);")
	if err != .None {
		return {}, err
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, title)
	bind_text(stmt, 2, body)
	sqlite3_bind_int64(stmt, 3, now)

	if sqlite3_step(stmt) != SQLITE_DONE {
		return {}, .Query_Failed
	}
	id := sqlite3_last_insert_rowid(s.db)
	return get(s, id, allocator)
}

// Update an existing note's title/body and bump `updated` to `now`. Returns
// .Not_Found if the id does not exist (no row changed). Caller has validated title.
update :: proc(s: Store, id: i64, title, body: string, now: i64, allocator := context.allocator) -> (Note, Error) {
	stmt, err := prepare(s, "UPDATE notes SET title = ?2, body = ?3, updated = ?4 WHERE id = ?1;")
	if err != .None {
		return {}, err
	}
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, id)
	bind_text(stmt, 2, title)
	bind_text(stmt, 3, body)
	sqlite3_bind_int64(stmt, 4, now)

	if sqlite3_step(stmt) != SQLITE_DONE {
		return {}, .Query_Failed
	}
	if sqlite3_changes(s.db) == 0 {
		return {}, .Not_Found
	}
	return get(s, id, allocator)
}

// Delete the note with `id`. Idempotent: deleting a missing id is success. Returns
// removed=true only when a row was actually deleted, so the caller emits its
// changed-event only on a real change.
remove :: proc(s: Store, id: i64) -> (removed: bool, err: Error) {
	stmt, perr := prepare(s, "DELETE FROM notes WHERE id = ?1;")
	if perr != .None {
		return false, perr
	}
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, id)
	if sqlite3_step(stmt) != SQLITE_DONE {
		return false, .Query_Failed
	}
	return sqlite3_changes(s.db) > 0, .None
}

// --- internals ------------------------------------------------------------

// Run a summary-row query (columns: id, title, body, updated) and collect the rows
// into a slice, deriving each snippet from the body. `pattern`, when non-empty, is
// bound as ?1 (the search LIKE); an empty pattern binds nothing (the list query has
// no parameter).
@(private)
query_summaries :: proc(s: Store, sql: string, pattern: string, allocator: runtime.Allocator) -> ([]Note_Summary, Error) {
	stmt, err := prepare(s, sql)
	if err != .None {
		return nil, err
	}
	defer sqlite3_finalize(stmt)
	if pattern != "" {
		bind_text(stmt, 1, pattern)
	}

	out := make([dynamic]Note_Summary, allocator)
	for {
		step := sqlite3_step(stmt)
		if step == SQLITE_DONE {
			break
		}
		if step != SQLITE_ROW {
			delete(out)
			return nil, .Query_Failed
		}
		body := column_string(stmt, 2, context.temp_allocator)
		append(
			&out,
			Note_Summary {
				id = sqlite3_column_int64(stmt, 0),
				title = column_string(stmt, 1, allocator),
				updated = sqlite3_column_int64(stmt, 3),
				snippet = snippet_of(body, allocator),
			},
		)
	}
	return out[:], .None
}

// Read a full Note (columns id, title, body, created, updated) from the current row.
@(private)
scan_note :: proc(stmt: rawptr, allocator: runtime.Allocator) -> Note {
	return Note {
		id = sqlite3_column_int64(stmt, 0),
		title = column_string(stmt, 1, allocator),
		body = column_string(stmt, 2, allocator),
		created = sqlite3_column_int64(stmt, 3),
		updated = sqlite3_column_int64(stmt, 4),
	}
}

// Prepare a statement, mapping any sqlite failure to .Query_Failed.
@(private)
prepare :: proc(s: Store, sql: string) -> (rawptr, Error) {
	csql := strings.clone_to_cstring(sql, context.temp_allocator)
	stmt: rawptr
	if sqlite3_prepare_v2(s.db, csql, -1, &stmt, nil) != SQLITE_OK || stmt == nil {
		return nil, .Query_Failed
	}
	return stmt, .None
}

// Bind a Go-side string as text parameter `idx`, asking sqlite to copy it
// (SQLITE_TRANSIENT) so the temp cstring need not outlive the call.
@(private)
bind_text :: proc(stmt: rawptr, idx: c.int, value: string) {
	cstr := strings.clone_to_cstring(value, context.temp_allocator)
	sqlite3_bind_text(stmt, idx, cstr, -1, SQLITE_TRANSIENT)
}

// Copy a text column into `allocator`. sqlite owns the column pointer only until the
// next step/finalize, so it must be cloned immediately. A NULL column reads as "".
@(private)
column_string :: proc(stmt: rawptr, col: c.int, allocator: runtime.Allocator) -> string {
	raw := sqlite3_column_text(stmt, col)
	if raw == nil {
		return strings.clone("", allocator)
	}
	return strings.clone(string(raw), allocator)
}

// A single-line preview of `body`: its first SNIPPET_RUNES runes with newlines and
// tabs folded to spaces, so the list view shows readable context. Rune-aware so it
// never splits a UTF-8 sequence.
@(private)
snippet_of :: proc(body: string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	count := 0
	for r in body {
		if count >= SNIPPET_RUNES {
			strings.write_string(&b, "…")
			break
		}
		if r == '\n' || r == '\r' || r == '\t' {
			strings.write_rune(&b, ' ')
		} else {
			strings.write_rune(&b, r)
		}
		count += 1
	}
	return strings.to_string(b)
}
