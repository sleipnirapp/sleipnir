# Build the initial Sleipnir MVP/POC

You are a senior systems engineer with strong experience in Odin, C interoperability, native desktop applications, embedded webviews, Vite and TypeScript.

Your task is to build the first functional proof of concept for **Sleipnir**, a lightweight desktop application framework for Odin inspired by Tauri and Wails.

Sleipnir should allow developers to build the native application backend in Odin while using any Vite-compatible frontend framework.

The goal is not to build a production-ready framework. The goal is to prove that the complete architecture is viable with the smallest possible implementation.

## Product idea

Sleipnir is:

> A simple, predictable and low-magic desktop framework powered by Odin and the operating system WebView.

The initial POC must demonstrate:

1. Opening a native desktop window from Odin.
2. Loading a Vite frontend during development.
3. Embedding the generated Vite `dist` directory in the production binary.
4. Calling an Odin procedure from JavaScript.
5. Returning a typed result from Odin to JavaScript.
6. Sending an event from Odin to the frontend.
7. Producing a standalone executable that does not require Node.js at runtime.

## Guiding principles

Keep the implementation:

* small;
* explicit;
* understandable;
* easy to debug;
* free from unnecessary abstractions;
* free from macros and code generation unless strictly required;
* structured so an LLM or developer can understand the whole repository quickly.

Do not attempt to reproduce all Tauri or Wails features.

Do not add:

* plugin systems;
* installers;
* auto-updates;
* system tray;
* multiple windows;
* authentication;
* databases;
* file permissions;
* mobile support;
* frontend component libraries;
* complex CLI argument parsing.

The POC should only prove the core runtime and frontend bridge.

## Technology decisions

Use:

* Odin for the native runtime;
* `webview/webview` or another minimal native WebView library with a stable C API;
* Odin foreign imports for the C bridge;
* Vite with vanilla TypeScript for the example frontend;
* JSON for the initial RPC protocol;
* operating system WebViews:

  * WebView2 on Windows;
  * WKWebView on macOS;
  * WebKitGTK on Linux.

Before implementing, validate that the selected WebView dependency currently supports the target platforms and has a usable C API.

Prefer the smallest dependency surface.

## Target platforms

The architecture must support:

* Linux;
* macOS;
* Windows.

However, the first implementation may target the current development operating system.

Platform-specific decisions must be isolated so support for the other platforms can be added later without rewriting the runtime.

Clearly document which platform has actually been tested.

## Required repository structure

Create a repository with a structure close to:

```text
sleipnir/
├── README.md
├── LICENSE
├── sleipnir.json
├── build.odin
├── runtime/
│   ├── app.odin
│   ├── window.odin
│   ├── commands.odin
│   ├── events.odin
│   ├── protocol.odin
│   └── assets.odin
├── platform/
│   └── webview/
│       ├── bindings.odin
│       └── native/
├── generated/
│   └── assets_generated.odin
├── tools/
│   └── asset_generator/
│       └── main.odin
├── frontend/
│   ├── package.json
│   ├── vite.config.ts
│   ├── index.html
│   └── src/
│       ├── main.ts
│       └── sleipnir.ts
└── examples/
    └── hello/
        └── main.odin
```

You may adjust this structure when Odin package rules require it, but keep the separation between:

* runtime;
* platform integration;
* generated assets;
* frontend SDK;
* example application.

## Public Odin API

Design the smallest useful API.

The example application should look approximately like this:

```odin
package main

import sleipnir "../../runtime"

Greet_Request :: struct {
    name: string,
}

Greet_Response :: struct {
    message: string,
}

greet :: proc(request: Greet_Request) -> Greet_Response {
    return Greet_Response{
        message = "Hello, " + request.name + " from Odin",
    }
}

main :: proc() {
    application, err := sleipnir.create({
        title      = "Sleipnir Hello",
        width      = 1000,
        height     = 700,
        dev_url    = "http://localhost:5173",
        entry_path = "/index.html",
    })

    if err != nil {
        panic("Could not create Sleipnir application")
    }

    sleipnir.command(application, "greet", greet)
    sleipnir.run(application)
}
```

The exact syntax may differ depending on what is realistically possible in Odin.

Prioritize a clean and explicit API over matching the example exactly.

Avoid requiring framework-specific annotations or macros.

## Frontend API

Provide a very small TypeScript SDK.

Expected usage:

```ts
import { invoke, listen } from "./sleipnir";

const result = await invoke<{ message: string }>("greet", {
  name: "Marcos",
});

console.log(result.message);

const unsubscribe = listen<{ count: number }>("counter:tick", event => {
  console.log(event.count);
});
```

