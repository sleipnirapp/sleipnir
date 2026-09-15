# Safe external URLs

`sleipnir.shell.openExternal(url)` opens a validated external URL with the operating
system's default handler — and nothing more. It is not shell access: no command runs, no
script is interpreted, no executable path, argument or environment variable is injected. The
OS opener receives the URL as a single, separate `argv` element, so a shell never parses it.

For how capabilities are registered, gated and made available in general, see
[native-capabilities.md](native-capabilities.md) and
[capability-availability.md](capability-availability.md). This page is the usage reference for
one capability.

## API

```ts
import { shell } from "@sleipnir/runtime";

await shell.openExternal({ url: "https://example.com/docs" });
```

- **Method** — `shell.openExternal(request: { url: string }): Promise<void>`
- **Reserved command** — `sleipnir:shell:open-external`
- **Permission** — `shell.openExternal`
- Resolves once the opener has been launched; rejects with a typed
  [`SleipnirError`](error-model.md) if validation or the opener fails.

## Permission & configuration

Deny-by-default: the capability is inert until the grant is present. Declare it in
`sleipnir.json` under `capabilities`:

```jsonc
"capabilities": {
  "shell": { "openExternal": { "schemes": ["https", "http", "mailto"] } }
}
```

- `schemes` **extends** the allow-list; it never narrows the built-in defaults.
- Default schemes are `https`, `http`, `mailto`. The effective allow-list is the union of the
  defaults and the configured `schemes`, and is recorded in the generated contract's
  top-level `urlSchemes` policy (visible via `sleipnir inspect`).
- An unknown group or field in `capabilities` fails config loading — grants are explicit.

## Validation

Validation runs **before** the OS opener is ever reached, so a raw RPC cannot bypass it:

- empty URL, a URL with no scheme, or one containing characters no valid URI may carry →
  `INVALID_URL`;
- a well-formed URL whose scheme is not in the effective allow-list → `URL_SCHEME_DENIED`;
- shell-metacharacter input is rejected as `INVALID_URL` — it never reaches an opener.

## Errors

| Code | When |
| --- | --- |
| `INVALID_URL` | The URL is empty, has no scheme, or contains an invalid URI character. |
| `URL_SCHEME_DENIED` | The scheme is not in the app's allowed set (defaults ∪ configured). |
| `OPEN_EXTERNAL_FAILED` | The OS opener could not launch an otherwise-valid URL. |
| `CAPABILITY_DENIED` | The `shell.openExternal` permission is not granted. |

See [error-model.md](error-model.md) for the shared error envelope and the `code` discriminant.

## Platform backend & availability

The opener is the platform default: `xdg-open` on Linux, `/usr/bin/open` on macOS (0.5.0 port), each
invoked with the URL as a separate `argv` element (no shell, no `sh -c`). No extra dependency is linked.
The capability is `available` on the tested Linux and macOS targets whenever the opener is present; see
[platform-support.md](platform-support.md) for the honest per-capability platform matrix. Windows is
planned, not implemented.
