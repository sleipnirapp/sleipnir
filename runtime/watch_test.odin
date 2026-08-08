package sleipnir

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"

// Filesystem-watch registry, inotify decoding and event translation (watch.odin / watch_events.odin,
// ticket 12). The headless half of prompt §27 "Filesystem watchers": create, get, list, stop, a repeated
// stop, an unknown watcher, the active-watcher limit, honest degradation (no backend / refused), the
// permission gate, cleanup during shutdown, the reserved event, plus the pure inotify decode + the
// create/modify/remove/rename translation, recursive-subdir discovery and event coalescing. No real
// inotify fd is opened — the injected FAKE backend records start/stop, exactly as the shortcut/tray units
// drive the registry without the native seam. On-screen delivery (the reader thread + emit) is HITL-
// confirmed by the Showcase (ticket 20); the inotify recipe itself is well understood (no spike).

@(private = "file")
new_watch_test_app :: proc() -> App {
	app := App{allocator = runtime.default_context().allocator}
	app.watchers = make(map[string]^Watcher, app.allocator)
	app.watch_backend = fake_watch_backend()
	return app
}

@(private = "file")
free_watch_test_app :: proc(app: ^App) {
	watch_registry_free(app) // watch_session_close no-ops (no session opened headless)
	delete(app.watchers)
}

// A fake backend that always establishes the watch — enough to prove the id lifecycle, limit, get/list/
// stop and shutdown without a real inotify instance.
@(private = "file")
fake_watch_backend :: proc() -> Watch_Backend {
	return Watch_Backend {
		available = proc(user_data: rawptr) -> bool {return true},
		start = proc(user_data: rawptr, id: string, path: string, recursive: bool, kinds: Watch_Event_Kinds) -> bool {return true},
		stop = proc(user_data: rawptr, id: string) {},
	}
}

@(private = "file")
werr_code :: proc(err: Maybe(Command_Error)) -> string {
	if e, has := err.?; has {
		return e.code
	}
	return ""
}

@(private = "file")
is_werr :: proc(err: Maybe(Command_Error)) -> bool {
	_, has := err.?
	return has
}

// --- registry: create / get / list --------------------------------------------

@(test)
watch_start_creates_and_reports_facts :: proc(t: ^testing.T) {
	app := new_watch_test_app()
	defer free_watch_test_app(&app)

	fw, err := watch_start(&app, "/tmp/project", true, WATCH_ALL_KINDS)
	testing.expect(t, !is_werr(err), "a valid watch succeeds")
	testing.expect_value(t, fw.id, "watch-0") // first minted id
	testing.expect_value(t, fw.path, "/tmp/project")
	testing.expect_value(t, fw.recursive, true)
	testing.expect_value(t, len(app.watchers), 1)
}

@(test)
watch_get_reports_or_not_found :: proc(t: ^testing.T) {
	app := new_watch_test_app()
	defer free_watch_test_app(&app)

	_, _ = watch_start(&app, "/tmp/a", false, WATCH_ALL_KINDS)
	fw, err := watch_get(&app, "watch-0")
	testing.expect(t, !is_werr(err))
	testing.expect_value(t, fw.path, "/tmp/a")

	_, e := watch_get(&app, "watch-404")
	testing.expect_value(t, werr_code(e), error_code_string(.WATCHER_NOT_FOUND))
}

@(test)
watch_list_is_sorted_by_id :: proc(t: ^testing.T) {
	app := new_watch_test_app()
	defer free_watch_test_app(&app)

	_, _ = watch_start(&app, "/tmp/a", false, WATCH_ALL_KINDS) // watch-0
	_, _ = watch_start(&app, "/tmp/b", false, WATCH_ALL_KINDS) // watch-1
	list := watch_list(&app, context.temp_allocator)
	testing.expect_value(t, len(list), 2)
	testing.expect_value(t, list[0].id, "watch-0")
	testing.expect_value(t, list[1].id, "watch-1")
}

// --- registry: stop / repeated stop / unknown ---------------------------------

@(test)
watch_stop_then_repeat_is_already_stopped :: proc(t: ^testing.T) {
	app := new_watch_test_app()
	defer free_watch_test_app(&app)

	_, _ = watch_start(&app, "/tmp/a", false, WATCH_ALL_KINDS) // watch-0
	testing.expect(t, !is_werr(watch_stop(&app, "watch-0")), "first stop succeeds")
	testing.expect_value(t, len(app.watchers), 0)
	// A repeated stop of a watcher that DID exist is a clear WATCHER_ALREADY_STOPPED, not a silent success.
	testing.expect_value(t, werr_code(watch_stop(&app, "watch-0")), error_code_string(.WATCHER_ALREADY_STOPPED))
	// An id that never existed is WATCHER_NOT_FOUND — told apart from a stopped one without a tombstone set.
	testing.expect_value(t, werr_code(watch_stop(&app, "watch-999")), error_code_string(.WATCHER_NOT_FOUND))
}

