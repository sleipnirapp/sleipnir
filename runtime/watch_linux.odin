package sleipnir

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:thread"

// The native filesystem-watch backend for Linux: a single inotify instance and ONE background reader
// thread for the whole application (0.5.0 ticket 12, prompt §8/§24). It sits behind the Watch_Backend
// seam (watch.odin), so the registry logic is exercised headless with a fake backend and only a live app
// drives this. The reader thread NEVER touches the WebView, a window, or any UI resource directly — it
// decodes inotify records and delivers change events solely through the thread-safe event channel
// (emit_to_all_windows), exactly as AGENTS.md requires of worker-to-UI communication.
//
// Recursion is inotify's classic gotcha: inotify does not watch subtrees, so a recursive watch adds one
// inotify watch per directory — every existing subdirectory at start, and each new subdirectory as it is
// created. Symlinked directories are NOT followed (only real directories are recursed into), so a
// recursive watch can never escape the canonical subtree it was authorized for (prompt §8 symlink
// escape). A brief gap between a mkdir and its watch being added can miss events inside the new
// directory — documented best-effort (prompt §8 "ordering best-effort where platform semantics
// require").

// The inotify mask requested per watch: creations, content + metadata changes, deletions and moves —
// enough to surface created/modified/removed/renamed. IN_DELETE_SELF/IN_MOVE_SELF let a watched leaf
// report its own removal; the kernel then sends IN_IGNORED and drops the wd, which the reader forgets.
@(private)
WATCH_MASK :: linux.Inotify_Event_Mask{.CREATE, .MODIFY, .ATTRIB, .DELETE, .DELETE_SELF, .MOVED_FROM, .MOVED_TO, .MOVE_SELF}

// The ceiling on inotify watch descriptors across the whole application (recursive trees can hold many).
// Beyond it a watch (or a recursive descent) stops adding — honest, never an unbounded descriptor leak.
@(private)
MAX_WATCH_DESCRIPTORS :: 8192

// The context one inotify watch descriptor carries, so the reader can resolve a fired wd back to its
// watcher and build absolute paths. Strings are app-allocator owned (the session outlives a read batch).
@(private)
Wd_Info :: struct {
	watcher_id: string,
	dir:        string, // the directory (or file) this wd watches
	recursive:  bool,
	kinds:      Watch_Event_Kinds,
}

// The application's single inotify session: the instance fd, a self-pipe used to wake the blocking poll
// at shutdown, the reader thread, and the wd bookkeeping (guarded by its own mutex — the reader never
// takes the app-level watch_mutex, so the two locks never nest). Opened lazily on the first watcher.
Watch_Session :: struct {
	app:        ^App,
	fd:         linux.Fd,
	wake_r:     linux.Fd,
	wake_w:     linux.Fd,
	thread:     ^thread.Thread,
	mutex:      sync.Mutex,
	wds:        map[i32]Wd_Info,
	by_watcher: map[string][dynamic]i32,
	stopping:   bool, // atomic — set to unblock/stop the reader
}

// --- backend seam (production) ------------------------------------------------

// Build the production filesystem-watch backend for this platform: inotify on Linux, reached through the
// App's lazily-opened session. `user_data` is the ^App. Availability is unconditional on Linux — inotify
// is a kernel feature present everywhere — and the session opens on the first watcher; a start that cannot
// open the session or add the watch returns false (WATCHER_CREATION_FAILED). The procs are plain and
// non-capturing, matching the codebase's seam style (shortcut/notification backends). The Darwin sibling
// (watch_darwin.odin) provides the same-named factory backed by FSEvents.
@(private)
native_watch_backend :: proc(app: ^App) -> Watch_Backend {
	return Watch_Backend {
		available = proc(user_data: rawptr) -> bool {
			return true
		},
		start = proc(user_data: rawptr, id: string, path: string, recursive: bool, kinds: Watch_Event_Kinds) -> bool {
			return watch_session_start((^App)(user_data), id, path, recursive, kinds)
		},
		stop = proc(user_data: rawptr, id: string) {
			watch_session_stop((^App)(user_data), id)
		},
		user_data = app,
	}
}

