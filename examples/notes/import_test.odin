package main

// Headless units for the notes:import workflow (N1, prompt §24). They drive the
// real import handlers against an in-memory store and real temp files, covering
// valid JSON, invalid entries (warned + skipped, import continues), the Markdown
// directory route, incremental commit, and cooperative cancellation. GUI automation
// is avoided; the dialog/authorize steps are the frontend's job.
//
// Only one test touches the package global `g`, so it does not race the parallel
// runner. The store is in-memory; fs reads are authorized via an absolute static
// read scope on the constructed app (no dialog, no auth store needed here).

import "core:os"
import "core:path/filepath"
import "core:sync"
import "core:testing"
import fs "../../capabilities/filesystem"
import sleipnir "../../runtime"
import store "store"

// Both import tests drive the package global `g`, so they must not run concurrently
// under the parallel test runner; this serialises them.
@(private = "file")
import_test_lock: sync.Mutex

@(private = "file")
tjoin :: proc(elems: []string) -> string {
	s, _ := filepath.join(elems, context.temp_allocator)
	return s
}

@(private = "file")
setup_import_app :: proc(t: ^testing.T, read_scope: string) -> (^sleipnir.App, ^sleipnir.Task_Context) {
	s, err := store.store_open(":memory:")
	testing.expect_value(t, err, store.Error.None)

	app := new(sleipnir.App)
	app.allocator = context.allocator
	app.fs_auth = make(map[string]sleipnir.Fs_Auth_Entry)
	// Heap-allocate the scope slice so it outlives this proc's stack frame.
	scopes := make([]string, 1)
	scopes[0] = read_scope
	app.capability_config = sleipnir.Capability_Config {
		fs_read = scopes,
	}
	g = Notes_App {
		store = s,
		app   = app,
	}
	// A Task_Context whose record carries the app (task_progress/cancel reach it);
	// emit is a no-op here because the app is not Running.
	rec := new(sleipnir.Task_Record)
	rec.app = app
	ctx := new(sleipnir.Task_Context)
	ctx.app = app
	ctx.record = rec
	return app, ctx
}

@(private = "file")
teardown_import_app :: proc(app: ^sleipnir.App, ctx: ^sleipnir.Task_Context) {
	store.store_close(&g.store)
	sleipnir.fs_auth_revoke_all(app)
	delete(app.fs_auth)
	delete(app.capability_config.fs_read)
	free(ctx.record)
	free(ctx)
	free(app)
	g = {}
}

@(test)
import_json_and_markdown_workflow :: proc(t: ^testing.T) {
	sync.mutex_lock(&import_test_lock)
	defer sync.mutex_unlock(&import_test_lock)
	dir, derr := os.make_directory_temp("", "slp-import-*", context.temp_allocator)
	testing.expect_value(t, derr, os.ERROR_NONE)
	canonical, _ := os.get_absolute_path(dir, context.temp_allocator)
	defer os.remove_all(canonical)

	app, ctx := setup_import_app(t, canonical)
	defer teardown_import_app(app, ctx)

	// --- valid JSON with a mix of good and bad entries ---
	json_path := tjoin({canonical, "notes.json"})
	_ = os.write_entire_file_from_string(
		json_path,
		`[{"title":"First","content":"one"},{"title":"Second","content":"two"},{"content":"no title"},{"title":"","content":"empty title"},42]`,
	)
	report, err := import_json(ctx, json_path)
	testing.expect_value(t, err.code, "")
	testing.expect_value(t, report.added, 2) // First, Second
	testing.expect_value(t, report.skipped, 3) // missing-title, empty-title, non-object
	testing.expect_value(t, len(report.warnings), 3)
	testing.expect_value(t, report.cancelled, false)

	// The two valid notes were actually committed (incremental + additive).
	rows, lerr := store.list(g.store)
	testing.expect_value(t, lerr, store.Error.None)
	testing.expect_value(t, len(rows), 2)

	// --- fatal: JSON root not an array -> task fails, no report ---
	bad_path := tjoin({canonical, "bad.json"})
	_ = os.write_entire_file_from_string(bad_path, `{"not":"an array"}`)
	_, ferr := import_json(ctx, bad_path)
	testing.expect_value(t, ferr.code, CODE_IMPORT)

	// --- Markdown directory route ---
	md_dir := tjoin({canonical, "md"})
	os.make_directory(md_dir)
	_ = os.write_entire_file_from_string(tjoin({md_dir, "alpha.md"}), "# Alpha")
	_ = os.write_entire_file_from_string(tjoin({md_dir, "beta.md"}), "# Beta")
	_ = os.write_entire_file_from_string(tjoin({md_dir, "notes.txt"}), "ignored") // non-.md skipped
	mreport, merr := import_markdown_dir(ctx, md_dir)
	testing.expect_value(t, merr.code, "")
	testing.expect_value(t, mreport.added, 2)
	testing.expect(t, mreport.skipped >= 1) // the .txt file

	rows2, _ := store.list(g.store)
	testing.expect_value(t, len(rows2), 4) // 2 json + 2 md
}

@(test)
import_cancellation_keeps_committed_notes :: proc(t: ^testing.T) {
	sync.mutex_lock(&import_test_lock)
	defer sync.mutex_unlock(&import_test_lock)
	dir, _ := os.make_directory_temp("", "slp-cancel-*", context.temp_allocator)
	canonical, _ := os.get_absolute_path(dir, context.temp_allocator)
	defer os.remove_all(canonical)

	app, ctx := setup_import_app(t, canonical)
	defer teardown_import_app(app, ctx)

	json_path := tjoin({canonical, "notes.json"})
	_ = os.write_entire_file_from_string(json_path, `[{"title":"A","content":"a"},{"title":"B","content":"b"}]`)

	// Request cancellation up front: the loop returns before committing anything.
	sync.atomic_store(&ctx.record.cancel, 1)
	report, err := import_json(ctx, json_path)
	testing.expect_value(t, err.code, "")
	testing.expect_value(t, report.cancelled, true)
	testing.expect_value(t, report.added, 0)

	// Cancel left the store untouched — no torn write.
	rows, _ := store.list(g.store)
	testing.expect_value(t, len(rows), 0)
}
