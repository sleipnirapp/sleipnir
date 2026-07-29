# Sleipnir

> A simple, predictable and low-magic desktop framework powered by Odin and the operating system WebView.

Sleipnir lets you build a native desktop application backend in [Odin](https://odin-lang.org)
while using any Vite-compatible frontend framework. It is inspired by Tauri and Wails,
but intentionally small and explicit.

## Status: scaffold

This repository is currently a **scaffold**. The directory structure, the frontend
SDK, the RPC contract types, and the build workflow are in place; the native Odin
runtime and the WebView bindings are stubbed with `TODO` markers and **not yet
implemented**. See [`docs/SLEIPNIR_POC.md`](docs/SLEIPNIR_POC.md) for the full POC spec
and milestones that fill these in.

Nothing here claims to work that has not been implemented.

## What the finished POC will prove

1. Opening a native desktop window from Odin.
2. Loading a Vite frontend during development.
3. Embedding the generated Vite `dist` into the production binary.
4. Calling an Odin procedure from JavaScript and returning a typed result.
5. Sending an event from Odin to the frontend.
6. Producing a standalone executable that needs no Node.js at runtime.

## Repository structure

```text
sleipnir/
├── sleipnir.json              # app + build configuration
├── build.odin                 # thin build-helper placeholder
├── Makefile                   # dev / production / check commands
├── runtime/                   # public Odin runtime (package sleipnir)
│   ├── app.odin               #   create / run + Config, App, Error
│   ├── window.odin            #   native window creation
│   ├── commands.odin          #   command registry + dispatch
│   ├── events.odin            #   Odin -> JS events
│   ├── protocol.odin          #   JSON RPC request/response types
│   └── assets.odin            #   embedded asset lookup
├── platform/webview/          # native WebView bindings (package webview)
│   ├── bindings.odin          #   OPEN DECISION: library not yet chosen
│   └── native/                #   compiled native artifacts
├── generated/                 # generated code (package generated)
│   └── assets_generated.odin  #   embedded asset table (empty until built)
├── tools/asset_generator/     # frontend/dist -> Odin source (package main)
├── frontend/                  # Vite + vanilla TypeScript example + SDK
│   ├── src/sleipnir.ts        #   invoke() / listen() SDK
│   └── src/main.ts            #   demo UI
└── examples/hello/            # the canonical example app (package main)
```

Strict separation is preserved between runtime, platform, generated code, the
frontend SDK, and examples. Examples must never become runtime dependencies.

## System dependencies

- [Odin](https://odin-lang.org) compiler
- Node.js + npm (for the frontend dev server and build)
- A native WebView library **(to be selected)** — WebView2 on Windows,
  WKWebView on macOS, WebKitGTK on Linux

## Supported / tested platforms

The architecture targets **Linux, macOS and Windows**, with platform-specific
code isolated under `platform/`. **No platform has been runtime-tested yet** —
this is a scaffold. The current development OS is Linux.

## Development

The dev workflow uses **two terminals** — Sleipnir does not launch Vite for you:

```bash
# Terminal 1 — frontend dev server (http://localhost:5173)
npm --prefix frontend install   # first run only
npm --prefix frontend run dev

# Terminal 2 — the Odin app (opens the native window, loads the dev URL)
odin run examples/hello -extra-linker-flags:"$(pkg-config --libs webkit2gtk-4.1) -lstdc++"
```

The window is pointed at `sleipnir.json`'s `build.devUrl`. Editing
`frontend/src/main.ts` reflects live in the window over Vite's HMR channel.

The `-extra-linker-flags` are required so the vendored `libwebview.a` resolves its
WebKitGTK and `libstdc++` references (a bare `odin run examples/hello` will not
link). The Makefile wraps both commands so you don't have to type the flags:

```bash
make dev-frontend   # Terminal 1
make dev-app        # Terminal 2 (builds libwebview.a, then runs with the flags)
```

## Production build

```bash
cd frontend
npm run build

cd ..
odin run tools/asset_generator -- frontend/dist generated/assets_generated.odin
odin build examples/hello -out:sleipnir-hello
```

Or: `make build`.

## RPC example

Frontend:

```ts
import { invoke, listen } from "./sleipnir";

const result = await invoke<{ message: string }>("greet", { name: "Marcos" });
console.log(result.message);

const unsubscribe = listen<{ count: number }>("counter:tick", (payload) => {
  console.log(payload.count);
});
```

Message shapes (JS → Odin, response, and event) are defined in
[`docs/SLEIPNIR_POC.md`](docs/SLEIPNIR_POC.md) and mirrored by the types in
`runtime/protocol.odin`.

## Embedded assets

In production the Vite `dist` is embedded into the executable:

```text
Vite build → frontend/dist → asset generator → generated Odin source → native executable
```

The generated `generated/assets_generated.odin` exposes an `Embedded_Asset`
table; `runtime/assets.odin` resolves request paths against it (with SPA
fallback). No external HTTP server is required at runtime.

## Architecture

```text
Vite frontend
      │  JSON RPC
      ▼
Sleipnir runtime
      │
      ▼
Native WebView
      │
      ▼
Operating system
```

## Current limitations

- Native runtime, window creation, command dispatch, events, protocol
  encoding, and asset embedding are **stubbed**, not implemented.
- The WebView library is **not yet chosen** (open decision in `bindings.odin`).
- No platform has been runtime-tested.
- Typed Odin command handlers are an unresolved design point (the registry
  currently uses raw-JSON handlers).

## Next milestones

1. Choose and validate the WebView library; implement `platform/webview` bindings.
2. Implement the JSON protocol (`protocol.odin`) + tests, and open a native window.
3. Wire command invocation and the `counter:tick` event end to end.

## License

MIT — see [LICENSE](LICENSE).
