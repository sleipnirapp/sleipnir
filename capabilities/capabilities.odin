package capabilities

// Native capability handlers (ticket S1, docs/native-capabilities.md). This package
// wires the tested `dialogs`/`clipboard` implementations onto the runtime's gated
// capability path: each handler is a trusted Odin proc over the privileged
// runtime.Capability_Context, registered under a reserved `sleipnir:` command with
// its required permission. The app enables the whole native surface with one call —
// `capabilities.register(app)` — and writes no per-operation Odin (prompt §1).
//
// Boundaries (AGENTS.md): this package depends on `runtime` (for the registry and
// context) and on the platform-facing `dialogs`/`clipboard` packages, which no
// longer import `runtime`. The runtime itself does not import this package, so an
// app that needs no native capabilities (and no GTK link) simply never calls
// register(). The request/response structs here are the wire contract; their json
// tags are the field names the TypeScript SDK sees.
//
// THREADING: capability calls run synchronously on the UI thread through dispatch()
// (dialogs are modal, clipboard is quick) — see docs/threading-and-lifecycle.md.

import "core:path/filepath"
import "core:sync"
import "../clipboard"
import "../dialogs"
import "../runtime"
import webview "../platform/webview"

// Every capability here is implemented and runtime-tested on Linux only; macOS and
// Windows remain planned (AGENTS.md platform states). authorize() turns a call on a
// non-tested platform into CAPABILITY_UNAVAILABLE — no fake success.
LINUX_TESTED :: runtime.Platform_Support {
	linux = .Tested,
}

// Tested on Linux (GTK/GDK) and macOS (NSPasteboard) — the clipboard backend has a real Darwin
// implementation (0.5.0 macOS port, ticket 07). Dialogs stay LINUX_TESTED until their Darwin backend
// (NSAlert/NSOpenPanel/NSSavePanel) lands (ticket 08).
CLIPBOARD_TESTED :: runtime.Platform_Support {
	linux = .Tested,
	macos = .Tested,
}

// --- Wire contracts (json tags = the TypeScript field names) ------------------

File_Filter :: struct {
	name:       string   `json:"name"`,
	extensions: []string `json:"extensions"`, // bare extensions, e.g. ["md","json"]
}

Selected_File :: struct {
	path: string `json:"path"`,
	name: string `json:"name"`,
}

Open_File_Options :: struct {
	title:   string        `json:"title"`,
	filters: []File_Filter `json:"filters"`,
}

// files holds 0-or-1 entry this release (multi-select is deferred without a wire
// change — the array shape already forward-supports it).
Open_File_Result :: struct {
	cancelled: bool            `json:"cancelled"`,
	files:     []Selected_File `json:"files"`,
}

Open_Directory_Options :: struct {
	title: string `json:"title"`,
}

Open_Directory_Result :: struct {
	cancelled: bool   `json:"cancelled"`,
	path:      string `json:"path"`, // "" when cancelled
	name:      string `json:"name"`,
}

Save_File_Options :: struct {
	title:          string        `json:"title"`,
	suggested_name: string        `json:"suggestedName"`,
	filters:        []File_Filter `json:"filters"`,
}

Save_File_Result :: struct {
	cancelled: bool   `json:"cancelled"`,
	path:      string `json:"path"`, // "" when cancelled
}

Clipboard_Text :: struct {
	text: string `json:"text"`,
}

// hasText reports whether the clipboard holds text without reading it (0.5.0 ticket 16, prompt §12).
Clipboard_Has_Text :: struct {
	has_text: bool `json:"hasText"`,
}

// Richer dialogs (0.5.0 ticket 15, prompt §10). message shows an informational alert; confirm asks
// a yes/no question. Both accept an OPTIONAL owning windowId — empty parents the dialog to the
// application's main window (as the file/save/directory dialogs already do), a non-empty id parents
// it to that window, and an id that names no live window is INVALID_DIALOG_OPTIONS (see
// resolve_owner_window). Platform-specific button models never cross this seam (prompt §10): the
// wire carries a message level and plain button captions, never a GTK response id.
Message_Dialog_Options :: struct {
	title:     string `json:"title"`,
	message:   string `json:"message"`,
	level:     string `json:"level"`,    // "info" | "warning" | "error"; empty defaults to info
	window_id: string `json:"windowId"`, // optional owner; empty = the main window
}

