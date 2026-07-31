package main

// The Notes example (brief Milestone 10): a real CRUD desktop app built entirely
// on Sleipnir's PUBLIC APIs — typed commands (ticket 04), structured command errors
// (05), Odin→JS events (emit), the native dialogs (14) and clipboard (15)
// capabilities, and the standalone frontend SDK (08). No example-specific behaviour
// leaks into the runtime (AGENTS.md): this file is the only adapter, translating
// typed request/response structs to and from the pure `store` package.
//
// This is the framework's own proof that it is usable end-to-end: everything here
// is code an application developer could write against the shipped API.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import clipboard "../../clipboard"
import sleipnir "../../runtime"
import dialogs "../../dialogs"
import store "store"

// Application state, reached by the command handlers through a single package
// global. Command_Context deliberately carries no ^App (the ticket-02 ownership
// rule keeps handlers from retaining *runtime* state); an application owning its
// own store and its own ^App is ordinary and fine. Dispatch is single-threaded on
// the UI thread, so the store needs no locking from handlers. `g` is set in main
// before run() and cleared after run() returns, before teardown.
Notes_App :: struct {
	store: store.Store,
	app:   ^sleipnir.App,
}

@(private)
g: Notes_App

// Application error codes surfaced to the frontend. They avoid the runtime-reserved
// set (INVALID_MESSAGE, PROTOCOL_MISMATCH, UNKNOWN_COMMAND, INVALID_REQUEST,
// INTERNAL_ERROR) so the SDK classifies them as `command` failures the app owns.
CODE_NOT_FOUND :: "NOTE_NOT_FOUND"
CODE_INVALID :: "INVALID_NOTE"
CODE_STORE :: "STORE_ERROR"
CODE_EXPORT :: "EXPORT_FAILED"
CODE_CLIPBOARD :: "CLIPBOARD_ERROR"

// The event the frontend listens for to refresh its list after any mutation. A
// trivial payload — the frontend refetches rather than patching a client cache, so
// there is nothing to carry (fits the no-state-library constraint).
Changed :: struct {}

// --- request / response payloads -----------------------------------------

Empty :: struct {}
Id_Request :: struct {
	id: i64,
}
Content_Request :: struct {
	title: string,
	body:  string,
}
Update_Request :: struct {
	id:    i64,
	title: string,
	body:  string,
}
Search_Request :: struct {
	query: string,
}

Note_Response :: struct {
	note: store.Note,
}
Summaries_Response :: struct {
	notes: []store.Note_Summary,
}
Export_Response :: struct {
	path:     string,
	exported: bool,
}

// --- command handlers -----------------------------------------------------
//
// Each handler runs on the UI thread (the runtime invokes handlers there), so it
// may call the store and the dialogs/clipboard capabilities directly. The bridge
// gives each invocation a temp arena as context.allocator and frees it afterwards,
// so store results allocated with the default allocator are reclaimed per request.

cmd_list :: proc(ctx: ^sleipnir.Command_Context, _: Empty) -> (Summaries_Response, sleipnir.Command_Error) {
	rows, err := store.list(g.store)
	if err != .None {
		return {}, store_error(err)
	}
	return {notes = rows}, {}
}

cmd_search :: proc(ctx: ^sleipnir.Command_Context, req: Search_Request) -> (Summaries_Response, sleipnir.Command_Error) {
	rows, err := store.search(g.store, req.query)
	if err != .None {
		return {}, store_error(err)
	}
	return {notes = rows}, {}
}

cmd_get :: proc(ctx: ^sleipnir.Command_Context, req: Id_Request) -> (Note_Response, sleipnir.Command_Error) {
	note, err := store.get(g.store, req.id)
	if err != .None {
		return {}, store_error(err)
	}
	return {note = note}, {}
}

cmd_create :: proc(ctx: ^sleipnir.Command_Context, req: Content_Request) -> (Note_Response, sleipnir.Command_Error) {
	if strings.trim_space(req.title) == "" {
		return {}, invalid_note("title")
	}
	note, err := store.create(g.store, req.title, req.body, now_seconds())
	if err != .None {
		return {}, store_error(err)
	}
	sleipnir.emit(g.app, "notes:changed", Changed{})
	return {note = note}, {}
}

cmd_update :: proc(ctx: ^sleipnir.Command_Context, req: Update_Request) -> (Note_Response, sleipnir.Command_Error) {
	if strings.trim_space(req.title) == "" {
		return {}, invalid_note("title")
	}
	note, err := store.update(g.store, req.id, req.title, req.body, now_seconds())
	if err != .None {
		return {}, store_error(err)
	}
	sleipnir.emit(g.app, "notes:changed", Changed{})
	return {note = note}, {}
}

cmd_delete :: proc(ctx: ^sleipnir.Command_Context, req: Id_Request) -> (Empty, sleipnir.Command_Error) {
	// Delete is idempotent: a missing id is success. Only emit when a row actually
	// went, so the frontend refreshes on real changes, not no-ops.
	removed, err := store.remove(g.store, req.id)
	if err != .None {
		return {}, store_error(err)
	}
	if removed {
		sleipnir.emit(g.app, "notes:changed", Changed{})
	}
	return {}, {}
}

