// The request/response half of the SDK. invoke() rides the promise the native
// __sleipnir_invoke returns: the WebView correlates each call with its response,
// so there is no id map to keep here — and therefore no per-request memory to
// leak. The one piece of client-side state a call can hold is its timeout timer,
// which every settle path clears, so nothing outlives the call.

import { nativeInvoke } from "./bridge.ts";
import { SleipnirError, toError } from "./errors.ts";
import type { InvokeOptions, ResponseMessage } from "./types.ts";

// The protocol version this SDK speaks. Every request carries it; a runtime that
// speaks a different version rejects the call with PROTOCOL_MISMATCH. Kept in
// sync with PROTOCOL_VERSION in runtime/protocol.odin.
const PROTOCOL_VERSION = 1;

let nextId = 0;
function makeId(): string {
  nextId += 1;
  return `request-${nextId}`;
}

// Live timeout timers, tracked only so cleanup is observable in tests. A call
// adds its timer here and removes it the instant it settles, by any path
// (response, rejection, or timeout) — the set is empty between calls.
const pendingTimers = new Set<ReturnType<typeof setTimeout>>();

/** Test-only: number of un-cleared timeout timers. Not part of the public API. */
export function pendingTimerCount(): number {
  return pendingTimers.size;
}

/**
 * Invoke a registered Odin command and resolve with its typed response payload.
 *
 * Rejects with a {@link SleipnirError} if the command returns a structured error,
 * the request is malformed, the bridge is unavailable, or (when `options.timeout`
 * is set) the response does not arrive in time — inspect its `kind` to tell the
 * six failure classes apart.
 */
export function invoke<TResponse>(
  command: string,
  payload?: unknown,
  options?: InvokeOptions,
): Promise<TResponse> {
  const id = makeId();
  const request = JSON.stringify({
    protocol: PROTOCOL_VERSION,
    id,
    type: "invoke",
    command,
    payload,
  });

  const native = nativeInvoke()(request);
  const timeout = options?.timeout;

  // No timeout requested: forward the native promise directly, normalising both
  // outcomes into the caller's payload or a typed error.
  if (timeout === undefined || timeout <= 0) {
    return native.then(
      (resolved) => unwrap<TResponse>(resolved),
      (rejected) => {
        throw toError(rejected);
      },
    );
  }

  // With a timeout: race the native promise against a timer. The first outcome
  // wins; whichever loses is a no-op. The timer is always cleared and removed
  // from the pending set, so a settled call leaves no state behind.
  return new Promise<TResponse>((resolve, reject) => {
    let settled = false;

    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      pendingTimers.delete(timer);
      reject(
        new SleipnirError(
          "TIMEOUT",
          `Command "${command}" timed out after ${timeout}ms`,
          undefined,
          "timeout",
        ),
      );
    }, timeout);
    pendingTimers.add(timer);

    const finish = () => {
      clearTimeout(timer);
      pendingTimers.delete(timer);
    };

    native.then(
      (resolved) => {
        if (settled) return;
        settled = true;
        finish();
        try {
          resolve(unwrap<TResponse>(resolved));
        } catch (err) {
          reject(err);
        }
      },
      (rejected) => {
        if (settled) return;
        settled = true;
        finish();
        reject(toError(rejected));
      },
    );
  });
}

// Turn a resolved native value into the caller's payload, or throw its typed
// error. The native side resolves with the response on success and rejects with
// it on failure, but an ok=false response arriving on the resolve path is still
// treated as the error it is.
function unwrap<T>(value: unknown): T {
  const response = value as ResponseMessage | undefined;
  if (response && response.ok) {
    return response.payload as T;
  }
  throw toError(value);
}
