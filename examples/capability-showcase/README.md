# Sleipnir Capability Showcase

The 0.5.0-alpha reference application (prompt §22): a single app that exercises
**every** native capability against the real Linux / WebKitGTK backend and renders
each capability's **available / unavailable / unsupported / permission-denied** state
honestly — never faked (§16). It is the runtime-validation vehicle that lets
capabilities move from `unit-tested` to `runtime-tested`.

Built entirely on the **public** frontend SDK (`@sleipnir/runtime`) and the public
capability packages — no runtime internals (AGENTS.md).

> **Status:** complete (wayfinder ticket 20). Every §22 section is wired to a real public
> capability and validated against the Linux / WebKitGTK backend. On the tested GNOME 50 /
> Wayland box the window controls (resize / maximize / restore), filesystem watcher + writes,
> and native message/confirm dialogs were confirmed producing real on-screen effects; the
> availability panel and event log stream live. **Global shortcuts** register but currently
> bind **inactive** on Wayland (honest `SHORTCUT_UNAVAILABLE`, never faked) until the runtime
> exports a real Wayland parent-window handle — tracked in ticket 22, not worked around here.

## Run it

From the repository root:

```sh
make cli                              # build the ./sleipnir CLI (once)
cd examples/capability-showcase
../../sleipnir dev                    # Vite dev server + the app, with HMR
```

`sleipnir dev` starts the frontend dev server and launches the app against it. The
Capability availability panel and the validation-run progress fill in from the live
`runtime.listCapabilities()`; the event log streams lifecycle and window events.

## Build the standalone app (embedded assets, no Node.js at runtime)

```sh
../../sleipnir build                  # → ./build/sleipnir-capability-showcase
./build/sleipnir-capability-showcase
```

The production binary embeds the frontend; it needs no Node.js, Vite, or HTTP server.

## Layout

* `main.odin` — the native adapter: creates the app and registers the capability
  **packages** (`capabilities`, `fs`, `shell`, `paths`). Runtime built-ins
  (window/notifications/shortcuts/deep-links/drag-drop) auto-register.
* `sleipnir.json` — declares **every** permission the showcase exercises, explicitly
  (deny-by-default).
* `frontend/src/ui.ts` — the reusable honest-state primitives (state chip, reason /
  structured-error note) shared by every section.
* `frontend/src/log.ts` — the shared "Recent capability events" feed.
* `frontend/src/main.ts` — the Checklist shell, the section registry, the always-on
  Capability-availability panel and the event-log drawer.
* `frontend/src/sections/*.ts` — one wire per §22 capability (notifications, shortcuts,
  drag-drop, watcher, window, dialogs, external URLs, deep links, application directories,
  and the capability-permission-error demo). Each uses only the public SDK.

## Notes on two honest states

* **Deep links** — `getInitial()` reads the URL the app was *launched* with. Under `dev` or a
  bare launch there is none (shown honestly). To see one, relaunch the built binary with a URL
  argument: `./build/sleipnir-capability-showcase showcase://demo?x=1`.
* **Capability permission errors** — the app registers the clipboard capability but does **not**
  grant it, so `clipboard.readText` returns the structured `CAPABILITY_DENIED` error. This is
  the concrete demonstration that availability ≠ permission (deny-by-default).
