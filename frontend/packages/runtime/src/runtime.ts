// The startup handshake. runtimeInfo() reads the runtime facts the frontend needs
// to confirm it is talking to a compatible runtime before invoking anything else.
//
// It is a thin wrapper over the reserved built-in command sleipnir:runtime:info
// (see runtime/handshake.odin), so it reuses the whole invoke path — versioning,
// validation, structured errors. An incompatible protocol version surfaces here
// as a PROTOCOL_ERROR SleipnirError: parse_request rejects the handshake request
// just like any other invoke, which is exactly the "detect an incompatible runtime
// and fail usefully" path.

import { invoke } from "./invoke.ts";
import type { CapabilityInfo, InvokeOptions, RuntimeInfo } from "./types.ts";

/** The reserved built-in handshake command, kept in sync with runtime/handshake.odin. */
const RUNTIME_INFO_COMMAND = "sleipnir:runtime:info";

/** The reserved capability-introspection commands, kept in sync with runtime/availability.odin. */
const GET_CAPABILITY_COMMAND = "sleipnir:runtime:get-capability";
const LIST_CAPABILITIES_COMMAND = "sleipnir:runtime:list-capabilities";

/**
 * Read the runtime facts (protocol version, runtime version, asset mode, target
 * platform) via the built-in handshake command. Rejects with a `PROTOCOL_ERROR`
 * {@link SleipnirError} when the runtime speaks an incompatible protocol version.
 */
export function runtimeInfo(options?: InvokeOptions): Promise<RuntimeInfo> {
  return invoke<RuntimeInfo>(RUNTIME_INFO_COMMAND, undefined, options);
}

/**
 * Inspect one native capability by its public name (e.g. `"notifications.show"`),
 * returning its availability, whether it is granted, and — when not available — a
 * short reason (0.5.0 §2). Introspection is always allowed; it never requires the
 * capability's own grant. Rejects with an `UNKNOWN_CAPABILITY` {@link SleipnirError}
 * when no capability carries that name.
 */
export function getCapability(name: string, options?: InvokeOptions): Promise<CapabilityInfo> {
  return invoke<CapabilityInfo>(GET_CAPABILITY_COMMAND, { name }, options);
}

/**
 * List every native capability's availability, sorted by public name (0.5.0 §2).
 */
export function listCapabilities(options?: InvokeOptions): Promise<CapabilityInfo[]> {
  return invoke<CapabilityInfo[]>(LIST_CAPABILITIES_COMMAND, undefined, options);
}

/**
 * The `sleipnir.runtime` namespace: startup facts plus capability introspection.
 * A convenience grouping over the flat exports so callers can write
 * `sleipnir.runtime.getCapability(...)` as the prompt's §2 API recommends.
 */
export const runtime = {
  info: runtimeInfo,
  getCapability,
  listCapabilities,
};
