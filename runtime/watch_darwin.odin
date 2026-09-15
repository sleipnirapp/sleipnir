package sleipnir

import "base:runtime"
import "core:c"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"

// The Darwin filesystem-watch backend: FSEvents (0.5.0 macOS port, ticket 09). It sits behind the same
// Watch_Backend seam as the Linux inotify backend (watch.odin / watch_linux.odin), so the registry, id
// lifecycle, limit, get/list/stop and shutdown are exercised by the SAME headless tests with a fake
// backend; only the native reader differs. Like the inotify reader, every change is delivered through the
// thread-safe event channel (emit_to_all_windows) — never a direct UI call from a worker (AGENTS.md §24).
//
// Design: one reader thread PER watcher. FSEvents delivers change callbacks on a CFRunLoop, so each
// watcher's thread creates its FSEventStream, schedules it on its OWN run loop, starts it, and blocks in
// CFRunLoopRun(); stop() stops that run loop from the UI thread and joins the thread. One thread per
// watcher (rather than the single inotify reader) keeps the run-loop lifecycle race-free — there is no
// cross-thread stream scheduling — at the cost of a thread per active watcher, which is fine for the small,
// bounded number of watchers an app holds (MAX_WATCHERS). FSEvents is recursive by design (it reports a
// whole subtree); a non-recursive watch, and a single-file watch, are served by watching the containing
// directory and FILTERING the delivered paths (see fse_should_emit).
//
// Rename handling (best-effort, documented): FSEvents reports a renamed item with the ItemRenamed flag on
// both the old and new path but does not pair them, so a rename degrades to removed (old path, now gone) +
// created (new path, now present) rather than a single "renamed" — the same documented best-effort the
// cross-batch inotify move degrades to (prompt §8).

// --- CoreFoundation / CoreServices bindings ----------------------------------

@(private)
CFRunLoopRef :: distinct rawptr
@(private)
CFStringRef :: distinct rawptr
@(private)
CFArrayRef :: distinct rawptr
@(private)
FSEventStreamRef :: distinct rawptr

// FSEventStreamContext: the `info` pointer (our ^Fse_Watch) is handed back to every callback.
@(private)
FSEventStreamContext :: struct {
	version:         c.intptr_t,
	info:            rawptr,
	retain:          rawptr,
	release:         rawptr,
	copyDescription: rawptr,
}

// The C callback FSEvents invokes on the run-loop thread.
@(private)
FSEventStreamCallback :: #type proc "c" (
	stream: FSEventStreamRef,
	info: rawptr,
	num_events: c.size_t,
	event_paths: [^]cstring, // char** — kFSEventStreamCreateFlagUseCFTypes is NOT set
	event_flags: [^]u32,
	event_ids: [^]u64,
)

foreign import cf "system:CoreFoundation.framework"
foreign import cs "system:CoreServices.framework"

@(default_calling_convention = "c")
foreign cf {
	kCFRunLoopDefaultMode: CFStringRef
	kCFAllocatorDefault: rawptr
	CFStringCreateWithCString :: proc(alloc: rawptr, cstr: cstring, encoding: u32) -> CFStringRef ---
	CFArrayCreate :: proc(alloc: rawptr, values: [^]rawptr, count: c.intptr_t, callbacks: rawptr) -> CFArrayRef ---
	CFRelease :: proc(obj: rawptr) ---
	CFRunLoopGetCurrent :: proc() -> CFRunLoopRef ---
	CFRunLoopRun :: proc() ---
	CFRunLoopStop :: proc(rl: CFRunLoopRef) ---
}

@(default_calling_convention = "c")
foreign cs {
	FSEventStreamCreate :: proc(alloc: rawptr, callback: FSEventStreamCallback, ctx: ^FSEventStreamContext, paths: CFArrayRef, since_when: u64, latency: f64, flags: u32) -> FSEventStreamRef ---
	FSEventStreamScheduleWithRunLoop :: proc(stream: FSEventStreamRef, rl: CFRunLoopRef, mode: CFStringRef) ---
	FSEventStreamStart :: proc(stream: FSEventStreamRef) -> c.int ---
	FSEventStreamStop :: proc(stream: FSEventStreamRef) ---
	FSEventStreamInvalidate :: proc(stream: FSEventStreamRef) ---
	FSEventStreamRelease :: proc(stream: FSEventStreamRef) ---
}

