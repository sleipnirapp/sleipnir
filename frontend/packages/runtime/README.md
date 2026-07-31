# @sleipnir/runtime

The framework-agnostic frontend SDK for the [Sleipnir](../../../README.md) desktop
runtime. No React/Vue/Svelte or state-management dependency; ships as ESM with
`.d.ts` declarations.

```ts
import { invoke, listen, once, runtimeInfo, isSleipnir, SleipnirError } from "@sleipnir/runtime";

// Call a registered Odin command. Rejects with a typed SleipnirError.
const { message } = await invoke<{ message: string }>("greet", { name: "Ada" });

// Give up if the runtime does not answer in time.
await invoke("slow", undefined, { timeout: 5_000 });

// Subscribe to Odin-emitted events; the return value unsubscribes.
const off = listen<{ count: number }>("counter:tick", (p) => console.log(p.count));
once("ready", () => console.log("runtime ready"));
off();

// Read the startup handshake facts (protocol/runtime version, mode, platform).
const info = await runtimeInfo();

if (!isSleipnir()) console.warn("not running inside a Sleipnir WebView");
```

## Errors

Every rejection is a `SleipnirError` with a `kind` that classifies the failure, so
callers branch on `kind` rather than string-matching `code`:

| `kind` | meaning |
| --- | --- |
| `bridge` | malformed / unreachable / version-incompatible native bridge |
| `unknown-command` | no command registered under that name |
| `invalid-request` | the request payload failed to decode |
| `runtime` | an internal runtime failure |
| `command` | an application command returned its own error |
| `timeout` | the request outlived its `timeout` option (client-side) |

## Development

```sh
npm run build   # tsc -> dist/ (ESM + .d.ts)
npm test        # build, then Node's built-in runner over test/*.test.mjs
```

The package is a workspace of the frontend; `make test-frontend` from the repo root
runs the suite. The Vite app consumes the SDK by its package name via an alias to
`src/index.ts`, so the embedded production build bundles it with no separate step.