// --- registry: honest degradation ---------------------------------------------

@(test)
watch_limit_reached :: proc(t: ^testing.T) {
	app := new_watch_test_app()
	defer free_watch_test_app(&app)

	for i in 0 ..< MAX_WATCHERS {
		_, err := watch_start(&app, "/tmp/x", false, WATCH_ALL_KINDS)
		testing.expect(t, !is_werr(err))
	}
	_, e := watch_start(&app, "/tmp/one-too-many", false, WATCH_ALL_KINDS)
	testing.expect_value(t, werr_code(e), error_code_string(.WATCH_LIMIT_REACHED))
	testing.expect_value(t, len(app.watchers), MAX_WATCHERS)
}

@(test)
watch_creation_failed_without_backend :: proc(t: ^testing.T) {
	app := new_watch_test_app()
	defer free_watch_test_app(&app)
	app.watch_backend = {} // no backend wired ⇒ available() nil

	_, e := watch_start(&app, "/tmp/a", false, WATCH_ALL_KINDS)
	testing.expect_value(t, werr_code(e), error_code_string(.WATCHER_CREATION_FAILED))
	testing.expect_value(t, len(app.watchers), 0)
}

@(test)
watch_creation_failed_on_refused_start :: proc(t: ^testing.T) {
	app := new_watch_test_app()
	defer free_watch_test_app(&app)
	app.watch_backend = Watch_Backend {
		available = proc(user_data: rawptr) -> bool {return true},
		start = proc(user_data: rawptr, id: string, path: string, recursive: bool, kinds: Watch_Event_Kinds) -> bool {return false},
		stop = proc(user_data: rawptr, id: string) {},
	}
	_, e := watch_start(&app, "/tmp/a", false, WATCH_ALL_KINDS)
	testing.expect_value(t, werr_code(e), error_code_string(.WATCHER_CREATION_FAILED))
	testing.expect_value(t, len(app.watchers), 0)
}

// --- registry: shutdown -------------------------------------------------------

@(test)
watch_ops_refused_during_shutdown :: proc(t: ^testing.T) {
	app := new_watch_test_app()
	defer free_watch_test_app(&app)

	_, _ = watch_start(&app, "/tmp/a", false, WATCH_ALL_KINDS)
	sync.atomic_store(&app.state, .Stopping)
	_, e := watch_start(&app, "/tmp/b", false, WATCH_ALL_KINDS)
	testing.expect_value(t, werr_code(e), error_code_string(.RUNTIME_SHUTTING_DOWN))
	testing.expect_value(t, werr_code(watch_stop(&app, "watch-0")), error_code_string(.RUNTIME_SHUTTING_DOWN))
}

@(test)
watch_registry_free_stops_and_clears :: proc(t: ^testing.T) {
	app := new_watch_test_app()

	_, _ = watch_start(&app, "/tmp/a", false, WATCH_ALL_KINDS)
	_, _ = watch_start(&app, "/tmp/b", false, WATCH_ALL_KINDS)
	testing.expect_value(t, len(app.watchers), 2)

	watch_registry_free(&app) // the shutdown hook
	testing.expect_value(t, len(app.watchers), 0)
	watch_registry_free(&app) // idempotent second call is a no-op
	testing.expect_value(t, len(app.watchers), 0)
	delete(app.watchers)
}

// --- permission gate ----------------------------------------------------------

@(test)
watch_permission_gate :: proc(t: ^testing.T) {
	testing.expect(t, !permission_granted(Capability_Config{}, "filesystem.watch"), "watch denied by default")
	testing.expect(t, permission_granted(Capability_Config{fs_watch = {"/data"}}, "filesystem.watch"), "granted when a watch scope is declared")
	// Independent of read/write.
	testing.expect(t, !permission_granted(Capability_Config{fs_read = {"/data"}}, "filesystem.watch"), "a read scope does not grant watch")
}

// --- reserved event -----------------------------------------------------------

@(test)
watch_event_is_registered :: proc(t: ^testing.T) {
	app := App{allocator = runtime.default_context().allocator}
	app.events = make(map[string]Event_Entry, app.allocator)
	defer delete(app.events)
	app.internal_registration = true
	register_fs_watch_events(&app)

	entry, ok := app.events[EVENT_FS_WATCH]
	testing.expect(t, ok, "the fs.watch event is registered")
	testing.expect(t, entry.payload_info == type_info_of(File_Watch_Event), "registered with the typed payload")
}

// --- events filter ------------------------------------------------------------

