package webview

// Shared global-shortcut seam types (0.5.0 macOS port ticket 01; capability shipped earlier). The runtime
// hands the backend an accelerator string and a C activation callback and gets back an opaque session —
// no native handle crosses the seam (prompt §4). Defined platform-neutrally so the runtime drives one
// shortcut contract that either backend implements: the XDG GlobalShortcuts portal (shortcuts_linux.odin)
// or Carbon RegisterEventHotKey / a CGEventTap (shortcuts_darwin.odin, ticket 13). The opaque
// Shortcut_Session points at a backend-private Portal_Session struct each backend defines.

// The runtime-facing callback fired (on the UI thread) when a bound shortcut activates. Matches the menu
// activation trampoline's shape: it receives the shortcut id and the user_data the runtime handed to
// shortcut_session_open, and only emits the typed event (prompt §4 — no arbitrary native hop).
Shortcut_Activate_Callback :: proc "c" (shortcut_id: cstring, user_data: rawptr)

// The opaque native global-shortcut session the runtime holds. nil means "no session" (headless, no
// portal/backend, or a failed registration — the honest-unavailable case). Owns the backend's connection
// reference, any session handle, the activation subscription, and the runtime callback. Portal_Session,
// the pointee, is defined by whichever backend compiles for the target OS.
Shortcut_Session :: ^Portal_Session
