package dialogs_native

// Linux / GTK backend for the dialogs capability, behind the platform seam.
//
// This package holds every GTK/GLib symbol the native file, save, directory and
// message dialogs need. The public `dialogs` capability calls the Odin-friendly
// procedures below and never sees a GTK type — it hands us an opaque parent
// window (the GtkWindow* the webview seam exposes as a rawptr) and plain-data
// options, exactly mirroring how the runtime talks to platform/webview. Adding a
// macOS (NSOpenPanel/NSSavePanel) or Windows (IFileDialog) backend later means a
// sibling package behind these same procedures, per AGENTS.md's runtime/platform
// separation.
//
// THREADING: GTK is not thread-safe; every procedure here opens a modal dialog
// and runs a nested GTK main loop, so all of them are UI-thread-only. GTK is
// already initialised by the time these run — creating the app's WebView calls
// gtk_init — so no initialisation happens here.
//
// The GTK link flags ride the same pkg-config line as the WebKitGTK build (see
// the Makefile); every symbol below comes from the standard gtk-3.0 / glib-2.0 /
// gobject-2.0 shared libraries via `system:` foreign imports.

import "core:c"
import "core:strings"

// A file-type filter passed from the capability. `patterns` are GTK glob
// patterns such as "*.txt" (the capability builds them from user extensions);
// this package stays free of any notion of a bare extension.
Filter :: struct {
	name:     string,
	patterns: []string,
}

// Outcome of a file / save / directory chooser.
//
//   - ok=false     the backend could not present the dialog (nil parent or a GTK
//                  failure) — the capability maps this to a structured error.
//   - ok=true, accepted=false   a normal user cancel; `path` is empty.
//   - ok=true, accepted=true    `path` holds the selection, heap-cloned with
//                  context.allocator; the CALLER owns it and must delete it.
Result :: struct {
	path:     string,
	accepted: bool,
	ok:       bool,
}

Message_Level :: enum {
	Info,
	Warning,
	Error,
}

// GtkFileChooserAction (gtkfilechooser.h).
@(private)
ACTION_OPEN :: c.int(0)
@(private)
ACTION_SAVE :: c.int(1)
@(private)
ACTION_SELECT_FOLDER :: c.int(2)

// GTK_RESPONSE_ACCEPT (gtkdialog.h); the value a native chooser returns when the
// user confirms a selection.
@(private)
RESPONSE_ACCEPT :: c.int(-3)

// GtkDialogFlags: keep the dialog modal to its parent and torn down with it.
@(private)
DIALOG_MODAL_DESTROY :: c.int(1 | 2) // GTK_DIALOG_MODAL | GTK_DIALOG_DESTROY_WITH_PARENT

// GtkMessageType (gtkmessagedialog.h).
@(private)
MESSAGE_INFO :: c.int(0)
@(private)
MESSAGE_WARNING :: c.int(1)
@(private)
MESSAGE_QUESTION :: c.int(2) // used by confirm() — a decision the user must answer
@(private)
MESSAGE_ERROR :: c.int(3)

// GtkButtonsType. BUTTONS_OK is a single OK button (the message dialog); BUTTONS_NONE lets confirm()
// add its own two buttons with caller-supplied labels via gtk_dialog_add_button.
@(private)
BUTTONS_OK :: c.int(1)
@(private)
BUTTONS_NONE :: c.int(0)

// GtkResponseType values confirm() assigns to its two buttons (gtkdialog.h). The confirm button
// carries RESPONSE_OK, the cancel button RESPONSE_CANCEL; the window-manager close (delete-event)
// yields GTK_RESPONSE_DELETE_EVENT, which — being neither OK — reads as a cancel.
@(private)
RESPONSE_OK :: c.int(-5)
@(private)
RESPONSE_CANCEL :: c.int(-6)

// A printf-style format for the message body. The body is passed as the single
// argument so a literal '%' in it is never interpreted as a format directive.
@(private)
MSG_FORMAT: cstring : "%s"

// Link names are the shared-library sonames, not the pkg-config module names:
// libgtk-3.so is `gtk-3`, libglib-2.0.so is `glib-2.0`, libgobject-2.0.so is
// `gobject-2.0`. The library search paths come from the Makefile's pkg-config
// line (see DIALOG_LDFLAGS).
foreign import gtk "system:gtk-3"
foreign import glib "system:glib-2.0"
foreign import gobject "system:gobject-2.0"