@(test)
watch_kinds_from_strings_maps_and_defaults :: proc(t: ^testing.T) {
	testing.expect(t, watch_kinds_from_strings(nil) == WATCH_ALL_KINDS, "an empty filter reports every kind")
	testing.expect(t, watch_kinds_from_strings({"created", "removed"}) == Watch_Event_Kinds{.Created, .Removed}, "named kinds narrow the set")
	testing.expect(t, watch_kinds_from_strings({"bogus"}) == WATCH_ALL_KINDS, "an all-unknown filter falls back to every kind")
}

// --- pure: inotify decode -----------------------------------------------------

@(private = "file")
put_u32 :: proc(b: ^[dynamic]u8, v: u32) {
	append(b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
}

// push one inotify record (16-byte header + NUL-terminated name) onto the buffer, mirroring the kernel
// wire format the reader reads.
@(private = "file")
push_inotify :: proc(b: ^[dynamic]u8, wd: i32, mask: u32, cookie: u32, name: string) {
	put_u32(b, u32(wd))
	put_u32(b, mask)
	put_u32(b, cookie)
	put_u32(b, u32(len(name) + 1)) // len includes the trailing NUL
	for c in transmute([]u8)name {
		append(b, c)
	}
	append(b, 0)
}

@(test)
parse_inotify_events_decodes_records :: proc(t: ^testing.T) {
	buf := make([dynamic]u8, 0, 64, context.temp_allocator)
	push_inotify(&buf, 1, IN_CREATE, 0, "a.txt")
	push_inotify(&buf, 2, IN_MOVED_TO, 42, "b.txt")

	raws := parse_inotify_events(buf[:], context.temp_allocator)
	testing.expect_value(t, len(raws), 2)
	testing.expect_value(t, raws[0].wd, i32(1))
	testing.expect_value(t, raws[0].mask, IN_CREATE)
	testing.expect_value(t, raws[0].name, "a.txt")
	testing.expect_value(t, raws[1].wd, i32(2))
	testing.expect_value(t, raws[1].cookie, u32(42))
	testing.expect_value(t, raws[1].name, "b.txt")
}

@(test)
watch_kind_from_mask_classifies :: proc(t: ^testing.T) {
	k, _, ok := watch_kind_from_mask(IN_CREATE)
	testing.expect(t, ok && k == .Created)
	k, _, ok = watch_kind_from_mask(IN_MODIFY)
	testing.expect(t, ok && k == .Modified)
	k, _, ok = watch_kind_from_mask(IN_ATTRIB)
	testing.expect(t, ok && k == .Modified)
	k, _, ok = watch_kind_from_mask(IN_DELETE)
	testing.expect(t, ok && k == .Removed)
	_, _, ok = watch_kind_from_mask(IN_IGNORED)
	testing.expect(t, !ok, "IN_IGNORED carries no reportable change")
}

// --- pure: translation --------------------------------------------------------

@(private = "file")
one_watcher_resolver :: proc(kinds := WATCH_ALL_KINDS, recursive := true) -> map[i32]Wd_Resolver {
	m := make(map[i32]Wd_Resolver, 1, context.temp_allocator)
	m[1] = Wd_Resolver{watcher_id = "w", dir = "/root", kinds = kinds, recursive = recursive}
	return m
}

@(test)
translate_maps_create_modify_remove :: proc(t: ^testing.T) {
	resolve := one_watcher_resolver()
	raws := []Raw_Inotify_Event {
		{wd = 1, mask = IN_CREATE, name = "a.txt"},
		{wd = 1, mask = IN_MODIFY, name = "a.txt"},
		{wd = 1, mask = IN_DELETE, name = "a.txt"},
	}
	events, _ := translate_watch_events(raws, resolve, context.temp_allocator)
	testing.expect_value(t, len(events), 3)
	testing.expect_value(t, events[0].kind, "created")
	testing.expect_value(t, events[0].path, "/root/a.txt")
	testing.expect_value(t, events[1].kind, "modified")
	testing.expect_value(t, events[2].kind, "removed")
}

@(test)
translate_correlates_rename_by_cookie :: proc(t: ^testing.T) {
	resolve := one_watcher_resolver()
	raws := []Raw_Inotify_Event {
		{wd = 1, mask = IN_MOVED_FROM, cookie = 7, name = "old.txt"},
		{wd = 1, mask = IN_MOVED_TO, cookie = 7, name = "new.txt"},
	}
	events, _ := translate_watch_events(raws, resolve, context.temp_allocator)
	testing.expect_value(t, len(events), 1)
	testing.expect_value(t, events[0].kind, "renamed")
	testing.expect_value(t, events[0].path, "/root/new.txt")
	old, has := events[0].old_path.?
	testing.expect(t, has && old == "/root/old.txt", "renamed carries the previous path")
}

@(test)
translate_unmatched_move_from_is_removed :: proc(t: ^testing.T) {
	resolve := one_watcher_resolver()
	raws := []Raw_Inotify_Event{{wd = 1, mask = IN_MOVED_FROM, cookie = 9, name = "gone.txt"}}
	events, _ := translate_watch_events(raws, resolve, context.temp_allocator)
	testing.expect_value(t, len(events), 1)
	testing.expect_value(t, events[0].kind, "removed") // moved out of the watched tree
	testing.expect_value(t, events[0].path, "/root/gone.txt")
}

@(test)
translate_recursive_discovers_new_subdir :: proc(t: ^testing.T) {
	resolve := one_watcher_resolver(recursive = true)
	raws := []Raw_Inotify_Event{{wd = 1, mask = IN_CREATE | IN_ISDIR, name = "sub"}}
	events, new_dirs := translate_watch_events(raws, resolve, context.temp_allocator)
	testing.expect_value(t, len(events), 1)
	testing.expect_value(t, events[0].kind, "created")
	testing.expect_value(t, len(new_dirs), 1) // the reader must add a watch for the new subdir
	testing.expect_value(t, new_dirs[0].path, "/root/sub")
}

@(test)
translate_filters_by_requested_kinds :: proc(t: ^testing.T) {
	resolve := one_watcher_resolver(kinds = {.Created}) // only wants creations
	raws := []Raw_Inotify_Event {
		{wd = 1, mask = IN_CREATE, name = "a.txt"},
		{wd = 1, mask = IN_MODIFY, name = "a.txt"}, // filtered out
	}
	events, _ := translate_watch_events(raws, resolve, context.temp_allocator)
	testing.expect_value(t, len(events), 1)
	testing.expect_value(t, events[0].kind, "created")
}

// --- reader thread: resolver snapshot must own its strings (regression) -------

// A wd→watcher snapshot taken under the session lock must CLONE watcher_id/dir, never alias the session's
// own strings. The very same batch frees those session strings for any IN_IGNORED record (watch_forget_wd,
// under the same lock) and a concurrent watch_stop can free them the instant the lock is released — while
// translation and emission read the snapshot AFTER the unlock. An aliasing snapshot is therefore a
// use-after-free (§29). Asserting the copy owns distinct memory pins the fix deterministically.
@(test)
watch_resolve_snapshot_clones_strings :: proc(t: ^testing.T) {
	s := Watch_Session {
		wds        = make(map[i32]Wd_Info),
		by_watcher = make(map[string][dynamic]i32),
	}
	defer {
		for _, info in s.wds {
			delete(info.watcher_id)
			delete(info.dir)
		}
		for _, arr in s.by_watcher {
			delete(arr)
		}
		delete(s.wds)
		delete(s.by_watcher)
	}
	// One tracked wd whose strings are heap-owned, exactly as a live session owns them.
	s.wds[1] = Wd_Info {
		watcher_id = strings.clone("watch-0"),
		dir        = strings.clone("/root"),
		recursive  = true,
		kinds      = WATCH_ALL_KINDS,
	}
	arr := make([dynamic]i32)
	append(&arr, i32(1))
	s.by_watcher["watch-0"] = arr

	raws := []Raw_Inotify_Event{{wd = 1, mask = IN_DELETE, name = "a.txt"}}
	snap := watch_resolve_snapshot(&s, raws, context.temp_allocator)

	r, ok := snap[1]
	testing.expect(t, ok, "the tracked wd is resolved")
	src := s.wds[1]
	testing.expect(t, raw_data(r.watcher_id) != raw_data(src.watcher_id), "watcher_id is cloned, not aliased into the session")
	testing.expect(t, raw_data(r.dir) != raw_data(src.dir), "dir is cloned, not aliased into the session")
	testing.expect_value(t, r.watcher_id, "watch-0")
	testing.expect_value(t, r.dir, "/root")
}

// --- pure: coalescing ---------------------------------------------------------

@(test)
coalesce_collapses_consecutive_modified :: proc(t: ^testing.T) {
	events := []File_Watch_Event {
		{watcher_id = "w", kind = "modified", path = "/root/a"},
		{watcher_id = "w", kind = "modified", path = "/root/a"}, // collapsed into the one above
		{watcher_id = "w", kind = "modified", path = "/root/b"}, // different path — kept
		{watcher_id = "w", kind = "created", path = "/root/a"}, // different kind — kept
	}
	out := coalesce_watch_events(events, context.temp_allocator)
	testing.expect_value(t, len(out), 3)
	testing.expect_value(t, out[0].path, "/root/a")
	testing.expect_value(t, out[1].path, "/root/b")
	testing.expect_value(t, out[2].kind, "created")
}
