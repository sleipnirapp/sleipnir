package dialogs_native

// Darwin dialogs backend — honest-unavailable stub (0.5.0 macOS port, ticket 01 prefactor). Satisfies the
// dialogs seam that dialogs_linux.odin implements over GTK, so the `dialogs` capability compiles and links
// on macOS while degrading honestly (its Platform_Support.macos stays below .Tested). Ticket 08 replaces
// this with NSAlert (message/confirm) and NSOpenPanel/NSSavePanel (open/save) and flips the capability to
// tested. Every procedure reports "could not present the dialog" (ok=false), never a faked selection.

// Present an "open file" chooser. ok=false stub on macOS (no backend).
open_file :: proc(parent: rawptr, title: string, filters: []Filter) -> Result {
	return {ok = false}
}

// Present a "save file" chooser. ok=false stub on macOS (no backend).
save_file :: proc(parent: rawptr, title: string, default_name: string, filters: []Filter) -> Result {
	return {ok = false}
}

// Present a directory chooser. ok=false stub on macOS (no backend).
select_directory :: proc(parent: rawptr, title: string) -> Result {
	return {ok = false}
}

// Present a message dialog. Returns false on macOS (no backend): the capability maps this to a structured
// error rather than a silently-swallowed dialog.
message :: proc(parent: rawptr, title: string, body: string, level: Message_Level) -> bool {
	return false
}

// Present a confirm (question) dialog. ok=false on macOS (no backend); confirmed is false.
confirm :: proc(parent: rawptr, title: string, body: string, confirm_label: string, cancel_label: string) -> (confirmed: bool, ok: bool) {
	return false, false
}
