package dialogs

import native "../platform/dialogs"
import "core:testing"

// Unit for the capability's only pure logic: translating public filters (bare
// extensions) into the backend's GTK glob patterns. This runs headless — it never
// opens a dialog — so it stays a deterministic unit test rather than fragile GUI
// automation (AGENTS.md). The dialog procedures themselves are exercised end-to-
// end by hand on Linux (see the ticket resolution); linking this test already
// proves every GTK symbol the backend binds against resolves.

@(test)
to_native_filters_builds_glob_patterns :: proc(t: ^testing.T) {
	out := to_native_filters({{"Text files", {"txt", "md"}}, {"Images", {"png"}}})

	testing.expect_value(t, len(out), 2)

	testing.expect_value(t, out[0].name, "Text files")
	testing.expect_value(t, len(out[0].patterns), 2)
	testing.expect_value(t, out[0].patterns[0], "*.txt")
	testing.expect_value(t, out[0].patterns[1], "*.md")

	testing.expect_value(t, out[1].name, "Images")
	testing.expect_value(t, len(out[1].patterns), 1)
	testing.expect_value(t, out[1].patterns[0], "*.png")
}

@(test)
to_native_filters_maps_empty_to_nil :: proc(t: ^testing.T) {
	// No filters means "show all files" — the backend takes a nil slice, not an
	// empty filter that would hide everything.
	out := to_native_filters(nil)
	testing.expect_value(t, len(out), 0)

	empty := []Filter{}
	testing.expect_value(t, len(to_native_filters(empty)), 0)
}

// The public Message_Level maps 1:1 onto the backend enum by ordinal, so a cast
// is sound; this pins that contract so reordering either enum fails the build's
// intent visibly rather than silently mislabelling a dialog.
@(test)
message_level_matches_backend_ordinals :: proc(t: ^testing.T) {
	testing.expect_value(t, native.Message_Level(Message_Level.Info), native.Message_Level.Info)
	testing.expect_value(t, native.Message_Level(Message_Level.Warning), native.Message_Level.Warning)
	testing.expect_value(t, native.Message_Level(Message_Level.Error), native.Message_Level.Error)
}

// confirm refuses to present without a parent window, headless — the only branch of the confirm
// path that does not reach GTK (the accept/cancel/label-default logic is exercised at the capability
// layer through the presenter seam, and on-screen by the Showcase, ticket 20).
@(test)
confirm_without_window_is_no_window :: proc(t: ^testing.T) {
	confirmed, err := confirm(nil, {message = "proceed?"})
	testing.expect_value(t, err, Error.No_Window)
	testing.expect(t, !confirmed)
}
