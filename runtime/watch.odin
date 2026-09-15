package sleipnir

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

// Application filesystem watchers (0.5.0 ticket 12, prompt §8/§16/§17/§24/§25).
//
// A watcher observes a path (a file or a directory subtree) and emits a typed change event
// (watch_events.odin) when the OS reports a create/modify/remove/rename under it. Watchers belong to
// the APPLICATION, not a window: the registry below is application-owned and mutex-guarded (never a
// global — two Apps never share it, prompt §16), holds stable application-scoped ids, refuses new
// watchers once shutdown has begun, and stops every watcher deterministically at shutdown (there are
// NO persistent watchers, prompt §8). The registry, the id lifecycle, the inotify-buffer decoding and
// the event translation are all headless-testable; the native inotify reader thread runs only inside a
// live app (watch_inotify.odin).
//
// Backend (ticket 12, LOCKED — no separate spike, inotify is well understood): a single inotify
// instance and ONE background reader thread for the whole application (watch_inotify.odin). The thread
// only ever emits through the thread-safe event channel (emit_to_all_windows) — it never touches the
// WebView, a window, or any UI resource directly (prompt §24). Path authorization + symlink-escape
// prevention happen on the UI thread, BEFORE a watch is created, through the SAME filesystem scopes and
// realpath containment as read/write (capabilities/filesystem), so a watcher can never escape its
// declared filesystem.watch scope — the reader thread only ever watches the canonical, in-scope path it
// was handed.
//
// Security & threading (prompt §18/§24): a change NEVER invokes an arbitrary Odin procedure — it emits
// one typed event carrying only strings (the watcher id, the kind, the path(s)); the application decides
// what to do. Only strings cross the seam — no inotify descriptor, no native handle (prompt §33).

// The per-application ceiling on ACTIVE watchers (WATCH_LIMIT_REACHED beyond it). Small and explicit —
// a watcher is a privileged, long-lived resource; an app that needs hundreds is misusing the capability.
MAX_WATCHERS :: 256

// --- backend seam -------------------------------------------------------------

// The platform backend the registry watches through. A struct of proc pointers rather than a hard call
// into the inotify code, so the registry logic is exercised in full headless: a fake backend records
// start/stop (proving the id lifecycle, the limit, get/list/stop, shutdown), while production wires the
// real per-platform backend (native_watch_backend — inotify on Linux, FSEvents on macOS). A zero value —
// `available` nil — means "no backend":
// every watch fails honestly with WATCHER_CREATION_FAILED.
Watch_Backend :: struct {
	// Whether filesystem watching can be established right now. nil ⇒ no backend at all.
	available: proc(user_data: rawptr) -> bool,
	// Begin watching `path` (already canonical + in-scope) under the stable `id`, reporting only the
	// `kinds` the caller asked for. `recursive` watches the whole subtree. ok=false ⇒ the native watch
	// could not be established (WATCHER_CREATION_FAILED).
	start:     proc(user_data: rawptr, id: string, path: string, recursive: bool, kinds: Watch_Event_Kinds) -> bool,
	// Stop watching `id`. Best-effort; a no-op on an unknown id.
	stop:      proc(user_data: rawptr, id: string),
	user_data: rawptr,
}

// --- records / wire types -----------------------------------------------------

// The change categories a watcher may report (prompt §8). A "renamed" is a move within the watched
// tree (old + new path); a move out of the tree reads as "removed", a move in as "created".
Watch_Kind :: enum {
	Created,
	Modified,
	Removed,
	Renamed,
}

// The set of kinds a watcher reports — the optional `events` filter on start (empty ⇒ all).
Watch_Event_Kinds :: bit_set[Watch_Kind]

// A live watcher record. Owns clones of its id and canonical path; independent of the caller's request
// strings. Watchers are application-owned and freed at shutdown.
Watcher :: struct {
	id:        string,
	path:      string, // the canonical (realpath'd) watched root — a file or a directory
	recursive: bool,
	kinds:     Watch_Event_Kinds,
}

// The public watcher facts the frontend reads (start response + get + list element share this shape,
// prompt §8 FileWatcher). Carries no native handle (prompt §33): the stable id, the canonical path, and
// whether the watch is recursive.
File_Watcher :: struct {
	id:        string `json:"id"`,
	path:      string `json:"path"`,
	recursive: bool   `json:"recursive"`,
}

// --- registry ops -------------------------------------------------------------