Confirm_Dialog_Options :: struct {
	title:         string `json:"title"`,
	message:       string `json:"message"`,
	confirm_label: string `json:"confirmLabel"`, // optional; empty uses the dialogs default caption
	cancel_label:  string `json:"cancelLabel"`,  // optional; empty uses the dialogs default caption
	window_id:     string `json:"windowId"`,     // optional owner; empty = the main window
}

// confirm resolves to a boolean: true iff the user chose the affirmative button. A cancellation is
// confirmed=false, NOT an error (prompt §10).
Confirm_Result :: struct {
	confirmed: bool `json:"confirmed"`,
}

Empty :: struct {}

// register installs the nine dialog/clipboard capabilities on the app. Call it
// once, before run() (the registry freezes when the loop starts). Each capability
// is gated by its permission in the app's capability config — deny-by-default, so
// declaring nothing in sleipnir.json denies every call with CAPABILITY_DENIED.
//
// hasText and clear (0.5.0 ticket 16) deliberately REUSE the read/write permissions
// rather than minting new grants: hasText reveals strictly less than readText (mere
// presence, never the contents), and clear confers no authority beyond writeText (a
// write of empty text already clears). So an app that granted clipboard.readText also
// gets hasText, and one that granted clipboard.writeText also gets clear — no new
// config key, no new permission-switch case (mirrors ticket 14's window controls,
// which added ops on window.read/window.manage with zero grant plumbing).
register :: proc(app: ^runtime.App) {
	runtime.capability(app, "sleipnir:dialog:open-file", "dialog.open", LINUX_TESTED, open_file_capability)
	runtime.capability(app, "sleipnir:dialog:open-directory", "dialog.open", LINUX_TESTED, open_directory_capability)
	runtime.capability(app, "sleipnir:dialog:save-file", "dialog.save", LINUX_TESTED, save_file_capability)
	runtime.capability(app, "sleipnir:dialog:message", "dialog.message", LINUX_TESTED, message_capability)
	runtime.capability(app, "sleipnir:dialog:confirm", "dialog.confirm", LINUX_TESTED, confirm_capability)
	runtime.capability(app, "sleipnir:clipboard:read-text", "clipboard.readText", CLIPBOARD_TESTED, read_text_capability)
	runtime.capability(app, "sleipnir:clipboard:write-text", "clipboard.writeText", CLIPBOARD_TESTED, write_text_capability)
	runtime.capability(app, "sleipnir:clipboard:has-text", "clipboard.readText", CLIPBOARD_TESTED, has_text_capability)
	runtime.capability(app, "sleipnir:clipboard:clear", "clipboard.writeText", CLIPBOARD_TESTED, clear_capability)
}

// --- Handlers -----------------------------------------------------------------

open_file_capability :: proc(
	ctx: ^runtime.Capability_Context,
	req: Open_File_Options,
) -> (
	Open_File_Result,
	runtime.Command_Error,
) {
	path, accepted, derr := dialogs.open_file(
		webview.native_window(ctx.view),
		{title = req.title, filters = to_dialog_filters(req.filters)},
	)
	if derr != .None {
		return {}, runtime.runtime_error(.DIALOG_FAILED, "could not present the open-file dialog")
	}
	// Cancellation is not an error (prompt §5): an ok response with cancelled=true.
	if !accepted {
		return Open_File_Result{cancelled = true, files = {}}, {}
	}
	// The files slice is marshalled before the temp arena is reclaimed (per request),
	// so temp-allocating it is safe and leak-free.
	files := make([]Selected_File, 1, context.temp_allocator)
	files[0] = Selected_File{path = path, name = filepath.base(path)}
	return Open_File_Result{cancelled = false, files = files}, {}
}

open_directory_capability :: proc(
	ctx: ^runtime.Capability_Context,
	req: Open_Directory_Options,
) -> (
	Open_Directory_Result,
	runtime.Command_Error,
) {
	path, accepted, derr := dialogs.select_directory(webview.native_window(ctx.view), {title = req.title})
	if derr != .None {
		return {}, runtime.runtime_error(.DIALOG_FAILED, "could not present the open-directory dialog")
	}
	if !accepted {
		return Open_Directory_Result{cancelled = true}, {}
	}
	return Open_Directory_Result{cancelled = false, path = path, name = filepath.base(path)}, {}
}

