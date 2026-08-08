package sleipnir

import "base:runtime"
import "core:os"
import "core:sync"
import "core:testing"
import webview "../platform/webview"

// File drag-and-drop into WebView windows (dragdrop.odin, ticket 11). The headless half of prompt §27
// "Drag and drop": a dropped file, a dropped directory, the temporary authorization it mints, sibling /
// parent rejection (via the grant KIND that produces them), revoke, window targeting, destroyed-window
// rejection, and shutdown cleanup — plus the deny-by-default mount gate. No native drag-dest is installed:
// the drop edges are driven straight into process_drop (the tested core the UI-thread trampoline calls),
// exactly as the shortcut/tray units drive their registries without the native seam. The native GTK
// drag-dest + on-screen drop are HITL-confirmed by the Showcase (ticket 20); the mechanism was proven by
// spike 05.

// A headless App with the fs_auth store and window registry the drop path touches. state defaults to
// Created; process_drop and fs_auth are state-independent (only emit checks Running, which these units do
// not exercise — emit_to_window's targeting is covered in window_frontend_test).
@(private = "file")
new_dragdrop_test_app :: proc() -> App {
	return App {
		fs_auth = make(map[string]Fs_Auth_Entry),
		windows = make(map[string]^Window),
		allocator = runtime.default_context().allocator,
	}
}

@(private = "file")
free_dragdrop_test_app :: proc(app: ^App) {
	window_registry_free(app)
	fs_auth_free(app)
}

@(private = "file")
dd_win_cfg :: proc(id: string) -> Window_Config {
	return Window_Config{id = id, title = id, visible = true, participates_in_lifetime = true}
}

// Stand up a temporary tree — a file (a.txt) and a directory (folder) to drop — under one shared temp dir.
// Idempotent and content-fixed, so tests running in parallel share it safely (every test creates the same
// bytes and only READS the paths through canonicalization). Deliberately NOT deleted: coordinated cleanup
// across parallel tests would race, and the artifacts are tiny, deterministic, and overwritten each run.
@(private = "file")
DD_TEST_DIR :: "/tmp/sleipnir-dd-test"

@(private = "file")
setup_drop_fixtures :: proc(t: ^testing.T) -> (file_path: string, dir_path: string) {
	os.make_directory_all(DD_TEST_DIR)
	dir_path = DD_TEST_DIR + "/folder"
	os.make_directory_all(dir_path)
	file_path = DD_TEST_DIR + "/a.txt"
	werr := os.write_entire_file_from_string(file_path, "drop me")
	testing.expect(t, werr == nil, "fixture file could be written")
	return file_path, dir_path
}

// No-op: the shared fixtures are left in place (see setup_drop_fixtures). Present so each test reads as a
// self-contained setup/teardown pair.
@(private = "file")
cleanup_drop_fixtures :: proc(file_path, dir_path: string) {}

// The canonical form a dropped path is authorized on (realpath), so assertions match regardless of any
// symlink in the temp path.
@(private = "file")
canonical :: proc(path: string) -> string {
	c, _ := os.get_absolute_path(path, context.temp_allocator)
	return c
}

// A dropped file mints a single temporary READ authorization of kind File on the path's canonical form,
// and the FilesDropped payload reports the dropped path + basename for the originating window. A File
// grant authorizes ONLY its exact path (siblings denied — the containment itself is proven in
// capabilities/filesystem), so asserting kind == File is the drag-drop side of "sibling rejection".
@(test)
dragdrop_file_mints_read_file_grant :: proc(t: ^testing.T) {
	app := new_dragdrop_test_app()
	defer free_dragdrop_test_app(&app)
	file_path, dir_path := setup_drop_fixtures(t)
	defer cleanup_drop_fixtures(file_path, dir_path)
	window_register(&app, dd_win_cfg("main"), nil)

	items := []Drop_Candidate{{path = file_path, is_dir = false}}
	ev, ok := process_drop(&app, "main", items, nil, nil, context.temp_allocator)
	testing.expect(t, ok, "a drop on a live window is accepted")
	testing.expect_value(t, ev.window_id, "main")
	testing.expect_value(t, len(ev.files), 1)
	testing.expect_value(t, ev.files[0].path, file_path)
	testing.expect_value(t, ev.files[0].name, "a.txt")

	grants := fs_auth_snapshot(&app, context.temp_allocator)
	testing.expect_value(t, len(grants), 1)
	testing.expect_value(t, grants[0].access, Fs_Access.Read)
	testing.expect_value(t, grants[0].kind, Fs_Kind.File)
	testing.expect_value(t, grants[0].canonical_root, canonical(file_path))
}

