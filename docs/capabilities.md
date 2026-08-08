# Capability configuration & permission model

Related: [native-capabilities.md](native-capabilities.md) (the `authorize()` gate that consumes
grants), [filesystem.md](filesystem.md) (fs scope semantics), [platform-support.md](platform-support.md)
(the sibling `build.linkLibraries` schema addition).

An application declares which native capabilities it may use in `sleipnir.json`. This is the app's
**visible, static intent**; the runtime enforces it. The model is deliberately small — no generic
policy language, not Tauri's full permission system.

## Schema (`sleipnir.json`)

```jsonc
{
  "capabilities": {
    "dialog":      { "open": true, "save": true },
    "clipboard":   { "readText": true, "writeText": true },
    "filesystem": {
      "read":  ["$APP_DATA/**", "$APP_CONFIG/**", "$USER_SELECTED/**"],
      "write": ["$APP_DATA/**", "$APP_CONFIG/**"],
      "watch": ["$APP_DATA/**"] // 0.5.0 ticket 12: paths sleipnir.fs.watch.* may observe (separate from read/write)
    },
    // Window & application control exposed to the frontend (0.4.0 ticket 08, prompt §8/§19).
    "window":      { "read": true, "manage": true, "create": true },
    "application": { "read": true, "exit": true },
    // Native menu control exposed to the frontend (0.4.0 ticket 10, prompt §14).
    "menu":        { "read": true, "manage": true },
    // System tray control exposed to the frontend (0.4.0 ticket 11, prompt §17).
    "tray":        { "read": true, "manage": true }
  }
}
```

The `window` / `application` groups gate the `sleipnir.window.*` / `sleipnir.application.*`
TypeScript APIs. `window.read` covers `get`/`list`; `window.manage` covers
`show`/`hide`/`focus`/`close`/`destroy`; `window.create` covers `create`. `application.read`
covers `getInfo`; `application.exit` covers `exit`. The runtime opens the **static startup window**
itself (governed by `App_Config`), so it needs **no** `window.create` grant — only
**frontend-driven** `sleipnir.window.create()` consults `window.create` (prompt §32).

The `menu` group gates the `sleipnir.menu.*` TypeScript API. `menu.manage` covers
`setApplicationMenu`/`setWindowMenu`/`setItemEnabled`/`setItemChecked`/`setItemLabel` (every
operation mutates menu state); `menu.read` is reserved for the menu-inspection surface a later
ticket exposes. **Static** menus declared in Odin need no grant; only **frontend-driven** mutation
consults `menu.manage`. On Linux a menu is an **in-window `GtkMenuBar`**: `setApplicationMenu`
mounts it on the main window, `setWindowMenu` on the named window. A global/shell application menu
bar is **out of scope** (GNOME removed it); the tray menu is a separate surface (ticket 11).

The `tray` group gates the `sleipnir.tray.*` TypeScript API. `tray.read` covers `get`; `tray.manage`
covers `setTooltip`/`setIcon`/`setVisible`/`setMenu`/`destroy`. The tray is created by the runtime
from **static** `App_Config` (like the main window), so there is **no** `tray.create` grant — the
frontend inspects and mutates the tray the application declared, never mints one. `setIcon` takes an
**embedded asset key**, never a host path, so a page cannot bypass filesystem permissions (prompt
§16). A tray action emits `sleipnir:menu:activated` with `source: "tray-menu"`. On a desktop with no
StatusNotifier host the tray is `TRAY_UNAVAILABLE` and `get().available` is `false` — no fake tray.

Added to the `Config` struct and to the **strict allowed-key sets** (the mechanism at
`config/config.odin:196-206`, which already rejects unknown top-level/`build`/`window` fields).
Ship in the **same schema bump** as X3's `build.linkLibraries` (see
[platform-support.md](platform-support.md)) so both land as one coherent change.

## Validation (parse / generate time)

Deny-by-default and strict (prompt §4):

