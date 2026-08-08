# Filesystem capability

Related: [native-capabilities.md](native-capabilities.md) (the gate), [capabilities.md](capabilities.md)
(scope declaration), [error-model.md](error-model.md) (fs codes),
[application-contract.md](application-contract.md) (the `Bytes` contract type).

A new Odin package **`sleipnir/capabilities/filesystem`** wraps filesystem access with
authorization. It does **not** replace Odin's standard filesystem library for trusted internal code
(e.g. the Notes SQLite store opens its DB directly). This is **application-level capability
enforcement, not OS sandboxing** (prompt §22).

## Methods

Only what real `0.3.0-alpha` workflows need:

```text
readText  readBytes  writeText  writeBytes  exists  listDirectory  createDirectory  removeFile
```

Reserved commands: `sleipnir:fs:read-text`, `:read-bytes`, `:write-text`, `:write-bytes`, `:exists`,
`:list-directory`, `:create-directory`, `:remove-file` (permission `filesystem.read` or
`filesystem.write` as appropriate). Backing calls: `os.read_entire_file` / `write_entire_file` /
`exists` / `read_all_directory_by_path` / `make_directory` / `remove`.

TypeScript contract shapes (prompt §7, folded verbatim):

```ts
interface WriteTextOptions { create?: boolean; truncate?: boolean; }
interface DirectoryEntry {
  name: string;
  path: string;
  kind: "file" | "directory" | "symlink" | "other";  // via per-entry lstat (accurate .symlink)
}
```

`readBytes`/`writeBytes` use the [`Bytes`](#binary-transport) type.

## Path variables

`$APP_DATA`, `$APP_CONFIG`, `$APP_CACHE`, `$USER_SELECTED` — only variables mappable safely on Linux
(prompt §8). The three `$APP_*` roots resolve **once at startup** from Odin's XDG helpers +
a new `App_Config.identifier`:

```text
$APP_DATA   = os.user_data_dir()   / <identifier>
$APP_CONFIG = os.user_config_dir() / <identifier>
$APP_CACHE  = os.user_cache_dir()  / <identifier>
```

- Add `identifier: string` to `App_Config`. An app declaring any `$APP_*` scope must set it; `inspect`
  validates `App_Config.identifier == sleipnir.json` `identifier`.
- **Add the "ignore non-absolute `XDG_*`" check** that Odin's `_xdg_lookup` omits (a security-relevant
  gap in the stdlib helper).
- If `$HOME` is unset → structured `CAPABILITY_UNAVAILABLE`, **no silent fallback**.

