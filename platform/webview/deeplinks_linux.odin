package webview

// Linux deep-link OS adapter — a no-op behind the seam (0.5.0 macOS port, ticket 15). On Linux the OS
// launches a scheme handler as `<binary> <url>` (the `.desktop` `%u` convention), so the runtime reads the
// launch link straight from argv (runtime/deeplinks.odin, deeplink_capture_initial) with no OS event
// handler to install. These stubs satisfy the seam that deeplinks_darwin.odin implements with an Apple Event
// handler, so the runtime drives one deep-link reception contract on both platforms.

// Install the OS deep-link handler. No-op on Linux (argv covers reception); returns false so the runtime
// records that no live OS adapter was installed and continues to rely on the argv capture.
deeplink_install :: proc(cb: Deep_Link_Callback, user_data: rawptr) -> bool {
	return false
}

// Remove the OS deep-link handler. No-op on Linux (nothing was installed).
deeplink_uninstall :: proc() {
}