// Start a watcher on `canonical_path` (already authorized + realpath-resolved by the filesystem
// capability, prompt §16) reporting `kinds`. Mints a stable application-scoped id, establishes the
// native watch through the backend, and records it. Errors: RUNTIME_SHUTTING_DOWN (during shutdown),
// WATCH_LIMIT_REACHED (too many active watchers), WATCHER_CREATION_FAILED (no backend, or the native
// watch could not be established). UI-thread-only (the authorization ran there). The returned facts and
// their strings are the registry's own clones.
watch_start :: proc(app: ^App, canonical_path: string, recursive: bool, kinds: Watch_Event_Kinds) -> (File_Watcher, Maybe(Command_Error)) {
	sync.mutex_lock(&app.watch_mutex)
	defer sync.mutex_unlock(&app.watch_mutex)

	if sync.atomic_load(&app.state) >= .Stopping {
		return {}, runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down")
	}
	if len(app.watchers) >= MAX_WATCHERS {
		return {}, runtime_error(.WATCH_LIMIT_REACHED, "the maximum number of active filesystem watchers was reached")
	}
	if app.watch_backend.available == nil || !app.watch_backend.available(app.watch_backend.user_data) {
		return {}, runtime_error(.WATCHER_CREATION_FAILED, "filesystem watching is not available on this system")
	}

	id := fmt.aprintf("watch-%d", app.watch_seq, allocator = app.allocator)
	if app.watch_backend.start == nil ||
	   !app.watch_backend.start(app.watch_backend.user_data, id, canonical_path, recursive, kinds) {
		delete(id, app.allocator)
		return {}, runtime_error(.WATCHER_CREATION_FAILED, "the filesystem watch could not be established")
	}
	// Only a successful create advances the counter, so the id space stays a dense record of watchers
	// that really existed — which is what lets a repeated stop tell WATCHER_ALREADY_STOPPED apart from
	// WATCHER_NOT_FOUND without a growing tombstone set (watch_id_was_minted).
	app.watch_seq += 1

	w := new(Watcher, app.allocator)
	w.id = id
	w.path = strings.clone(canonical_path, app.allocator)
	w.recursive = recursive
	w.kinds = kinds
	app.watchers[w.id] = w
	return File_Watcher{id = w.id, path = w.path, recursive = w.recursive}, nil
}

// The facts for one watcher by id. WATCHER_NOT_FOUND when no active watcher has that id (a stopped or
// never-created id). UI-thread-safe (locks).
watch_get :: proc(app: ^App, id: string) -> (File_Watcher, Maybe(Command_Error)) {
	sync.mutex_lock(&app.watch_mutex)
	defer sync.mutex_unlock(&app.watch_mutex)
	w, found := app.watchers[id]
	if !found {
		return {}, runtime_error(.WATCHER_NOT_FOUND, "no watcher with this id exists")
	}
	return File_Watcher{id = w.id, path = w.path, recursive = w.recursive}, nil
}

// Every active watcher's facts, sorted by id for a deterministic order. The slice and its strings are
// allocated in `allocator`. UI-thread-safe (locks).
watch_list :: proc(app: ^App, allocator := context.allocator) -> []File_Watcher {
	sync.mutex_lock(&app.watch_mutex)
	defer sync.mutex_unlock(&app.watch_mutex)
	out := make([dynamic]File_Watcher, 0, len(app.watchers), allocator)
	for _, w in app.watchers {
		append(&out, File_Watcher{id = strings.clone(w.id, allocator), path = strings.clone(w.path, allocator), recursive = w.recursive})
	}
	slice.sort_by(out[:], proc(a, b: File_Watcher) -> bool {return a.id < b.id})
	return out[:]
}

// Stop a watcher by id (prompt §8). Releases the native watch and frees the record. WATCHER_NOT_FOUND
// when no watcher with that id was ever created; WATCHER_ALREADY_STOPPED when it existed but has already
// been stopped (a repeated stop is a clear signal, not a silent success). RUNTIME_SHUTTING_DOWN during
// shutdown (the shutdown sequence stops everything itself). UI-thread-only.
watch_stop :: proc(app: ^App, id: string) -> Maybe(Command_Error) {
	sync.mutex_lock(&app.watch_mutex)
	defer sync.mutex_unlock(&app.watch_mutex)

	if sync.atomic_load(&app.state) >= .Stopping {
		return runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down")
	}
	w, found := app.watchers[id]
	if !found {
		if watch_id_was_minted(app, id) {
			return runtime_error(.WATCHER_ALREADY_STOPPED, "this watcher has already been stopped")
		}
		return runtime_error(.WATCHER_NOT_FOUND, "no watcher with this id exists")
	}
	if app.watch_backend.stop != nil {
		app.watch_backend.stop(app.watch_backend.user_data, id)
	}
	delete_key(&app.watchers, id)
	free_watcher(w, app.allocator)
	return nil
}