Implement at least:

```ts
invoke<TResponse>(
  command: string,
  payload?: unknown
): Promise<TResponse>
```

And:

```ts
listen<TPayload>(
  event: string,
  handler: (payload: TPayload) => void
): () => void
```

## RPC protocol

Use a small JSON message protocol.

JavaScript to Odin:

```json
{
  "id": "request-1",
  "type": "invoke",
  "command": "greet",
  "payload": {
    "name": "Marcos"
  }
}
```

Successful response:

```json
{
  "id": "request-1",
  "type": "response",
  "ok": true,
  "payload": {
    "message": "Hello, Marcos from Odin"
  }
}
```

Error response:

```json
{
  "id": "request-1",
  "type": "response",
  "ok": false,
  "error": {
    "code": "COMMAND_FAILED",
    "message": "The command failed"
  }
}
```

Odin event to JavaScript:

```json
{
  "type": "event",
  "event": "counter:tick",
  "payload": {
    "count": 1
  }
}
```

Requirements:

* each invocation must have a unique ID;
* JavaScript must resolve the correct Promise;
* errors must reject the Promise;
* malformed messages must not crash the native process;
* unknown commands must return a structured error;
* the runtime must log protocol errors in development mode.

## Development mode

Implement a development mode where Sleipnir loads:

```text
http://localhost:5173
```

Expected workflow:

```bash
cd frontend
npm install
npm run dev
```

In another terminal:

```bash
odin run examples/hello
```

The WebView should load the Vite development server and preserve frontend hot module replacement.

The POC does not need to automatically launch Vite.

Document the two-terminal workflow clearly.

## Production asset embedding

The production build must embed the generated Vite `dist` directory into the native executable.

Expected process:

```bash
cd frontend
npm run build

cd ..
odin run tools/asset_generator -- frontend/dist generated/assets_generated.odin

odin build examples/hello -out:sleipnir-hello
```

The asset generator must:

1. recursively inspect the `frontend/dist` directory;
2. include every generated file;
3. preserve relative paths;
4. determine common MIME types;
5. generate valid Odin source;
6. expose an asset lookup function or asset table;
7. handle Vite hashed filenames;
8. fail clearly when the directory does not exist.

Supported MIME types should include at least:

```text
.html
.js
.mjs
.css
.json
.svg
.png
.jpg
.jpeg
.webp
.ico
.woff
.woff2
.ttf
.map
```

Unknown file types may use:

```text
application/octet-stream
```

The generated source can conceptually expose:

```odin
Embedded_Asset :: struct {
    path:         string,
    content_type: string,
    data:         []u8,
}
```

And:

```odin
find_asset :: proc(path: string) -> (Embedded_Asset, bool)
```

Use `#load` where practical.

Do not manually list the Vite output files.

## Embedded frontend loading

In production, load assets without requiring an external HTTP server.

Choose the smallest viable approach supported by the selected WebView library.

Possible approaches include:

* a custom URI scheme;
* an in-memory resource resolver;
* WebView HTML injection with resource interception;
* a loopback HTTP server only as a last resort.

Preferred URL shape:

```text
sleipnir://localhost/index.html
```

or:

```text
sleipnir://app/index.html
```

The implementation must correctly resolve:

```text
/index.html
/assets/index-HASH.js
/assets/index-HASH.css
```

It must also support SPA fallback:

* return the requested asset when it exists;
* return `index.html` for application routes;
* return an actual not-found response for missing static assets where appropriate.

Ensure Vite is configured with a compatible base path.

For example:

```ts
export default defineConfig({
  base: "./",
});
```

Validate the final production build rather than assuming relative paths work.

## Events proof

After the window is created, Odin should periodically emit a counter event:

```text
counter:tick
```

Example payload:

```json
{
  "count": 1
}
```

The frontend must display the latest count.

This proves communication from Odin to JavaScript independently from command responses.

## Demo frontend

Create a minimal interface containing:

* the Sleipnir name;
* a text input;
* a button labelled `Call Odin`;
* the response returned by the `greet` command;
* the latest counter event;
* an indicator showing whether the app runs in development or embedded mode.

Keep the design clean and simple.

Do not spend significant effort on styling.

## Configuration

Create a minimal `sleipnir.json`:

