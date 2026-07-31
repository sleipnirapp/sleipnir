package sleipnir

import "core:fmt"
import "core:strings"
import "core:sync"

// Temporary user-selected filesystem authorizations (ticket S5,
// docs/filesystem.md). A path returned by a native dialog is NOT globally trusted:
// the application authorizes it explicitly, temporarily and revocably before the
// filesystem capability will touch it. This file owns the runtime side of that
// store — the storage on ^App plus the synchronized add/remove/snapshot/revoke-all
// operations. The canonicalization and containment logic that USES these grants
// lives in the stdlib-only capabilities/filesystem package (no runtime dependency
// beyond these accessors).
//
// The store is deliberately separate from the static App.capability_config scopes:
// static scopes are the app's compile-time declared intent; these are dynamic,
// per-instance, never persisted, and all revoked at shutdown (before app state is
// freed — see run()).

// The access a grant confers. Read/write are distinct so a read grant never
// authorizes a write (and vice versa); Read_Write covers both.
Fs_Access :: enum {
	Read,
	Write,
	Read_Write,
}

// Whether a grant covers a single file or a directory subtree. A file grant
// authorizes exactly its canonical path (siblings denied); a directory grant
// authorizes the subtree rooted at its canonical path (the parent denied).
Fs_Kind :: enum {
	File,
	Directory,
}

// One temporary authorization. `canonical_root` is the symlink-resolved absolute
// path captured at grant time; every field is owned by app.allocator. Never
// serialized, never persisted.
Fs_Auth_Entry :: struct {
	id:             string,
	canonical_root: string,
	access:         Fs_Access,
	kind:           Fs_Kind,
}

// Mint a temporary authorization for an already-canonicalized path. Returns the
// stable id ("auth-<n>", monotonic) the SDK builds revoke() around. Thread-safe:
// callable from the UI-thread capability handler. Strings are cloned into
// app.allocator so the grant outlives the RPC call's temp arena.
fs_auth_add :: proc(app: ^App, canonical_root: string, access: Fs_Access, kind: Fs_Kind) -> string {
	sync.mutex_lock(&app.fs_auth_mutex)
	defer sync.mutex_unlock(&app.fs_auth_mutex)

	app.next_auth_id += 1
	id := fmt.aprintf("auth-%d", app.next_auth_id, allocator = app.allocator)
	app.fs_auth[id] = Fs_Auth_Entry {
		id             = id,
		canonical_root = strings.clone(canonical_root, app.allocator),
		access         = access,
		kind           = kind,
	}
	return id
}

// Revoke a temporary authorization by id. Returns whether an entry was removed;
// an unknown id is a safe no-op (repeated revoke is safe — S5). Frees the entry's
// owned strings.
fs_auth_remove :: proc(app: ^App, id: string) -> bool {
	sync.mutex_lock(&app.fs_auth_mutex)
	defer sync.mutex_unlock(&app.fs_auth_mutex)

	entry, found := app.fs_auth[id]
	if !found {
		return false
	}
	delete_key(&app.fs_auth, id)
	delete(entry.canonical_root, app.allocator)
	delete(entry.id, app.allocator)
	return true
}

// Snapshot every current authorization into `allocator` (a per-call temp arena)
// so the filesystem capability can run its containment check without holding the
// mutex during the (blocking) filesystem work. The copied entries alias the
// app-owned strings, which are only freed by remove/revoke — both of which run on
// the UI thread alongside capability dispatch, so a snapshot taken during a
// synchronous op cannot be freed mid-use.
fs_auth_snapshot :: proc(app: ^App, allocator := context.temp_allocator) -> []Fs_Auth_Entry {
	sync.mutex_lock(&app.fs_auth_mutex)
	defer sync.mutex_unlock(&app.fs_auth_mutex)

	out := make([]Fs_Auth_Entry, len(app.fs_auth), allocator)
	i := 0
	for _, entry in app.fs_auth {
		out[i] = entry
		i += 1
	}
	return out
}

// Revoke every temporary authorization. Called from run() during shutdown, after
// the task workers are joined, so no worker can still be reading through a grant
// (X6). Leaves the map allocated but empty; fs_auth_free releases the map itself.
fs_auth_revoke_all :: proc(app: ^App) {
	sync.mutex_lock(&app.fs_auth_mutex)
	defer sync.mutex_unlock(&app.fs_auth_mutex)

	for id, entry in app.fs_auth {
		delete(entry.canonical_root, app.allocator)
		delete(entry.id, app.allocator)
		_ = id
	}
	clear(&app.fs_auth)
}

// Free the store's remaining entries and the map. Called from free_app_memory;
// idempotent after fs_auth_revoke_all (which leaves the map empty).
@(private)
fs_auth_free :: proc(app: ^App) {
	for id, entry in app.fs_auth {
		delete(entry.canonical_root, app.allocator)
		delete(entry.id, app.allocator)
		_ = id
	}
	delete(app.fs_auth)
}