// A dropped directory mints a Directory-kind grant on its canonical root — a subtree authorization exactly
// like a dialog-selected folder. A Directory grant authorizes the subtree but NOT the parent, so asserting
// kind == Directory is the drag-drop side of "parent rejection".
@(test)
dragdrop_directory_mints_directory_grant :: proc(t: ^testing.T) {
	app := new_dragdrop_test_app()
	defer free_dragdrop_test_app(&app)
	file_path, dir_path := setup_drop_fixtures(t)
	defer cleanup_drop_fixtures(file_path, dir_path)
	window_register(&app, dd_win_cfg("main"), nil)

	items := []Drop_Candidate{{path = dir_path, is_dir = true}}
	ev, ok := process_drop(&app, "main", items, nil, nil, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, len(ev.files), 1)
	testing.expect_value(t, ev.files[0].name, "folder")

	grants := fs_auth_snapshot(&app, context.temp_allocator)
	testing.expect_value(t, len(grants), 1)
	testing.expect_value(t, grants[0].kind, Fs_Kind.Directory)
	testing.expect_value(t, grants[0].canonical_root, canonical(dir_path))
}

// A multi-item drop (a file and a directory together) mints one grant per item with the right kind — the
// spike-05 multi-drop case.
@(test)
dragdrop_multi_drop_authorizes_each :: proc(t: ^testing.T) {
	app := new_dragdrop_test_app()
	defer free_dragdrop_test_app(&app)
	file_path, dir_path := setup_drop_fixtures(t)
	defer cleanup_drop_fixtures(file_path, dir_path)
	window_register(&app, dd_win_cfg("main"), nil)

	items := []Drop_Candidate{{path = file_path, is_dir = false}, {path = dir_path, is_dir = true}}
	ev, ok := process_drop(&app, "main", items, nil, nil, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, len(ev.files), 2)
	testing.expect_value(t, len(fs_auth_snapshot(&app, context.temp_allocator)), 2)
}

// A dropped-path authorization is revocable by id exactly like a dialog-selected one (fs_auth_remove) —
// proving a drop confers no permanent access.
@(test)
dragdrop_dropped_grant_is_revocable :: proc(t: ^testing.T) {
	app := new_dragdrop_test_app()
	defer free_dragdrop_test_app(&app)
	file_path, dir_path := setup_drop_fixtures(t)
	defer cleanup_drop_fixtures(file_path, dir_path)
	window_register(&app, dd_win_cfg("main"), nil)

	process_drop(&app, "main", []Drop_Candidate{{path = file_path, is_dir = false}}, nil, nil, context.temp_allocator)
	grants := fs_auth_snapshot(&app, context.temp_allocator)
	testing.expect_value(t, len(grants), 1)

	testing.expect(t, fs_auth_remove(&app, grants[0].id), "the dropped grant is removed by id")
	testing.expect_value(t, len(fs_auth_snapshot(&app, context.temp_allocator)), 0)
}

// The dropped event targets the originating window: the payload carries the id of the window the drop
// landed on, which emit_to_window then delivers to (targeting itself is proven in window_frontend_test).
@(test)
dragdrop_targets_originating_window :: proc(t: ^testing.T) {
	app := new_dragdrop_test_app()
	defer free_dragdrop_test_app(&app)
	file_path, dir_path := setup_drop_fixtures(t)
	defer cleanup_drop_fixtures(file_path, dir_path)
	window_register(&app, dd_win_cfg("a"), nil)
	window_register(&app, dd_win_cfg("b"), nil)

	ev, ok := process_drop(&app, "b", []Drop_Candidate{{path = file_path, is_dir = false}}, nil, nil, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, ev.window_id, "b")
}

// A destroyed window cannot receive a drop: process_drop rejects it and mints NO authorization (a gone
// window must never leave a dangling grant behind).
@(test)
dragdrop_destroyed_window_rejected :: proc(t: ^testing.T) {
	app := new_dragdrop_test_app()
	defer free_dragdrop_test_app(&app)
	file_path, dir_path := setup_drop_fixtures(t)
	defer cleanup_drop_fixtures(file_path, dir_path)
	window_register(&app, dd_win_cfg("main"), nil)
	win, _ := window_lookup(&app, "main")
	sync.atomic_store(&win.status, Window_Status.Destroyed)

	_, ok := process_drop(&app, "main", []Drop_Candidate{{path = file_path, is_dir = false}}, nil, nil, context.temp_allocator)
	testing.expect(t, !ok, "a destroyed window rejects the drop")
	testing.expect_value(t, len(fs_auth_snapshot(&app, context.temp_allocator)), 0)
}