// Export every note to a Markdown file the user picks via a native save dialog.
// Cancelling the dialog is NOT an error (the dialogs capability's contract): it
// returns exported=false. A write failure is a structured EXPORT_FAILED.
cmd_export :: proc(ctx: ^sleipnir.Command_Context, _: Empty) -> (Export_Response, sleipnir.Command_Error) {
	path, accepted, derr := dialogs.save_file(
		sleipnir.native_window(g.app),
		{
			title = "Export notes",
			default_name = "notes.md",
			filters = {{name = "Markdown", extensions = {"md"}}},
		},
	)
	if derr != .None {
		return {}, sleipnir.command_error(CODE_EXPORT, "could not present the save dialog")
	}
	if !accepted {
		return {exported = false}, {}
	}

	notes, serr := store.all(g.store)
	if serr != .None {
		return {}, store_error(serr)
	}
	if os.write_entire_file(path, transmute([]u8)markdown_document(notes)) != nil {
		return {}, sleipnir.command_error(CODE_EXPORT, "could not write the export file")
	}
	return {path = path, exported = true}, {}
}

// Copy a single note (title + body) to the system clipboard. A missing id is a
// structured NOT_FOUND; a clipboard backend failure is a structured CLIPBOARD_ERROR.
cmd_copy :: proc(ctx: ^sleipnir.Command_Context, req: Id_Request) -> (Empty, sleipnir.Command_Error) {
	note, gerr := store.get(g.store, req.id)
	if gerr != .None {
		return {}, store_error(gerr)
	}
	text := fmt.tprintf("%s\n\n%s", note.title, note.body)
	if clipboard.write_text(sleipnir.native_window(g.app), text) != .None {
		return {}, sleipnir.command_error(CODE_CLIPBOARD, "could not write to the clipboard")
	}
	return {}, {}
}

// --- helpers --------------------------------------------------------------

// Map a store failure onto the example's application error codes. Not_Found is the
// only one the frontend branches on specifically (to show a "missing note" state);
// the rest collapse to a generic STORE_ERROR.
@(private)
store_error :: proc(err: store.Error) -> sleipnir.Command_Error {
	if err == .Not_Found {
		return sleipnir.command_error(CODE_NOT_FOUND, "no note with that id")
	}
	return sleipnir.command_error(CODE_STORE, "the notes database could not complete the request")
}

// A validation error carrying the offending field name in `details`, so the
// frontend can attach the message to the right input rather than string-matching.
@(private)
invalid_note :: proc(field: string) -> sleipnir.Command_Error {
	obj := make(json.Object, context.temp_allocator)
	obj["field"] = json.String(field)
	return sleipnir.command_error(CODE_INVALID, "title must not be empty", obj)
}

// Render all notes as a single Markdown document for export. Allocated in the temp
// allocator (freed with the per-invocation arena after the file is written).
@(private)
markdown_document :: proc(notes: []store.Note) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "# Notes\n\n")
	for note in notes {
		fmt.sbprintf(&b, "## %s\n\n%s\n\n", note.title, note.body)
	}
	return strings.to_string(b)
}

// Current wall-clock time in unix seconds — the store's timestamp unit.
@(private)
now_seconds :: proc() -> i64 {
	return time.time_to_unix(time.now())
}

// Resolve the on-disk database path: $XDG_DATA_HOME/sleipnir-notes/notes.db, or
// ~/.local/share/sleipnir-notes/notes.db when XDG_DATA_HOME is unset (the XDG Base
// Directory default). The directory is created if missing. The returned path is
// owned by the caller.
@(private)
notes_db_path :: proc() -> (string, bool) {
	data_home := os.get_env("XDG_DATA_HOME", context.temp_allocator)
	if data_home == "" {
		home := os.get_env("HOME", context.temp_allocator)
		if home == "" {
			return "", false
		}
		data_home, _ = filepath.join({home, ".local", "share"}, context.temp_allocator)
	}
	dir, _ := filepath.join({data_home, "sleipnir-notes"}, context.temp_allocator)
	if err := os.make_directory_all(dir); err != nil && !os.is_dir(dir) {
		return "", false
	}
	db_path, _ := filepath.join({dir, "notes.db"})
	return db_path, true
}

// --- lifecycle ------------------------------------------------------------

main :: proc() {
	db_path, path_ok := notes_db_path()
	if !path_ok {
		fmt.eprintln("[notes] could not resolve a data directory (set XDG_DATA_HOME or HOME)")
		os.exit(1)
	}
	defer delete(db_path)

	s, serr := store.store_open(db_path)
	if serr != .None {
		fmt.eprintfln("[notes] could not open the notes database at %s", db_path)
		os.exit(1)
	}

	app, err := sleipnir.create(
		{
			title = "Sleipnir Notes",
			width = 1000,
			height = 720,
			resizable = true,
			dev_url = "http://localhost:5173",
			entry_path = "/index.html",
		},
	)
	if err != .None {
		store.store_close(&s)
		fmt.eprintfln("[notes] could not create the application: %v", err)
		os.exit(1)
	}

	g = Notes_App {
		store = s,
		app   = app,
	}

	sleipnir.command(app, "notes:list", cmd_list)
	sleipnir.command(app, "notes:search", cmd_search)
	sleipnir.command(app, "notes:get", cmd_get)
	sleipnir.command(app, "notes:create", cmd_create)
	sleipnir.command(app, "notes:update", cmd_update)
	sleipnir.command(app, "notes:delete", cmd_delete)
	sleipnir.command(app, "notes:export", cmd_export)
	sleipnir.command(app, "notes:copy", cmd_copy)
	// notes:changed is a typed, registered event (S3) — declare it before emitting.
	sleipnir.register_event(app, "notes:changed", Changed)

	if run_err := sleipnir.run(app); run_err != .None {
		fmt.eprintfln("[notes] run() failed: %v", run_err)
	}

	// The window has closed. No background threads emit through this app, so tear
	// down deterministically: clear the global first (so no stray handler sees a
	// half-freed app), destroy the WebView, then close the database.
	g = {}
	sleipnir.destroy(app)
	store.store_close(&s)
}
