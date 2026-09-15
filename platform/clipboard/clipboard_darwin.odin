package clipboard_native

// Darwin clipboard backend (0.5.0 macOS port, ticket 07). Implements the clipboard seam against
// NSPasteboard, replacing the GTK/GDK path. Odin's Foundation binds NSPasteboard as a bare class only, so
// its methods are called through Odin's first-class Objective-C interop (intrinsics.objc_send) — the
// binding pattern established in ticket 03 (see docs/platform-support.md). The general pasteboard is
// application-wide, so the `window` handle the seam passes (used on GTK to pick the display) is not needed
// here; it is accepted to keep the seam signature identical across backends. UI-thread-only, like the GTK
// side.

import NS "core:sys/darwin/Foundation"
import "base:intrinsics"
import "core:strings"

// NSPasteboardTypeString — the UTI for plain UTF-8 text on the pasteboard. A compile-time constant
// NSString (NS.AT / __CFStringMakeConstantString), so it is never allocated or freed.
@(private)
pasteboard_type_string :: proc "contextless" () -> ^NS.String {
	return NS.AT("public.utf8-plain-text")
}

// The application-wide general pasteboard (the Cmd-C / Cmd-V clipboard), or nil if unavailable.
@(private)
general_pasteboard :: proc "contextless" () -> ^NS.Pasteboard {
	return intrinsics.objc_send(^NS.Pasteboard, NS.Pasteboard, "generalPasteboard")
}

// Write `text` to the system clipboard. NSPasteboard requires clearContents (which declares ownership and
// bumps the change count) before setString:forType:. The NSString is created from the Odin bytes and
// released after the pasteboard has copied it. Returns false only if the pasteboard is unavailable or the
// write is rejected.
write_text :: proc(window: rawptr, text: string) -> bool {
	pb := general_pasteboard()
	if pb == nil {
		return false
	}
	intrinsics.objc_send(NS.Integer, pb, "clearContents")
	ns := NS.String_alloc()
	ns = NS.String_initWithOdinString(ns, text)
	defer intrinsics.objc_send(nil, ns, "release")
	return bool(intrinsics.objc_send(NS.BOOL, pb, "setString:forType:", ns, pasteboard_type_string()))
}

// Read UTF-8 text from the system clipboard. stringForType: returns nil for an empty or non-text
// clipboard (a normal empty read), else the string — cloned into context.allocator so the CALLER owns it
// (the pasteboard's NSString is autoreleased). ok=false only if the pasteboard is unavailable.
read_text :: proc(window: rawptr) -> Read_Result {
	pb := general_pasteboard()
	if pb == nil {
		return {ok = false}
	}
	s := intrinsics.objc_send(^NS.String, pb, "stringForType:", pasteboard_type_string())
	if s == nil {
		return {ok = true, text = ""}
	}
	return {ok = true, text = strings.clone(NS.String_odinString(s))}
}

// Report whether the clipboard holds text WITHOUT returning the contents. availableTypeFromArray: answers
// from the offered types (it does not copy the data), so the presence check never exposes the contents to
// the caller — the privacy distinction the GTK side draws too. `ok` is false only when the pasteboard is
// unavailable.
has_text :: proc(window: rawptr) -> (present: bool, ok: bool) {
	pb := general_pasteboard()
	if pb == nil {
		return false, false
	}
	// [pb availableTypeFromArray:@[NSPasteboardTypeString]] — nil when no text type is offered.
	objs := [1]^NS.Object{(^NS.Object)(pasteboard_type_string())}
	types := NS.Array_alloc()
	types = NS.Array_initWithObjects(types, &objs[0], 1)
	defer intrinsics.objc_send(nil, types, "release")
	avail := intrinsics.objc_send(^NS.String, pb, "availableTypeFromArray:", types)
	return avail != nil, true
}

// Clear the system clipboard by declaring empty ownership (clearContents removes every representation, so a
// subsequent read yields nothing). Always succeeds when the pasteboard is reachable.
clear :: proc(window: rawptr) -> bool {
	pb := general_pasteboard()
	if pb == nil {
		return false
	}
	intrinsics.objc_send(NS.Integer, pb, "clearContents")
	return true
}
