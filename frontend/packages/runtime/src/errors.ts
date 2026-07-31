// The typed error every rejection is normalised into, so callers always see one
// shape. `code` is the sole discriminant (X5 error model): the runtime emits a
// stable code catalogued in the generated SleipnirErrorCode union, so there is no
// separate `kind` to compute — branch on `error.code` directly.

import type { ResponseMessage } from "./types.ts";

/**
 * The typed error {@link invoke} rejects with. Branch on `code` (see the runtime's
 * error catalog); `operation` names the command/capability that failed when known;
 * `details` is the optional structured context the command attached. `details`
 * never carries a native stack trace — the runtime does not populate them.
 */
export class SleipnirError extends Error {
  readonly code: string;
  readonly operation?: string;
  readonly details?: unknown;

  constructor(
    code: string,
    message: string,
    options?: { operation?: string; details?: unknown },
  ) {
    super(message);
    this.name = "SleipnirError";
    this.code = code;
    this.operation = options?.operation;
    this.details = options?.details;
  }
}

/**
 * Normalise any rejected value into a {@link SleipnirError}. A wire error keeps
 * its code/operation/details; the missing-bridge rejection (a bare `Error`)
 * becomes `BRIDGE_UNAVAILABLE`; anything else becomes an `INTERNAL_ERROR`.
 */
export function toError(value: unknown): SleipnirError {
  if (value instanceof SleipnirError) return value;
  const wire = (value as Partial<ResponseMessage> | undefined)?.error;
  if (wire) {
    return new SleipnirError(wire.code, wire.message, {
      operation: wire.operation,
      details: wire.details,
    });
  }
  if (value instanceof Error) {
    return new SleipnirError("BRIDGE_UNAVAILABLE", value.message);
  }
  return new SleipnirError(
    "INTERNAL_ERROR",
    typeof value === "string" ? value : "Command failed",
  );
}
