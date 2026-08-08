# Error model

Related: [application-contract.md](application-contract.md) (the `"errors"` list + generated union),
[native-capabilities.md](native-capabilities.md), [filesystem.md](filesystem.md),
[tasks.md](tasks.md) (code producers).

One structured error envelope across the runtime; a single-source Odin enum reflected into the
generated TypeScript union; a **three-tier catalog** where only the wire tier crosses the RPC
boundary; and a flattened TS surface where **`code` is the sole discriminant**.

## Single source — an Odin `Error_Code` enum, reflected by generate

Wire codes are declared **once** as an Odin `Error_Code` enum. The headless generate walk reflects its
members (the same build-time `core:reflect` pattern — see
[application-contract.md](application-contract.md)) and emits:

- the TS `SleipnirErrorCode` **string-literal union** (shape fixed by C2, members by X5), and
- the contract-JSON `"errors"` list.

The **wire value is the enum member-name string** (`"CAPABILITY_DENIED"`) — consistent with the
contract type system's enum-name marshalling, so the enum name *is* the wire code, with no separate
literal to drift. TS is **derived, never hand-edited**; `generate --check` is the drift guard.
*Declared set ≡ served set ≡ generated set*, applied to errors.

## The catalog — four tiers, one table for humans, distinct emission paths

Only the **wire tier** reaches a JS `catch`. Splitting the tiers keeps every member of the generated
union **reachable** (no dead `error.code ===` branches).

### Wire tier — the `Error_Code` enum → TS union + contract `"errors"`

Returned in RPC error responses:

```text
CAPABILITY_DENIED   CAPABILITY_UNAVAILABLE   UNKNOWN_CAPABILITY
DIALOG_FAILED   INVALID_DIALOG_OPTIONS   CLIPBOARD_READ_FAILED   CLIPBOARD_WRITE_FAILED
PATH_NOT_ALLOWED   PATH_TRAVERSAL   PATH_NOT_FOUND   INVALID_PATH   SYMLINK_ESCAPE
READ_FAILED   WRITE_FAILED   DIRECTORY_READ_FAILED   DIRECTORY_CREATE_FAILED   REMOVE_FAILED
WATCHER_NOT_FOUND   WATCHER_ALREADY_STOPPED   WATCHER_CREATION_FAILED   WATCH_PATH_NOT_ALLOWED   WATCH_LIMIT_REACHED
TASK_NOT_FOUND   TASK_ALREADY_FINISHED   TASK_CANCELLED   TASK_FAILED   INVALID_TASK_REQUEST
INVALID_NOTIFICATION   INVALID_NOTIFICATION_ICON   NOTIFICATIONS_UNAVAILABLE   NOTIFICATION_FAILED
DRAG_DROP_UNAVAILABLE   INVALID_DROPPED_PATH   (drag-drop is event-driven — these are in the enum/TS union and logged, never in an RPC response)
INVALID_DEEP_LINK   DEEP_LINK_SCHEME_DENIED   DEEP_LINK_UNAVAILABLE
INVALID_WINDOW_GEOMETRY   WINDOW_OPERATION_UNAVAILABLE   (richer window controls — bad setSize / Wayland-restricted setPosition·getPosition·setAlwaysOnTop)
RUNTIME_SHUTTING_DOWN
PROTOCOL_ERROR   SERIALIZATION_FAILED   UNKNOWN_COMMAND   INTERNAL_ERROR
```

### Registration / startup tier — a separate native list (not the wire enum)

Raised by `command()` / `capability()` / `register_event()` / `register_task()` / `create()`
**before the WebView exists**, surfaced as the Odin `Error` from `create()`, never in an RPC response:

```text
DUPLICATE_COMMAND   DUPLICATE_EVENT   DUPLICATE_TASK   DUPLICATE_CAPABILITY
RESERVED_NAMESPACE   INVALID_CAPABILITY_CONFIG
```

### Generate / CLI tier — CLI non-zero exits, not wire codes

