package webview

// Darwin desktop-notification backend (0.5.0 macOS port, ticket 14). Implements the notification seam — the
// same contract notifications_linux.odin drives over the freedesktop D-Bus daemon — with
// UNUserNotificationCenter, replacing the ticket-01 honest-unavailable stub and flipping notifications to
// tested on macOS.
//
// Availability is honest and has TWO gates (§3 "no faked success"):
//   1. Bundle: UNUserNotificationCenter.currentNotificationCenter RAISES in a process whose main bundle has
//      no bundle identifier (an unbundled binary), so session_open first checks the bundle id and returns nil
//      (NOTIFICATIONS_UNAVAILABLE) when absent. Notifications therefore work only from a `.app` bundle with a
//      bundle id — exactly what ticket 04 produces. This is why the ticket depends on 04.
//   2. Authorization: session_open requests authorization asynchronously; notify() refuses (ok=false) until
//      the user has granted it. So a notify before the permission prompt is answered, or after a denial,
//      fails honestly rather than silently dropping a notification the OS will not show.
//
// server_id: the D-Bus daemon assigns the id on Linux; macOS uses a string identifier instead, so this
// backend mints a u32 and uses its decimal string as the UNNotificationRequest identifier. A `replaces_id`
// reuses that identifier, so UNUserNotificationCenter updates the existing notification in place (the `tag`
// mechanism). Action and dismissal both arrive through the one UNUserNotificationCenterDelegate response
// callback, routed to action_cb / closed_cb by the response's actionIdentifier.
//
// No AppKit/UN type crosses the seam (§18): the delegate resolves each response to a u32 and calls the
// runtime callback. Threading: UN delivers delegate callbacks and the auth completion on the main queue /
// a background queue respectively; the auth flag is written under an atomic so notify() reads it safely.
// UI-thread-only for open/notify/close (the runtime calls them on the UI thread).

import NS "core:sys/darwin/Foundation"
import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"

foreign import un "system:UserNotifications.framework"

// objc_send stand-ins for the UserNotifications classes (Odin's Foundation binds none of them). Dispatch is
// dynamic; the attribute only names a receiver class for the compiler.
@(private)
@(objc_class = "UNUserNotificationCenter")
UN_Center :: struct {
	using _: NS.Object,
}
@(private)
@(objc_class = "UNMutableNotificationContent")
UN_Content :: struct {
	using _: NS.Object,
}
@(private)
@(objc_class = "UNNotificationRequest")
UN_Request :: struct {
	using _: NS.Object,
}
@(private)
@(objc_class = "UNNotificationSound")
UN_Sound :: struct {
	using _: NS.Object,
}
@(private)
@(objc_class = "NSBundle")
UN_Bundle :: struct {
	using _: NS.Object,
}

// UNAuthorizationOptions: Badge(1<<0) | Sound(1<<1) | Alert(1<<2) = 7 — the standard alert notification set.
@(private)
UN_AUTH_OPTIONS :: NS.UInteger(7)

// UNNotificationPresentationOptions to show a notification while the app is foreground: Banner(1<<4) |
// List(1<<3) | Sound(1<<1) = 26. Without this a foreground app shows nothing.
@(private)
UN_PRESENT_OPTIONS :: NS.UInteger(26)

// The Objective-C dismiss action identifier; any other actionIdentifier (default tap or a custom action) is
// treated as an activation, matching the Linux "any invoked action is one activation" rule.
@(private)
UN_DISMISS_ACTION :: "com.apple.UNNotificationDismissActionIdentifier"

// The minimal Objective-C block layout, so a completion handler passed to a delegate method can be invoked
// by reading its `invoke` pointer (offset 16: isa 8 + flags 4 + reserved 4). Used only to CALL blocks the OS
// hands us; blocks WE create use NS.Block_* helpers.
@(private)
Block_Layout :: struct {
	isa:        rawptr,
	flags:      u32,
	reserved:   u32,
	invoke:     rawptr,
	descriptor: rawptr,
}
@(private)
Invoke_With_Options :: proc "c" (block: rawptr, options: NS.UInteger)
@(private)
Invoke_Void :: proc "c" (block: rawptr)

// The private session state Notification_Session (notifications.odin) points at.
@(private)
Notify_Session :: struct {
	center:     rawptr, // UNUserNotificationCenter*
	delegate:   rawptr, // our retained UNUserNotificationCenterDelegate
	action_cb:  Notification_Action_Callback,
	closed_cb:  Notification_Closed_Callback,
	cb_ud:      rawptr,
	next_id:    u32,
	authorized: bool, // set from the auth completion (background queue); read atomically by notify()
}

// The one live notification session (a single app has one). The UN delegate is app-global (no user_data), so
// it routes through this, mirroring the tray/shortcut single-binding model. UI-thread-only for structure;
// the auth flag inside is atomic.
@(private)
active_notify_session: ^Notify_Session

// The registered delegate class, created once and reused.
@(private)
un_delegate_class: NS.Class

