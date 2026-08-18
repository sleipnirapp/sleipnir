# Capability availability

Every native capability answers two independent questions. **Permission** — did the build grant
this? — is decided by the binary `authorize()` gate. **Availability** — can I actually use this
right now, and if not, why? — is a separate, **read-only** axis that never runs the call. This page
documents that availability axis, which is shared across every capability.

For how capabilities are registered, gated and dispatched, see
[native-capabilities.md](native-capabilities.md). This page is the concise, user-facing reference
for the availability model alone.

## Availability is distinct from permission

Availability and permission are orthogonal. A capability can be granted yet not usable (its backend
is down), or usable yet not granted (deny-by-default). The introspection surface reports both axes,
so a frontend can tell "granted but unavailable" apart from "available but not granted".

A capability's availability is one of four states:

| status | meaning |
|---|---|
| `available` | implemented on this platform, backend reachable, and granted |
| `unavailable` | implemented and granted, but its runtime backend is not reachable now |
| `unsupported` | not implemented on this platform at all |
| `permission-denied` | available, but the build did not grant it |

These are the exact string values of the `CapabilityStatus` union in the generated contract.

## How the status is computed

The status is resolved in a fixed precedence order — a later factor is only ever consulted once the
earlier ones are settled:

1. **Platform support** — is the capability implemented on this host? If not, `unsupported`.
2. **Runtime backend `probe`** (optional) — is the backend reachable right now? If not,
   `unavailable`. A capability with no probe is availability-by-compile-time only.
3. **Permission grant** — did the build grant it? If not, `permission-denied`. Otherwise
   `available`.

Because permission is considered last, three consequences hold and are worth stating plainly:

- **An enabled grant never implies the capability is actually available.** The grant is only the
  final factor; a granted capability on an unsupported platform, or with an unreachable backend, is
  still not `available`.
- **An `unsupported` capability never silently succeeds.** Platform support is settled first, so an
  attempted call on an unsupported host fails with a structured `CAPABILITY_UNAVAILABLE`, never a
  fake success. See [platform-support.md](platform-support.md).
- **A granted-but-unavailable capability is not the same as an available-but-ungranted one.** They
  are distinct states (`unavailable` vs `permission-denied`) and are reported separately.

The `probe` feeds **inspection only** — it never participates in `authorize()`. The permission gate
is entirely unchanged by this model: a capability whose backend is momentarily down still reaches
its handler, which returns its own structured error. See
[native-capabilities.md](native-capabilities.md) for the gate internals.

## Introspection surface

Two reserved, **ungated** commands expose the model — introspection is always allowed and never
requires the capability's own grant:

```text
sleipnir:runtime:get-capability    { name }  → CapabilityInfo
sleipnir:runtime:list-capabilities           → CapabilityInfo[]   (sorted by name)
```

The SDK wraps them in the `runtime` namespace (both the namespaced form and the flat named exports
are exported from `@sleipnir/runtime`):

```ts
import { runtime } from "@sleipnir/runtime";

runtime.getCapability(name: string): Promise<CapabilityInfo>;
runtime.listCapabilities(): Promise<CapabilityInfo[]>;
```

`getCapability` rejects with an `UNKNOWN_CAPABILITY` [`SleipnirError`](error-model.md) when no
capability carries that name.

### `CapabilityInfo`

The shape returned by both wrappers, from the generated contract:

```ts
interface CapabilityInfo {
  name: string;                 // stable public name, e.g. "notifications.show"
  available: boolean;           // status === "available"
  enabled: boolean;             // the grant alone, independent of availability
  platform: string;             // the runtime's target platform, e.g. "linux"
  status: CapabilityStatus;     // the precise availability state (see table above)
  reason: string;               // short, user-safe explanation; empty when available
}
```

`available` and `enabled` are independent booleans — the two axes above. A non-`available`
capability carries a short, user-safe `reason`; it never exposes a machine path, a handle, or
internal detail.

### Example

```ts
import { runtime } from "@sleipnir/runtime";

for (const cap of await runtime.listCapabilities()) {
  if (cap.status !== "available") {
    console.warn(`${cap.name}: ${cap.status} — ${cap.reason}`);
  }
}
```

## `sleipnir inspect`

`sleipnir inspect` renders an **Availability** section built from this same model — per-capability
status, straight from the generated contract and the runtime probe. See
[platform-support.md](platform-support.md) for the per-capability platform matrix and
[application-contract.md](application-contract.md) for how availability reaches the contract.

## Honest posture

Capabilities report `unavailable` rather than faking success when the platform declines. Global
shortcuts, for instance, surface `unavailable` when the desktop refuses to register an accelerator
instead of pretending it bound — the same honest degradation the system tray and notifications give.
See [global-shortcuts.md](global-shortcuts.md) and [platform-support.md](platform-support.md).