- Undeclared native access is **denied** — a capability with no matching grant fails `authorize()`.
- **Read and write remain separate** scopes.
- Unknown capability groups fail validation.
- Unknown capability fields fail validation.
- Malformed scopes fail validation.
- Decisions are **deterministic**.
- Configuration is **immutable after startup** (see
  [threading-and-lifecycle.md](threading-and-lifecycle.md)).
- Temporary user-selected scopes are stored **separately** (not in config) — see
  [filesystem.md](filesystem.md#user-selected-authorization).

Registration-time config errors surface as `INVALID_CAPABILITY_CONFIG` (a
registration-tier code, not a wire code — [error-model.md](error-model.md)).

## Grants delivery — generated-embedded, runtime never imports config

The **key mechanic**: `sleipnir.json` stays the single source of truth, and the runtime never imports
the config package (preserving the CLI-only config boundary from AGENTS.md).

```text
sleipnir.json  ──(generate / build reads it)──▶  generated/capabilities.odin  (Odin literal value)
                                                          │
                                       runtime imports the generated package
                                                          │
                                     F1 authorize() reads it at startup
```

- `generate` / `build` reads the `capabilities` block and emits an Odin capability-config value into
  the **`generated/` package** (the named Odin collection X3 established — see
  [platform-support.md](platform-support.md)). The runtime imports it; `authorize()` reads it once at
  startup.
- This keeps `sleipnir.json` the single source (§4), avoids runtime→config coupling, is
  deterministic, and is validated at generate time so the runtime trusts it.
- A binary built **without** generating → no grants → **deny-all** (secure default).

Emission mechanics (read `sleipnir.json` → emit `generated/capabilities.odin` → embed via the
`generated:` collection) are owned by [application-contract.md](application-contract.md) (C2/C3);
`build` runs the config-embed step like asset packing so grants stay current.

*(Rejected alternatives: an `App_Config` Odin struct as source — makes Odin authoritative and leaves
`sleipnir.json`'s block redundant; runtime parsing `sleipnir.json` — breaks the CLI-only boundary and
needs the manifest at runtime.)*

## Permission names

Capability entries declare a required `permission` string (e.g. `dialog.open`, `clipboard.readText`,
`filesystem.read`); `authorize()` checks the grant for that permission. Filesystem read/write are
distinct permissions with distinct scope lists.

## Filesystem scopes

Scopes are **glob strings** in config, resolved by the filesystem capability to `(canonical-root,
mode)` pairs. `$USER_SELECTED` is a valid scope value that **gates** dynamic per-path authorization
(see [filesystem.md](filesystem.md)). Path-variable and containment semantics live in
[filesystem.md](filesystem.md); this doc only fixes that the scopes are declared here, per read/write.

## Surfacing

Capability configuration appears in both `inspect` output and the generated contract (`grants`,
`permissions`, `filesystemScopes` keys — see
[application-contract.md](application-contract.md#contract-json-schema)). `inspect` also validates
that the compiled-in `App_Config.identifier` matches `sleipnir.json`'s `identifier` (the identifier
is used to derive `$APP_*` roots — see [filesystem.md](filesystem.md#path-variables)).

## Example: the Notes app's declaration

Notes declares exactly what it uses, proving minimal deny-by-default (see the Notes workflow in
[typescript-api.md](typescript-api.md#notes-validation-workflow)):

```jsonc
"capabilities": {
  "dialog":     { "open-file": true, "open-directory": true, "save-file": true },
  "clipboard":  { "write-text": true },                 // copy only — no read-text
  "filesystem": { "$USER_SELECTED": ["read", "write"] } // import reads, export writes
}
```

No `clipboard.read-text` (nothing pastes into Notes); no `$APP_*` scopes (the SQLite store is opened
internally, not through the fs capability); no `App_Config.identifier` (Notes declares no `$APP_*`
roots — add the field only when a scope needs it). Removing any one grant must break the matching
action with `CAPABILITY_DENIED` — the deny-by-default proof in the
[Definition of done](implementation-running-order.md#definition-of-done).
