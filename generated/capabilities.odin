package generated

// GENERATED FILE — do not edit by hand.
// Produced by `sleipnir generate` / `sleipnir build` from sleipnir.json.

Capabilities :: struct {
	dialog_open:     bool,
	dialog_save:     bool,
	clipboard_read:  bool,
	clipboard_write: bool,
	fs_read:         []string,
	fs_write:        []string,
}

CAPABILITY_CONFIG := Capabilities{
	dialog_open = false,
	dialog_save = false,
	clipboard_read = false,
	clipboard_write = false,
	fs_read = []string{},
	fs_write = []string{},
}
