package webview

// Shared deep-link OS-adapter seam (0.5.0 macOS port, ticket 15). Unlike the other capabilities, deep links
// have no runtime-side backend on Linux — the OS delivers the launch URL as an argv element (the `.desktop`
// `%u` convention), which the runtime reads directly (runtime/deeplinks.odin). macOS is different: it
// delivers URLs through Apple Events to a running app, so a small platform adapter is needed to receive them.
//
// This seam is that adapter, kept platform-neutral so the runtime installs one deep-link reception contract:
// the Darwin backend registers an Apple Event (`GURL`) handler (deeplinks_darwin.odin); the Linux backend is
// a no-op (deeplinks_linux.odin) because argv already covers it. Only a URL string crosses the seam (§18) —
// never an NSAppleEventDescriptor or any native handle.

// The runtime callback fired (on the UI thread) when the OS delivers a deep-link URL to the running app.
// `user_data` is the ^App the runtime handed to deeplink_install; the runtime validates the URL against the
// configured schemes and either captures it as the launch link or emits the typed opened event.
Deep_Link_Callback :: proc "c" (url: cstring, user_data: rawptr)
