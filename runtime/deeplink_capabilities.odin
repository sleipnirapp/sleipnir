package sleipnir

// Deep-link TypeScript control surface (0.5.0 ticket 13, prompt §7/§32).
//
// This file exposes the launch-link query (deeplinks.odin) to the frontend as a permission-gated reserved
// RPC command, exactly like the shortcut / notification / window control surfaces. It maps to one native
// capability under the reserved `sleipnir:` namespace and is gated by authorize() BEFORE any work — so a
// hand-typed `sleipnir:deep-links:get-initial` reaches the SAME dispatch()→authorize() choke point as the
// generated TS wrapper and cannot bypass the permission check (prompt §18/§32). The handler is thin:
// delegate to the tested runtime op (deep_link_get_initial) — no deep-link logic lives here (prompt §33).
//
// The OTHER half of the capability — later links — is not a command but the reserved
// sleipnir:deep-links:opened event (deeplink_events.odin), subscribed through sleipnir.deepLinks.onOpen.
// Reception itself (accept_deep_link) is driven by the OS adapter — argv at startup on Linux, an Apple Event
// (`GURL`) handler on macOS (ticket 15, both cold + warm) — not the frontend; the frontend only READS the
// launch link (this command) and LISTENS for later links (the event).
//
// Permission model (prompt §7, the smallest that draws a line): a single grant, deepLinks.read, gates
// getInitial — holding a deep link is not a capability escalation, so read is all a frontend needs. There
// is NO runtime availability probe: deep-link reception is `available` once the runtime holds a string
// (research 06) — there is no backend that can be momentarily down, unlike the tray/notification daemon.
//
// Threading: this runs on the UI thread (the per-window bridge callback), the reading side of the set-once
// launch link (prompt §24), like the window/menu/tray/shortcut commands.

// Reserved command name backing sleipnir.deepLinks.getInitial (prompt §7). A constant so the registration
// and the tests share one spelling. `deep-links` projects to the camelCase `deepLinks`, `get-initial` to
// `getInitial`.
DEEP_LINK_GET_INITIAL_COMMAND :: "sleipnir:deep-links:get-initial"

// The single permission gating the deep-link capability (prompt §7). Granted when the build declared at
// least one deepLinks.schemes entry (permission_granted / capabilities.odin).
PERM_DEEP_LINKS_READ :: "deepLinks.read"

// sleipnir:deep-links:get-initial (deepLinks.read). Returns the deep link the app was launched with, or
// none. No request payload; a pure read of the captured launch link, so it never fails at the op level
// (the gate's CAPABILITY_DENIED covers a missing grant).
@(private)
deep_link_get_initial_command :: proc(ctx: ^Capability_Context, req: struct {}) -> (Deep_Link_Initial, Command_Error) {
	return deep_link_get_initial(ctx.app), {}
}

// Register the deep-link control capability on `app`. Called from register_builtins (handshake.odin) while
// internal registration is enabled, so its reserved `sleipnir:` name is claimed before any application
// command. Registered unconditionally but deny-by-default: authorize() refuses it unless the build declared
// the deepLinks.read grant (at least one scheme, §32). No probe — reception has no runtime backend to
// query (research 06): the capability is `available` on Linux once the runtime holds a link. Runtime-tested
// on Linux for the parse/validate/store/event path (headless units); OS-routed launch is documented but
// NOT claimed as validated this release (docs/deep-links.md, prompt §7).
@(private)
register_deep_link_capabilities :: proc(app: ^App) {
	// macOS backend (ticket 15): the Apple Event (`GURL`) OS adapter delivers launch + live links; the
	// reception/store/event path is the same as Linux.
	capability(app, DEEP_LINK_GET_INITIAL_COMMAND, PERM_DEEP_LINKS_READ, Platform_Support{linux = .Tested, macos = .Tested}, deep_link_get_initial_command)
}
