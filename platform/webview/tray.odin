package webview

// Shared system-tray seam type (0.4.0 ticket 11; macOS port ticket 01). The runtime hands the backend
// plain values (an id, an icon name/path, a tooltip, a Menu_Node tree) and holds back only an opaque
// handle — no toolkit type crosses the seam (AGENTS.md). Defined platform-neutrally so the runtime drives
// one tray contract that either backend implements: libayatana-appindicator3 / StatusNotifierItem
// (tray_linux.odin) or NSStatusItem / NSStatusBar (tray_darwin.odin, ticket 12).

// The opaque native tray handle the runtime holds. nil means "no native tray" (headless, or a
// failed/absent backend). An AppIndicator* under the GTK backend, an NSStatusItem* under the Cocoa one.
Tray_Handle :: rawptr
