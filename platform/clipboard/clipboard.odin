package clipboard_native

// Linux / GTK backend for the clipboard capability, behind the platform seam.
//
// This package holds every GTK/GDK/GLib symbol the text clipboard needs. The
// public `clipboard` capability calls the Odin-friendly procedures below and
// never sees a GTK type — it hands us the opaque parent window (the GtkWindow*
// the webview seam exposes as a rawptr) and plain strings, exactly mirroring how
// the runtime talks to platform/webview and how platform/dialogs works. Adding a
// macOS (NSPasteboard) or Windows (OpenClipboard/SetClipboardData) backend later
// means a sibling package behind these same procedures, per AGENTS.md's
// runtime/platform separation.
//
// The clipboard is resolved from the window's display via gtk_widget_get_clipboard
// (a GtkWindow* is a GtkWidget*), so the right display is used on multi-display
// setups rather than an implicit default — and a nil/invalid window is reported as
// a failure instead of crashing.
//
// THREADING: GTK is not thread-safe, and read_text spins a nested GTK main loop to
// wait for the selection owner, so every procedure here is UI-thread-only. GTK is
// already initialised by the time these run — creating the app's WebView calls
// gtk_init — so no initialisation happens here.
//
// The GTK link flags ride the same pkg-config line as the WebKitGTK build (see the
// Makefile's GTK_LDFLAGS); every symbol below comes from the standard gtk-3.0 /
// gdk-3.0 / glib-2.0 shared libraries via `system:` foreign imports.

import "core:c"
import "core:strings"

// Outcome of read_text.
//
//   - ok=false                    the backend could not reach the clipboard (nil
//                                 window or no clipboard object) — the capability
//                                 maps this to a structured error.
//   - ok=true, text=""            the clipboard holds no text (empty, or a
//                                 non-text selection) — a normal empty read.
//   - ok=true, text=<non-empty>   `text` is the clipboard contents, heap-cloned
//                                 with context.allocator; the CALLER owns it and
//                                 must delete it.
Read_Result :: struct {
	text: string,
	ok:   bool,
}

// The X11 / Wayland selection that maps to the familiar Ctrl-C / Ctrl-V clipboard
// (as opposed to PRIMARY, the middle-click selection). Interned into a GdkAtom
// through gdk_atom_intern so we never depend on GTK's internal atom numbering.
@(private)
CLIPBOARD_SELECTION: cstring : "CLIPBOARD"

// Link names are the shared-library sonames, not the pkg-config module names:
// libgtk-3.so is `gtk-3`, libgdk-3.so is `gdk-3`, libglib-2.0.so is `glib-2.0`.
// gdk-3 (for gdk_atom_intern) is pulled in by the same `pkg-config gtk+-3.0` line
// that already links the dialogs backend (see GTK_LDFLAGS in the Makefile).
foreign import gtk "system:gtk-3"
foreign import gdk "system:gdk-3"
foreign import glib "system:glib-2.0"

@(default_calling_convention = "c")
foreign gtk {
	gtk_widget_get_clipboard :: proc(widget: rawptr, selection: rawptr) -> rawptr ---
	gtk_clipboard_set_text :: proc(clipboard: rawptr, text: cstring, len: c.int) ---
	gtk_clipboard_wait_for_text :: proc(clipboard: rawptr) -> cstring ---
	gtk_clipboard_wait_is_text_available :: proc(clipboard: rawptr) -> c.int ---
}

@(default_calling_convention = "c")
foreign gdk {
	gdk_atom_intern :: proc(atom_name: cstring, only_if_exists: c.int) -> rawptr ---
}

@(default_calling_convention = "c")
foreign glib {
	g_free :: proc(mem: rawptr) ---
}

// Write `text` to the system clipboard. gtk_clipboard_set_text copies the bytes
// synchronously, so a temp-allocator cstring is sufficient; the explicit byte
// length keeps a `text` with interior NULs intact rather than truncating at one.
// Returns false only when the clipboard cannot be reached (nil/invalid window).
write_text :: proc(window: rawptr, text: string) -> bool {
	clip := clipboard_for(window)
	if clip == nil {
		return false
	}
	gtk_clipboard_set_text(clip, temp_cstring(text), c.int(len(text)))
	return true
}

// Read UTF-8 text from the system clipboard. See Read_Result for the three cases.
// Never crashes: a nil clipboard becomes ok=false, a text-less clipboard an empty
// ok read.
read_text :: proc(window: rawptr) -> Read_Result {
	clip := clipboard_for(window)
	if clip == nil {
		return {ok = false}
	}
	raw := gtk_clipboard_wait_for_text(clip)
	if raw == nil {
		return {ok = true, text = ""}
	}
	// GTK owns `raw` (g_malloc'd); clone into Odin's allocator and free the original.
	text := strings.clone(string(raw))
	g_free(rawptr(raw))
	return {ok = true, text = text}
}

// Report whether the system clipboard currently holds text, WITHOUT reading it.
// gtk_clipboard_wait_is_text_available inspects the offered targets for a text
// target, so it answers the presence question without ever copying the contents
// (the privacy distinction from read_text). Two bits are returned: `ok` is false
// only when the clipboard cannot be reached (nil/invalid window); when ok is true,
// `present` is whether text is available. Like read_text this may briefly spin a
// nested GTK loop to receive the TARGETS reply, so it is UI-thread-only.
has_text :: proc(window: rawptr) -> (present: bool, ok: bool) {
	clip := clipboard_for(window)
	if clip == nil {
		return false, false
	}
	return gtk_clipboard_wait_is_text_available(clip) != 0, true
}

// Clear the system clipboard by setting it to empty text. On X11 / Wayland an
// application can only *set* a selection it owns, not erase another owner's, so
// replacing the contents with an empty string is the portable "clear" (a paste
// afterwards yields nothing). Returns false only when the clipboard cannot be
// reached.
clear :: proc(window: rawptr) -> bool {
	clip := clipboard_for(window)
	if clip == nil {
		return false
	}
	gtk_clipboard_set_text(clip, "", 0)
	return true
}

// Resolve the GtkClipboard for the CLIPBOARD selection on the window's display, or
// nil if the window is nil (the capability guards this) or GTK cannot supply one.
@(private)
clipboard_for :: proc(window: rawptr) -> rawptr {
	if window == nil {
		return nil
	}
	selection := gdk_atom_intern(CLIPBOARD_SELECTION, 0)
	return gtk_widget_get_clipboard(window, selection)
}

// GTK copies the string synchronously (set_text), so a temp-allocator cstring that
// outlives the single call is sufficient — the same convention the webview and
// dialogs seams use.
@(private)
temp_cstring :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}
