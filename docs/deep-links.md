# Deep links

Sleipnir receives deep links — custom-scheme URLs like `myapp://open/note/42` — parses and validates them,
and delivers them to the frontend. It does **not** register itself with the operating system as the handler
for a scheme this release. This page draws that boundary precisely, because the two halves fail
independently and only one is validated in 0.5.0-alpha.

The honest one-sentence version: **Sleipnir reliably does everything *after* it holds a deep-link URL
string; it does not yet reliably *obtain* that string from the desktop environment in dev mode.** The
former ships and is validated; the latter is documented here and validated in a future packaging release.

## What ships and is validated (`tested`)

On the confirmed target (Ubuntu 26.04, GNOME 50, Wayland, GTK 3, WebKitGTK 4.1) the following are
runtime-tested and headless-tested:

- **Strict URL parsing and scheme validation.** A link that is empty, has no scheme, is not of the
  `scheme://…` form, or carries a character no valid URI may hold unencoded is `INVALID_DEEP_LINK`. A link
  whose scheme is not in the app's configured `capabilities.deepLinks.schemes` is `DEEP_LINK_SCHEME_DENIED`.
- **`getInitial()`** — the deep link the app was launched with (from `argv` on Linux, or the launch-time
  Apple Event on macOS), or `null`. Read it once at startup.
  Provable both by a headless unit and by launching the binary with a URL argument.
- **`onOpen(handler)`** — later links, delivered as the reserved `sleipnir:deep-links:opened` event
  (`DeepLink { url, scheme }`), broadcast to every window; the handler returns an unsubscribe function.
- **A single test-injection seam.** `accept_deep_link(app, raw_url, initial)` runs the exact production
  parse → validate → store/emit chain for any raw string, so the whole capability is exercised without a
  display, a `.desktop` file, or the compositor.
- **Shutdown refusal.** A link handed in once shutdown has begun is `DEEP_LINK_UNAVAILABLE`, never a silent
  success.
- **The invariants:** no implicit navigation, no implicit window creation, application-scoped delivery, and
  no bypass of window permissions (holding a link is not a capability escalation).

## macOS backend (tested — 0.5.0 tickets 04/15)

macOS delivers deep links differently from Linux: not as an `argv` element, but as an Apple Event to a
running (or launching) app. Two pieces make this work, and both ship:

1. **`CFBundleURLTypes` in the bundle** (ticket 04): `sleipnir build` writes one URL type into the `.app`'s
   `Info.plist` listing every `capabilities.deepLinks.schemes` entry, so macOS knows the app owns those
   schemes. (Getting the OS to actually route a click also requires the `.app` to be registered with Launch
   Services — which happens when it is placed in `/Applications` or opened once; unlike Linux there is no
   separate install step to write.)
2. **An Apple Event (`GURL`) handler** (ticket 15): the runtime registers an `NSAppleEventManager` handler
   for the Internet `GURL` event at startup (before the run loop), which is how macOS hands a custom-scheme
   URL to the app. It is used instead of `application:openURLs:` because the vendored webview backend already
   owns the single `NSApplicationDelegate`; the Apple Event handler coexists with it. Both **cold-start** (the
   URL arrives as a `GURL` event during launch) and **warm** (delivered while running) deliveries funnel
   through the same handler into `accept_deep_link`, so `getInitial()` returns a cold launch link and
   `onOpen` fires for warm links — the same reception path as Linux. The handler is removed during the
   deterministic shutdown sequence.

## What is documented but NOT yet validated on Linux (`planned`, 0.7.0 packaging)

Binding `myapp://` to Sleipnir at the OS level, and routing a click in a browser to a running instance, are
**install-time** actions that a packaging story owns. 0.5.0-alpha has no installer and runs unpackaged
binaries, so on Linux it stops at reception and only *documents* the registration recipe. **A dev-mode app
with no installed `.desktop` cannot get the OS to route a `myapp://` click to it at all** — the resolver only
knows schemes recorded in an installed desktop entry.

To turn this from `planned` into `tested`, a future packaging release (0.7.0) must:

1. **Install a `.desktop` entry** into `$XDG_DATA_HOME/applications` (or the system directory) whose
   basename matches `config.identifier` (the same single entry ticket 10's global shortcuts already
   require — deep links **add lines** to it, they do not ship a second file):

   ```ini
   [Desktop Entry]
   Type=Application
   Name=My App
   Exec=my-app %u                          # %u so the URL reaches argv
   MimeType=x-scheme-handler/myapp;        # binds the myapp:// scheme
   DBusActivatable=true                    # enables second-instance forwarding
   ```

2. **Index and default it:** run `update-desktop-database` (so the association enters `mimeinfo.cache`) and
   optionally `xdg-mime default my-app.desktop x-scheme-handler/myapp`.

3. **Adopt single-instance forwarding** so a second launch hands its URL to the running instance rather than
   starting anew. The recommended mechanism is **`GApplication` + `G_APPLICATION_HANDLES_OPEN` +
   `DBusActivatable=true`** — the environment calls the primary instance's `org.freedesktop.Application.Open`
   over the session bus GDBus already provides (zero new native dependencies). 0.5.0 ships neither a
   `GApplication` nor a manual lock+socket; it captures `argv` for `getInitial()` and relies on the
   injection seam for later links. This mechanism is recorded now so it is not re-litigated.

4. **Validate end-to-end on the target:** install the entry, click a `myapp://…` link from a browser, and
   confirm it reaches the running instance and emits `sleipnir:deep-links:opened`. Only then does the
   OS-registration claim move from `planned` to `tested`.

Because every link — launch-time or later — funnels through the one `accept_deep_link` seam, 0.7.0 adds
**only** the OS adapter and the install step; the parse/validate/event/`getInitial`/invariant logic is
unchanged and already tested. That is the payoff of drawing the boundary at the string seam.

## Configuration

```json
{
  "capabilities": {
    "deepLinks": { "schemes": ["myapp"] }
  }
}
```

Declaring at least one scheme grants `deepLinks.read`; the schemes list is the whole allow-list (there is no
default deep-link scheme). A malformed scheme fails config validation.

## Frontend usage

```ts
import { deepLinks } from "@sleipnir/runtime";

// The link the app was launched with, or null.
const initial = await deepLinks.getInitial();
if (initial) navigateTo(initial.url);

// Links that arrive while running.
const off = deepLinks.onOpen((link) => navigateTo(link.url));
// off() to unsubscribe.
```

The frontend decides how to interpret a route — Sleipnir never navigates the WebView on your behalf.

See [platform-support.md](platform-support.md) for the `tested`/`planned` state definitions.