@(private) KCF_STRING_ENCODING_UTF8 :: u32(0x0800_0100)
@(private) FSE_SINCE_NOW :: u64(0xFFFF_FFFF_FFFF_FFFF) // kFSEventStreamEventIdSinceNow
@(private) FSE_LATENCY :: f64(0.1)
// kFSEventStreamCreateFlag*: NoDefer delivers the first event promptly; FileEvents reports per-file paths.
@(private) FSE_CREATE_FLAG_NODEFER :: u32(0x0000_0002)
@(private) FSE_CREATE_FLAG_FILE_EVENTS :: u32(0x0000_0010)
// kFSEventStreamEventFlag* item flags (FileEvents mode).
@(private) FSE_ITEM_CREATED :: u32(0x0000_0100)
@(private) FSE_ITEM_REMOVED :: u32(0x0000_0200)
@(private) FSE_ITEM_RENAMED :: u32(0x0000_0800)
@(private) FSE_ITEM_MODIFIED :: u32(0x0000_1000)
@(private) FSE_ITEM_INODE_META_MOD :: u32(0x0000_0400)

// --- session / per-watcher state ---------------------------------------------

// One active FSEvents watcher: its reader thread, that thread's run loop (so stop() can stop it), the
// stream, and the watch parameters (owned copies). `dir` is the directory handed to FSEvents (the watched
// path itself when it is a directory, else its parent); `target` is the original watched path used for
// filtering; `is_dir` distinguishes a directory watch from a single-file watch.
@(private)
Fse_Watch :: struct {
	app:       ^App,
	id:        string,
	target:    string,
	dir:       string,
	is_dir:    bool,
	recursive: bool,
	kinds:     Watch_Event_Kinds,
	stream:    FSEventStreamRef,
	thread:    ^thread.Thread,
	run_loop:  CFRunLoopRef,
	ready:     sync.Sema, // posted once the worker has stored run_loop + started the stream
}

// The Darwin watch session: the application-owned registry of active FSEvents watchers, mutex-guarded like
// the inotify session. Opened lazily on the first watcher; nil headless and until then.
Watch_Session :: struct {
	app:      ^App,
	mutex:    sync.Mutex,
	watchers: map[string]^Fse_Watch,
}

// --- backend seam (production) ------------------------------------------------

// Build the production filesystem-watch backend for this platform: FSEvents on macOS, reached through the
// App's lazily-opened session. Availability is unconditional on macOS (FSEvents is a system service). The
// Linux sibling (watch_linux.odin) provides the same-named factory backed by inotify.
@(private)
native_watch_backend :: proc(app: ^App) -> Watch_Backend {
	return Watch_Backend {
		available = proc(user_data: rawptr) -> bool {
			return true
		},
		start = proc(user_data: rawptr, id: string, path: string, recursive: bool, kinds: Watch_Event_Kinds) -> bool {
			return fse_start((^App)(user_data), id, path, recursive, kinds)
		},
		stop = proc(user_data: rawptr, id: string) {
			fse_stop((^App)(user_data), id)
		},
		user_data = app,
	}
}

@(private)
fse_session_ensure :: proc(app: ^App) -> ^Watch_Session {
	if app.watch_session == nil {
		s := new(Watch_Session, app.allocator)
		s.app = app
		s.watchers = make(map[string]^Fse_Watch, app.allocator)
		app.watch_session = s
	}
	return app.watch_session
}