```json
{
  "productName": "Sleipnir Hello",
  "identifier": "dev.sleipnir.hello",
  "build": {
    "devUrl": "http://localhost:5173",
    "frontendDist": "./frontend/dist",
    "assetMode": "embedded"
  },
  "window": {
    "title": "Sleipnir Hello",
    "width": 1000,
    "height": 700,
    "resizable": true
  }
}
```

For the POC, it is acceptable if not every field is consumed automatically.

However:

* document which fields are used;
* do not pretend unsupported configuration works;
* keep configuration parsing separate from the WebView runtime.

## Build workflow

Provide simple commands or scripts for:

### Development

```bash
npm --prefix frontend run dev
odin run examples/hello
```

### Production

```bash
npm --prefix frontend run build
odin run tools/asset_generator -- frontend/dist generated/assets_generated.odin
odin build examples/hello -out:sleipnir-hello
```

A small `Makefile`, shell script or Odin build tool may wrap these commands, but the underlying steps must remain understandable.

Avoid introducing a large CLI in this POC.

## Error handling

Handle at least:

* WebView initialization failure;
* invalid JSON messages;
* unknown commands;
* command execution errors;
* missing embedded assets;
* missing Vite `dist`;
* asset generation errors;
* JavaScript invocation timeout or bridge failure;
* failure to load the development URL.

Do not silently ignore errors.

Return structured RPC errors where possible.

Use clear native logs for errors that cannot be returned to JavaScript.

## Security boundaries

Even though this is a POC:

* only explicitly registered commands may be called;
* do not expose arbitrary Odin procedures;
* do not expose arbitrary shell execution;
* do not enable unrestricted filesystem access;
* block or avoid unexpected external navigation;
* do not evaluate JavaScript received from untrusted frontend payloads;
* separate bridge messages from arbitrary application JavaScript.

Document which security aspects remain unresolved for production use.

## Tests

Add focused tests for parts that can be tested without opening a native window.

Test at least:

* RPC request parsing;
* successful response serialization;
* error response serialization;
* unknown command handling;
* asset path normalization;
* MIME type detection;
* embedded asset lookup;
* SPA fallback behavior.

Do not attempt complicated GUI automation in the initial POC.

## README

The README must include:

1. what Sleipnir is;
2. what this POC proves;
3. supported and tested operating systems;
4. system dependencies;
5. repository structure;
6. development instructions;
7. production build instructions;
8. RPC example;
9. embedded asset explanation;
10. current limitations;
11. next recommended milestones.

Include a concise architecture diagram:

```text
Vite frontend
      │
      │ JSON RPC
      ▼
Sleipnir runtime
      │
      ▼
Native WebView
      │
      ▼
Operating system
```

Also describe production assets:

```text
Vite build
    │
    ▼
frontend/dist
    │
    ▼
asset generator
    │
    ▼
generated Odin source
    │
    ▼
native executable
```

## Definition of done

The POC is complete only when all of the following are true:

* an Odin executable opens a native window;
* the window loads the Vite frontend in development;
* pressing `Call Odin` invokes a registered Odin command;
* the frontend receives and displays the Odin response;
* Odin emits periodic events received by the frontend;
* `vite build` produces a `dist`;
* the asset generator embeds all files from `dist`;
* the production executable loads the embedded frontend;
* the production executable runs without Node.js;
* frontend routing and hashed Vite assets work;
* the implementation includes error handling;
* the repository contains reproducible instructions;
* unsupported features are clearly documented;
* the project does not claim support that has not been tested.

## Working method

Work incrementally.

Use these implementation milestones:

### Milestone 1

Open a native WebView window and load a static HTML string.

### Milestone 2

Load the Vite development server.

### Milestone 3

Implement JavaScript-to-Odin invocation.

### Milestone 4

Implement Odin-to-JavaScript events.

### Milestone 5

Generate Odin source from the Vite `dist`.

### Milestone 6

Load embedded assets in production.

### Milestone 7

Add tests, documentation and build commands.

After every milestone:

1. compile the project;
2. run the smallest relevant test;
3. fix compilation errors before continuing;
4. update the README when the real implementation differs from the plan.

Do not create placeholder implementations and describe them as complete.

Do not leave core runtime behavior as pseudocode.

When an API assumed by this prompt is not supported by the selected WebView library, investigate the real API and implement the nearest viable solution.

Prefer working, explicit code over architectural perfection.

## Final output

At completion, provide:

1. the resulting repository tree;
2. the exact development commands;
3. the exact production build commands;
4. the tested operating system;
5. the generated executable path;
6. a concise list of working features;
7. a concise list of limitations;
8. the next three recommended milestones.

The final result must be a runnable proof of concept, not only a design document.

