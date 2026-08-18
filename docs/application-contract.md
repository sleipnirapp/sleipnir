# Application contract, type system & generation

Related: [error-model.md](error-model.md) (`"errors"` list), [typescript-api.md](typescript-api.md)
(the generated wrapper surface), [platform-support.md](platform-support.md) (the CLI build substrate).

The contract is a **deterministic, machine-readable description** of the app and every exposed native
capability. The same walk that produces it also produces the TypeScript wrappers — one source, no
hand-mirroring.

## Type-source without reflection (F2 — the root decision)

**The Odin `Req`/`Res` (and event/task payload) struct is the single source of truth.** No parallel
hand table, no source parser. Extract it by **build-time introspection**, never at dispatch.

1. **Capture at registration, hot path unchanged.** `command()`/`capability()`/`register_event()`/
   `register_task()` already hold the concrete types (today `command()` erases them into `rawptr` at
   `commands.odin:100`). Add `req_info, res_info: ^Type_Info` (from `type_info_of(Req/Res)`) to each
   registry entry — one `type_table` lookup **at registration/startup**, off the per-request path.
   `dispatch` keeps using `handler` + `adapter` verbatim.

2. **Extraction is headless via a build define — `run()` diverts.** The CLI compiles the app with
   `-define:SLEIPNIR_MODE=generate`. In that mode the lifecycle runs `create → app's own registration
   → dump contract → exit`, **never opening a WebView** (prompt §16 "no GUI launch"). The app's
   `main()` is **unchanged** — the divert lives inside `run()`. The generate binary therefore reflects
   over the *exact* registry production serves from → **registered set ≡ served set ≡ generated set**.

3. **Reflection is build-time only.** The `core:reflect` walk (`struct_fields_zipped` /
   `struct_field_types` / `struct_tag_get(...,"json")`) runs **only** in the generate binary, not in
   dispatch. This is compatible with "no runtime reflection": that constraint governs the *routing*
   layer, and dispatch already calls `json.marshal`/`unmarshal` per request — fully reflective, over
   the *same* `json:"…"` tags. Generate-time reflection is *strictly less* runtime reflection than what
   already ships, over the same tags → **wire format and generated contract cannot desync.**

4. **Wire names come from the existing `json:"…"` tags** (read via reflect at generate time). No
   second naming mechanism. Named/`distinct` types are unwrapped with `type_info_base` before the
   `Type_Info_Struct` assertion.

This mechanism feeds C1 (the variant classification the walk applies), C2/C3 (which consume the
descriptor + the divert), and the capability/event/task registries (same capture pattern).

## The type system (C1)

One deliberately-limited model, walked from `Type_Info` at generate time; JSON-native mappings; one
model shared by application commands, native capabilities, events, and tasks.

### Mapping table

| Odin | Wire | TypeScript |
|---|---|---|
| `bool` | boolean | `boolean` |
| `i8…i32`, `u8…u32`, `f32`, `f64` | number | `number` |
| `i64` / `u64` | number | `number` **+ documented >2^53 caveat** (apps needing exact large values use a string field) |
| `string` | string | `string` |
| `enum { Info, Warning, Error }` | **member-name string** `"Warning"` | `"Info" \| "Warning" \| "Error"` (string-literal union) |
| `struct` | object | `interface` (nested recurse) |
| `[]T` / `[N]T` | array | `T[]` |
| `Maybe(T)` field | omitted-when-`None` | **optional `foo?: T`** |
| `Bytes` (distinct `[]u8`, from S6) | **base64 string** | `Uint8Array` |

- **Enums → member-name strings** (not numeric): readable, self-documenting, and **stable if the enum
  is reordered/renumbered**. **Implementation flag:** the wire marshalling must emit enum *names*; if
  `core:encoding/json` defaults to the numeric value, the generated/adapter marshalling adds enum-name
  handling via `reflect` (the name is available from the enum `Type_Info`). **Verify
  `json.marshal`'s enum default during implementation.**

