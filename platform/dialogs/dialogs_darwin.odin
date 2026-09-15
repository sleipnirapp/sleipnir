package dialogs_native

// Darwin dialogs backend (0.5.0 macOS port, ticket 08). Implements the dialogs seam against AppKit:
// NSOpenPanel / NSSavePanel for the file choosers and NSAlert for message/confirm, replacing the GTK
// path, mapping results and cancellation to the existing Result / (confirmed, ok) contract. Odin's
// Foundation binds the panels; NSAlert is hand-bound through Odin's Objective-C interop
// (intrinsics.objc_send) with a local @(objc_class) type — the binding pattern from ticket 03 (see
// docs/platform-support.md).
//
// Modality: the alerts and panels run app-modal (runModal) — synchronous, matching the seam's blocking
// contract — so the `parent` window handle (used on GTK to parent the dialog) is not needed and the dialog
// is centered on screen rather than attached as a sheet. UI-thread-only, like the GTK side, and only ever
// reached inside a running NSApplication (a live app); the headless unit tests exercise the pure filter
// translation, never runModal.

import NS "core:sys/darwin/Foundation"
import "base:intrinsics"
import "core:strings"

// A minimal NSAlert handle (Odin's Foundation does not bind NSAlert). The @(objc_class) attribute lets the
// type name stand in for the class as an objc_send receiver, exactly as Foundation's own bound types do.
@(objc_class = "NSAlert")
Alert :: struct {
	using _: NS.Object,
}

// NSAlertStyle values (AppKit): warning is the default, informational a plain notice, critical an error.
@(private)
NS_ALERT_STYLE_WARNING :: NS.Integer(0)
@(private)
NS_ALERT_STYLE_INFORMATIONAL :: NS.Integer(1)
@(private)
NS_ALERT_STYLE_CRITICAL :: NS.Integer(2)

// The modal response the FIRST added NSAlert button returns (NSAlertFirstButtonReturn); the second returns
// this + 1. The confirm button is added first, so an affirmative answer is exactly this value.
@(private)
NS_ALERT_FIRST_BUTTON :: NS.Integer(1000)

// Create an autoreleased-free NSString from Odin bytes; the caller releases it after the (synchronous)
// dialog copies it.
@(private)
make_ns_string :: proc(s: string) -> ^NS.String {
	o := NS.String_alloc()
	return NS.String_initWithOdinString(o, s)
}

@(private)
release_obj :: proc(o: ^NS.Object) {
	intrinsics.objc_send(nil, o, "release")
}

// Present a native "open file" chooser.
open_file :: proc(parent: rawptr, title: string, filters: []Filter) -> Result {
	panel := NS.OpenPanel_openPanel()
	if panel == nil {
		return {ok = false}
	}
	NS.OpenPanel_setCanChooseFiles(panel, true)
	NS.OpenPanel_setCanChooseDirectories(panel, false)
	NS.OpenPanel_setAllowsMultipleSelection(panel, false)
	set_panel_title(panel, title)
	return run_open_panel(panel)
}

// Present a native directory chooser.
select_directory :: proc(parent: rawptr, title: string) -> Result {
	panel := NS.OpenPanel_openPanel()
	if panel == nil {
		return {ok = false}
	}
	NS.OpenPanel_setCanChooseFiles(panel, false)
	NS.OpenPanel_setCanChooseDirectories(panel, true)
	NS.OpenPanel_setAllowsMultipleSelection(panel, false)
	set_panel_title(panel, title)
	return run_open_panel(panel)
}

// Present a native "save file" chooser. `default_name` pre-fills the file-name field.
save_file :: proc(parent: rawptr, title: string, default_name: string, filters: []Filter) -> Result {
	panel := NS.SavePanel_savePanel()
	if panel == nil {
		return {ok = false}
	}
	set_panel_title(panel, title)
	if default_name != "" {
		name := make_ns_string(default_name)
		defer release_obj(name)
		intrinsics.objc_send(nil, panel, "setNameFieldStringValue:", name)
	}
	if intrinsics.objc_send(NS.ModalResponse, panel, "runModal") != .OK {
		return {ok = true, accepted = false}
	}
	url := NS.SavePanel_URL(panel)
	if url == nil {
		return {ok = true, accepted = false}
	}
	return {ok = true, accepted = true, path = strings.clone(string(NS.URL_fileSystemRepresentation(url)))}
}