// --- session lifecycle --------------------------------------------------------

// Open the inotify session and spawn the reader thread if not already open. Called from
// watch_session_start, which runs under the app's watch_mutex, so session creation is serialized (never
// races itself). Returns false if inotify or the wake pipe could not be created.
@(private)
watch_session_ensure :: proc(app: ^App) -> bool {
	if app.watch_session != nil {
		return true
	}
	fd, e1 := linux.inotify_init1({.NONBLOCK, .CLOEXEC})
	if e1 != .NONE {
		return false
	}
	pipes: [2]linux.Fd
	if e2 := linux.pipe2(&pipes, {.CLOEXEC}); e2 != .NONE {
		linux.close(fd)
		return false
	}
	s := new(Watch_Session, app.allocator)
	s.app = app
	s.fd = fd
	s.wake_r = pipes[0]
	s.wake_w = pipes[1]
	s.wds = make(map[i32]Wd_Info, app.allocator)
	s.by_watcher = make(map[string][dynamic]i32, app.allocator)
	app.watch_session = s
	{
		context.allocator = app.allocator
		s.thread = thread.create(watch_worker)
	}
	s.thread.data = rawptr(s)
	thread.start(s.thread)
	return true
}

// Begin watching `path` under `id`. Adds the root watch (a file or a directory) and, when recursive,
// every existing subdirectory. A failure to add the ROOT is fatal (rolls back, returns false); a failure
// on a subdirectory is skipped. Runs under the app's watch_mutex (via the backend seam), then takes the
// session mutex for the wd bookkeeping.
@(private)
watch_session_start :: proc(app: ^App, id: string, path: string, recursive: bool, kinds: Watch_Event_Kinds) -> bool {
	if !watch_session_ensure(app) {
		return false
	}
	s := app.watch_session
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)

	if !watch_add_dir(s, id, path, recursive, kinds) {
		watch_remove_id(s, id)
		return false
	}
	if recursive {
		watch_add_subtree(s, id, path, kinds)
	}
	return true
}

// Stop watching `id`: remove every inotify watch it holds. Runs under the backend seam (app watch_mutex);
// takes the session mutex. A no-op when no session was opened.
@(private)
watch_session_stop :: proc(app: ^App, id: string) {
	s := app.watch_session
	if s == nil {
		return
	}
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	watch_remove_id(s, id)
}

// Close the inotify session: stop the reader thread (wake it, join it), then release every watch, the
// descriptors and the bookkeeping. Called from watch_registry_free OUTSIDE the app watch_mutex. A no-op
// when no session was ever opened. Idempotent (nils app.watch_session).
@(private)
watch_session_close :: proc(app: ^App) {
	s := app.watch_session
	if s == nil {
		return
	}
	// Signal the reader and wake its blocking poll so it observes `stopping` and returns.
	sync.atomic_store(&s.stopping, true)
	one := [1]u8{0}
	linux.write(s.wake_w, one[:])
	if s.thread != nil {
		thread.join(s.thread)
		thread.destroy(s.thread)
	}
	// The reader has returned — no one else touches the session now. Free everything.
	for _, info in s.wds {
		delete(info.watcher_id, app.allocator)
		delete(info.dir, app.allocator)
	}
	for _, arr in s.by_watcher {
		delete(arr)
	}
	delete(s.wds)
	delete(s.by_watcher)
	linux.close(s.fd)
	linux.close(s.wake_r)
	linux.close(s.wake_w)
	free(s, app.allocator)
	app.watch_session = nil
}

// --- wd bookkeeping (session mutex held) --------------------------------------