### Rejected — `UNSUPPORTED_CONTRACT_TYPE` naming `Parent.field`

Raw pointers, procedure values, native handles, allocators, opaque platform objects, **all maps** (not
in §15's set — use a struct or array of pairs), arbitrary unions, and a **bare `[]u8`** (must use
`Bytes`, else it would bloat to a JSON number array). Each rejection names the parent type + field. The
`Type_Info`-variant switch makes this natural.

**Self-referential types are supported** (0.4.0 ticket 12). A field that reaches back to a struct still
being registered — only legal in Odin through a slice or `Maybe`, never a bare embed — resolves to that
struct's name, producing a recursive TS interface (e.g. `Menu_Item_Request { children: Menu_Item_Request[] }`
for nested submenus). The walk stays finite because the outer frame owns the single registration; the
inner reference only needs the name.

## Generation output (C2)

The Odin generate binary **renders both JSON and TS itself** (it already holds the `Type_Info` walk;
TS is produced by string templates in the same binary). No Node/TS renderer runs at generate time.

### File layout — the §13 three-file split, partitioned by nature

The `sleipnir:*` capability set is **fixed by the runtime and identical across every app**; app
commands/events/tasks are not. Output partitions by *nature*, not by app (this is X2's placement split
made concrete — see [typescript-api.md](typescript-api.md)):

**Universal slice — committed in the SDK package** `packages/runtime/src/generated/` (TS only, no
JSON):
- `sleipnir-runtime-contract.ts` — types for the `sleipnir:*` capabilities, tasks (`sleipnir:task:*`),
  runtime/window/menu/tray/lifecycle events, plus the runtime error-code union.
