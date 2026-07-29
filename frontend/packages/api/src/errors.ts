// The typed error every rejection is normalised into, so callers always see one
// shape and branch on `kind` rather than string-matching on `code`.

import type { ResponseMessage, SleipnirErrorKind } from "./types.ts";

// Codes the native runtime reserves for its own failures; every other code is an
// application command failure. Kept in sync with the reserved set documented on
// Command_Error in runtime/commands.odin and the classes in protocol.odin.
const RUNTIME_ERROR_KINDS: Readonly<Record<string, SleipnirErrorKind>> = {
  INVALID_MESSAGE: "bridge",
  PROTOCOL_MISMATCH: "bridge", // an incompatible protocol version is a bridge-level failure
  UNKNOWN_COMMAND: "unknown-command",
  INVALID_REQUEST: "invalid-request",
  INTERNAL_ERROR: "runtime",
  TIMEOUT: "timeout",
};

/**
 * The typed error {@link invoke} rejects with. `kind` classifies the failure
 * into one of the six documented classes; `details` is the optional structured
 * context the command attached. `details` never carries a native stack trace —
 * the runtime does not populate them.
 */
export class SleipnirError extends Error {
  readonly code: string;
  readonly details: unknown;
  readonly kind: SleipnirErrorKind;

  constructor(
    code: string,
    message: string,
    details?: unknown,
    kind?: SleipnirErrorKind,
  ) {
    super(message);
    this.name = "SleipnirError";
    this.code = code;
    this.details = details;
    this.kind = kind ?? RUNTIME_ERROR_KINDS[code] ?? "command";
  }
}

/**
 * Normalise any rejected value into a {@link SleipnirError}. A wire error keeps
 * its code/details; the missing-bridge rejection (a bare `Error`) becomes a
 * `"bridge"` failure; anything else becomes an internal `"runtime"` failure.
 */
export function toError(value: unknown): SleipnirError {
  if (value instanceof SleipnirError) return value;
  const wire = (value as Partial<ResponseMessage> | undefined)?.error;
  if (wire) return new SleipnirError(wire.code, wire.message, wire.details);
  if (value instanceof Error) {
    return new SleipnirError("BRIDGE_UNAVAILABLE", value.message, undefined, "bridge");
  }
  return new SleipnirError(
    "INTERNAL_ERROR",
    typeof value === "string" ? value : "Command failed",
    undefined,
    "runtime",
  );
}