save_file_capability :: proc(
	ctx: ^runtime.Capability_Context,
	req: Save_File_Options,
) -> (
	Save_File_Result,
	runtime.Command_Error,
) {
	path, accepted, derr := dialogs.save_file(
		webview.native_window(ctx.view),
		{title = req.title, default_name = req.suggested_name, filters = to_dialog_filters(req.filters)},
	)
	if derr != .None {
		return {}, runtime.runtime_error(.DIALOG_FAILED, "could not present the save-file dialog")
	}
	if !accepted {
		return Save_File_Result{cancelled = true}, {}
	}
	return Save_File_Result{cancelled = false, path = path}, {}
}

// --- Richer dialogs: message + confirm (0.5.0 ticket 15) ----------------------
//
// A pluggable dialog presenter, mirroring shell's Url_Opener seam. The one modal, GTK-touching step
// is behind these proc types so the request→wire mapping (level parsing, owner resolution, cancel
// handling) is exercised headless: tests pass a fake presenter that records the call (or reports a
// backend failure), while production uses dialogs.message / dialogs.confirm directly.
Message_Presenter :: proc(window: rawptr, opts: dialogs.Message_Options) -> dialogs.Error
Confirm_Presenter :: proc(window: rawptr, opts: dialogs.Confirm_Options) -> (bool, dialogs.Error)

// Resolve the dialog's owning window from the request's optional windowId. An empty id means "the
// caller/main window" (use_caller=true, the caller reads ctx.view). A non-empty id is looked up in
// the runtime window registry; a missing or destroyed window is INVALID_DIALOG_OPTIONS (prompt §10:
// invalid/destroyed owners fail clearly), raised before any native call. Pure over the registry, so
// the owner-error paths are deterministic headless units — no GTK, no real window handle.
@(private)
resolve_owner_window :: proc(app: ^runtime.App, window_id: string) -> (win: ^runtime.Window, use_caller: bool, err: runtime.Command_Error) {
	if window_id == "" {
		return nil, true, {}
	}
	w, found := runtime.window_lookup(app, window_id)
	if !found {
		return nil, false, runtime.runtime_error(.INVALID_DIALOG_OPTIONS, "the owning windowId names no registered window")
	}
	if sync.atomic_load(&w.status) == .Destroyed {
		return nil, false, runtime.runtime_error(.INVALID_DIALOG_OPTIONS, "the owning window has been destroyed")
	}
	return w, false, {}
}

// Map the wire message level onto the backend enum. An omitted (empty) level defaults to info; any
// other unrecognised value is rejected (ok=false) so the handler raises INVALID_DIALOG_OPTIONS
// rather than silently mislabelling the dialog (AGENTS.md: never silently ignore bad input).
@(private)
message_level_from_string :: proc(s: string) -> (level: dialogs.Message_Level, ok: bool) {
	switch s {
	case "", "info":
		return .Info, true
	case "warning":
		return .Warning, true
	case "error":
		return .Error, true
	}
	return .Info, false
}

// Present a message dialog on the already-resolved `parent`. Split from the handler so the level
// parsing + backend-failure mapping are unit-tested through the presenter seam without a window.
present_message :: proc(parent: rawptr, opts: Message_Dialog_Options, present: Message_Presenter = dialogs.message) -> runtime.Command_Error {
	level, ok := message_level_from_string(opts.level)
	if !ok {
		return runtime.runtime_error(.INVALID_DIALOG_OPTIONS, "unknown message level (expected info, warning, or error)")
	}
	if present(parent, {title = opts.title, message = opts.message, level = level}) != .None {
		return runtime.runtime_error(.DIALOG_FAILED, "could not present the message dialog")
	}
	return {}
}