- `sleipnir-runtime-api.ts` — the `dialog` / `clipboard` / `fs` / `application` / `window` / `menu` /
  `tray` wrappers (named exports), importing the types + `invoke` from the hand-written primitives.
  The `window` namespace is re-composed in `src/window.ts` with its two non-capability specials
  (`current()` — the reserved `sleipnir:window:current` command — and `list()`'s array unwrap).
- Refreshed only when the **runtime capability set** changes, from the dedicated maintainer reference
  app `tools/contract_reference` (it registers exactly the full built-in `sleipnir:*` set and nothing
  app-specific, so the slice never depends on an example):
  `sleipnir generate --runtime frontend/packages/runtime/src/generated tools/contract_reference`.
  Determinism ⇒ regeneration is byte-identical → a CI `generate --runtime --check … tools/contract_reference`
  keeps the committed slice honest against the served registry.

**Per-app slice — regenerated into the app tree** `<app>/frontend/src/generated/` (what a normal
`sleipnir generate` writes; never mutates the SDK):
- `sleipnir-contract.json` — the **whole-app** machine contract (both the `sleipnir:*` universal
  entries *and* the app's commands/events/tasks + that app's grants / fs scopes).
- `sleipnir-contract.ts` — data interfaces + enums + error-code union for the **app's own**
  commands/events/tasks (does not re-declare universal types).
- `sleipnir-api.ts` — the `commands.<group>.<name>` app-command wrappers + app event/task wrappers,
  importing app types from `./sleipnir-contract.ts` and `invoke`/`listen` from `@sleipnir/runtime`.

Both slices come from the **same** `Type_Info` walk and the **same** emit code, filtered by whether the
name is under the reserved `sleipnir:` prefix → **one generator, not two**. This kills the hand-written
duplication in `examples/notes/frontend/src/api.ts`.

### Contract JSON schema

Top-level keys (the §13 required list; exact field spelling below is authoritative):

```jsonc
{
  "schemaVersion": 1,                    // contract-schema version, distinct from runtime/protocol
  "note": "generated by `sleipnir generate` — do not edit",   // "marked as generated" (no timestamp)
  "application":     { "name": "...", "version": "...", "identifier": "...",
                       "lifetime": "exit-on-last-window-close", "startup": "visible" },  // 0.4.0 §24; lifetime/startup omitted for a pre-0.4 spec
  "runtimeVersion":  "0.3.0-alpha",      // RUNTIME_VERSION (X4)
  "protocolVersion": 1,                  // PROTOCOL_VERSION stays 1 (S6/X4)
  "sdkCompatibility":"@sleipnir/runtime",                     // X2 identity
  "windows":      { "main": { "initial": true, "closeBehavior": "destroy",     // 0.4.0 §24: statically-declared windows, id-sorted
                     "participatesInLifetime": true, "route": "/index.html" } },
  "defaultWindow":"main",                // 0.4.0 §24: primary window ("" when windowless)
  "tray":         { "enabled": false, "id": "" },            // 0.4.0 §24: static tray declaration
  "types":        { "<TypeName>": { "<field>": { "type": "...", "optional": false } } },
  "enums":        { "<EnumName>": ["Info", "Warning", "Error"] },              // member names (C1)
  "errors":       ["<CODE>"],            // wire-tier error catalog (single source = X5)
  "commands":     { "notes:create": { "request": "...", "response": "..." } },
  "capabilities": { "dialog.openFile": { "command": "sleipnir:dialog:open-file",
                     "request": "OpenFileOptions", "response": "OpenFileResult",
                     "permission": "dialog.open", "implementedBy": "odin",
                     "platforms": { "linux": "tested", "macos": "planned", "windows": "planned" } } },
  "events":       { "<name>": { "payload": "...", "scope": "app" } },          // "app" | "runtime"
  "tasks":        { "<name>": { "request": "...", "result": "...", "events": [] } },
  "permissions":  ["dialog.open"],
  "grants":       { },                   // configured capability grants (X1, per-app sleipnir.json)
  "filesystemScopes": [ { "root": "...", "mode": "read" } ],                   // fs scopes incl. "watch" mode (S4, 0.5.0 §7)
  "urlSchemes":       ["https", "http", "mailto"],                            // safe-external-URL policy (0.5.0 §6/§19; [] unless shell.openExternal granted)
  "deepLinkSchemes":  ["myapp"],                                             // deep-link scheme policy (0.5.0 §7/§19; [] unless deepLinks.read granted)
  "platforms":    { "linux": "tested", "macos": "planned", "windows": "planned" }
}
```

### 0.4.0 declarative metadata & schema version (ticket 12, §24/§37)

0.4.0 adds the application's static *posture* to the whole-app JSON, derived from the immutable
`App_Config` at generate time (so it is deterministic and handle-free — never runtime state):

- `application.lifetime` / `application.startup` — the declared lifetime policy and startup mode, as
  kebab wire spellings. Omitted entirely for a pre-0.4 spec that sets neither, so the older application
  shape stays byte-stable.
- `windows` — the statically-declared windows (the main window today), keyed by id and id-sorted; a
  windowless startup declares none. Windows created later through `sleipnir:window:create` are the
  **dynamic** side and never appear here — this is the static/dynamic distinction §24 asks for.
- `defaultWindow` — the primary window's id (`""` when windowless).
- `tray` — the static tray declaration (`enabled` + `id`); the tray *control* capabilities appear under
  `capabilities` regardless, and the live tray state is never in the contract.

The window/menu/tray/application **capabilities, commands and events** are not special-cased: they flow
from the same registry walk as any capability/event, so `sleipnir:*` platform availability rides each
capability's `platforms` block and the lifecycle/window/menu event payloads land in `types`.

**Schema version stays `1`.** Every 0.4.0 change is *additive* — new keys inside `application`, new
top-level `windows` / `defaultWindow` / `tray`, and new capability/event/error entries. A 0.3.0 consumer
that ignores unknown keys still reads a 0.4.0 contract, so the schema is not incompatible and §37's rule
("increment only if incompatible or semantics require it") keeps it at 1. `PROTOCOL_VERSION` likewise
stays 1 — the wire framing is unchanged.

### 0.5.0 native capability library (ticket 17, §19/§20/§30)

0.5.0 adds nine native capabilities (notifications, global shortcuts, drag-and-drop, safe external
URLs, deep links, filesystem watchers, richer window controls, richer dialogs, application
directories, + clipboard extensions). **Almost none of them touched the generator.** Each capability
registered its command / permission / request+response types / events through `register_builtins`, and
`build_spec` walks the live registries — so the new `capabilities`, `events`, `errors` and
`permissions` entries flowed into both the whole-app JSON and the universal TS slice with **no
capability-specific generator code**, exactly as 0.4.0's window/menu/tray did. The one generic
generator extension came from ticket 12 (filesystem watchers): the TS emitter grows a nested
`fs.watch.*` namespace for 4-segment capability names, done additively so every existing
`group.leaf` method stays byte-identical.

**Configured policies — kept as top-level lists, not nested under the capability entry.** Three
capabilities carry a *configured allowlist* the contract must record (§19 "configured policies are
included"):

- `filesystemScopes` — read / write / **watch** roots (`mode` ∈ `read | write | watch`); the 0.5.0
  watcher scope is just a third mode on the existing list.
- `urlSchemes` — the effective safe-external-URL allowlist (fixed defaults ∪ configured extras) when
  `shell.openExternal` is granted, else `[]`.
- `deepLinkSchemes` — the declared deep-link schemes when `deepLinks.read` is granted, else `[]`. The
  schemes *are* the grant (no default scheme), emitted in declared order.

§19 illustrates a *conceptual* entry that nests `allowedSchemes` **under** `capabilities.shell.openExternal`.
Ticket 17 deliberately kept all three policies as **top-level lists beside `filesystemScopes`** instead:
02's keystone is that the generic `Capability_Spec` carries no capability-specific field, and nesting
per-capability policy arrays would reintroduce exactly that. The requirement ("configured policies are
included") is satisfied either way; the top-level shape is smaller and avoids a per-entry refactor
(AGENTS.md). Same reasoning for **availability**: static per-capability platform availability rides each
`capabilities.*.platforms` block, and the *dynamic* availability model (`available` / `unavailable` /
`unsupported` / `permission-denied`, ticket 02 §2) is a **runtime query**
(`sleipnir:runtime:get-capability` / `:list-capabilities`), never baked into the static contract — a
probe result is machine-dependent and would break determinism.

**Long-lived resource types** (watchers, shortcuts) surface as ordinary generated TS types
(`File_Watcher`, `Shortcut`, …) returned by their capability methods; the SDK's hand-written
availability helpers (`runtime.getCapability` / `listCapabilities`, `CapabilityInfo`,
`CapabilityStatus`) consume the two reserved introspection commands, matching how handshake and task
control stay hand-written (ticket 02).

**Schema version stays `1`; protocol version stays `1`.** Every 0.5.0 change is *additive* — new
`capabilities` / `events` / `errors` / `permissions` / `grants` entries, and the two new top-level
policy lists (`urlSchemes`, `deepLinkSchemes`). A consumer that ignores unknown keys still reads a
0.5.0 contract, so §37's rule keeps `schemaVersion` at 1; the wire framing is unchanged, so
`PROTOCOL_VERSION` stays 1.

### Namespace → wrapper mapping (the "safe namespace mapping", §14)

Split the wire name on `:`.

- **Capabilities:** drop the leading `sleipnir` segment; remaining segments become object nesting; the
  final kebab segment → camelCase leaf. `sleipnir:dialog:open-file` → `dialog.openFile`;
  `sleipnir:fs:read-text` → `fs.readText`.
- **App commands:** first segment = group, second = leaf. `notes:create` → `commands.notes.create`.
- Any segment that is not a valid JS identifier after camelCasing → **generation fails**, naming the
  offending wire name.
- Commands and events live in **separate namespaces** — a command and an event may share a name
  without colliding.

### Determinism

- **Ordering:** top-level collections (`types`, `commands`, `capabilities`, `events`, `tasks`,
  `enums`) and every generated map are **name-sorted** (byte-stable keys); struct fields keep
  **declaration/offset order** from `Type_Info_Struct`; arrays keep semantic order. No timestamps, no
  random, no machine paths (the config-relative identifier/scopes are content, not host paths).
- **Formatting:** the generator owns its own printer (no external formatter). JSON and TS both
  2-space indent, `\n` newlines, single trailing newline, no BOM. Output must `tsc`-compile.
- **Marked as generated:** every `.ts` opens with `// Code generated by \`sleipnir generate\`. DO NOT
  EDIT.`; the JSON carries the `"note"` field above. Neither carries a timestamp or path →
  regeneration is a byte-level no-op.
- **Collisions fail:** two entries resolving to the same wrapper path or the same wire name **abort
  generation** with an error naming both sources (a generate-time non-zero exit — a CLI failure, not an
  X5 runtime code). Unsupported types abort with `UNSUPPORTED_CONTRACT_TYPE` naming `Parent.field`.

## CLI: `generate` & `inspect` (C3)

Both verbs compile the app **once** as a headless `-define:SLEIPNIR_MODE=generate` binary (F2's
divert — no WebView) and select the action by a **runtime argument**, so one compile serves
`generate` / `--check` / `inspect`. The CLI is a thin orchestrator: self-bootstrap → compile → run →
surface the exit code.

```
sleipnir generate [project] [--runtime] [--check]
sleipnir inspect  [project]
```

1. **Output handoff — the binary writes its own files, given the output dir as a plain runtime
   argument.** The binary already holds every rendered byte + the path-layout logic; the CLI forwards
   a directory and surfaces the exit code (never parses the contract). The two-slice split becomes
   *which directory the CLI passes* — no recompile.
2. **App slice vs universal slice.** Bare `sleipnir generate [project]` regenerates the three files
   into `<app>/frontend/src/generated/` and **never touches the SDK package**. `sleipnir generate
   --runtime` (maintainer-only) walks a tiny **internal reference app** carrying just the built-in
   `sleipnir:*` set and rewrites `packages/runtime/src/generated/`. Same orchestration for both → one
   code path.
3. **`inspect` shares generate's exact registry walk.** One divert produces the in-memory contract,
   then branches: `generate` writes the deterministic file set; `inspect` prints the §17 human report
   (from the live registry, never the stale committed JSON) → a name can't appear in `inspect` but be
   missing from `generate`.
4. **Stale detection — `--check`** regenerates in memory and byte-compares, exit non-zero on any diff /
   missing file, writes nothing. Determinism makes it exact (no false positives). This is the **sole**
   staleness mechanism + CI drift guard (`generate --check`, `generate --runtime --check`), git-free.
5. **Self-bootstrap (no frontend build).** Prep is two deterministic emits: always (re)write
   `generated/capabilities.odin` from `sleipnir.json` (grants + identifier — see
   [capabilities.md](capabilities.md)); emit an **empty** asset holder *only if absent* (a real archive
   from a prior `build` is left untouched). Then `odin build
   -define:SLEIPNIR_MODE=generate -collection:generated=<dir>/generated` + `linkLibraries` (see
   [platform-support.md](platform-support.md)) → run. **Ordering: emit `capabilities.odin` → stub
   assets if needed → compile → run.** The binary reads the embedded grants exactly as production
   `authorize()` does, so the contract's grants can't drift from what the runtime enforces.
6. **Validate-then-write; the binary owns the identifier check for both verbs.** The binary builds the
   full contract in memory and runs **every check** — permission validity, contract-type support
   (`UNSUPPORTED_CONTRACT_TYPE`), namespace-mapping validity, wrapper-path/wire-name collisions, and
   `App_Config.identifier == config identifier` — **before** writing anything. On failure it prints the
   offending source and exits non-zero, leaving on-disk files **untouched** (a half-written tree would
   poison the next `--check`).

Every external command is printed before it runs; any failing step aborts non-zero with a clear
message. Generate/inspect failures are **CLI-level non-zero exits**, not X5 wire codes.

### `sleipnir inspect` report (prompt §26)

The human report is rendered by `render_inspect` as a pure function of the shared `contract.Spec`
(the same walk `generate` uses — never a separate inspection model) plus a few live facts: the
lifecycle status, the tray's visibility, and its static menu size. The sections are authoritative:

```text
Application: Sleipnir Notes
Version: 0.3.0-alpha
Runtime: 0.3.0-alpha
Protocol: 1
Platform: linux

Lifecycle:                    # live status + the declared policy
  status      created         # inspect never starts the loop, so the app sits in Created
  lifetime    exit-on-last-window-close
  startup     visible

Windows:                      # statically-declared windows (dynamic window.create ones are not shown)
  main
    initial                  true
    close behavior           destroy
    participates in lifetime true
    route                    /index.html

Tray:                         # `(none)` when the app declares no static tray
  id       main
  enabled  true
  visible  true

Menus:                        # only the static tray menu exists at generate time; app/window menus are frontend-set
  application  none
  tray         3 items

Enabled capabilities:         # granted permissions (deny-by-default), dotted, sorted; `(none)` when nothing is granted
  dialog.open
  ...

Availability:                 # 0.5.0 §2: each capability's runtime status, SEPARATE from "Enabled" (enabled ≠ available)
  shell.openExternal             available
  deepLinks.getInitial           unavailable   the "deepLinks.getInitial" capability backend is not available on this system
  ...                            # non-available rows carry a short, user-safe reason; states: available / unavailable / unsupported / permission-denied

External URL schemes:         # 0.5.0 §21: the shell.openExternal allowlist (defaults ∪ configured); omitted when empty
  https
  ...

Deep-link schemes:            # the deepLinks.read allowlist (the schemes ARE the grant); omitted when empty
  sleipnir-demo

Filesystem scopes:            # read/write scopes only; omitted when the app declares none
  read  $APP_DATA/**
  write $APP_DATA/**

Filesystem watch scopes:      # the distinct filesystem.watch scope list (ticket 12); omitted when empty
  $APP_DATA/**

Native TypeScript APIs:       # namespace-mapped names, one per registered sleipnir:* capability
  sleipnir.dialog.openFile
  ...

Long-lived resources:         # 0.5.0 §21: capability-owned resources that must be released; `(none)` when none
  File_Watcher  fs.watch (release with fs.watch.stop)
  Shortcut      shortcuts (release with shortcuts.unregister)

Platform support:
  linux   tested
  macos   planned
  windows planned
```

The **Availability** section is computed by the same `list_capabilities` model the
`sleipnir:runtime:list-capabilities` query serves (platform → probe → permission precedence, §2) — so
availability stays a *runtime* view, never baked into the deterministic contract JSON (a probe result
is machine-dependent). `render_inspect` stays pure: the availability list and the live facts are
projected in `do_inspect` and passed in.

Before rendering, inspect re-checks — over the runtime-accessible metadata — the invariants create()
and config loading already enforce, exiting non-zero with a clear message rather than printing a
misleading report (prompt §26 / §21 "detect invalid combinations / schemes / watcher scopes /
unsupported APIs"): `validate_lifetime_startup`, unique declared-window ids, well-formed URL and
deep-link schemes (the shared RFC-3986 check), well-formed watch scopes, and every registered
capability being runtime-tested on the build platform. These restate guarantees made earlier — the
well-formed 0.5.0 configs never trip them; like the duplicate-window-id gate they guard a future
mis-registration. The authoritative scheme/scope validation lives at config load in the scoped
packages (which the runtime must not import), so inspect restates only the part reachable from the
runtime package.
