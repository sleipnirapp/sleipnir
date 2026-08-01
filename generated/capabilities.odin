package generated

// GENERATED FILE — do not edit by hand.
// Produced by `sleipnir generate` / `sleipnir build` from sleipnir.json.

Capabilities :: struct {
	dialog_open:      bool,
	dialog_save:      bool,
	clipboard_read:   bool,
	clipboard_write:  bool,
	fs_read:          []string,
	fs_write:         []string,
	window_read:      bool,
	window_manage:    bool,
	window_create:    bool,
	application_read: bool,
	application_exit: bool,
	menu_read:        bool,
	menu_manage:      bool,
	tray_read:        bool,
	tray_manage:      bool,
}

CAPABILITY_CONFIG := Capabilities{
	dialog_open = false,
	dialog_save = false,
	clipboard_read = false,
	clipboard_write = false,
	fs_read = []string{},
	fs_write = []string{},
	window_read = false,
	window_manage = false,
	window_create = false,
	application_read = false,
	application_exit = false,
	menu_read = false,
	menu_manage = false,
	tray_read = false,
	tray_manage = false,
}
