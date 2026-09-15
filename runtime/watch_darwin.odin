package sleipnir

// The Darwin filesystem-watch backend seam (0.5.0 macOS port, ticket 01 prefactor).
//
// This is the honest-unavailable stub that lets `package sleipnir` compile and link on macOS while no
// real backend exists yet: it satisfies the three symbols the platform-neutral watch code (watch.odin,
// app.odin) references — the opaque `Watch_Session` the App holds, the backend factory create() wires,
// and the session-close teardown watch_registry_free calls — without importing `core:sys/linux` (which
// is why the inotify backend lives in the Linux-only watch_linux.odin).
//
// Because the returned Watch_Backend is the zero value (`available` nil), watch_start fails every request
// with WATCHER_CREATION_FAILED and the filesystem-watcher capability degrades honestly (its
// Platform_Support.macos stays below .Tested). Ticket 09 replaces this stub with a real FSEvents backend
// and flips the capability to tested.

// The opaque native watch session the App holds (`app.watch_session: ^Watch_Session`). Empty on Darwin
// until the FSEvents backend (ticket 09) gives it real state; the neutral code only ever nil-checks the
// pointer, never its fields.
Watch_Session :: struct {}

// The Darwin watch backend: no backend yet (ticket 09). Returning the zero Watch_Backend leaves
// `available` nil, so watch_start reports WATCHER_CREATION_FAILED — the honest-unavailable path, never a
// faked success. Named to match the create() call site shared with the Linux inotify factory.
@(private)
inotify_watch_backend :: proc(app: ^App) -> Watch_Backend {
	return {}
}

// Close the watch session. A no-op on Darwin: no session is ever opened by the stub backend, so there is
// nothing to join or release. Idempotent, matching the Linux watch_session_close contract.
@(private)
watch_session_close :: proc(app: ^App) {
}
