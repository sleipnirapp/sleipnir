package main

// The Notes import workflow (ticket N1, docs/typescript-api.md) — the release's
// validation vehicle. A single background task, registered in Odin and driven from
// TypeScript, chains every 0.3.0 subsystem through PUBLIC APIs only:
//
//	dialog -> fs.authorizeUserPath -> tasks.start("notes:import")
//	   -> sleipnir.fs reads (scope-checked) -> parse -> store.create (incremental)
//	   -> task progress + cooperative cancellation -> Import_Report -> notes:changed
//
// Import is ADDITIVE and INCREMENTAL: each valid note is committed as it is parsed,
// so a cancel or a mid-stream invalid item leaves every note parsed-so-far
// committed and never mutates or deletes a pre-existing note (a consistent prefix,
// never a torn write). There is no new store-transaction machinery.
//
// THREADING: the task body runs on a worker thread (S2). The SQLite store is a
// single connection shared with the UI-thread command handlers, so every store call
// — here and in main.odin — is guarded by g.store_mutex (AGENTS.md: thread safety is
// explicit). The worker reads files through the filesystem capability, which
// re-checks the temporary authorization the frontend granted.

import "core:encoding/json"
import "core:strings"
import "core:sync"
import fs "../../capabilities/filesystem"
import sleipnir "../../runtime"
import store "store"

// Where the import reads from. Maps to a TS string-literal-style enum in the
// generated contract.
Import_Source :: enum {
	Json_File,
	Markdown_Directory,
}

// The discriminated import request. The dialog + fs.authorizeUserPath run in the
// frontend BEFORE tasks.start; the task body is pure read + parse + store.
Import_Request :: struct {
	source:  Import_Source `json:"source"`,
	path:    string        `json:"path"`,
	auth_id: string        `json:"authId"`,
}

// The three-tier validation taxonomy's Warning code (Skip is silent; Fatal uses the
// task-failed channel, never the report).
Import_Warning_Code :: enum {
	Invalid_Entry,   // a JSON entry that is not an object, or missing/mistyped title/content
	Empty_Note,      // a supported item whose note would be empty
	Unreadable_File, // a supported .md file that could not be read
}

Import_Warning :: struct {
	source:  string              `json:"source"`,
	code:    Import_Warning_Code `json:"code"`,
	message: string              `json:"message"`,
}

// The import result, delivered on the task's `completed` event (the single source of
// truth for the rich outcome; notes:changed only signals "refetch").
Import_Report :: struct {
	added:     int              `json:"added"`,
	skipped:   int              `json:"skipped"`,
	warnings:  []Import_Warning `json:"warnings"`,
	cancelled: bool             `json:"cancelled"`,
}

// A single note as it appears in the JSON import/export format: [{title, content}].
Import_Item :: struct {
	title:   string `json:"title"`,
	content: string `json:"content"`,
}

// notes_import is the registered task handler. It dispatches on the source and, at
// its terminal state, fires notes:changed{Imported} once so the UI refetches.
notes_import :: proc(ctx: ^sleipnir.Task_Context, req: Import_Request) -> (Import_Report, sleipnir.Command_Error) {
	report: Import_Report
	err: sleipnir.Command_Error
	switch req.source {
	case .Json_File:
		report, err = import_json(ctx, req.path)
	case .Markdown_Directory:
		report, err = import_markdown_dir(ctx, req.path)
	case:
		return {}, sleipnir.command_error(CODE_INVALID, "unknown import source")
	}
	if err.code != "" {
		return {}, err
	}
	// One terminal signal for the whole import (per-mutation events cover single
	// create/update/delete). Fired from the worker — emit is thread-safe.
	sleipnir.emit(g.app, "notes:changed", Notes_Changed{reason = .Imported})
	return report, {}
}

