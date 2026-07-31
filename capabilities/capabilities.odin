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

Empty :: struct {}

// register installs the five dialog/clipboard capabilities on the app. Call it
// once, before run() (the registry freezes when the loop starts). Each capability
// is gated by its permission in the app's capability config — deny-by-default, so
// declaring nothing in sleipnir.json denies every call with CAPABILITY_DENIED.
register :: proc(app: ^runtime.App) {
	runtime.capability(app, "sleipnir:dialog:open-file", "dialog.open", LINUX_TESTED, open_file_capability)
	runtime.capability(app, "sleipnir:dialog:open-directory", "dialog.open", LINUX_TESTED, open_directory_capability)
	runtime.capability(app, "sleipnir:dialog:save-file", "dialog.save", LINUX_TESTED, save_file_capability)
	runtime.capability(app, "sleipnir:clipboard:read-text", "clipboard.readText", LINUX_TESTED, read_text_capability)
	runtime.capability(app, "sleipnir:clipboard:write-text", "clipboard.writeText", LINUX_TESTED, write_text_capability)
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