// Open the notification session: verify the app is bundled, take the notification center, install our
// delegate, and request authorization. Returns nil (honest-unavailable) when the app has no bundle id (an
// unbundled binary, where currentNotificationCenter would raise) or the center/delegate cannot be created.
// UI-thread-only.
notification_session_open :: proc(
	app_name: string,
	action_cb: Notification_Action_Callback,
	closed_cb: Notification_Closed_Callback,
	user_data: rawptr,
) -> Notification_Session {
	// Gate 1: no bundle id ⇒ UNUserNotificationCenter would raise. Degrade honestly instead.
	main_bundle := intrinsics.objc_send(^UN_Bundle, UN_Bundle, "mainBundle")
	if main_bundle == nil {
		return nil
	}
	bundle_id := intrinsics.objc_send(^NS.String, main_bundle, "bundleIdentifier")
	if bundle_id == nil {
		return nil
	}
	center := intrinsics.objc_send(^UN_Center, UN_Center, "currentNotificationCenter")
	if center == nil {
		return nil
	}
	if !ensure_un_delegate_class() {
		return nil
	}
	delegate := NS.class_createInstance(un_delegate_class, 0)
	if delegate == nil {
		return nil
	}
	delegate = intrinsics.objc_send(NS.id, (^UN_Delegate)(delegate), "init")

	s := new(Notify_Session)
	s.center = rawptr(center)
	s.delegate = rawptr(delegate)
	s.action_cb = action_cb
	s.closed_cb = closed_cb
	s.cb_ud = user_data
	s.next_id = 1
	active_notify_session = s

	intrinsics.objc_send(nil, center, "setDelegate:", delegate)

	// Request authorization; the completion (on a background queue) records whether it was granted. A global
	// block: no lifetime management needed.
	block, _ := NS.Block_createGlobalWithParam(rawptr(s), on_auth_result)
	intrinsics.objc_send(nil, center, "requestAuthorizationWithOptions:completionHandler:", UN_AUTH_OPTIONS, block)
	return s
}

// Show (or update) one notification and return its id. ok=false when the session is nil or authorization has
// not been granted (the runtime maps that to NOTIFICATIONS_UNAVAILABLE — never a silently-dropped
// notification). A replaces_id reuses the identifier so UN updates the existing notification in place.
// UI-thread-only.
notification_notify :: proc(session: Notification_Session, payload: Notification_Payload) -> (server_id: u32, ok: bool) {
	if session == nil {
		return 0, false
	}
	if !intrinsics.atomic_load(&session.authorized) {
		return 0, false
	}
	content := intrinsics.objc_send(^UN_Content, UN_Content, "alloc")
	content = intrinsics.objc_send(^UN_Content, content, "init")
	if content == nil {
		return 0, false
	}
	defer intrinsics.objc_send(nil, content, "release")

	title := ns_menu_string(payload.summary)
	defer intrinsics.objc_send(nil, title, "release")
	intrinsics.objc_send(nil, content, "setTitle:", title)
	body := ns_menu_string(payload.body)
	defer intrinsics.objc_send(nil, body, "release")
	intrinsics.objc_send(nil, content, "setBody:", body)
	if !payload.silent {
		sound := intrinsics.objc_send(^UN_Sound, UN_Sound, "defaultSound")
		intrinsics.objc_send(nil, content, "setSound:", sound)
	}

	id_num := payload.replaces_id
	if id_num == 0 {
		id_num = session.next_id
		session.next_id += 1
	}
	ident := ns_menu_string(fmt.tprintf("%d", id_num))
	defer intrinsics.objc_send(nil, ident, "release")
	req := intrinsics.objc_send(
		^UN_Request,
		UN_Request,
		"requestWithIdentifier:content:trigger:",
		ident,
		content,
		NS.id(nil), // nil trigger: deliver immediately
	)
	if req == nil {
		return 0, false
	}
	// completion handler nil is documented as allowed.
	intrinsics.objc_send(nil, (^UN_Center)(session.center), "addNotificationRequest:withCompletionHandler:", req, NS.id(nil))
	return id_num, true
}

// Withdraw a delivered notification by its id. No-op on a nil session. Uses the same decimal-string
// identifier notify() assigned.
notification_close :: proc(session: Notification_Session, server_id: u32) {
	if session == nil {
		return
	}
	ident := ns_menu_string(fmt.tprintf("%d", server_id))
	defer intrinsics.objc_send(nil, ident, "release")
	objs := [1]^NS.Object{(^NS.Object)(ident)}
	arr := NS.Array_alloc()
	arr = NS.Array_initWithObjects(arr, &objs[0], 1)
	defer intrinsics.objc_send(nil, arr, "release")
	intrinsics.objc_send(nil, (^UN_Center)(session.center), "removeDeliveredNotificationsWithIdentifiers:", arr)
}