// import_json reads a JSON array of {title, content} and creates a note per valid
// entry. A non-array root or unparseable/unreadable file is FATAL (task fails); a
// bad entry is a warning and the import continues.
@(private)
import_json :: proc(ctx: ^sleipnir.Task_Context, path: string) -> (Import_Report, sleipnir.Command_Error) {
	data, rerr := fs.read_bytes(ctx.app, path)
	if rerr.code != "" {
		return {}, rerr
	}
	value, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None {
		return {}, sleipnir.command_error(CODE_IMPORT, "the file is not valid JSON")
	}
	arr, is_arr := value.(json.Array)
	if !is_arr {
		return {}, sleipnir.command_error(CODE_IMPORT, "the JSON root must be an array of notes")
	}

	warnings := make([dynamic]Import_Warning, context.temp_allocator)
	report := Import_Report{}
	total := len(arr)
	sleipnir.task_progress(ctx, 0, total)

	for entry, i in arr {
		if sleipnir.task_cancelled(ctx) {
			report.cancelled = true
			break
		}
		obj, is_obj := entry.(json.Object)
		if !is_obj {
			append(&warnings, warn(.Invalid_Entry, entry_label(i), "entry is not an object"))
			report.skipped += 1
			continue
		}
		title, t_ok := json_string_field(obj, "title")
		content, c_ok := json_string_field(obj, "content")
		if !t_ok || !c_ok {
			append(&warnings, warn(.Invalid_Entry, entry_label(i), "entry is missing a string title or content"))
			report.skipped += 1
			continue
		}
		if strings.trim_space(title) == "" {
			append(&warnings, warn(.Empty_Note, entry_label(i), "entry has an empty title"))
			report.skipped += 1
			continue
		}
		if !commit_note(title, content) {
			append(&warnings, warn(.Invalid_Entry, entry_label(i), "the note could not be stored"))
			report.skipped += 1
			continue
		}
		report.added += 1
		sleipnir.task_progress(ctx, i + 1, total)
	}

	report.warnings = warnings[:]
	return report, {}
}

// import_markdown_dir imports each `.md` file in a directory as a note (filename ->
// title, contents -> body). Non-.md and non-file entries are silently skipped;
// unreadable/empty files are warnings; a directory that cannot be listed is FATAL.
@(private)
import_markdown_dir :: proc(ctx: ^sleipnir.Task_Context, path: string) -> (Import_Report, sleipnir.Command_Error) {
	entries, lerr := fs.list_directory(ctx.app, path)
	if lerr.code != "" {
		return {}, lerr
	}

	// Enumerate the .md files first so `total` is known up front.
	md := make([dynamic]fs.Directory_Entry, context.temp_allocator)
	for e in entries {
		if e.kind == "file" && strings.has_suffix(e.name, ".md") {
			append(&md, e)
		}
	}

	warnings := make([dynamic]Import_Warning, context.temp_allocator)
	report := Import_Report{}
	total := len(md)
	sleipnir.task_progress(ctx, 0, total)

	for e, i in md {
		if sleipnir.task_cancelled(ctx) {
			report.cancelled = true
			break
		}
		content, rerr := fs.read_text(ctx.app, e.path)
		if rerr.code != "" {
			append(&warnings, warn(.Unreadable_File, e.name, "the file could not be read"))
			report.skipped += 1
			continue
		}
		title := strings.trim_suffix(e.name, ".md")
		if strings.trim_space(content) == "" {
			append(&warnings, warn(.Empty_Note, e.name, "the file is empty"))
			report.skipped += 1
			continue
		}
		if !commit_note(title, content) {
			append(&warnings, warn(.Unreadable_File, e.name, "the note could not be stored"))
			report.skipped += 1
			continue
		}
		report.added += 1
		sleipnir.task_progress(ctx, i + 1, total)
	}

	// Count non-.md entries as skipped (documented: unsupported files are skipped).
	report.skipped += len(entries) - len(md)
	report.warnings = warnings[:]
	return report, {}
}

// commit_note stores one note under the store mutex (the worker races the UI-thread
// command handlers otherwise). Returns whether it was stored.
@(private)
commit_note :: proc(title, content: string) -> bool {
	sync.mutex_lock(&g.store_mutex)
	defer sync.mutex_unlock(&g.store_mutex)
	_, err := store.create(g.store, title, content, now_seconds())
	return err == .None
}

@(private)
warn :: proc(code: Import_Warning_Code, source, message: string) -> Import_Warning {
	return Import_Warning{source = strings.clone(source, context.temp_allocator), code = code, message = message}
}

@(private)
entry_label :: proc(i: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "entry ")
	strings.write_int(&b, i)
	return strings.to_string(b)
}

@(private)
json_string_field :: proc(obj: json.Object, key: string) -> (string, bool) {
	v, has := obj[key]
	if !has {
		return "", false
	}
	s, is_string := v.(json.String)
	return string(s), is_string
}
