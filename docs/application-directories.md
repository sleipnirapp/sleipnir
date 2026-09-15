# Application directories

`sleipnir.paths.getApplicationDirectories()` returns the app's logical directories — `data`,
`config`, `cache` and `resources` — as absolute path strings, and nothing more. It is not
filesystem access: obtaining a path and accessing it are separate operations. `paths.read` hands
out the strings only; reading or writing under any of them still requires a scoped `filesystem`
grant. There is no environment dump and no `$HOME` fallback.

For how capabilities are registered, gated and made available in general, see
[native-capabilities.md](native-capabilities.md) and
[capability-availability.md](capability-availability.md). This page is the usage reference for
one capability.

## API

```ts
import { paths } from "@sleipnir/runtime";

const dirs = await paths.getApplicationDirectories();
// dirs.data, dirs.config, dirs.cache, dirs.resources — all absolute paths
```

- **Method** — `paths.getApplicationDirectories(): Promise<Application_Directories>`, where
  `Application_Directories = { data: string; config: string; cache: string; resources: string }`
- **Reserved command** — `sleipnir:paths:get-application-directories`
- **Permission** — `paths.read`
- Takes no input. Resolves with the four roots, or rejects with a typed
  [`SleipnirError`](error-model.md) if a root cannot be resolved or the permission is not granted.

## Permission & configuration

Deny-by-default: the capability is inert until the grant is present. Declare it in
`sleipnir.json` under `capabilities`:

```jsonc
"capabilities": {
  "paths": { "read": true }
}
```

- `paths.read` is a single boolean grant that hands out the directory strings.
- An unknown group or field in `capabilities` fails config loading — grants are explicit.

## Obtaining a path is not filesystem access

This is the capability's keystone invariant (spec §11): a path returned here is inert until a
separate `filesystem` scope covers it.

- `paths.read` grants **no** filesystem scope. Reading or writing under any returned path still
  requires a `filesystem` read/write scope grant — see [filesystem.md](filesystem.md).
- `data`, `config` and `cache` are the identifier-scoped `$APP_DATA` / `$APP_CONFIG` /
  `$APP_CACHE` XDG roots — the same roots the filesystem capability resolves, not a re-implementation.
- `resources` is the running executable's own directory, canonicalized. It is the read-only
  bundled-resource root and always exists.
- No raw environment variable is ever returned, and there is no `$HOME` fallback. An app with no
  configured identifier cannot derive the `$APP_*` roots and surfaces `CAPABILITY_UNAVAILABLE`
  rather than a silent default.

## Errors

| Code | When |
| --- | --- |
| `CAPABILITY_UNAVAILABLE` | No application identifier is configured, or a directory cannot be resolved. |
| `CAPABILITY_DENIED` | The `paths.read` permission is not granted. |

See [error-model.md](error-model.md) for the shared error envelope and the `code` discriminant.

## Availability

The capability is `available` on the tested Linux and macOS targets. On Linux `data`/`config`/`cache`
derive from the XDG base directories; on macOS (0.5.0 port) `data` and `config` derive from
`~/Library/Application Support` and `cache` from `~/Library/Caches` (the Apple convention — XDG variables
are not consulted), each identifier-scoped. `resources` is the executable's directory on both. Windows is
planned, not implemented; see [platform-support.md](platform-support.md) for the honest per-capability
platform matrix.