// An unknown window id (no such window) is rejected the same way — no grant, no event.
@(test)
dragdrop_unknown_window_rejected :: proc(t: ^testing.T) {
	app := new_dragdrop_test_app()
	defer free_dragdrop_test_app(&app)
	file_path, dir_path := setup_drop_fixtures(t)
	defer cleanup_drop_fixtures(file_path, dir_path)

	_, ok := process_drop(&app, "ghost", []Drop_Candidate{{path = file_path, is_dir = false}}, nil, nil, context.temp_allocator)
	testing.expect(t, !ok)
	testing.expect_value(t, len(fs_auth_snapshot(&app, context.temp_allocator)), 0)
}

// A dropped path that cannot be canonicalized (does not exist) is skipped, never authorized on a fabricated
// path (INVALID_DROPPED_PATH), and an empty path is skipped too — the window still accepts the drop but the
// payload and the auth store carry only the valid items.
@(test)
dragdrop_unresolvable_path_skipped :: proc(t: ^testing.T) {
	app := new_dragdrop_test_app()
	defer free_dragdrop_test_app(&app)
	window_register(&app, dd_win_cfg("main"), nil)

	items := []Drop_Candidate{{path = "/no/such/path/xyz", is_dir = false}, {path = "", is_dir = false}}
	ev, ok := process_drop(&app, "main", items, nil, nil, context.temp_allocator)
	testing.expect(t, ok, "the window still accepts the drop")
	testing.expect_value(t, len(ev.files), 0)
	testing.expect_value(t, len(fs_auth_snapshot(&app, context.temp_allocator)), 0)
}

// Shutdown cleanup (prompt §17, spike 05): dropped-path authorizations are revoked by the EXISTING
// fs_auth_revoke_all shutdown step — drag-drop adds no new long-lived resource and no new hook, so the
// step-6 revoke that clears dialog-selected grants clears dropped ones identically.
@(test)
dragdrop_shutdown_revokes_dropped_grants :: proc(t: ^testing.T) {
	app := new_dragdrop_test_app()
	defer free_dragdrop_test_app(&app)
	file_path, dir_path := setup_drop_fixtures(t)
	defer cleanup_drop_fixtures(file_path, dir_path)
	window_register(&app, dd_win_cfg("main"), nil)

	process_drop(
		&app,
		"main",
		[]Drop_Candidate{{path = file_path, is_dir = false}, {path = dir_path, is_dir = true}},
		nil,
		nil,
		context.temp_allocator,
	)
	testing.expect_value(t, len(fs_auth_snapshot(&app, context.temp_allocator)), 2)

	fs_auth_revoke_all(&app) // the existing shutdown step-6
	testing.expect_value(t, len(fs_auth_snapshot(&app, context.temp_allocator)), 0)
}

// --- mount gate ---------------------------------------------------------------

// Records native-drag-dest installs so the deny-by-default mount gate can be asserted without a display.
@(private = "file")
Install_Record :: struct {
	count:       int,
	last_window: string,
}

@(private = "file")
recording_backend :: proc(rec: ^Install_Record) -> Drag_Backend {
	return Drag_Backend {
		install = proc(seam_data: rawptr, app: ^App, view: webview.Instance, window_id: string) -> bool {
			r := (^Install_Record)(seam_data)
			r.count += 1
			r.last_window = window_id
			return true
		},
		seam_data = rec,
	}
}

// A window record carrying a dummy (non-nil) view, so dragdrop_mount reaches the grant gate rather than
// short-circuiting on a nil view (the native handle is never dereferenced by the fake backend).
@(private = "file")
register_window_with_view :: proc(app: ^App, id: string) {
	window_register(app, dd_win_cfg(id), webview.Instance(rawptr(uintptr(1))))
}

// Deny-by-default: without the dragDrop.files grant, dragdrop_mount installs no native drop target, so no
// drop event can ever fire and no path is authorized.
@(test)
dragdrop_mount_denied_without_grant :: proc(t: ^testing.T) {
	app := new_dragdrop_test_app()
	defer free_dragdrop_test_app(&app)
	rec: Install_Record
	app.drag_backend = recording_backend(&rec)
	app.capability_config.drag_drop_files = false
	register_window_with_view(&app, "main")

	win, _ := window_lookup(&app, "main")
	dragdrop_mount(&app, win)
	testing.expect_value(t, rec.count, 0)
}

// Granted: dragdrop_mount installs the native drop target for the window.
@(test)
dragdrop_mount_installs_when_granted :: proc(t: ^testing.T) {
	app := new_dragdrop_test_app()
	defer free_dragdrop_test_app(&app)
	rec: Install_Record
	app.drag_backend = recording_backend(&rec)
	app.capability_config.drag_drop_files = true
	register_window_with_view(&app, "main")

	win, _ := window_lookup(&app, "main")
	dragdrop_mount(&app, win)
	testing.expect_value(t, rec.count, 1)
	testing.expect_value(t, rec.last_window, "main")
}
