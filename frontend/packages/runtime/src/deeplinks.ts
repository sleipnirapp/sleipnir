// The deepLinks namespace of the SDK (sleipnir.deepLinks.*). Deep-link reception has two halves, so —
// like the window namespace — it composes the GENERATED capability method with hand-written specials:
//
//   - getInitial(): the launch link. The generated wrapper returns the { link? } envelope; this unwraps
//     it to the ergonomic `DeepLink | null` the prompt's §7 API describes. Requires deepLinks.read.
//   - onOpen(handler): later links. Not a command but the reserved sleipnir:deep-links:opened event, so it
//     is a thin `listen` subscription (the generator emits capability COMMANDS, not event wrappers). The
//     runtime broadcasts a received link to every window; the handler decides how to interpret the route.
//     Returns an unsubscribe function.
//
// The runtime does ALL deep-link work — parsing, scheme validation against the app's configured schemes,
// launch capture, event emission; the frontend only reads the launch link and listens for later ones, and
// never navigates on its own (the app owns route interpretation). Everything received is handle-free.

import { listen } from "./events.ts";
import { deepLinks as deepLinkCapabilities } from "./generated/sleipnir-runtime-api.ts";
import type { Deep_Link } from "./generated/sleipnir-runtime-contract.ts";

// The reserved deep-link event, kept in sync with runtime/deeplink_events.odin.
const DEEP_LINK_OPENED_EVENT = "sleipnir:deep-links:opened";

// Resolve the deep link the app was launched with, or null when it was launched without one. Rejects with
// a CAPABILITY_DENIED SleipnirError when the build did not grant deepLinks.read.
function getInitial(): Promise<Deep_Link | null> {
  return deepLinkCapabilities.getInitial().then((r) => r.link ?? null);
}

// Subscribe to deep links that arrive while the app is running (application-scoped — every window receives
// them). Returns a function that unsubscribes the handler.
function onOpen(handler: (link: Deep_Link) => void): () => void {
  return listen<Deep_Link>(DEEP_LINK_OPENED_EVENT, handler);
}

// The generated capability method with getInitial replaced by the unwrapping variant and onOpen added.
const deepLinksApi = { ...deepLinkCapabilities, getInitial, onOpen };
export { deepLinksApi as deepLinks };
