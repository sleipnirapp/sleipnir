package webview

// Darwin global-shortcut backend (0.5.0 macOS port, ticket 13). Implements the shortcut seam — the same
// contract shortcuts_linux.odin drives over the XDG GlobalShortcuts portal — with Carbon's
// RegisterEventHotKey, replacing the ticket-01 honest-unavailable stub and flipping global shortcuts to
// tested on macOS.
//
// Why Carbon RegisterEventHotKey and not a CGEventTap / NSEvent global monitor: RegisterEventHotKey installs
// an application-scoped system-wide hotkey that fires while the app is UNFOCUSED and requires NO
// accessibility / input-monitoring permission (the permission prompt the ticket flags is a CGEventTap
// concern). So there is no permission gate to handle here — the honest failure surface is a registration
// that the OS refuses (e.g. the combo is already owned by another app), which returns ok=false and the
// runtime maps to SHORTCUT_REGISTRATION_FAILED. That is the smallest mechanism that satisfies the contract
// (AGENTS.md), with no dependency beyond the Carbon framework the build already links.
//
// Effective trigger: unlike a Wayland compositor (which may rebind Ctrl+Shift+Space → Super+Shift+Space),
// macOS grants EXACTLY the requested combo, so the effective trigger a bind reports back is the accelerator
// it was asked for — the runtime clones it into the Shortcut_Info / activation event.
//
// Threading: RegisterEventHotKey, the bind/unbind calls and the Carbon event handler all run on the app's
// main thread (the run loop the NSApplication drives), so the one live session and its hotkey registry are
// UI-thread-only and unlocked, mirroring the menu backend's single current-binding model. Only plain values
// cross the seam (§18): a shortcut id string and the runtime callback — never a Carbon handle.

import "base:runtime"
import "core:strings"

foreign import carbon "system:Carbon.framework"

// Carbon Event Manager types (Carbon/HIToolbox). Opaque refs are pointers; OSStatus is the shared status
// code (noErr == 0). EventHotKeyID/EventTypeSpec are passed by value.
@(private)
OSStatus :: i32
@(private)
OSType :: u32
@(private)
EventHotKeyRef :: rawptr
@(private)
EventTargetRef :: rawptr
@(private)
EventHandlerRef :: rawptr
@(private)
EventHandlerCallRef :: rawptr
@(private)
EventRef :: rawptr

@(private)
EventHotKeyID :: struct {
	signature: OSType,
	id:        u32,
}

@(private)
EventTypeSpec :: struct {
	eventClass: OSType,
	eventKind:  u32,
}

// The Carbon event handler ABI: (nextHandler, event, userData) -> OSStatus.
@(private)
Carbon_Event_Handler :: proc "c" (call: EventHandlerCallRef, event: EventRef, user_data: rawptr) -> OSStatus

@(default_calling_convention = "c")
foreign carbon {
	GetApplicationEventTarget :: proc() -> EventTargetRef ---
	RegisterEventHotKey :: proc(inHotKeyCode: u32, inHotKeyModifiers: u32, inHotKeyID: EventHotKeyID, inTarget: EventTargetRef, inOptions: u32, outRef: ^EventHotKeyRef) -> OSStatus ---
	UnregisterEventHotKey :: proc(inHotKey: EventHotKeyRef) -> OSStatus ---
	InstallEventHandler :: proc(inTarget: EventTargetRef, inHandler: Carbon_Event_Handler, inNumTypes: u32, inList: ^EventTypeSpec, inUserData: rawptr, outRef: ^EventHandlerRef) -> OSStatus ---
	RemoveEventHandler :: proc(inHandlerRef: EventHandlerRef) -> OSStatus ---
	GetEventParameter :: proc(inEvent: EventRef, inName: OSType, inDesiredType: OSType, outActualType: ^OSType, inBufferSize: u32, outActualSize: ^u32, outData: rawptr) -> OSStatus ---
}

// Carbon constants. FourCharCodes packed big-endian: 'keyb' the keyboard event class, '----' the direct
// object param, 'hkid' the EventHotKeyID type. kEventHotKeyPressed == 5. The modifier bits RegisterEventHotKey
// expects (cmdKey/shiftKey/optionKey/controlKey). SLEIPNIR_SIGNATURE tags our hotkeys ('SLPN').
@(private)
K_EVENT_CLASS_KEYBOARD :: OSType(0x6B657962) // 'keyb'
@(private)
K_EVENT_HOTKEY_PRESSED :: u32(5)
@(private)
K_EVENT_PARAM_DIRECT_OBJECT :: OSType(0x2D2D2D2D) // '----'
@(private)
TYPE_EVENT_HOTKEY_ID :: OSType(0x686B6964) // 'hkid'
@(private)
SLEIPNIR_SIGNATURE :: OSType(0x534C504E) // 'SLPN'