Not in the enum (see [application-contract.md](application-contract.md#cli-generate--inspect-c3)):

```text
UNSUPPORTED_CONTRACT_TYPE   CONTRACT_GENERATION_FAILED   GENERATED_OUTPUT_STALE
```

### Client-only — synthesized in the SDK, unioned *over* the generated file

Never emitted by Odin; keeps the "DO NOT EDIT" generated file untouched:

```text
TIMEOUT   BRIDGE_UNAVAILABLE
```

```ts
// hand-written in the SDK; GeneratedErrorCode imported from the generated union
export type SleipnirErrorCode = GeneratedErrorCode | "TIMEOUT" | "BRIDGE_UNAVAILABLE";
```

*(Rejected: one unified enum for every native code — the TS union would then list
`GENERATED_OUTPUT_STALE`, `DUPLICATE_COMMAND`, etc. as valid `error.code` values an RPC rejection can
never carry, making those branches dead code the type system silently blesses.)*

## Transport-layer naming — adopt the prompt's vocabulary *(breaking → CHANGELOG)*

Today's granular parse/version/decode codes collapse into the §21 names:

- `INVALID_MESSAGE` + `PROTOCOL_MISMATCH` + `INVALID_REQUEST` → a single **`PROTOCOL_ERROR`** (the
  specific failure — bad envelope / unsupported version / payload decode — is distinguished in
  `details.reason`).
- **`SERIALIZATION_FAILED`** added — response-payload encoding failure.
- `UNKNOWN_COMMAND` and `INTERNAL_ERROR` kept as-is.

Breaking: the three old codes disappear from the wire and the golden-test strings; the SDK sites
naming `PROTOCOL_MISMATCH`/`INVALID_MESSAGE` change. → [CHANGELOG](CHANGELOG-0.3.0-alpha.md).

## Wire envelope — four keys, `operation` stamped by `dispatch()`

```jsonc
{ "code": "...", "message": "...", "operation": "sleipnir:fs:read-text", "details": { } }
```

- **`operation`** is optional, stamped **centrally by `dispatch()`** (which already holds the
  command/capability name for every call) — so every error routed through dispatch carries it with
  zero handler effort. **Absent** for pre-dispatch failures (`PROTOCOL_ERROR` from `parse_request`,
  before any name is parsed).
- **Fixed key order** in the deterministic serializer (`protocol.odin` `write_response`): `code`,
  `message`, `operation` (when present), `details` (when present); nil/absent keys omitted —
  preserving today's byte-determinism.
- **Production discipline** (§21/§22/AGENTS): no raw pointer values, no uncontrolled stack traces, no
  unnecessary sensitive paths. `details` carries command context, never a native stack trace. fs codes
  must not leak absolute canonical paths beyond what the caller supplied.
- **`PROTOCOL_VERSION` stays `1`** — `operation` is an additive optional key; old clients ignore
  unknown keys. The envelope *shape* is a superset, not a breaking wire change.

## TS surface — `code` is the sole discriminant *(breaking → CHANGELOG)*

`SleipnirErrorKind`, `SleipnirError.kind`, and the hand-maintained `RUNTIME_ERROR_KINDS` map are
**removed** — `kind` existed only because, pre-codegen, there was no exhaustive code type to branch
on; the generated union now *is* that type.

```ts
export class SleipnirError extends Error {
  readonly code: string;        // narrowed by the generated SleipnirErrorCode union
  readonly message: string;
  readonly operation?: string;  // §21 operation name, when known
  readonly details?: unknown;   // command-attached structured context; never a native stack trace
}

try {
  await sleipnir.clipboard.readText();
} catch (error) {
  if (error instanceof SleipnirError && error.code === "CAPABILITY_DENIED") {
    showPermissionMessage();
  }
}
```

`toError()` still synthesizes `TIMEOUT` (client timeout) and `BRIDGE_UNAVAILABLE` (missing bridge)
client-side, and copies `code`/`message`/`operation`/`details` from a wire error — it just no longer
computes a `kind`. Breaking: consumers branching on `error.kind` migrate to `error.code`. →
[CHANGELOG](CHANGELOG-0.3.0-alpha.md).

## Unknown authorization id — idempotent, no code

`revoke()` means "ensure this grant is no longer active"; an unknown or already-revoked id trivially
satisfies that, so `sleipnir:fs:revoke-path` **succeeds as a no-op** on an unknown id. No error code.
Consistent with shutdown revoke-all being safe/repeatable. The auth id is the **only** auth reference
that crosses the wire from the frontend; the containment check consults the store internally and never
accepts an id from JS.
