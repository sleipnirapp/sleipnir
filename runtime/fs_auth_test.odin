package sleipnir

import "base:runtime"
import "core:testing"

// Temporary user-selected authorization store units (fs_auth.odin, S5). The path
// containment that consumes these grants is tested in the stdlib-only
// capabilities/filesystem package; here we cover the store lifecycle: add mints
// unique ids, remove is idempotent, and shutdown revokes everything (X6).

@(private = "file")
new_auth_test_app :: proc() -> App {
	return App {
		fs_auth = make(map[string]Fs_Auth_Entry),
		// Grants clone their strings through this allocator; use the process heap so it
		// matches the runtime's real ownership (fs_auth_free deletes with it).
		allocator = runtime.default_context().allocator,
	}
}

@(test)
fs_auth_add_mints_unique_ids :: proc(t: ^testing.T) {
	app := new_auth_test_app()
	defer fs_auth_free(&app)

	a := fs_auth_add(&app, "/data/one", .Read, .File)
	b := fs_auth_add(&app, "/data/two", .Write, .Directory)
	testing.expect(t, a != b)
	testing.expect_value(t, len(app.fs_auth), 2)
	testing.expect_value(t, app.fs_auth[a].canonical_root, "/data/one")
	testing.expect_value(t, app.fs_auth[a].access, Fs_Access.Read)
	testing.expect_value(t, app.fs_auth[b].kind, Fs_Kind.Directory)
}

@(test)
fs_auth_remove_is_idempotent :: proc(t: ^testing.T) {
	app := new_auth_test_app()
	defer fs_auth_free(&app)

	id := fs_auth_add(&app, "/data/x", .Read, .File)
	testing.expect_value(t, fs_auth_remove(&app, id), true)
	testing.expect_value(t, len(app.fs_auth), 0)
	// A second remove, and an unknown id, are safe no-ops.
	testing.expect_value(t, fs_auth_remove(&app, id), false)
	testing.expect_value(t, fs_auth_remove(&app, "auth-nope"), false)
}

@(test)
fs_auth_revoke_all_clears_the_store :: proc(t: ^testing.T) {
	app := new_auth_test_app()
	defer fs_auth_free(&app)

	fs_auth_add(&app, "/a", .Read, .File)
	fs_auth_add(&app, "/b", .Write, .Directory)
	fs_auth_add(&app, "/c", .Read_Write, .Directory)
	testing.expect_value(t, len(app.fs_auth), 3)

	fs_auth_revoke_all(&app)
	testing.expect_value(t, len(app.fs_auth), 0)
	// The map is still usable after a revoke-all (shutdown then teardown).
	fs_auth_add(&app, "/d", .Read, .File)
	testing.expect_value(t, len(app.fs_auth), 1)
}

@(test)
fs_auth_snapshot_copies_entries :: proc(t: ^testing.T) {
	app := new_auth_test_app()
	defer fs_auth_free(&app)

	fs_auth_add(&app, "/a", .Read, .File)
	fs_auth_add(&app, "/b", .Write, .Directory)
	snap := fs_auth_snapshot(&app, context.temp_allocator)
	testing.expect_value(t, len(snap), 2)
}
