package capabilities

import "core:testing"
import "../runtime"

// Non-GUI capability units (docs/native-capabilities.md, prompt §24). The dialog
// bodies open modal GTK windows and are exercised by hand on Linux; what stays a
// deterministic headless unit is the filter translation and the registration
// wiring (names, permissions, platform availability). Linking this test proves the
// GTK/GDK symbols the dialog/clipboard backends bind against resolve.

@(test)
to_dialog_filters_maps_extensions :: proc(t: ^testing.T) {
	out := to_dialog_filters({{name = "Notes", extensions = {"json", "md"}}})
	testing.expect_value(t, len(out), 1)
	testing.expect_value(t, out[0].name, "Notes")
	testing.expect_value(t, len(out[0].extensions), 2)
	testing.expect_value(t, out[0].extensions[0], "json")
}

@(test)
to_dialog_filters_maps_empty_to_nil :: proc(t: ^testing.T) {
	testing.expect_value(t, len(to_dialog_filters(nil)), 0)
	testing.expect_value(t, len(to_dialog_filters({})), 0)
}

@(test)
register_installs_the_five_capabilities :: proc(t: ^testing.T) {
	app := runtime.App {
		commands     = make(map[string]runtime.Command_Entry),
		capabilities = make(map[string]runtime.Capability_Entry),
	}
	defer delete(app.commands)
	defer delete(app.capabilities)

	register(&app)

	testing.expect_value(t, len(app.capabilities), 5)
	cases := [][2]string {
		{"sleipnir:dialog:open-file", "dialog.open"},
		{"sleipnir:dialog:open-directory", "dialog.open"},
		{"sleipnir:dialog:save-file", "dialog.save"},
		{"sleipnir:clipboard:read-text", "clipboard.readText"},
		{"sleipnir:clipboard:write-text", "clipboard.writeText"},
	}
	for c in cases {
		entry, found := app.capabilities[c[0]]
		testing.expectf(t, found, "capability %q should be registered", c[0])
		testing.expect_value(t, entry.permission, c[1])
		testing.expect_value(t, entry.platforms.linux, runtime.Platform_State.Tested)
	}
}
