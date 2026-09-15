package sleipnir

import "core:strings"
import "core:testing"

// Linux-only watch tests: the inotify session's reader-thread snapshot. The rest of the watch suite
// (registry, pure decode + translation, coalescing) is platform-neutral and lives in watch_test.odin;
// this one test reaches the inotify-specific Watch_Session / Wd_Info / watch_resolve_snapshot, which only
// exist in the Linux backend (watch_linux.odin), so it is guarded to Linux by its filename suffix.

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