// Close the session: detach and release the delegate, and free the session. The deterministic release path
// (AGENTS.md). Shown notifications are the user's and are not withdrawn (matching the Linux backend).
notification_session_close :: proc(session: Notification_Session) {
	if session == nil {
		return
	}
	if session.center != nil {
		intrinsics.objc_send(nil, (^UN_Center)(session.center), "setDelegate:", NS.id(nil))
	}
	if session.delegate != nil {
		intrinsics.objc_send(nil, (^UN_Delegate)(session.delegate), "release")
	}
	if active_notify_session == session {
		active_notify_session = nil
	}
	free(session)
}

// The auth completion (runs on a background queue): record whether the user granted authorization. Written
// atomically because notify() reads it on the UI thread. The trailing NSError argument the OS also passes is
// ignored (the block trampoline reads only the first parameter).
@(private)
on_auth_result :: proc "c" (user_data: rawptr, granted: NS.BOOL) {
	s := (^Notify_Session)(user_data)
	if s != nil {
		intrinsics.atomic_store(&s.authorized, bool(granted))
	}
}

// Register the UNUserNotificationCenterDelegate subclass once: willPresentNotification (so notifications show
// while the app is foreground) and didReceiveNotificationResponse (action/dismissal routing). Both take three
// object args after self/_cmd ("v@:@@@"). Returns false if the class pair could not be created.
@(private)
ensure_un_delegate_class :: proc() -> bool {
	if un_delegate_class != nil {
		return true
	}
	cls := NS.objc_lookUpClass("SleipnirUNDelegate")
	if cls == nil {
		cls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSObject"), "SleipnirUNDelegate", 0)
		if cls == nil {
			return false
		}
		if proto := NS.objc_getProtocol("UNUserNotificationCenterDelegate"); proto != nil {
			NS.class_addProtocol(cls, proto)
		}
		NS.class_addMethod(cls, NS.sel_registerName("userNotificationCenter:willPresentNotification:withCompletionHandler:"), auto_cast on_will_present, "v@:@@@")
		NS.class_addMethod(cls, NS.sel_registerName("userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:"), auto_cast on_did_receive, "v@:@@@")
		NS.objc_registerClassPair(cls)
	}
	un_delegate_class = cls
	return true
}

// A stand-in for our delegate instance so it can be messaged (init/release).
@(private)
@(objc_class = "NSObject")
UN_Delegate :: struct {
	using _: NS.Object,
}

// willPresentNotification: show the banner + play the sound even when the app is foreground by invoking the
// completion handler with the presentation options. Runs on the main queue.
@(private)
on_will_present :: proc "c" (self: NS.id, cmd: NS.SEL, center: NS.id, notification: NS.id, handler: rawptr) {
	if handler == nil {
		return
	}
	layout := (^Block_Layout)(handler)
	inv := transmute(Invoke_With_Options)layout.invoke
	inv(handler, UN_PRESENT_OPTIONS)
}

// didReceiveNotificationResponse: the user acted on a notification. Route a dismissal to closed_cb and any
// other action (default tap / custom) to action_cb with the notification's id, then invoke the completion
// handler so the OS knows we finished. Runs on the main queue (the UI thread — the seam's contract).
@(private)
on_did_receive :: proc "c" (self: NS.id, cmd: NS.SEL, center: NS.id, response: NS.id, handler: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	s := active_notify_session
	if s != nil && response != nil {
		id_num, ok := response_server_id(response)
		if ok {
			action := intrinsics.objc_send(^NS.String, (^UN_Response)(response), "actionIdentifier")
			dismissed := action != nil && NS.String_odinString(action) == UN_DISMISS_ACTION
			if dismissed {
				if s.closed_cb != nil {
					s.closed_cb(id_num, s.cb_ud)
				}
			} else {
				if s.action_cb != nil {
					s.action_cb(id_num, s.cb_ud)
				}
			}
		}
	}
	// Always tell the OS we handled the response.
	if handler != nil {
		layout := (^Block_Layout)(handler)
		inv := transmute(Invoke_Void)layout.invoke
		inv(handler)
	}
}

// A stand-in for UNNotificationResponse so it can be messaged.
@(private)
@(objc_class = "NSObject")
UN_Response :: struct {
	using _: NS.Object,
}
@(private)
@(objc_class = "NSObject")
UN_Notification :: struct {
	using _: NS.Object,
}

// Recover the u32 id a notification response carries, by parsing the request identifier notify() assigned
// (response.notification.request.identifier). ok=false when any hop is nil or the identifier is not numeric.
@(private)
response_server_id :: proc(response: NS.id) -> (u32, bool) {
	notification := intrinsics.objc_send(^UN_Notification, (^UN_Response)(response), "notification")
	if notification == nil {
		return 0, false
	}
	request := intrinsics.objc_send(^UN_Request, notification, "request")
	if request == nil {
		return 0, false
	}
	ident := intrinsics.objc_send(^NS.String, request, "identifier")
	if ident == nil {
		return 0, false
	}
	n, ok := strconv.parse_u64(NS.String_odinString(ident))
	if !ok {
		return 0, false
	}
	return u32(n), true
}
