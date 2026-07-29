// The startup handshake. runtimeInfo() reads the runtime facts the frontend needs
// to confirm it is talking to a compatible runtime before invoking anything else.
//
// It is a thin wrapper over the reserved built-in command sleipnir.runtimeInfo
// (see runtime/handshake.odin), so it reuses the whole invoke path — versioning,
// validation, structured errors. An incompatible protocol version surfaces here
// as a PROTOCOL_MISMATCH SleipnirError (kind "bridge"): parse_request rejects the
// handshake request just like any other invoke, which is exactly the "detect an
// incompatible runtime and fail usefully" path.

import { invoke } from "./invoke.ts";
import type { InvokeOptions, RuntimeInfo } from "./types.ts";

/** The reserved built-in handshake command, kept in sync with runtime/handshake.odin. */
const RUNTIME_INFO_COMMAND = "sleipnir.runtimeInfo";

/**
 * Read the runtime facts (protocol version, runtime version, asset mode, target
 * platform) via the built-in handshake command. Rejects with a `"bridge"`
 * {@link SleipnirError} when the runtime speaks an incompatible protocol version.
 */
export function runtimeInfo(options?: InvokeOptions): Promise<RuntimeInfo> {
  return invoke<RuntimeInfo>(RUNTIME_INFO_COMMAND, undefined, options);
}