@(private)
CARBON_CMD_KEY :: u32(0x0100)
@(private)
CARBON_SHIFT_KEY :: u32(0x0200)
@(private)
CARBON_OPTION_KEY :: u32(0x0800)
@(private)
CARBON_CONTROL_KEY :: u32(0x1000)

// One registered hotkey: the Carbon registration ref, the runtime's shortcut id (owned cstring, freed on
// unbind/close), and the numeric id RegisterEventHotKey was given (the key the event handler routes on).
@(private)
Hotkey :: struct {
	shortcut_id: cstring,
	ref:         EventHotKeyRef,
	num:         u32,
}

// The private session state Shortcut_Session (shortcuts.odin) points at. Holds the runtime callback, the
// installed Carbon handler, a monotonically increasing hotkey number, and the live registrations keyed by
// that number (the handler's lookup key). UI-thread-only.
@(private)
Portal_Session :: struct {
	callback:    Shortcut_Activate_Callback,
	user_data:   rawptr,
	handler_ref: EventHandlerRef,
	next_num:    u32,
	hotkeys:     map[u32]Hotkey,
}

// The one live session (a single app has one). The Carbon handler is app-global, so it routes through this;
// UI-thread-only, like the menu backend's current binding.
@(private)
active_session: ^Portal_Session

// Open a global-shortcut session: install the app-scoped Carbon handler for hot-key-pressed events and
// record the runtime callback. Returns nil (honest-unavailable) only if the handler cannot be installed. On
// macOS the session is always usable once open — RegisterEventHotKey needs no daemon or permission.
shortcut_session_open :: proc(app_id: string, cb: Shortcut_Activate_Callback, user_data: rawptr) -> Shortcut_Session {
	s := new(Portal_Session)
	s.callback = cb
	s.user_data = user_data
	s.next_num = 1
	s.hotkeys = make(map[u32]Hotkey)

	spec := EventTypeSpec {
		eventClass = K_EVENT_CLASS_KEYBOARD,
		eventKind  = K_EVENT_HOTKEY_PRESSED,
	}
	status := InstallEventHandler(GetApplicationEventTarget(), on_hotkey, 1, &spec, nil, &s.handler_ref)
	if status != 0 {
		delete(s.hotkeys)
		free(s)
		return nil
	}
	active_session = s
	return s
}

// Bind ONE accelerator on the session, returning the effective trigger (== the accelerator, since macOS
// grants exactly what is asked). ok=false when the accelerator names no mappable macOS key or Carbon refuses
// the registration (e.g. the combo is taken) — the honest failure the runtime reports, never a fake grab.
shortcut_bind :: proc(session: Shortcut_Session, id: string, accelerator: string) -> (effective: string, ok: bool) {
	if session == nil {
		return "", false
	}
	keycode, mods, parsed := parse_accelerator(accelerator)
	if !parsed {
		return "", false
	}
	hkid := EventHotKeyID {
		signature = SLEIPNIR_SIGNATURE,
		id        = session.next_num,
	}
	ref: EventHotKeyRef
	status := RegisterEventHotKey(keycode, mods, hkid, GetApplicationEventTarget(), 0, &ref)
	if status != 0 || ref == nil {
		return "", false
	}
	num := session.next_num
	session.next_num += 1
	session.hotkeys[num] = Hotkey {
		shortcut_id = strings.clone_to_cstring(id),
		ref         = ref,
		num         = num,
	}
	// The runtime clones the effective trigger; hand back the (borrowed) accelerator it requested.
	return accelerator, true
}

// Unbind the accelerator registered for `id`: unregister the Carbon hotkey and drop its record. No-op when
// the id has no live binding. Scans the small hotkey registry (a handful of shortcuts) rather than keeping a
// second id→num index.
shortcut_unbind :: proc(session: Shortcut_Session, id: string) {
	if session == nil {
		return
	}
	target: u32
	found := false
	for num, hk in session.hotkeys {
		if string(hk.shortcut_id) == id {
			UnregisterEventHotKey(hk.ref)
			delete(hk.shortcut_id)
			target = num
			found = true
			break
		}
	}
	if found {
		delete_key(&session.hotkeys, target)
	}
}

// Close the session: unregister every remaining hotkey, remove the Carbon handler, and free the session.
// The deterministic release path for the whole shortcut surface (AGENTS.md).
shortcut_session_close :: proc(session: Shortcut_Session) {
	if session == nil {
		return
	}
	for _, hk in session.hotkeys {
		UnregisterEventHotKey(hk.ref)
		delete(hk.shortcut_id)
	}
	delete(session.hotkeys)
	if session.handler_ref != nil {
		RemoveEventHandler(session.handler_ref)
	}
	if active_session == session {
		active_session = nil
	}
	free(session)
}