// Begin watching `path` under `id`. Runs under the app watch_mutex (via the backend seam). Creates the
// FSEventStream and spawns its reader thread; returns false if the stream cannot be created.
@(private)
fse_start :: proc(app: ^App, id: string, path: string, recursive: bool, kinds: Watch_Event_Kinds) -> bool {
	s := fse_session_ensure(app)

	w := new(Fse_Watch, app.allocator)
	w.app = app
	w.id = strings.clone(id, app.allocator)
	w.is_dir = os.is_dir(path)
	w.recursive = recursive
	w.kinds = kinds

	// FSEvents delivers symlink-RESOLVED paths (e.g. /tmp/x arrives as /private/tmp/x on macOS), so the
	// watched directory must be resolved to the same canonical form before delivered paths are filtered
	// against it in fse_should_emit — otherwise the prefix check never matches and every event is dropped.
	// The directory (the watched path itself, or a file's parent) is resolved; the file target keeps that
	// canonical directory plus the leaf name (the file may not exist yet, so it is not realpath'd directly).
	raw_dir := w.is_dir ? path : filepath.dir(path)
	defer if !w.is_dir { delete(raw_dir) }
	resolved_dir := raw_dir
	if real, rerr := os.get_absolute_path(raw_dir, context.temp_allocator); rerr == nil {
		resolved_dir = real
	}
	w.dir = strings.clone(resolved_dir, app.allocator)
	if w.is_dir {
		w.target = strings.clone(resolved_dir, app.allocator)
	} else {
		w.target = strings.concatenate({resolved_dir, "/", filepath.base(path)}, app.allocator)
	}

	// Build the single-element CFArray of paths for FSEvents.
	cpath := strings.clone_to_cstring(w.dir, context.temp_allocator)
	cfpath := CFStringCreateWithCString(kCFAllocatorDefault, cpath, KCF_STRING_ENCODING_UTF8)
	if cfpath == nil {
		fse_free_watch(w, app.allocator)
		return false
	}
	values := [1]rawptr{rawptr(cfpath)}
	arr := CFArrayCreate(kCFAllocatorDefault, &values[0], 1, nil)
	defer CFRelease(rawptr(cfpath))
	if arr != nil {
		defer CFRelease(rawptr(arr))
	} else {
		fse_free_watch(w, app.allocator)
		return false
	}

	ctx := FSEventStreamContext{info = w}
	w.stream = FSEventStreamCreate(
		kCFAllocatorDefault,
		fse_callback,
		&ctx,
		arr,
		FSE_SINCE_NOW,
		FSE_LATENCY,
		FSE_CREATE_FLAG_NODEFER | FSE_CREATE_FLAG_FILE_EVENTS,
	)
	if w.stream == nil {
		fse_free_watch(w, app.allocator)
		return false
	}

	sync.mutex_lock(&s.mutex)
	s.watchers[w.id] = w
	sync.mutex_unlock(&s.mutex)

	{
		context.allocator = app.allocator
		w.thread = thread.create(fse_worker)
	}
	w.thread.data = rawptr(w)
	thread.start(w.thread)
	// Wait until the worker has scheduled+started the stream and stored its run loop, so a following stop()
	// always has a valid run_loop to stop (bounded — the worker posts immediately after scheduling).
	sync.sema_wait(&w.ready)
	return true
}

// The reader thread: schedule the stream on THIS thread's run loop, start it, signal ready, run the loop
// until stop() stops it, then tear the stream down HERE — every FSEventStream op (schedule/start/stop/
// invalidate/release) happens on the one thread that owns the run loop, so there is no cross-thread stream
// access.
@(private)
fse_worker :: proc(t: ^thread.Thread) {
	w := (^Fse_Watch)(t.data)
	w.run_loop = CFRunLoopGetCurrent()
	FSEventStreamScheduleWithRunLoop(w.stream, w.run_loop, kCFRunLoopDefaultMode)
	FSEventStreamStart(w.stream)
	sync.sema_post(&w.ready)
	CFRunLoopRun() // blocks until CFRunLoopStop (from fse_teardown) unwinds it
	// Torn down on this thread — the stream was scheduled on this run loop.
	FSEventStreamStop(w.stream)
	FSEventStreamInvalidate(w.stream)
	FSEventStreamRelease(w.stream)
	w.stream = nil
}

// Stop watching `id`: stop its run loop (unblocking the worker, which then tears the stream down), join the
// thread, and free the record. Runs under the app watch_mutex (via the seam). A no-op on an unknown id.
@(private)
fse_stop :: proc(app: ^App, id: string) {
	s := app.watch_session
	if s == nil {
		return
	}
	sync.mutex_lock(&s.mutex)
	w, found := s.watchers[id]
	if found {
		delete_key(&s.watchers, id)
	}
	sync.mutex_unlock(&s.mutex)
	if !found {
		return
	}
	fse_teardown(w)
	fse_free_watch(w, app.allocator)
}

// Stop the worker's run loop (which makes it tear the stream down and return) and join it. Only the run
// loop is touched cross-thread — CFRunLoopStop is thread-safe; the stream itself is only ever touched on
// the worker thread.
@(private)
fse_teardown :: proc(w: ^Fse_Watch) {
	if w.run_loop != nil {
		CFRunLoopStop(w.run_loop)
	}
	if w.thread != nil {
		thread.join(w.thread)
		thread.destroy(w.thread)
		w.thread = nil
	}
}

