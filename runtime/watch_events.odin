package sleipnir

// Typed filesystem-watch change event (0.5.0 ticket 12, prompt §8/§18/§24). A filesystem watcher is
// command-driven (start/get/list/stop, watch_capabilities via the filesystem package), but its change
// notifications arrive asynchronously from a background inotify reader thread and are delivered as ONE
// reserved typed event — never an arbitrary native callback (prompt §18). The event rides the same
// __sleipnir_receive channel and typed registry as the shortcut/notification/drag-drop events
// (events.odin); there is no second event system (prompt §24). Watchers are application-scoped (they
// belong to the app, not a window), so a change broadcasts to every live window.

// Reserved filesystem-watch event name (prompt §8).
EVENT_FS_WATCH :: "sleipnir:fs:watch:event"

// Payload of sleipnir:fs:watch:event (prompt §8 FileWatchEvent). `watcherId` is the stable
// application-scoped id of the watcher that observed the change; `kind` is one of
// "created" | "modified" | "removed" | "renamed"; `path` is the canonical (symlink-resolved) path
// the change occurred at; `oldPath` is present only for a "renamed" event (the path before the move).
// No native handle crosses the seam (§18) — only strings.
File_Watch_Event :: struct {
	watcher_id: string        `json:"watcherId"`,
	kind:       string        `json:"kind"`,
	path:       string        `json:"path"`,
	old_path:   Maybe(string) `json:"oldPath"`,
}

// Register the reserved filesystem-watch event. Called from register_builtins (handshake.odin) while
// the internal-registration flag is set, so the reserved sleipnir: name passes register_event's
// namespace guard, exactly like the shortcut, notification, drag-drop, menu, window and task events.
@(private)
register_fs_watch_events :: proc(app: ^App) {
	register_event(app, EVENT_FS_WATCH, File_Watch_Event)
}