// Whether `id` names a watcher this app minted at some point (and has therefore since been stopped, as
// it is not in the live registry). Ids are minted monotonically as `watch-<n>` for n in [0, watch_seq),
// so a well-formed id below the counter was created; anything else was never a watcher of this app.
@(private)
watch_id_was_minted :: proc(app: ^App, id: string) -> bool {
	if !strings.has_prefix(id, "watch-") {
		return false
	}
	n, ok := strconv.parse_int(id[len("watch-"):])
	return ok && n >= 0 && n < app.watch_seq
}

// Free the watcher registry: stop every watcher through the backend, then close the inotify session
// (which joins the reader thread — done outside the registry lock, since closing the session must not
// race the reader while holding a lock the reader could contend). Shared by the shutdown hook
// (shutdown_watchers) and free_app_memory's no-run() teardown, mirroring shortcut_registry_free.
// Idempotent — the map is cleared and the session closed, so a second call is a no-op.
@(private)
watch_registry_free :: proc(app: ^App) {
	sync.mutex_lock(&app.watch_mutex)
	for id, w in app.watchers {
		if app.watch_backend.stop != nil {
			app.watch_backend.stop(app.watch_backend.user_data, id)
		}
		free_watcher(w, app.allocator)
	}
	clear(&app.watchers)
	sync.mutex_unlock(&app.watch_mutex)
	// Close the inotify session (join the reader thread + close the descriptors) OUTSIDE the registry
	// lock. The reader never takes watch_mutex, but the join blocks until it returns, so holding a lock
	// across it is needless; watch_session_close is a no-op when no session was ever opened (headless).
	watch_session_close(app)
}

// Free one watcher record's owned strings and the record itself.
@(private)
free_watcher :: proc(w: ^Watcher, allocator := context.allocator) {
	delete(w.id, allocator)
	delete(w.path, allocator)
	free(w, allocator)
}

// The set of every reportable kind — the default when a watcher declares no `events` filter.
WATCH_ALL_KINDS :: Watch_Event_Kinds{.Created, .Modified, .Removed, .Renamed}

// Build a Watch_Event_Kinds from the request's optional `events` filter. `events` NARROWS what a watcher
// reports; an empty filter (or one naming only kinds Sleipnir cannot report) means "report every kind".
// An unrecognized kind contributes nothing to the filter rather than failing the whole watch — the
// generated TypeScript already constrains `events` to the valid union, so this is defensive narrowing,
// not a silent error path. Exported so the filesystem capability (a separate package) shares this one
// mapping.
watch_kinds_from_strings :: proc(events: []string) -> Watch_Event_Kinds {
	if len(events) == 0 {
		return WATCH_ALL_KINDS
	}
	kinds: Watch_Event_Kinds
	for e in events {
		switch e {
		case "created":
			kinds += {.Created}
		case "modified":
			kinds += {.Modified}
		case "removed":
			kinds += {.Removed}
		case "renamed":
			kinds += {.Renamed}
		}
	}
	if kinds == {} {
		return WATCH_ALL_KINDS
	}
	return kinds
}

// --- inotify decode & translation (the pure, headless-testable core) ----------
//
// These operate on the raw inotify wire format and a caller-supplied wd→watcher resolver, so the whole
// create/modify/remove/rename mapping — including move correlation and recursive-subdir discovery — is
// unit-tested without a real inotify fd (watch_test.odin). The inotify event mask bits are the stable
// Linux ABI values (kept here as plain u32 so this decoder needs no core:sys/linux import and stays
// platform-free); watch_inotify.odin builds the add-watch request mask from the typed core enum.

