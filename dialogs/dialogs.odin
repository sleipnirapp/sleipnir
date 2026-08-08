package dialogs

// Built-in dialogs capability (brief Milestone 8): native file, save, directory
// and message dialogs exposed as ordinary Odin procedures — no plugin system, no
// builders, no hidden global state (AGENTS.md). Each dialog is parented to the
// application's native window, resolved through the webview seam; the GTK
// implementation is isolated in the platform seam (platform/dialogs), so this
// package holds only the cross-platform public API and the translation to it.
//
// Usage:
//
//	import dialogs "sleipnir/dialogs"
//
//	path, accepted, err := dialogs.open_file(app, {
//	    title   = "Open file",
//	    filters = {{"Text files", {"txt", "md"}}},
//	})
//
// THREADING: every procedure opens a modal native dialog and MUST be called on
// the UI thread — the thread that runs the app's event loop. In practice you call
// these from a registered command handler, which the runtime already invokes on
// the UI thread. Calling them from a background thread is undefined (GTK is not
// thread-safe).
//
// Platform support: Linux / WebKitGTK is implemented and runtime-tested. macOS
// and Windows are planned — the platform/dialogs seam is shaped for a sibling
// backend but none exists yet.

import native "../platform/dialogs"
import "core:strings"

// A file-type filter. `extensions` are bare extensions without a dot, e.g.
// {"txt", "md"}; the capability turns each into a "*.ext" glob for the backend.
Filter :: struct {
	name:       string,
	extensions: []string,
}

Open_Options :: struct {
	title:   string,
	filters: []Filter, // empty shows all files
}

Save_Options :: struct {
	title:        string,
	default_name: string, // pre-fills the file-name field; empty leaves it blank
	filters:      []Filter,
}

Directory_Options :: struct {
	title: string,
}

Message_Level :: enum {
	Info,
	Warning,
	Error,
}

Message_Options :: struct {
	title:   string,
	message: string,
	level:   Message_Level,
}

Confirm_Options :: struct {
	title:         string,
	message:       string,
	confirm_label: string, // affirmative button caption; empty falls back to a default
	cancel_label:  string, // dismiss button caption; empty falls back to a default
}

Error :: enum {
	None      = 0,
	No_Window, // the app has no native window to parent the dialog to
	Failed,    // the platform backend could not present the dialog
}

// Show a native "open file" chooser parented to `window` (the app's native
// top-level, resolved by the caller through the webview seam). On confirmation
// returns the selected path (heap-allocated with context.allocator — the CALLER
// owns it and must delete it) with accepted=true. A user cancel returns
// ("", false, .None). A nil window returns .No_Window. Never crashes.
open_file :: proc(window: rawptr, opts: Open_Options) -> (path: string, accepted: bool, err: Error) {
	if window == nil {
		return "", false, .No_Window
	}
	r := native.open_file(window, opts.title, to_native_filters(opts.filters))
	return finish(r)
}

// Show a native "save file" chooser (confirms before overwriting). Return and
// ownership contract match open_file.
save_file :: proc(window: rawptr, opts: Save_Options) -> (path: string, accepted: bool, err: Error) {
	if window == nil {
		return "", false, .No_Window
	}
	r := native.save_file(window, opts.title, opts.default_name, to_native_filters(opts.filters))
	return finish(r)
}

// Show a native directory chooser. Return and ownership contract match open_file.
select_directory :: proc(window: rawptr, opts: Directory_Options) -> (path: string, accepted: bool, err: Error) {
	if window == nil {
		return "", false, .No_Window
	}
	r := native.select_directory(window, opts.title)
	return finish(r)
}

// Show a modal message dialog with a single OK button. Returns .None once the
// user dismisses it, or a structured error if it could not be shown.
message :: proc(window: rawptr, opts: Message_Options) -> Error {
	if window == nil {
		return .No_Window
	}
	if !native.message(window, opts.title, opts.message, native.Message_Level(opts.level)) {
		return .Failed
	}
	return .None
}

// Default button captions for confirm when the caller leaves a label empty. Kept here (not in the
// GTK backend) so every platform backend shares one wording and the backend stays label-agnostic.
DEFAULT_CONFIRM_LABEL :: "OK"
DEFAULT_CANCEL_LABEL :: "Cancel"

// Show a modal confirm dialog with an affirmative and a dismiss button. Returns confirmed=true only
// when the user chooses the affirmative button; a cancel or a window dismissal is confirmed=false
// with .None — a cancellation is NOT an error (prompt §10). A structured error is returned only when
// the dialog could not be presented (.Failed) or the app has no window to parent it to (.No_Window).
confirm :: proc(window: rawptr, opts: Confirm_Options) -> (confirmed: bool, err: Error) {
	if window == nil {
		return false, .No_Window
	}
	confirm_label := opts.confirm_label != "" ? opts.confirm_label : DEFAULT_CONFIRM_LABEL
	cancel_label := opts.cancel_label != "" ? opts.cancel_label : DEFAULT_CANCEL_LABEL
	ok: bool
	confirmed, ok = native.confirm(window, opts.title, opts.message, confirm_label, cancel_label)
	if !ok {
		return false, .Failed
	}
	return confirmed, .None
}

// Map a backend Result onto the public (path, accepted, err) triple.
@(private)
finish :: proc(r: native.Result) -> (path: string, accepted: bool, err: Error) {
	if !r.ok {
		return "", false, .Failed
	}
	return r.path, r.accepted, .None
}

// Translate the public filters (bare extensions) into the backend's glob
// patterns. Allocated in the temp allocator: the backend copies every string
// into GTK synchronously, so the translation need not outlive the call.
@(private)
to_native_filters :: proc(filters: []Filter) -> []native.Filter {
	if len(filters) == 0 {
		return nil
	}
	out := make([]native.Filter, len(filters), context.temp_allocator)
	for f, i in filters {
		patterns := make([]string, len(f.extensions), context.temp_allocator)
		for ext, j in f.extensions {
			patterns[j] = strings.concatenate({"*.", ext}, context.temp_allocator)
		}
		out[i] = native.Filter {
			name     = f.name,
			patterns = patterns,
		}
	}
	return out
}
