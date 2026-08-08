package clipboard

import "core:testing"

// The clipboard capability is almost entirely a thin translation to the platform
// seam, so its one piece of headless-testable logic is the No_Window guard: with
// no app (and so no native window) every entry point must fail cleanly with
// .No_Window and never touch GTK. These run without a display — no clipboard is
// opened — so they stay deterministic units rather than fragile GUI automation
// (AGENTS.md). The read/write/clear round-trip itself is exercised end-to-end by
// hand on Linux (see the ticket resolution); linking this test already proves
// every GTK/GDK symbol the backend binds against resolves.

@(test)
write_text_without_window_is_no_window :: proc(t: ^testing.T) {
	testing.expect_value(t, write_text(nil, "hi"), Error.No_Window)
}

@(test)
read_text_without_window_is_no_window :: proc(t: ^testing.T) {
	text, err := read_text(nil)
	testing.expect_value(t, err, Error.No_Window)
	testing.expect_value(t, text, "")
}

@(test)
has_text_without_window_is_no_window :: proc(t: ^testing.T) {
	present, err := has_text(nil)
	testing.expect_value(t, err, Error.No_Window)
	testing.expect_value(t, present, false)
}

@(test)
clear_without_window_is_no_window :: proc(t: ^testing.T) {
	testing.expect_value(t, clear(nil), Error.No_Window)
}
