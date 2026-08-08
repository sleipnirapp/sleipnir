package filesystem

import "core:os"
import "core:path/filepath"
import "core:testing"
import "../../runtime"

// Watch-path authorization for the filesystem-watch capability (watch.odin, ticket 12). These cover the
// security core of prompt §27 "Filesystem watchers" that is specific to authorization: a watch on an
// in-scope path succeeds; a path outside the declared filesystem.watch scopes is WATCH_PATH_NOT_ALLOWED;
// a symlink that escapes its scope root is rejected with the shared SYMLINK_ESCAPE. The runtime registry
// half (create/get/list/stop/limit/shutdown + inotify decode/translate) lives in runtime/watch_test.odin;
// on-screen event delivery is HITL-confirmed by the Showcase (ticket 20). A FAKE backend records the
// watch so no real inotify fd is opened.

@(private = "file")
wjoin :: proc(elems: []string) -> string {
	s, _ := filepath.join(elems, context.temp_allocator)
	return s
}

// A runtime.App with the given filesystem.watch scopes, an empty auth store, an allocated watcher
// registry and a fake backend that always establishes the watch.
@(private = "file")
watch_test_app :: proc(watch_scopes: []string) -> ^runtime.App {
	app := new(runtime.App)
	app.allocator = context.allocator
	app.fs_auth = make(map[string]runtime.Fs_Auth_Entry)
	app.watchers = make(map[string]^runtime.Watcher)
	app.capability_config = runtime.Capability_Config {
		fs_watch = watch_scopes,
	}
	app.watch_backend = runtime.Watch_Backend {
		available = proc(user_data: rawptr) -> bool {return true},
		start = proc(user_data: rawptr, id: string, path: string, recursive: bool, kinds: runtime.Watch_Event_Kinds) -> bool {return true},
		stop = proc(user_data: rawptr, id: string) {},
	}
	return app
}

@(private = "file")
free_watch_test_app :: proc(app: ^runtime.App) {
	// Stop any watcher created by a successful case (watch_stop frees the record + clears the map entry).
	ids := make([dynamic]string, 0, len(app.watchers), context.temp_allocator)
	for id in app.watchers {
		append(&ids, id)
	}
	for id in ids {
		runtime.watch_stop(app, id)
	}
	runtime.fs_auth_revoke_all(app)
	delete(app.watchers)
	delete(app.fs_auth)
	free(app)
}

@(private = "file")
make_temp_dir :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "slp-watch-*", context.temp_allocator)
	testing.expect_value(t, err, os.ERROR_NONE)
	canonical, cerr := os.get_absolute_path(dir, context.allocator)
	testing.expect(t, cerr == nil)
	return canonical
}

@(test)
watch_authorized_path_succeeds :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := watch_test_app({dir})
	defer free_watch_test_app(app)

	fw, err := start_watch(app, dir, true, nil)
	testing.expect_value(t, err.code, "") // authorized + established
	testing.expect_value(t, fw.path, dir) // the canonical watched path
	testing.expect_value(t, fw.recursive, true)
}

@(test)
watch_unauthorized_path_is_not_allowed :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	outside := make_temp_dir(t)
	defer os.remove_all(outside)
	defer delete(outside)

	app := watch_test_app({dir}) // only `dir` is in the watch scope
	defer free_watch_test_app(app)

	_, err := start_watch(app, outside, false, nil)
	testing.expect_value(t, err.code, runtime.error_code_string(.WATCH_PATH_NOT_ALLOWED))
}

@(test)
watch_symlink_escape_rejected :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	outside := make_temp_dir(t)
	defer os.remove_all(outside)
	defer delete(outside)

	// A symlink INSIDE the watch scope pointing OUT of it must not become a watchable path.
	link := wjoin({dir, "escape"})
	testing.expect_value(t, os.symlink(outside, link), os.ERROR_NONE)

	app := watch_test_app({dir})
	defer free_watch_test_app(app)

	_, err := start_watch(app, link, true, nil)
	testing.expect_value(t, err.code, runtime.error_code_string(.SYMLINK_ESCAPE))
}
