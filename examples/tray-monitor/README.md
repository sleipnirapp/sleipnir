# Tray Monitor example

The **Sleipnir Tray Monitor** — the 0.4.0 reference application for the *resident*
application model, built entirely on Sleipnir's **public APIs**. Where the Notes
example proves the request/response + capability surface, the Tray Monitor proves
that an application can outlive its windows: it starts hidden, lives in the system
tray, and is driven from a resident frontend over the typed TypeScript API.

## Resident model

```
startup  = .Hidden        the main window is created but not shown; its frontend
                          loads and stays resident while hidden
lifetime = .Explicit_Exit closing the window never exits the app; it lives in the
                          tray until the user quits through it
```

The window (`main.odin`) declares a **static system tray** with a menu
(Show / Hide / Run background task / Cancel task / Quit) and registers one
**background task** (`monitor:work`). Everything else lives in the **frontend**
(`frontend/src/main.ts`), which:

- reacts to the tray menu's `sleipnir:menu:activated` events (source `tray-menu`);
- mirrors the same actions as in-window buttons, so the app is fully drivable from
  the window too, and stays usable where the tray is unavailable;
- shows / hides / focuses the main window, never minting a second one
  (Show reveals the existing window — the app holds no `window.create` grant);
- runs the background task, receives progress, and updates the **tray tooltip**
  from TypeScript;
- displays live application / window / tray / task status and a rolling event log;
- exits through `application.exit`.

**Honest degradation:** on a desktop with no StatusNotifier host (or in dev mode,
see below) the tray is unavailable — hiding into it would strand the user, so the
frontend shows its own window instead. This is correct behaviour for any resident
tray app, not a workaround.

## Layout

```
examples/tray-monitor/
  main.odin        the whole native adapter: App_Config (Hidden + Explicit_Exit +
                   static tray), and one registered background task
  sleipnir.json    the app manifest — grants exactly window/application/tray
  icon.svg         the tray icon source (regenerate the PNG from it, see below)
  frontend/        its own Vite app; consumes @sleipnir/runtime via a source alias
    public/icons/tray.png   the embedded tray icon (packed into the archive)
```

## Build & run (Linux / WebKitGTK)

Unlike Notes (which links GTK + SQLite and so uses dedicated Makefile targets), the
Tray Monitor links only what every Sleipnir binary already does — WebKitGTK and the
tray backend — so it builds through the **`sleipnir` CLI** directly.

One-time, install the example frontend's dev toolchain:

```sh
npm --prefix examples/tray-monitor/frontend install
```

**Production (single embedded binary, no Node.js at runtime):**

```sh
make cli                                   # build the ./sleipnir CLI
./sleipnir build examples/tray-monitor     # frontend build + asset pack + compile
./build/sleipnir-tray-monitor              # (from examples/tray-monitor)
```

**Development (Vite HMR + auto rebuild/restart):**

```sh
./sleipnir dev examples/tray-monitor
```

**Inspect / regenerate the contract:**

```sh
./sleipnir inspect  examples/tray-monitor  # lifecycle, window, tray, capabilities
./sleipnir generate examples/tray-monitor  # writes the application contract + TS
```

Regenerate the embedded tray icon after editing `icon.svg`:

```sh
rsvg-convert -w 128 -h 128 icon.svg -o frontend/public/icons/tray.png
```

## Known limitations

- **Dev mode has no tray icon.** In `sleipnir dev` the frontend is served by Vite
  and the embedded asset archive is not loaded, so the `Tray_Asset_Icon` cannot be
  resolved and the tray reports `available: false`. The app stays fully usable in
  dev through the in-window buttons (the honest-degradation path above); the tray
  itself is validated in the embedded production build.