@(private) IN_MODIFY :: u32(0x0000_0002)
@(private) IN_ATTRIB :: u32(0x0000_0004)
@(private) IN_MOVED_FROM :: u32(0x0000_0040)
@(private) IN_MOVED_TO :: u32(0x0000_0080)
@(private) IN_CREATE :: u32(0x0000_0100)
@(private) IN_DELETE :: u32(0x0000_0200)
@(private) IN_DELETE_SELF :: u32(0x0000_0400)
@(private) IN_MOVE_SELF :: u32(0x0000_0800)
@(private) IN_IGNORED :: u32(0x0000_8000)
@(private) IN_ISDIR :: u32(0x4000_0000)

// One decoded inotify record: the watch descriptor it fired on, the event mask, the rename-correlation
// cookie (0 when not a move), and the child name ("" for an event on the watched path itself).
Raw_Inotify_Event :: struct {
	wd:     i32,
	mask:   u32,
	cookie: u32,
	name:   string,
}

// A wd's watcher context, supplied by the reader thread so translation stays pure.
Wd_Resolver :: struct {
	watcher_id: string,
	dir:        string, // the directory (or file) this wd watches (absolute, canonical)
	kinds:      Watch_Event_Kinds,
	recursive:  bool,
}

// A newly-created subdirectory under a recursive watch that the reader must add a watch for.
Watch_New_Dir :: struct {
	watcher_id: string,
	path:       string,
	kinds:      Watch_Event_Kinds,
	recursive:  bool,
}

@(private)
Pending_Move :: struct {
	res:      Wd_Resolver,
	old_path: string,
}

// parse_inotify_events decodes a raw inotify read buffer into records. The wire format is a packed
// sequence of `struct inotify_event { s32 wd; u32 mask; u32 cookie; u32 len; char name[len]; }`; the
// kernel pads `name` so each record stays naturally aligned. Names are NUL-padded — trimmed at the first
// NUL. Allocated in `allocator` (temp at the call site). A truncated trailing record is ignored.
parse_inotify_events :: proc(buf: []u8, allocator := context.temp_allocator) -> []Raw_Inotify_Event {
	HEADER :: 16 // s32 + u32 + u32 + u32
	out := make([dynamic]Raw_Inotify_Event, 0, 8, allocator)
	off := 0
	for off + HEADER <= len(buf) {
		wd := (^i32)(&buf[off + 0])^
		mask := (^u32)(&buf[off + 4])^
		cookie := (^u32)(&buf[off + 8])^
		namelen := int((^u32)(&buf[off + 12])^)
		start := off + HEADER
		if start + namelen > len(buf) {
			break // a truncated trailing record — ignore it
		}
		name := ""
		if namelen > 0 {
			raw := buf[start:start + namelen]
			end := 0
			for end < len(raw) && raw[end] != 0 {
				end += 1
			}
			name = strings.clone(string(raw[:end]), allocator)
		}
		append(&out, Raw_Inotify_Event{wd = wd, mask = mask, cookie = cookie, name = name})
		off = start + namelen
	}
	return out[:]
}

// watch_kind_from_mask maps a single inotify mask to a change kind, IGNORING the move bits (which are
// correlated by cookie in translate_watch_events). ok=false for a mask that carries no reportable change
// (IN_IGNORED, IN_Q_OVERFLOW, a bare move handled elsewhere). Pure.
watch_kind_from_mask :: proc(mask: u32) -> (kind: Watch_Kind, is_dir: bool, ok: bool) {
	is_dir = (mask & IN_ISDIR) != 0
	switch {
	case mask & IN_CREATE != 0:
		return .Created, is_dir, true
	case mask & (IN_DELETE | IN_DELETE_SELF | IN_MOVE_SELF) != 0:
		return .Removed, is_dir, true
	case mask & (IN_MODIFY | IN_ATTRIB) != 0:
		return .Modified, is_dir, true
	}
	return .Modified, is_dir, false
}

// watch_kind_string is the wire string for a kind ("created" | "modified" | "removed" | "renamed").
@(private)
watch_kind_string :: proc(k: Watch_Kind) -> string {
	switch k {
	case .Created:
		return "created"
	case .Modified:
		return "modified"
	case .Removed:
		return "removed"
	case .Renamed:
		return "renamed"
	}
	return ""
}

// watch_join builds a child path from a watched directory and an inotify child name; an empty name
// (an event on the watched path itself, e.g. DELETE_SELF) yields the directory path unchanged.
@(private)
watch_join :: proc(dir, name: string, allocator := context.temp_allocator) -> string {
	if name == "" {
		return strings.clone(dir, allocator)
	}
	return strings.concatenate({dir, "/", name}, allocator)
}