// Present a confirm dialog on the already-resolved `parent`. A cancel is confirmed=false, never an
// error (prompt §10); only a backend that could not present the dialog is DIALOG_FAILED.
present_confirm :: proc(parent: rawptr, opts: Confirm_Dialog_Options, present: Confirm_Presenter = dialogs.confirm) -> (Confirm_Result, runtime.Command_Error) {
	confirmed, derr := present(
		parent,
		{title = opts.title, message = opts.message, confirm_label = opts.confirm_label, cancel_label = opts.cancel_label},
	)
	if derr != .None {
		return {}, runtime.runtime_error(.DIALOG_FAILED, "could not present the confirm dialog")
	}
	return Confirm_Result{confirmed = confirmed}, {}
}

message_capability :: proc(
	ctx: ^runtime.Capability_Context,
	req: Message_Dialog_Options,
) -> (
	Empty,
	runtime.Command_Error,
) {
	win, use_caller, oerr := resolve_owner_window(ctx.app, req.window_id)
	if oerr.code != "" {
		return {}, oerr
	}
	parent := use_caller ? webview.native_window(ctx.view) : webview.native_window(win.view)
	return {}, present_message(parent, req)
}

confirm_capability :: proc(
	ctx: ^runtime.Capability_Context,
	req: Confirm_Dialog_Options,
) -> (
	Confirm_Result,
	runtime.Command_Error,
) {
	win, use_caller, oerr := resolve_owner_window(ctx.app, req.window_id)
	if oerr.code != "" {
		return {}, oerr
	}
	parent := use_caller ? webview.native_window(ctx.view) : webview.native_window(win.view)
	return present_confirm(parent, req)
}

read_text_capability :: proc(
	ctx: ^runtime.Capability_Context,
	req: Empty,
) -> (
	Clipboard_Text,
	runtime.Command_Error,
) {
	// A clipboard with no text returns the empty string (documented), not an error.
	text, cerr := clipboard.read_text(webview.native_window(ctx.view))
	if cerr != .None {
		return {}, runtime.runtime_error(.CLIPBOARD_READ_FAILED, "could not read the clipboard")
	}
	return Clipboard_Text{text = text}, {}
}

write_text_capability :: proc(
	ctx: ^runtime.Capability_Context,
	req: Clipboard_Text,
) -> (
	Empty,
	runtime.Command_Error,
) {
	if clipboard.write_text(webview.native_window(ctx.view), req.text) != .None {
		return {}, runtime.runtime_error(.CLIPBOARD_WRITE_FAILED, "could not write to the clipboard")
	}
	return {}, {}
}

// hasText reports clipboard text presence without reading the contents (0.5.0 ticket 16). It is a
// read-class probe, so an unreachable clipboard maps to the existing CLIPBOARD_READ_FAILED.
has_text_capability :: proc(
	ctx: ^runtime.Capability_Context,
	req: Empty,
) -> (
	Clipboard_Has_Text,
	runtime.Command_Error,
) {
	present, cerr := clipboard.has_text(webview.native_window(ctx.view))
	if cerr != .None {
		return {}, runtime.runtime_error(.CLIPBOARD_READ_FAILED, "could not read the clipboard")
	}
	return Clipboard_Has_Text{has_text = present}, {}
}

// clear replaces the clipboard contents with empty text (0.5.0 ticket 16). It is a write-class
// operation, so an unreachable clipboard maps to the existing CLIPBOARD_WRITE_FAILED.
clear_capability :: proc(
	ctx: ^runtime.Capability_Context,
	req: Empty,
) -> (
	Empty,
	runtime.Command_Error,
) {
	if clipboard.clear(webview.native_window(ctx.view)) != .None {
		return {}, runtime.runtime_error(.CLIPBOARD_WRITE_FAILED, "could not clear the clipboard")
	}
	return {}, {}
}

// Translate the wire filters (bare extensions) into the dialogs package's shape.
// Temp-allocated: the dialog copies every string into GTK synchronously, so the
// translation need not outlive the call.
@(private)
to_dialog_filters :: proc(filters: []File_Filter) -> []dialogs.Filter {
	if len(filters) == 0 {
		return nil
	}
	out := make([]dialogs.Filter, len(filters), context.temp_allocator)
	for f, i in filters {
		out[i] = dialogs.Filter{name = f.name, extensions = f.extensions}
	}
	return out
}