@(private)
fse_free_watch :: proc(w: ^Fse_Watch, allocator: runtime.Allocator) {
	delete(w.id, allocator)
	delete(w.target, allocator)
	delete(w.dir, allocator)
	free(w, allocator)
}

// Close the whole session: stop every watcher and free the registry. Called from watch_registry_free
// OUTSIDE the app watch_mutex. Idempotent — a no-op when no session was ever opened.
@(private)
watch_session_close :: proc(app: ^App) {
	s := app.watch_session
	if s == nil {
		return
	}
	// Snapshot the watchers under the lock, then tear down + free outside it (join must not hold the lock).
	sync.mutex_lock(&s.mutex)
	pending := make([dynamic]^Fse_Watch, 0, len(s.watchers), context.temp_allocator)
	for _, w in s.watchers {
		append(&pending, w)
	}
	clear(&s.watchers)
	sync.mutex_unlock(&s.mutex)
	for w in pending {
		fse_teardown(w)
		fse_free_watch(w, app.allocator)
	}
	delete(s.watchers)
	free(s, app.allocator)
	app.watch_session = nil
}

// --- callback + event translation --------------------------------------------

// Runs on the worker's run-loop thread (C calling convention). Maps each delivered path+flags to a change
// event honoring the watcher's recursion scope, single-file target and requested kinds, and emits it
// through the thread-safe event channel. Only strings cross the seam (prompt §33).
@(private)
fse_callback :: proc "c" (
	stream: FSEventStreamRef,
	info: rawptr,
	num_events: c.size_t,
	event_paths: [^]cstring,
	event_flags: [^]u32,
	event_ids: [^]u64,
) {
	context = runtime.default_context()
	w := (^Fse_Watch)(info)
	n := int(num_events)
	for i in 0 ..< n {
		path := string(event_paths[i])
		if !fse_should_emit(w, path) {
			continue
		}
		kind, ok := fse_kind_from_flags(event_flags[i], path)
		if !ok || kind not_in w.kinds {
			continue
		}
		ev := File_Watch_Event {
			watcher_id = w.id,
			kind       = watch_kind_string(kind),
			path       = path,
		}
		emit_to_all_windows(w.app, EVENT_FS_WATCH, ev)
	}
}

// fse_should_emit applies the watcher's scope to a delivered path: a single-file watch emits only its exact
// target; a non-recursive directory watch emits only direct children (and the directory itself); a
// recursive directory watch emits anything at or under the watched directory. Pure.
@(private)
fse_should_emit :: proc(w: ^Fse_Watch, path: string) -> bool {
	if !w.is_dir {
		return path == w.target
	}
	if path == w.dir {
		return true
	}
	if !strings.has_prefix(path, w.dir) {
		return false
	}
	rel := path[len(w.dir):]
	rel = strings.trim_prefix(rel, "/")
	if rel == "" {
		return true
	}
	if w.recursive {
		return true
	}
	// Non-recursive: only direct children (no further path separator).
	return !strings.contains(rel, "/")
}

// fse_kind_from_flags maps FSEvents item flags to a change kind. FSEvents coalesces flags over the latency
// window and does not pair renames, so it is best-effort: a rename resolves by existence (present ⇒ created,
// gone ⇒ removed), and remove/create/modify are checked against the path's current existence so a
// created-then-deleted burst reads as removed. ok=false when no reportable change is present. Pure.
@(private)
fse_kind_from_flags :: proc(flags: u32, path: string) -> (Watch_Kind, bool) {
	exists := os.exists(path)
	if flags & (FSE_ITEM_REMOVED | FSE_ITEM_RENAMED) != 0 && !exists {
		return .Removed, true
	}
	if flags & FSE_ITEM_RENAMED != 0 && exists {
		return .Created, true // moved in / renamed-to (old path degrades to a separate removed)
	}
	if flags & FSE_ITEM_CREATED != 0 && exists {
		return .Created, true
	}
	if flags & (FSE_ITEM_MODIFIED | FSE_ITEM_INODE_META_MOD) != 0 && exists {
		return .Modified, true
	}
	if flags & FSE_ITEM_REMOVED != 0 {
		return .Removed, true
	}
	return .Modified, false
}