// Add one inotify watch on `path` and record its wd context. Returns false if inotify refused the add
// (the path vanished, or the descriptor limit was hit). Strings are cloned into the app allocator.
@(private)
watch_add_dir :: proc(s: ^Watch_Session, id: string, path: string, recursive: bool, kinds: Watch_Event_Kinds) -> bool {
	if len(s.wds) >= MAX_WATCH_DESCRIPTORS {
		return false
	}
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	wd, errno := linux.inotify_add_watch(s.fd, cpath, WATCH_MASK)
	if errno != .NONE {
		return false
	}
	key := i32(wd)
	// inotify collapses a re-add of the same inode onto the existing wd; if we already track it for this
	// id there is nothing to do, and if for another id the newest wins the resolve (harmless overlap).
	if existing, ok := s.wds[key]; ok {
		delete(existing.watcher_id, s.app.allocator)
		delete(existing.dir, s.app.allocator)
		watch_detach_wd_from_lists(s, key)
	}
	s.wds[key] = Wd_Info {
		watcher_id = strings.clone(id, s.app.allocator),
		dir        = strings.clone(path, s.app.allocator),
		recursive  = recursive,
		kinds      = kinds,
	}
	arr := s.by_watcher[id]
	append(&arr, key)
	s.by_watcher[id] = arr
	return true
}

// Recursively add watches for every real subdirectory of `root`. Symlinked directories are skipped, so a
// recursive watch never escapes the canonical subtree (prompt §8). Best-effort: stops at the descriptor
// ceiling and skips entries it cannot add.
@(private)
watch_add_subtree :: proc(s: ^Watch_Session, id: string, root: string, kinds: Watch_Event_Kinds) {
	infos, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err != nil {
		return
	}
	for info in infos {
		if info.type != .Directory { // .Symlink and files are not recursed into — no symlink escape
			continue
		}
		if len(s.wds) >= MAX_WATCH_DESCRIPTORS {
			return
		}
		if watch_add_dir(s, id, info.fullpath, true, kinds) {
			watch_add_subtree(s, id, info.fullpath, kinds)
		}
	}
}

// Remove every inotify watch held by `id` and free its bookkeeping.
@(private)
watch_remove_id :: proc(s: ^Watch_Session, id: string) {
	wds, ok := s.by_watcher[id]
	if !ok {
		return
	}
	for wd in wds {
		linux.inotify_rm_watch(s.fd, linux.Wd(wd)) // best-effort; the kernel may have dropped it already
		if info, e := s.wds[wd]; e {
			delete(info.watcher_id, s.app.allocator)
			delete(info.dir, s.app.allocator)
			delete_key(&s.wds, wd)
		}
	}
	delete(wds)
	delete_key(&s.by_watcher, id)
}

// Drop a single wd whose watch the kernel auto-removed (IN_IGNORED — the directory was deleted or moved
// away). The watcher record itself survives (the app still lists it until it is stopped); only this
// descriptor is forgotten.
@(private)
watch_forget_wd :: proc(s: ^Watch_Session, wd: i32) {
	info, ok := s.wds[wd]
	if !ok {
		return
	}
	watch_detach_wd_from_lists(s, wd)
	delete(info.watcher_id, s.app.allocator)
	delete(info.dir, s.app.allocator)
	delete_key(&s.wds, wd)
}

// Remove `wd` from its watcher's descriptor list (leaving the Wd_Info map entry to the caller).
@(private)
watch_detach_wd_from_lists :: proc(s: ^Watch_Session, wd: i32) {
	info, ok := s.wds[wd]
	if !ok {
		return
	}
	arr, has := s.by_watcher[info.watcher_id]
	if !has {
		return
	}
	for w, i in arr {
		if w == wd {
			ordered_remove(&arr, i)
			break
		}
	}
	s.by_watcher[info.watcher_id] = arr
}

// --- reader thread ------------------------------------------------------------

