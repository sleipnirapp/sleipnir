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
import "core:sync"
import "core:time"
import capabilities "../../capabilities"
import fs "../../capabilities/filesystem"
import sleipnir "../../runtime"
import store "store"

// Application state, reached by the command handlers through a single package
// global. Command_Context deliberately carries no ^App (the ticket-02 ownership
// rule keeps handlers from retaining *runtime* state); an application owning its
// own store and its own ^App is ordinary and fine. Dispatch is single-threaded on
// the UI thread, so the store needs no locking from handlers. `g` is set in main
// before run() and cleared after run() returns, before teardown.
Notes_App :: struct {
	store:       store.Store,
	app:         ^sleipnir.App,
	// Guards the single SQLite connection: the notes:import task runs on a worker
	// thread while command handlers run on the UI thread, so every store call on
	// either side locks this (AGENTS.md: thread safety is explicit).
	store_mutex: sync.Mutex,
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
CODE_IMPORT :: "IMPORT_FAILED"

// Why the note set changed (S3). Single-mutation handlers fire the matching reason;
// the import task fires Imported once at its terminal state. The frontend refetches
// on any reason (it holds no client cache — the no-state-library constraint).
Notes_Reason :: enum {
	Created,
	Updated,
	Deleted,
	Imported,
}

Notes_Changed :: struct {
	reason:  Notes_Reason `json:"reason"`,
	note_id: i64          `json:"noteId"`, // the mutated note; 0 for an import (many)
}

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
// Export returns the notes as a JSON string only; the FRONTEND drives the native
// save dialog, the temporary write authorization, the fs write and the revoke (N1
// S1-purity migration). The content round-trips through the JSON import format.
Export_Response :: struct {
	content: string `json:"content"`,
}

// One note in the [{title, content}] export/import JSON format.
Export_Item :: struct {
	title:   string `json:"title"`,
	content: string `json:"content"`,
}

// --- command handlers -----------------------------------------------------
//
// Each handler runs on the UI thread (the runtime invokes handlers there), so it
// may call the store and the dialogs/clipboard capabilities directly. The bridge
// gives each invocation a temp arena as context.allocator and frees it afterwards,
// so store results allocated with the default allocator are reclaimed per request.

cmd_list :: proc(ctx: ^sleipnir.Command_Context, _: Empty) -> (Summaries_Response, sleipnir.Command_Error) {
	sync.mutex_lock(&g.store_mutex)
	defer sync.mutex_unlock(&g.store_mutex)
	rows, err := store.list(g.store)
	if err != .None {
		return {}, store_error(err)
	}
	return {notes = rows}, {}
}

cmd_search :: proc(ctx: ^sleipnir.Command_Context, req: Search_Request) -> (Summaries_Response, sleipnir.Command_Error) {
	sync.mutex_lock(&g.store_mutex)
	defer sync.mutex_unlock(&g.store_mutex)
	rows, err := store.search(g.store, req.query)
	if err != .None {
		return {}, store_error(err)
	}
	return {notes = rows}, {}
}

cmd_get :: proc(ctx: ^sleipnir.Command_Context, req: Id_Request) -> (Note_Response, sleipnir.Command_Error) {
	sync.mutex_lock(&g.store_mutex)
	defer sync.mutex_unlock(&g.store_mutex)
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
	sync.mutex_lock(&g.store_mutex)
	note, err := store.create(g.store, req.title, req.body, now_seconds())
	sync.mutex_unlock(&g.store_mutex)
	if err != .None {
		return {}, store_error(err)
	}
	sleipnir.emit(g.app, "notes:changed", Notes_Changed{reason = .Created, note_id = note.id})
	return {note = note}, {}
}

cmd_update :: proc(ctx: ^sleipnir.Command_Context, req: Update_Request) -> (Note_Response, sleipnir.Command_Error) {
	if strings.trim_space(req.title) == "" {
		return {}, invalid_note("title")
	}
	sync.mutex_lock(&g.store_mutex)
	note, err := store.update(g.store, req.id, req.title, req.body, now_seconds())
	sync.mutex_unlock(&g.store_mutex)
	if err != .None {
		return {}, store_error(err)
	}
	sleipnir.emit(g.app, "notes:changed", Notes_Changed{reason = .Updated, note_id = note.id})
	return {note = note}, {}
}

cmd_delete :: proc(ctx: ^sleipnir.Command_Context, req: Id_Request) -> (Empty, sleipnir.Command_Error) {
	// Delete is idempotent: a missing id is success. Only emit when a row actually
	// went, so the frontend refreshes on real changes, not no-ops.
	sync.mutex_lock(&g.store_mutex)
	removed, err := store.remove(g.store, req.id)
	sync.mutex_unlock(&g.store_mutex)
	if err != .None {
		return {}, store_error(err)
	}
	if removed {
		sleipnir.emit(g.app, "notes:changed", Notes_Changed{reason = .Deleted, note_id = req.id})
	}
	return {}, {}
}

// Export serialises every note to the [{title, content}] JSON string. It performs
// NO dialog, filesystem or clipboard access — the frontend drives dialog.saveFile ->
// fs.authorizeUserPath(write) -> fs.writeText -> revoke through the public TS API.
// This keeps the S1 native surface out of application commands (N1).
cmd_export :: proc(ctx: ^sleipnir.Command_Context, _: Empty) -> (Export_Response, sleipnir.Command_Error) {
	sync.mutex_lock(&g.store_mutex)
	notes, serr := store.all(g.store)
	sync.mutex_unlock(&g.store_mutex)
	if serr != .None {
		return {}, store_error(serr)
	}
	items := make([]Export_Item, len(notes), context.temp_allocator)
	for note, i in notes {
		items[i] = Export_Item{title = note.title, content = note.body}
	}
	data, merr := json.marshal(items, allocator = context.temp_allocator)
	if merr != nil {
		return {}, sleipnir.command_error(CODE_EXPORT, "could not serialise the notes")
	}
	return {content = string(data)}, {}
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
			// Notes authorizes only user-selected paths (import/export), so no $APP_*
			// roots and no identifier are required; the SQLite store opens its own DB
			// directly, outside the fs capability.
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
	// notes:changed is a typed, registered event (S3) — declare it before emitting.
	sleipnir.register_event(app, "notes:changed", Notes_Changed)
	// The background import task (N1): read + parse + store off the UI thread.
	sleipnir.register_task(app, "notes:import", notes_import)
	// Enable the native capabilities the frontend uses through the public TS API:
	// dialogs + clipboard (GTK-backed) and the scoped filesystem (stdlib). Every call
	// is still gated by the grants in sleipnir.json — deny-by-default.
	capabilities.register(app)
	fs.register(app)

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