@(private)
watch_append_event :: proc(evs: ^[dynamic]File_Watch_Event, res: Wd_Resolver, k: Watch_Kind, path, old_path: string) {
	if k not_in res.kinds {
		return // the watcher did not ask for this kind (the events filter)
	}
	ev := File_Watch_Event{watcher_id = res.watcher_id, kind = watch_kind_string(k), path = path}
	if old_path != "" {
		ev.old_path = old_path
	}
	append(evs, ev)
}

// translate_watch_events turns decoded inotify records into the change events to emit, plus the list of
// newly-created subdirectories a recursive watch must start watching. Moves are correlated by cookie
// WITHIN this batch: a MOVED_FROM+MOVED_TO pair under the same watcher becomes one "renamed" (old +
// new path); an unmatched MOVED_TO (moved in from outside) becomes "created", an unmatched MOVED_FROM
// (moved out) becomes "removed" — a cross-batch move degrades to removed+created, which is documented
// best-effort ordering (prompt §8). Each event is filtered by the watcher's requested kinds. Pure — the
// caller supplies the wd→watcher resolver and applies the new-directory watches.
translate_watch_events :: proc(
	raws: []Raw_Inotify_Event,
	resolve: map[i32]Wd_Resolver,
	allocator := context.temp_allocator,
) -> (events: []File_Watch_Event, new_dirs: []Watch_New_Dir) {
	evs := make([dynamic]File_Watch_Event, 0, len(raws), allocator)
	dirs := make([dynamic]Watch_New_Dir, 0, 0, allocator)
	pending := make(map[u32]Pending_Move, allocator) // cookie → unmatched MOVED_FROM

	maybe_new_dir :: proc(dirs: ^[dynamic]Watch_New_Dir, res: Wd_Resolver, path: string, is_dir: bool) {
		if res.recursive && is_dir {
			append(dirs, Watch_New_Dir{watcher_id = res.watcher_id, path = path, kinds = res.kinds, recursive = res.recursive})
		}
	}

	for r in raws {
		res, known := resolve[r.wd]
		if !known {
			continue // a wd for a watcher already removed (raced with stop) — drop it
		}
		is_dir := (r.mask & IN_ISDIR) != 0
		full := watch_join(res.dir, r.name, allocator)

		if r.mask & IN_MOVED_FROM != 0 && r.cookie != 0 {
			pending[r.cookie] = Pending_Move{res = res, old_path = full}
			continue // resolved by its MOVED_TO below, or flushed as "removed" at the end
		}
		if r.mask & IN_MOVED_TO != 0 && r.cookie != 0 {
			if pm, ok := pending[r.cookie]; ok && pm.res.watcher_id == res.watcher_id {
				delete_key(&pending, r.cookie)
				watch_append_event(&evs, res, .Renamed, full, pm.old_path)
				maybe_new_dir(&dirs, res, full, is_dir)
				continue
			}
			watch_append_event(&evs, res, .Created, full, "")
			maybe_new_dir(&dirs, res, full, is_dir)
			continue
		}

		kind, _, ok := watch_kind_from_mask(r.mask)
		if !ok {
			continue // IGNORED / overflow / nothing to report
		}
		if kind == .Created {
			maybe_new_dir(&dirs, res, full, is_dir)
		}
		watch_append_event(&evs, res, kind, full, "")
	}

	// Any MOVED_FROM with no matching MOVED_TO in this batch = moved out of the watched tree → removed.
	for _, pm in pending {
		watch_append_event(&evs, pm.res, .Removed, pm.old_path, "")
	}
	return evs[:], dirs[:]
}

// coalesce_watch_events collapses consecutive identical "modified" events (same watcher + path) into one
// — the high-frequency case a single write can produce (prompt §8 "high-frequency events may be
// coalesced if documented"). Only "modified" is coalesced; create/remove/rename are never merged.
coalesce_watch_events :: proc(events: []File_Watch_Event, allocator := context.temp_allocator) -> []File_Watch_Event {
	out := make([dynamic]File_Watch_Event, 0, len(events), allocator)
	for e in events {
		if e.kind == "modified" && len(out) > 0 {
			last := out[len(out) - 1]
			if last.kind == "modified" && last.watcher_id == e.watcher_id && last.path == e.path {
				continue
			}
		}
		append(&out, e)
	}
	return out[:]
}