// The inotify reader thread. Blocks in poll on the inotify fd and the wake pipe; on inotify data it
// drains every available record, translates them to change events (pure, watch.odin) and emits each
// through the thread-safe event channel. On the wake pipe (shutdown) it returns. It only ever emits —
// never a direct UI/WebView call (prompt §24). Establishes its own Odin context (a fresh thread has
// none) with the app's thread-safe allocator, and resets the temp arena after every batch.
@(private)
watch_worker :: proc(t: ^thread.Thread) {
	s := (^Watch_Session)(t.data)
	context = runtime.default_context()
	context.allocator = s.app.allocator

	buf: [64 * 1024]u8
	fds := [2]linux.Poll_Fd{{fd = s.fd, events = {.IN}}, {fd = s.wake_r, events = {.IN}}}
	for {
		if sync.atomic_load(&s.stopping) {
			return
		}
		fds[0].revents = {}
		fds[1].revents = {}
		_, perr := linux.poll(fds[:], -1)
		if perr == .EINTR {
			continue
		}
		if perr != .NONE {
			return // an unexpected poll failure — stop the reader rather than spin
		}
		if sync.atomic_load(&s.stopping) {
			return
		}
		if .IN in fds[1].revents {
			// Wake pipe: drain it (non-blocking) and re-check `stopping` at the top of the loop.
			wbuf: [64]u8
			for {
				_, re := linux.read(s.wake_r, wbuf[:])
				if re != .NONE {
					break
				}
			}
			continue
		}
		if .IN in fds[0].revents {
			for { // drain all currently-available inotify records (the fd is non-blocking)
				nread, rerr := linux.read(s.fd, buf[:])
				if rerr == .EINTR {
					continue
				}
				if rerr != .NONE || nread <= 0 {
					break // EAGAIN (nothing left) or an error — stop draining this wake
				}
				watch_process_buffer(s, buf[:nread])
			}
		}
		free_all(context.temp_allocator)
	}
}

// Snapshot the wd→watcher resolver for a batch of raw records. Caller holds s.mutex. The watcher_id/dir
// strings MUST be cloned into `allocator` (the reader's temp arena), never aliased into s.wds: the batch's
// own IN_IGNORED records free those session-owned strings in the very same locked section
// (watch_forget_wd), and a concurrent watch_stop on the UI thread can free them the instant this lock is
// released — so translation and emission, which run outside the lock, would otherwise read freed memory
// (§29 "snapshot what you need under the lock"). The clone owns them for the batch; the temp arena is
// reset after the batch, so nothing leaks.
@(private)
watch_resolve_snapshot :: proc(s: ^Watch_Session, raws: []Raw_Inotify_Event, allocator := context.temp_allocator) -> map[i32]Wd_Resolver {
	resolve := make(map[i32]Wd_Resolver, len(raws), allocator)
	for r in raws {
		if info, ok := s.wds[r.wd]; ok {
			resolve[r.wd] = Wd_Resolver {
				watcher_id = strings.clone(info.watcher_id, allocator),
				dir        = strings.clone(info.dir, allocator),
				kinds      = info.kinds,
				recursive  = info.recursive,
			}
		}
	}
	return resolve
}

// Decode one inotify read buffer, translate it to change events and emit them. Runs on the reader
// thread. The wd→watcher resolver is snapshotted under the session mutex; translation, coalescing and
// emission run OUTSIDE the lock (§29: no lock held while delivering an event). Newly-created
// subdirectories under a recursive watch get their own watches added afterwards.
@(private)
watch_process_buffer :: proc(s: ^Watch_Session, data: []u8) {
	raws := parse_inotify_events(data, context.temp_allocator)
	if len(raws) == 0 {
		return
	}

	sync.mutex_lock(&s.mutex)
	resolve := watch_resolve_snapshot(s, raws, context.temp_allocator)
	// Forget any wd the kernel auto-removed (the watched directory vanished).
	for r in raws {
		if r.mask & IN_IGNORED != 0 {
			watch_forget_wd(s, r.wd)
		}
	}
	sync.mutex_unlock(&s.mutex)

	events, new_dirs := translate_watch_events(raws, resolve, context.temp_allocator)
	events = coalesce_watch_events(events, context.temp_allocator)

	for nd in new_dirs {
		sync.mutex_lock(&s.mutex)
		if watch_add_dir(s, nd.watcher_id, nd.path, nd.recursive, nd.kinds) {
			watch_add_subtree(s, nd.watcher_id, nd.path, nd.kinds)
		}
		sync.mutex_unlock(&s.mutex)
	}

	for ev in events {
		emit_to_all_windows(s.app, EVENT_FS_WATCH, ev)
	}
}