// Run an open panel modally and read the single selected path. Shared by open_file / select_directory.
@(private)
run_open_panel :: proc(panel: ^NS.OpenPanel) -> Result {
	if intrinsics.objc_send(NS.ModalResponse, panel, "runModal") != .OK {
		return {ok = true, accepted = false}
	}
	urls := NS.OpenPanel_URLs(panel)
	if urls == nil || NS.Array_count(urls) == 0 {
		return {ok = true, accepted = false}
	}
	url := NS.Array_objectAs(urls, 0, ^NS.URL)
	return {ok = true, accepted = true, path = strings.clone(string(NS.URL_fileSystemRepresentation(url)))}
}

// Set a panel's descriptive message (its "title" in the seam contract). NSSavePanel's setTitle: is
// deprecated; setMessage: is the current descriptive-text setter. Skipped for an empty title.
@(private)
set_panel_title :: proc(panel: ^NS.SavePanel, title: string) {
	if title == "" {
		return
	}
	msg := make_ns_string(title)
	defer release_obj(msg)
	intrinsics.objc_send(nil, panel, "setMessage:", msg)
}

// Present a modal message dialog with a single OK button. Returns false only if the alert could not be
// created.
message :: proc(parent: rawptr, title: string, body: string, level: Message_Level) -> bool {
	alert := new_alert(title, body)
	if alert == nil {
		return false
	}
	defer release_obj(alert)
	intrinsics.objc_send(nil, alert, "setAlertStyle:", alert_style(level))
	ok := make_ns_string("OK")
	defer release_obj(ok)
	intrinsics.objc_send(NS.id, alert, "addButtonWithTitle:", ok)
	intrinsics.objc_send(NS.Integer, alert, "runModal")
	return true
}

// Present a modal confirm (question) dialog with two buttons. Returns (confirmed, ok): ok=false only if
// the alert could not be created; confirmed is true iff the user chose the affirmative (first) button — a
// cancel is a normal confirmed=false answer, never an error (prompt §10).
confirm :: proc(parent: rawptr, title: string, body: string, confirm_label: string, cancel_label: string) -> (confirmed: bool, ok: bool) {
	alert := new_alert(title, body)
	if alert == nil {
		return false, false
	}
	defer release_obj(alert)
	intrinsics.objc_send(nil, alert, "setAlertStyle:", NS_ALERT_STYLE_INFORMATIONAL)
	// The confirm button is added first, so it carries NSAlertFirstButtonReturn.
	cb := make_ns_string(confirm_label)
	defer release_obj(cb)
	intrinsics.objc_send(NS.id, alert, "addButtonWithTitle:", cb)
	xb := make_ns_string(cancel_label)
	defer release_obj(xb)
	intrinsics.objc_send(NS.id, alert, "addButtonWithTitle:", xb)
	resp := intrinsics.objc_send(NS.Integer, alert, "runModal")
	return resp == NS_ALERT_FIRST_BUTTON, true
}

// Allocate an NSAlert and set its message (bold) + informative (body) text. With a title, the title is the
// bold message and the body the informative text; with no title the body is the bold message (matching the
// GTK dialog, where the body is the primary text). Returns nil if allocation fails.
@(private)
new_alert :: proc(title: string, body: string) -> ^Alert {
	alert := intrinsics.objc_send(^Alert, Alert, "alloc")
	alert = intrinsics.objc_send(^Alert, alert, "init")
	if alert == nil {
		return nil
	}
	message_text := title != "" ? title : body
	informative := title != "" ? body : ""
	mt := make_ns_string(message_text)
	defer release_obj(mt)
	intrinsics.objc_send(nil, alert, "setMessageText:", mt)
	if informative != "" {
		it := make_ns_string(informative)
		defer release_obj(it)
		intrinsics.objc_send(nil, alert, "setInformativeText:", it)
	}
	return alert
}

// Map the seam's message level onto the NSAlertStyle.
@(private)
alert_style :: proc(level: Message_Level) -> NS.Integer {
	switch level {
	case .Warning:
		return NS_ALERT_STYLE_WARNING
	case .Error:
		return NS_ALERT_STYLE_CRITICAL
	case .Info:
		return NS_ALERT_STYLE_INFORMATIONAL
	}
	return NS_ALERT_STYLE_INFORMATIONAL
}