`$USER_SELECTED` is dynamic — see [user-selected authorization](#user-selected-authorization).

## Resolution algorithm (prompt §8, nine steps)

Every operation runs:

```text
1. parse the logical path
2. resolve the path variable to its root
3. filepath.clean (normalize; reject malformed)
4. identify the required access mode (read | write)
5. check declared scopes + the temporary-auth store
6. canonicalize the relevant boundary          (see below)
7. reject traversal and symlink escape
8. perform the operation
9. return a structured result
```

### Canonicalization & symlink-escape → realpath + component-prefix check

- Canonicalize the boundary root once (`os.get_absolute_path` — a real symlink-resolving realpath on
  Linux) and each requested target the same way. Accept **only if the canonical target is
  component-wise prefixed by the canonical root** — so `/data-evil` is *not* under `/data` (a plain
  string-prefix check would wrongly accept it).
- Because `os.get_absolute_path` **fails on non-existent paths**, writes/creates/removes canonicalize
  the **nearest existing ancestor**, then lexically `clean`-append the remaining leaf, **rejecting any
  `..` in the remainder** and re-checking containment.
- All stdlib, no libc.

**TOCTOU is accepted and documented.** The check→open window is fine for the app-level threat model.
The race-free `openat` + `O_NOFOLLOW` component walk is **deferred as post-0.3.0 hardening** (heavier,
needs fd-based read/write, and `openat2(RESOLVE_BENEATH)` isn't wrapped in Odin yet).

## Scope model

- A scope is a `(canonical-root, mode)` pair. `$APP_DATA/**` = "canonical target under canonical
  `$APP_DATA` root" via the component-wise prefix check (custom logic — `filepath.match` has no `**`;
  arbitrary mid-path globs are deferred).
- **Read and write scopes are separate.**
- **Watch scopes are a third, separate list** (`capabilities.filesystem.watch`, 0.5.0 ticket 12): a
  filesystem watcher (`sleipnir.fs.watch.*`) may only watch a path contained by a declared watch scope,
  checked through the *same* realpath + component-prefix containment (so a symlink cannot escape it) and
  gated by the `filesystem.watch` permission. Watching is deliberately independent of read/write — a
  watch scope grants observation of change events, never file contents. Temporary user-selected grants do
  **not** extend to watching; only the configured watch scopes do.
- **Selected file vs selected directory scopes are distinct** (see below): a selected file must not
  authorize its siblings; a selected directory must not authorize its parent.

## User-selected authorization

**Source: S5.** A path returned by a dialog is **not** globally trusted and does **not** mutate static
config. The app authorizes it explicitly, temporarily, and revocably.

### API — `fs.authorizeUserPath` (fs owns the grant; dialogs stay pure)

```ts
interface PathAuthorization {
  id: string;
  path: string;
  access: "read" | "write" | "read-write";
  kind: "file" | "directory";
  revoke(): Promise<void>;
}

const auth = await sleipnir.fs.authorizeUserPath({ path: file.path, access: "read" });
try {
  const content = await sleipnir.fs.readText(file.path);
} finally {
  await auth.revoke();
}
```

The flow is visible and explicit (prompt §9): dialog returns a path → `authorizeUserPath` → use
`fs.*` → `revoke()` in `finally`. **Dialogs grant nothing.** Because functions can't cross the wire,
the SDK builds `revoke()` around the `id` (→ `sleipnir:fs:revoke-path {id}`). The combined
`openFile({authorize})` form is **not** maintained as a second surface (may reappear later as
documented sugar only).

Commands: `sleipnir:fs:authorize-path`, `sleipnir:fs:revoke-path`.

### Gating — a declared `$USER_SELECTED` scope

`authorizeUserPath({access})` requires the app to have declared `$USER_SELECTED` in its
`filesystem.read` / `filesystem.write` config for that mode, else `CAPABILITY_DENIED` — the same F1
gate that covers static scopes. Deny-by-default and uniform; the config scope *is* the app's declared
intent, visible in `inspect`/contract.

### Store & lifecycle

- **Synchronized** temporary-auth registry; IDs a monotonic counter (`auth-<n>`); **separate** from
  static config scopes; **never persisted**.
- Grant shape: `access ∈ {read, write, read-write}`; `kind ∈ {file, directory}`:
  - **file → exact canonical path** (siblings denied);
  - **directory → recursive boundary root** (parent denied).
- Canonicalized at grant time (write targets that don't exist yet use the nearest-existing-ancestor
  rule); **re-canonicalized per operation** to guard against a later symlink swap inside a granted
  directory.
- Belongs to one app instance; temporary; **repeated revoke is safe**; unknown id → the revoke
  succeeds as an **idempotent no-op** (no error code — see [error-model.md](error-model.md)).
- **Shutdown revokes all** temporary auths, before app state is freed (see
  [threading-and-lifecycle.md](threading-and-lifecycle.md)).

S4's containment check (step 5 above) consults this store: a granted `(root, access, kind)` entry
authorizes a target alongside the static scopes.

## Binary transport (`Bytes`)

**Source: S6.** Binary data (`readBytes`/`writeBytes`) rides as a **base64 string inside the existing
JSON payload** — no second transport (prompt §2), **no `PROTOCOL_VERSION` bump** (stays `1`; the
envelope is unchanged, only string content).

- TypeScript app code sees **`Uint8Array`**; the base64 ⇄ `Uint8Array` conversion is hidden in the
  generated wrapper (TS) and `core:encoding/base64` ⇄ `[]u8` (Odin).
- Modeled as a **first-class `Bytes` contract type** (a Sleipnir distinct type over `[]u8`) → maps to
  `Uint8Array` in TS + base64 on the wire. Reusable (events/tasks could carry bytes later) and it
  **prevents a bare `[]u8` from marshalling as a JSON number array**. A plain `[]u8` used as a
  contract field is therefore **rejected** by the type system (must use `Bytes`) — see
  [application-contract.md](application-contract.md#the-type-system-c1).
- Accepted cost: ~33% size overhead + encode/decode — fine for the modest files a Notes import
  handles. (Rejected: true binary transport — a new bridge channel + breaking protocol bump for what
  base64 already serves.)

## Errors

`CAPABILITY_DENIED`, `PATH_NOT_ALLOWED`, `PATH_TRAVERSAL`, `PATH_NOT_FOUND`, `INVALID_PATH`,
`SYMLINK_ESCAPE`, `READ_FAILED`, `WRITE_FAILED`, `DIRECTORY_READ_FAILED`, `DIRECTORY_CREATE_FAILED`,
`REMOVE_FAILED`, `CAPABILITY_UNAVAILABLE`. All catalogued in [error-model.md](error-model.md). fs
error responses must not leak absolute canonical paths beyond what the caller supplied.

## Security posture (stated plainly)

This is **application-level enforcement**, not OS sandboxing (prompt §22). Traversal and symlink
escape are rejected by realpath + component-prefix containment; the check→open TOCTOU window is
documented and accepted; the `openat`-walk hardening is post-0.3.0. Read and write are separate;
selected files never authorize siblings; selected directories never authorize parents; temporary
authorizations are never persisted and are all revoked at shutdown.
