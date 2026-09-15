package sleipnir

import "core:testing"

// Darwin-only unit tests for the pure FSEvents helpers (watch_darwin.odin): the scope filter that turns a
// recursive-subtree FSEvents stream into a per-watcher (file / non-recursive dir / recursive dir) view, and
// the flag→kind mapping. The live stream/thread/run-loop delivery has no committed automated test — it
// needs a running CFRunLoop — exactly as the Linux inotify reader's on-screen delivery is HITL, not a unit
// test; the delivery path was validated by a standalone FSEvents smoke check during development.

@(test)
fse_should_emit_scopes_paths :: proc(t: ^testing.T) {
	// A single-file watch: only the exact target path.
	file := Fse_Watch{is_dir = false, target = "/w/f.txt", dir = "/w"}
	testing.expect(t, fse_should_emit(&file, "/w/f.txt"), "file watch emits its target")
	testing.expect(t, !fse_should_emit(&file, "/w/g.txt"), "file watch ignores a sibling")

	// A recursive directory watch: the directory itself and anything under it.
	rec := Fse_Watch{is_dir = true, target = "/w", dir = "/w", recursive = true}
	testing.expect(t, fse_should_emit(&rec, "/w"), "recursive emits the root")
	testing.expect(t, fse_should_emit(&rec, "/w/a.txt"), "recursive emits a direct child")
	testing.expect(t, fse_should_emit(&rec, "/w/sub/b.txt"), "recursive emits a nested child")
	testing.expect(t, !fse_should_emit(&rec, "/other/x"), "recursive ignores outside the tree")

	// A non-recursive directory watch: the directory and its DIRECT children only.
	flat := Fse_Watch{is_dir = true, target = "/w", dir = "/w", recursive = false}
	testing.expect(t, fse_should_emit(&flat, "/w"), "non-recursive emits the root")
	testing.expect(t, fse_should_emit(&flat, "/w/a.txt"), "non-recursive emits a direct child")
	testing.expect(t, !fse_should_emit(&flat, "/w/sub/b.txt"), "non-recursive ignores a nested child")
}

@(test)
fse_kind_from_flags_maps_and_resolves :: proc(t: ^testing.T) {
	// A path that exists (this test file's directory is guaranteed present).
	existing := "."
	missing := "/definitely/not/a/real/path/xyzzy"

	k, ok := fse_kind_from_flags(FSE_ITEM_CREATED, existing)
	testing.expect(t, ok && k == .Created, "created + present -> Created")

	k, ok = fse_kind_from_flags(FSE_ITEM_MODIFIED, existing)
	testing.expect(t, ok && k == .Modified, "modified + present -> Modified")

	k, ok = fse_kind_from_flags(FSE_ITEM_REMOVED, missing)
	testing.expect(t, ok && k == .Removed, "removed + absent -> Removed")

	// A rename resolves by existence: gone -> removed (the old path), present -> created (the new path).
	k, ok = fse_kind_from_flags(FSE_ITEM_RENAMED, missing)
	testing.expect(t, ok && k == .Removed, "renamed + absent -> Removed")
	k, ok = fse_kind_from_flags(FSE_ITEM_RENAMED, existing)
	testing.expect(t, ok && k == .Created, "renamed + present -> Created")

	// No reportable item flag -> not ok.
	_, ok = fse_kind_from_flags(0, existing)
	testing.expect(t, !ok, "no item flag -> nothing to report")
}