// The Carbon event handler — runs on the main thread when a registered hotkey is pressed. Reads the
// EventHotKeyID, routes its numeric id to the session's registry, and fires the runtime callback with the
// shortcut id. Returns noErr to consume the event. Only strings cross the seam (§18).
@(private)
on_hotkey :: proc "c" (call: EventHandlerCallRef, event: EventRef, user_data: rawptr) -> OSStatus {
	context = runtime.default_context()
	hkid: EventHotKeyID
	status := GetEventParameter(event, K_EVENT_PARAM_DIRECT_OBJECT, TYPE_EVENT_HOTKEY_ID, nil, size_of(EventHotKeyID), nil, &hkid)
	if status != 0 {
		return status
	}
	if active_session == nil {
		return 0
	}
	if hk, ok := active_session.hotkeys[hkid.id]; ok && active_session.callback != nil {
		active_session.callback(hk.shortcut_id, active_session.user_data)
	}
	return 0 // noErr — consume
}

// Parse a NORMALISED accelerator ("Ctrl+Alt+Shift+Super+K", key upper-cased — the form the runtime's
// normalize_accelerator produces) into a Carbon key code + modifier mask. Super maps to Command on macOS.
// ok=false when a token is unrecognised or there is not exactly one non-modifier key.
@(private)
parse_accelerator :: proc(accelerator: string) -> (keycode: u32, mods: u32, ok: bool) {
	tokens := strings.split(accelerator, "+", context.temp_allocator)
	key := ""
	key_count := 0
	for tok in tokens {
		switch strings.to_lower(tok, context.temp_allocator) {
		case "ctrl", "control":
			mods |= CARBON_CONTROL_KEY
		case "alt", "option":
			mods |= CARBON_OPTION_KEY
		case "shift":
			mods |= CARBON_SHIFT_KEY
		case "super", "meta", "cmd", "command", "win", "windows", "logo":
			mods |= CARBON_CMD_KEY
		case:
			key = tok
			key_count += 1
		}
	}
	if key_count != 1 {
		return 0, 0, false
	}
	code, mapped := carbon_keycode(key)
	if !mapped {
		return 0, 0, false
	}
	return code, mods, true
}

// Map a normalised (upper-cased) key name to its Carbon virtual key code (kVK_*). These codes are
// layout-independent hardware positions, so they are a fixed table rather than derived. Covers letters,
// digits, the common named keys and F1–F12 — enough to name a shortcut without a full keymap (AGENTS.md).
// ok=false for a key outside the table, which surfaces as an honest registration failure.
@(private)
carbon_keycode :: proc(key: string) -> (u32, bool) {
	// Single letters A–Z (kVK_ANSI_* are not sequential).
	if len(key) == 1 && key[0] >= 'A' && key[0] <= 'Z' {
		letters := [26]u32 {
			0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, // A B C D E F G H I J
			0x28, 0x25, 0x2E, 0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11, // K L M N O P Q R S T
			0x20, 0x09, 0x0D, 0x07, 0x10, 0x06, // U V W X Y Z
		}
		return letters[key[0] - 'A'], true
	}
	// Single digits 0–9.
	if len(key) == 1 && key[0] >= '0' && key[0] <= '9' {
		digits := [10]u32{0x1D, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19}
		return digits[key[0] - '0'], true
	}
	switch key {
	case "SPACE":
		return 0x31, true
	case "ENTER", "RETURN":
		return 0x24, true
	case "TAB":
		return 0x30, true
	case "ESCAPE", "ESC":
		return 0x35, true
	case "DELETE", "BACKSPACE":
		return 0x33, true
	case "UP":
		return 0x7E, true
	case "DOWN":
		return 0x7D, true
	case "LEFT":
		return 0x7B, true
	case "RIGHT":
		return 0x7C, true
	case "HOME":
		return 0x73, true
	case "END":
		return 0x77, true
	case "PAGEUP":
		return 0x74, true
	case "PAGEDOWN":
		return 0x79, true
	case "F1":
		return 0x7A, true
	case "F2":
		return 0x78, true
	case "F3":
		return 0x63, true
	case "F4":
		return 0x76, true
	case "F5":
		return 0x60, true
	case "F6":
		return 0x61, true
	case "F7":
		return 0x62, true
	case "F8":
		return 0x64, true
	case "F9":
		return 0x65, true
	case "F10":
		return 0x6D, true
	case "F11":
		return 0x67, true
	case "F12":
		return 0x6F, true
	}
	return 0, false
}