@(default_calling_convention = "c")
foreign gtk {
	gtk_file_chooser_native_new :: proc(title: cstring, parent: rawptr, action: c.int, accept_label: cstring, cancel_label: cstring) -> rawptr ---
	gtk_native_dialog_run :: proc(self: rawptr) -> c.int ---
	gtk_file_chooser_get_filename :: proc(chooser: rawptr) -> cstring ---
	gtk_file_chooser_set_current_name :: proc(chooser: rawptr, name: cstring) ---
	gtk_file_chooser_set_do_overwrite_confirmation :: proc(chooser: rawptr, do_overwrite: c.int) ---
	gtk_file_chooser_add_filter :: proc(chooser: rawptr, filter: rawptr) ---
	gtk_file_filter_new :: proc() -> rawptr ---
	gtk_file_filter_set_name :: proc(filter: rawptr, name: cstring) ---
	gtk_file_filter_add_pattern :: proc(filter: rawptr, pattern: cstring) ---
	gtk_message_dialog_new :: proc(parent: rawptr, flags: c.int, type: c.int, buttons: c.int, message_format: cstring, #c_vararg args: ..any) -> rawptr ---
	gtk_dialog_add_button :: proc(dialog: rawptr, button_text: cstring, response_id: c.int) -> rawptr ---
	gtk_window_set_title :: proc(window: rawptr, title: cstring) ---
	gtk_dialog_run :: proc(dialog: rawptr) -> c.int ---
	gtk_widget_destroy :: proc(widget: rawptr) ---
}

@(default_calling_convention = "c")
foreign glib {
	g_free :: proc(mem: rawptr) ---
}

@(default_calling_convention = "c")
foreign gobject {
	g_object_unref :: proc(obj: rawptr) ---
}

// Present a native "open file" chooser parented to `parent`.
open_file :: proc(parent: rawptr, title: string, filters: []Filter) -> Result {
	return run_chooser(parent, title, ACTION_OPEN, "_Open", "", filters)
}

// Present a native "save file" chooser. `default_name` pre-fills the file name
// field (empty leaves it blank); the chooser confirms before overwriting.
save_file :: proc(parent: rawptr, title: string, default_name: string, filters: []Filter) -> Result {
	return run_chooser(parent, title, ACTION_SAVE, "_Save", default_name, filters)
}

// Present a native directory chooser parented to `parent`.
select_directory :: proc(parent: rawptr, title: string) -> Result {
	return run_chooser(parent, title, ACTION_SELECT_FOLDER, "_Select", "", nil)
}

// Shared chooser body. Uses GtkFileChooserNative (portal-backed where the desktop
// provides one) so no varargs constructor is needed and the dialog is native on
// every supported desktop. Runs modally, then releases the dialog. Never crashes:
// a nil dialog or nil filename becomes ok=false / a cancel.
@(private)
run_chooser :: proc(parent: rawptr, title: string, action: c.int, accept_label: string, default_name: string, filters: []Filter) -> Result {
	native := gtk_file_chooser_native_new(
		temp_cstring(title),
		parent,
		action,
		temp_cstring(accept_label),
		"_Cancel",
	)
	if native == nil {
		return {ok = false}
	}
	defer g_object_unref(native) // release our ref on the native dialog

	if action == ACTION_SAVE {
		if default_name != "" {
			gtk_file_chooser_set_current_name(native, temp_cstring(default_name))
		}
		gtk_file_chooser_set_do_overwrite_confirmation(native, 1)
	}

	// gtk_file_chooser_add_filter sinks the filter's floating ref (the chooser
	// takes ownership), so the filters are freed with the dialog above.
	for f in filters {
		filter := gtk_file_filter_new()
		gtk_file_filter_set_name(filter, temp_cstring(f.name))
		for pattern in f.patterns {
			gtk_file_filter_add_pattern(filter, temp_cstring(pattern))
		}
		gtk_file_chooser_add_filter(native, filter)
	}

	if gtk_native_dialog_run(native) != RESPONSE_ACCEPT {
		return {ok = true, accepted = false}
	}
	raw := gtk_file_chooser_get_filename(native)
	if raw == nil {
		return {ok = true, accepted = false}
	}
	// GTK owns `raw` (g_malloc'd); clone into Odin's allocator and free the original.
	path := strings.clone(string(raw))
	g_free(rawptr(raw))
	return {ok = true, accepted = true, path = path}
}

// Present a modal message dialog with a single OK button, parented to `parent`.
// Returns false only if GTK could not create the dialog.
message :: proc(parent: rawptr, title: string, body: string, level: Message_Level) -> bool {
	dialog := gtk_message_dialog_new(
		parent,
		DIALOG_MODAL_DESTROY,
		message_type(level),
		BUTTONS_OK,
		MSG_FORMAT,
		temp_cstring(body),
	)
	if dialog == nil {
		return false
	}
	if title != "" {
		gtk_window_set_title(dialog, temp_cstring(title))
	}
	gtk_dialog_run(dialog)
	gtk_widget_destroy(dialog)
	return true
}

// Present a modal confirm (question) dialog with two buttons, parented to `parent`. `confirm_label`
// and `cancel_label` are the button captions (the capability substitutes sane defaults for empty
// ones before calling), the cancel button placed first so the affirmative sits where a desktop user
// expects it. Returns (confirmed, ok): ok=false only if GTK could not create the dialog; otherwise
// confirmed is true iff the user chose the confirm button — a cancel, or dismissing the window, is a
// normal (confirmed=false) answer, never an error (prompt §10).
confirm :: proc(parent: rawptr, title: string, body: string, confirm_label: string, cancel_label: string) -> (confirmed: bool, ok: bool) {
	dialog := gtk_message_dialog_new(parent, DIALOG_MODAL_DESTROY, MESSAGE_QUESTION, BUTTONS_NONE, MSG_FORMAT, temp_cstring(body))
	if dialog == nil {
		return false, false
	}
	if title != "" {
		gtk_window_set_title(dialog, temp_cstring(title))
	}
	gtk_dialog_add_button(dialog, temp_cstring(cancel_label), RESPONSE_CANCEL)
	gtk_dialog_add_button(dialog, temp_cstring(confirm_label), RESPONSE_OK)
	response := gtk_dialog_run(dialog)
	gtk_widget_destroy(dialog)
	return response == RESPONSE_OK, true
}

@(private)
message_type :: proc(level: Message_Level) -> c.int {
	switch level {
	case .Warning:
		return MESSAGE_WARNING
	case .Error:
		return MESSAGE_ERROR
	case .Info:
		return MESSAGE_INFO
	}
	return MESSAGE_INFO
}

// GTK copies every string synchronously (dialog construction / filter setup), so
// a temp-allocator cstring that outlives the single call is sufficient — the same
// convention the webview seam uses.
@(private)
temp_cstring :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}
