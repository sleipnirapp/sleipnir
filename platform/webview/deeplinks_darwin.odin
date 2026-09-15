package webview

// Darwin deep-link OS adapter (0.5.0 macOS port, ticket 15). Implements the deep-link seam by registering
// an Apple Event handler for the Internet `GURL` event, which is how macOS delivers a custom-scheme URL to a
// running (or launching) app — replacing the argv reader the Linux side uses. Both cold-start (the URL is
// delivered as a `GURL` Apple Event during launch) and warm (delivered while running) arrive through this
// one handler, satisfying the ticket's cold+warm requirement.
//
// Why the Apple Event handler and NOT an NSApplicationDelegate application:openURLs: — the vendored webview
// backend installs its OWN NSApplicationDelegate (to set the activation policy at applicationDidFinishLaunching:)
// and an app has exactly one delegate, so overriding it would break that setup or be overwritten. The
// NSAppleEventManager `GURL` handler is a separate registration that coexists with the webview's delegate
// (which does not implement openURLs:, so AppKit routes URL events to the Apple Event handler). It is the
// classic, still-supported delivery path and needs no ownership of the app delegate.
//
// Only a URL string crosses the seam (§18): the handler extracts the direct-object string from the event and
// hands it to the runtime callback; no NSAppleEventDescriptor escapes. UI-thread-only (Apple Events dispatch
// on the main thread while the run loop pumps — the same loop the tray/shortcut backends rely on).

import NS "core:sys/darwin/Foundation"
import "base:intrinsics"
import "base:runtime"
import "core:strings"

// objc_send stand-ins for the Apple Event classes (Odin's Foundation binds neither). Dispatch is dynamic; the
// attribute only names a receiver class for the compiler.
@(private)
@(objc_class = "NSAppleEventManager")
Apple_Event_Manager :: struct {
	using _: NS.Object,
}

@(private)
@(objc_class = "NSAppleEventDescriptor")
Apple_Event_Descriptor :: struct {
	using _: NS.Object,
}

@(private)
@(objc_class = "NSObject")
Url_Handler :: struct {
	using _: NS.Object,
}

// FourCharCodes (packed big-endian). kInternetEventClass and kAEGetURL are both 'GURL'; keyDirectObject is
// '----', the event's direct parameter carrying the URL string. (OSType is defined in shortcuts_darwin.odin,
// same package.)
@(private)
K_INTERNET_EVENT_CLASS :: OSType(0x4755524C) // 'GURL'
@(private)
K_AE_GET_URL :: OSType(0x4755524C) // 'GURL'
@(private)
KEY_DIRECT_OBJECT :: OSType(0x2D2D2D2D) // '----'

// The runtime callback + its user_data (the ^App), and the one handler object registered with the Apple
// Event manager. UI-thread-only, like the tray/menu single-binding globals.
@(private)
deeplink_cb: Deep_Link_Callback
@(private)
deeplink_ud: rawptr
@(private)
deeplink_handler: NS.id

// Install the Apple Event `GURL` handler so a delivered deep-link URL is forwarded to `cb`. Returns false if
// the handler object or the Apple Event manager is unavailable, so the runtime can fall back to nothing
// rather than assume a live adapter. Called once at run() startup, before the loop, so a cold-launch URL
// queued for the app is delivered as soon as the loop pumps.
deeplink_install :: proc(cb: Deep_Link_Callback, user_data: rawptr) -> bool {
	deeplink_cb = cb
	deeplink_ud = user_data
	if !ensure_handler_object() {
		return false
	}
	mgr := intrinsics.objc_send(^Apple_Event_Manager, Apple_Event_Manager, "sharedAppleEventManager")
	if mgr == nil {
		return false
	}
	sel := NS.sel_registerName("handleGetURLEvent:withReplyEvent:")
	intrinsics.objc_send(nil, mgr, "setEventHandler:andSelector:forEventClass:andEventID:", deeplink_handler, sel, K_INTERNET_EVENT_CLASS, K_AE_GET_URL)
	return true
}

// Remove the Apple Event handler and release the handler object — the deterministic release path invoked
// during the runtime shutdown sequence. Idempotent.
deeplink_uninstall :: proc() {
	mgr := intrinsics.objc_send(^Apple_Event_Manager, Apple_Event_Manager, "sharedAppleEventManager")
	if mgr != nil {
		intrinsics.objc_send(nil, mgr, "removeEventHandlerForEventClass:andEventID:", K_INTERNET_EVENT_CLASS, K_AE_GET_URL)
	}
	if deeplink_handler != nil {
		intrinsics.objc_send(nil, (^Url_Handler)(deeplink_handler), "release")
		deeplink_handler = nil
	}
	deeplink_cb = nil
	deeplink_ud = nil
}

// Register the handler class (once) and allocate the single instance. The class adds one method,
// handleGetURLEvent:withReplyEvent: (encoding "v@:@@": void, two object args). Returns false if the class or
// instance could not be created.
@(private)
ensure_handler_object :: proc() -> bool {
	if deeplink_handler != nil {
		return true
	}
	cls := NS.objc_lookUpClass("SleipnirURLHandler")
	if cls == nil {
		cls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSObject"), "SleipnirURLHandler", 0)
		if cls == nil {
			return false
		}
		NS.class_addMethod(cls, NS.sel_registerName("handleGetURLEvent:withReplyEvent:"), auto_cast on_get_url, "v@:@@")
		NS.objc_registerClassPair(cls)
	}
	obj := NS.class_createInstance(cls, 0)
	if obj == nil {
		return false
	}
	deeplink_handler = intrinsics.objc_send(NS.id, (^Url_Handler)(obj), "init")
	return deeplink_handler != nil
}

// handleGetURLEvent:withReplyEvent: — runs on the main thread when macOS delivers a `GURL` Apple Event.
// Extracts the direct-object string (the URL) and forwards it to the runtime callback, which validates it
// against the configured schemes and captures/emits it. Only the string crosses the seam (§18).
@(private)
on_get_url :: proc "c" (self: NS.id, cmd: NS.SEL, event: NS.id, reply: NS.id) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	if deeplink_cb == nil || event == nil {
		return
	}
	desc := intrinsics.objc_send(^Apple_Event_Descriptor, (^Apple_Event_Descriptor)(event), "paramDescriptorForKeyword:", KEY_DIRECT_OBJECT)
	if desc == nil {
		return
	}
	s := intrinsics.objc_send(^NS.String, desc, "stringValue")
	if s == nil {
		return
	}
	url := NS.String_odinString(s)
	if url == "" {
		return
	}
	deeplink_cb(strings.clone_to_cstring(url, context.temp_allocator), deeplink_ud)
}
