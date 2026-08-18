# Sleipnir

> A simple, predictable and low-magic desktop framework powered by Odin and the operating system WebView.

Sleipnir lets you build a native desktop application backend in [Odin](https://odin-lang.org)
while using any Vite-compatible frontend framework. It is inspired by Tauri and Wails,
but intentionally small and explicit.

## 0.5.0-alpha — Native Capability Library

Sleipnir ships a first-party **native capability library**: nine OS capabilities, each
implemented in Odin, described by the deterministic contract and the generated TypeScript, and
gated by the same centralized `authorize()` choke point (**raw `invoke` cannot bypass
permissions**). Every capability is **deny-by-default** — inert until its grant is declared in
`sleipnir.json` — and reports its runtime **availability** honestly, distinct from permission:
where the platform cannot deliver a capability, the runtime returns a structured `*_UNAVAILABLE`
error and never fakes success.

```ts
import { shell, notifications, shortcuts, paths, listen } from "@sleipnir/runtime";

await shell.openExternal({ url: "https://odin-lang.org" });     // validated, no shell
await notifications.show({ title: "Build finished", body: "0 errors" });
const dirs = await paths.getApplicationDirectories();           // { data, config, cache, resources }
await shortcuts.register({ id: "toggle", accelerator: "Ctrl+Shift+Space" });
listen("sleipnir:shortcuts:activated", (e) => console.log("fired", e.accelerator));
```

The capabilities, and the shared model behind them:

- **Safe external URLs** — [external-urls.md](docs/external-urls.md)
- **Application directories** — [application-directories.md](docs/application-directories.md)
- **Desktop notifications** — [notifications.md](docs/notifications.md)
- **Global shortcuts** — [global-shortcuts.md](docs/global-shortcuts.md)
- **File drag-and-drop** — [drag-and-drop.md](docs/drag-and-drop.md)
- **Filesystem watchers** — [filesystem-watchers.md](docs/filesystem-watchers.md)
- **Deep links** — [deep-links.md](docs/deep-links.md)
- **Richer window controls** — [window-controls.md](docs/window-controls.md)
- **Richer dialogs** — [dialogs.md](docs/dialogs.md)
- The shared **capability descriptor & authoring pattern** — [native-capabilities.md](docs/native-capabilities.md)
- The runtime **availability model** — [capability-availability.md](docs/capability-availability.md)
- Honest **per-capability Linux limitations** — [platform-support.md](docs/platform-support.md)

Everything is exercised end-to-end by the `examples/capability-showcase` reference app, built
entirely on the public SDK. Linux is the tested platform; macOS and Windows seams stay portable
but unimplemented.

## 0.4.0-alpha — Resident Application Model

Sleipnir separates the lifetime of the **application** from the lifetime of any individual
**window**. The application is the root runtime object with an explicit lifecycle
(`create → configure → run → shutdown → destroy`) and a configurable lifetime policy, so an
app can outlive its windows — the resident pattern behind a system tray. On Linux it adds
native menus and a system tray, all controlled from a typed, framework-agnostic TypeScript
API behind explicit permissions.

```ts
import { application, window, tray } from "@sleipnir/runtime";

await window.show({ id: "main" });      // show the resident window from a tray-menu action
await tray.setTooltip({ tooltip: "Working…" });
await application.exit({ code: 0 });    // begin a safe, deterministic shutdown
```

This builds on the 0.3.0-alpha safe-capability runtime — native OS capabilities implemented
in Odin, gated by one centralized `authorize()` choke point (**raw `invoke` cannot bypass
permissions**), and described by a deterministic, generated contract:

```ts
import { dialog, fs } from "@sleipnir/runtime";

const picked = await dialog.openFile({ title: "Import", filters: [{ name: "Notes", extensions: ["json"] }] });
if (!picked.cancelled) {
  const auth = await fs.authorizePath({ path: picked.files[0].path, access: "read" });
  const text = await fs.readText({ path: picked.files[0].path });
  await fs.revokePath({ id: auth.id });
}
```

- Application, window, menu and tray control are **permission-gated capabilities** through
  that same gate; menu and tray actions are typed events, never arbitrary native calls.
- Applications declare grants in `sleipnir.json`; `sleipnir generate` emits the contract +
  TypeScript wrappers, and `sleipnir inspect` prints the native surface.
- An existing single-window 0.3.0-alpha application **runs unchanged** (see migration).

Focused docs live under [`docs/`](docs/):
[application-lifecycle](docs/application-lifecycle.md),
[windows](docs/windows.md), [multiple-windows](docs/multiple-windows.md),
[menus](docs/menus.md), [system-tray](docs/system-tray.md), [shutdown](docs/shutdown.md),
[native-capabilities](docs/native-capabilities.md), [typescript-api](docs/typescript-api.md),
[capabilities](docs/capabilities.md), [filesystem](docs/filesystem.md), [tasks](docs/tasks.md),
[application-state](docs/application-state.md),
[application-contract](docs/application-contract.md),
[threading-and-lifecycle](docs/threading-and-lifecycle.md),
[platform-support](docs/platform-support.md),
[migration 0.3.0→0.4.0](docs/migration-0.3.0-to-0.4.0.md). The full change list and breaking
changes are in [`CHANGELOG.md`](CHANGELOG.md). The `examples/notes` app is the 0.3.0
end-to-end validation vehicle; `examples/tray-monitor` is the 0.4.0 resident-model reference
app (hidden startup, system tray, hide-on-close, background task, safe shutdown).

## Status: Linux (tested)

Sleipnir is **implemented and tested on Linux / WebKitGTK**. The full runtime is in place:
the application lifecycle and lifetime policy, the synchronized window registry with native
menus and a system tray, the JS↔Odin bridge, the JSON RPC protocol and typed event channel,
scoped capabilities behind one `authorize()` gate, background tasks, the deterministic
contract + TypeScript generation, the embedded-asset scheme, and the asset generator. A
production build runs from a **standalone binary with no Node.js**. The original bridge/RPC
proof of concept is preserved in [`docs/SLEIPNIR_POC.md`](docs/SLEIPNIR_POC.md).

**Platform scope:** **Linux is tested**; macOS (WKWebView) and Windows (WebView2) are
**planned** — the platform seams stay portable but unimplemented, and no cross-platform
support is claimed. All WebKit/glib symbols stay behind the `platform/webview` seam, so those
backends can be added without touching the runtime. See
[platform-support.md](docs/platform-support.md).

## System dependencies

- [Odin](https://odin-lang.org) compiler (developed against `dev-2026-07`)
- Node.js + npm — for the frontend dev server and production build
- **WebKitGTK 4.1** development files — `webkit2gtk-4.1` (checked via `pkg-config`)
- A C++ toolchain (`g++`, `ar`) — to build the vendored WebView into a static lib

Sleipnir vendors [webview/webview](https://github.com/webview/webview) (v0.12.0, MIT)
under `platform/webview/native/` and compiles the Linux subset into a static
`libwebview.a` that the Odin bindings `foreign import`. There is no other native
dependency to install.

## Quick check

Verify the toolchain and native library resolve before running anything:

```bash
make check   # builds libwebview.a, then type-checks every Odin package
make test    # runs the Odin test suites (see Testing)
```

## Development

### One command: `sleipnir dev`

The `sleipnir` CLI drives the whole dev loop from `sleipnir.json`:

```bash
make cli                 # build the ./sleipnir CLI (first run only)
./sleipnir dev           # start the dev server, launch the app, watch + rebuild
```

`sleipnir dev` reads `sleipnir.json`, starts the frontend dev server via
`build.beforeDevCommand`, waits until `build.devUrl` accepts connections, compiles
the app with `-define:SLEIPNIR_ASSET_MODE=dev` and launches it, then watches the
project's `*.odin` sources and **rebuilds + restarts the app** on every change.
Frontend edits reload over Vite's HMR — the CLI never touches them. `Ctrl-C` tears
down the app and the dev server together.

Scope (kept small on purpose): the file watch is mtime polling (not inotify) and
any `.odin` change rebuilds the whole app; readiness is a TCP connect to
`devUrl`. If `beforeDevCommand` is empty, `sleipnir dev` does **not** start Vite —
it says so and waits for `devUrl` while you start the frontend yourself. The
sibling `./sleipnir build` produces the standalone embedded binary (see
[Production build](#production-build)).

### Two terminals (low-level)

The raw workflow uses **two terminals** — here Sleipnir does not launch Vite for you.
The Makefile wraps both commands (and the required link flags), so this is all you need:

```bash
npm --prefix frontend install   # first run only

make dev-frontend   # Terminal 1 — Vite dev server on http://localhost:5173
make dev-app        # Terminal 2 — builds libwebview.a, then opens the window on the dev URL
```

The window is pointed at `sleipnir.json`'s `build.devUrl`. Editing
`frontend/src/main.ts` reflects live in the window over Vite's HMR channel.

`make dev-app` compiles the example with `-define:SLEIPNIR_ASSET_MODE=dev`, which
selects the dev server as the frontend source at build time (see
[Dev vs. production](#dev-vs-production)).

<details>
<summary>Running without the Makefile</summary>

The `-extra-linker-flags` satisfy `libwebview.a`'s WebKitGTK and `libstdc++`
references — a bare `odin run examples/hello` will **not** link:

```bash
odin run examples/hello -define:SLEIPNIR_ASSET_MODE=dev \
  -extra-linker-flags:"$(pkg-config --libs webkit2gtk-4.1) -lstdc++"
```
</details>

## Production build

One command produces a standalone executable with the frontend embedded and **no
Node.js needed at runtime**:

```bash
make build      # build-frontend → generate → build the embedded binary
./sleipnir-hello
```

`make build` runs three steps you can also invoke individually:

1. `make build-frontend` — `vite build` → `frontend/dist`
2. `make generate` — `tools/asset_generator` embeds `dist` into `generated/assets_generated.odin`
3. `odin build examples/hello -define:SLEIPNIR_ASSET_MODE=embedded` — the final binary

The embedded binary serves its assets over a custom `sleipnir://` scheme; nothing
listens on a socket and no dev server is involved.

## Dev vs. production

Which frontend a binary loads is chosen **at compile time** via
`-define:SLEIPNIR_ASSET_MODE`, so one source tree yields either binary with no
runtime configuration parsing:

| Mode                 | Frontend source                         | Makefile target |
| -------------------- | --------------------------------------- | --------------- |
| `dev`                | Vite dev server at `build.devUrl` (HMR) | `make dev-app`  |
| `embedded` (default) | compiled-in `dist` over `sleipnir://`   | `make build`    |

## Make targets

| Target           | What it does                                             |
| ---------------- | -------------------------------------------------------- |
| `make check`     | Type-check every Odin package                            |
| `make test`      | Run the Odin test suites                                 |
| `make cli`       | Build the `sleipnir` CLI (`sleipnir dev` / `build`)      |
| `make dev-frontend` | Start the Vite dev server (Terminal 1)               |
| `make dev-app`   | Build `libwebview.a`, run the example on the dev server  |
| `make libwebview`| Build the vendored WebView into `libwebview.a`           |
| `make build-frontend` | `vite build` → `frontend/dist`                     |
| `make generate`  | Embed `frontend/dist` into generated Odin source         |
| `make build`     | Produce the standalone embedded executable               |
| `make clean`     | Remove `dist`, `node_modules`, and the built binary      |

Every documented command has a target — you never need to remember a bare
`odin …` invocation.

## RPC example

Frontend:

```ts
import { invoke, listen } from "./sleipnir";

const result = await invoke<{ message: string }>("greet", { name: "Marcos" });
console.log(result.message); // "Hello, Marcos from Odin"

const unsubscribe = listen<{ count: number }>("counter:tick", (payload) => {
  console.log(payload.count);
});
```

Odin — register a command handler and emit an event (see `examples/hello/main.odin`):

```odin
sleipnir.command(app, "greet", greet) // greet: proc(^Command_Context, Greet_Request) -> (Greet_Response, Command_Error)
sleipnir.emit(app, "counter:tick", Tick{count = 1}) // typed payload, marshalled by the runtime
```

A command handler receives its argument as raw JSON text and returns its result
as raw JSON text, so it owns its own typed (de)serialisation — the runtime carries
no per-command schema. Events go the other way: `emit` takes a typed Odin value
and marshals it for you. Message shapes are defined in
[`docs/SLEIPNIR_POC.md`](docs/SLEIPNIR_POC.md) and mirrored by `runtime/protocol.odin`.

## Testing

```bash
make test
```

`_test.odin` is **not** a special suffix in Odin, so tests live in two places by design:

- **`tests/`** — a sibling package that imports `runtime`, covering the protocol
  (request parse, deterministic response/error serialisation, event envelope),
  command dispatch (unknown command, handler error), and asset resolution (exact
  match, SPA fallback, `..` collapse, genuine 404). Because it imports the runtime
  it needs the WebKitGTK link flags, which `make test` supplies.
- **`tools/asset_generator/`** — MIME detection lives in the tool's own
  `package main` as `@(test)` procs (they coexist with `main`) and run with
  `odin test tools/asset_generator`, needing no native dependency.

`make test` runs both.

## Repository structure

```text
sleipnir/
├── sleipnir.json              # app + build configuration
├── Makefile                   # dev / production / check / test commands
├── runtime/                   # public Odin runtime (package sleipnir)
│   ├── app.odin               #   lifecycle: create / run / close / destroy + App_Config, App, Error
│   ├── window.odin            #   native window creation + asset-mode wiring
│   ├── bridge.odin            #   __sleipnir_invoke / __sleipnir_receive glue
│   ├── commands.odin          #   command registry + dispatch
│   ├── events.odin            #   Odin -> JS events (emit)
│   ├── protocol.odin          #   JSON RPC request/response/event serialisation
│   └── assets.odin            #   embedded asset lookup (SPA fallback, 404)
├── platform/webview/          # native WebView bindings (package webview)
│   ├── bindings.odin          #   Linux/WebKitGTK backend over libwebview.a
│   └── native/                #   vendored webview/webview + build_libwebview.sh
├── generated/                 # generated code (package generated)
│   └── assets_generated.odin  #   embedded asset table (produced by make generate)
├── tools/asset_generator/     # frontend/dist -> Odin source (package main)
├── frontend/                  # Vite + vanilla TypeScript example + SDK
│   ├── src/sleipnir.ts        #   invoke() / listen() SDK
│   └── src/main.ts            #   demo UI
└── examples/hello/            # the canonical example app (package main)
```

Strict separation is preserved between runtime, platform, generated code, the
frontend SDK, and examples. Examples must never become runtime dependencies.

## Architecture

```text
Vite frontend
      │  JSON RPC (invoke) + events
      ▼
Sleipnir runtime  (package sleipnir)
      │  Asset_Resolver / bind / eval seam
      ▼
platform/webview  →  libwebview.a  →  WebKitGTK
      │
      ▼
Operating system
```

## Out of scope (POC)

macOS/Windows backends, plus everything on the brief's "do not add" list — plugin
systems, installers, auto-updates, system tray, multiple windows, authentication,
databases, file permissions, mobile, frontend component libraries, complex CLI
parsing. The platform seam is designed so the other backends can be added later.

## License

MIT — see [LICENSE](LICENSE).
