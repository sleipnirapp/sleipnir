package clipboard_native

// Darwin clipboard backend — honest-unavailable stub (0.5.0 macOS port, ticket 01 prefactor). Satisfies
// the clipboard seam that clipboard_linux.odin implements over GTK/GDK, so the `clipboard` capability
// compiles and links on macOS while degrading honestly (its Platform_Support.macos stays below .Tested).
// Ticket 07 replaces this with an NSPasteboard backend and flips the capability to tested. Every procedure
// reports "could not reach the clipboard" (ok=false), never a faked read/write.

// Write text to the system clipboard. Returns false on macOS (no backend).
write_text :: proc(window: rawptr, text: string) -> bool {
	return false
}

// Read text from the system clipboard. ok=false stub on macOS (no backend).
read_text :: proc(window: rawptr) -> Read_Result {
	return {ok = false}
}

// Report whether the clipboard holds text. ok=false on macOS (no backend); present is false.
has_text :: proc(window: rawptr) -> (present: bool, ok: bool) {
	return false, false
}

// Clear the system clipboard. Returns false on macOS (no backend).
clear :: proc(window: rawptr) -> bool {
	return false
}
