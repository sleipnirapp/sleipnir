// The Odin -> JS event half of the SDK. The runtime delivers events by evaluating
// a call to window.__sleipnir_receive (see runtime/events.odin); this module owns
// that receiver and fans each event out to the registered listeners.
//
// Cleanup is the contract: unsubscribing removes the handler, and emptying an
// event's handler set drops the event key too, so a subscribe/unsubscribe cycle
// leaves the registry exactly as it found it.

import type { EventMessage } from "./types.ts";

type Handler = (payload: unknown) => void;

const listeners = new Map<string, Set<Handler>>();

/** Test-only: number of handlers registered for `event` (or in total). */
export function listenerCount(event?: string): number {
  if (event !== undefined) return listeners.get(event)?.size ?? 0;
  let total = 0;
  for (const set of listeners.values()) total += set.size;
  return total;
}

/**
 * Subscribe to an Odin-emitted event. Multiple handlers may listen to the same
 * event. Returns an unsubscribe function; calling it more than once is safe.
 */
export function listen<TPayload>(
  event: string,
  handler: (payload: TPayload) => void,
): () => void {
  let set = listeners.get(event);
  if (!set) {
    set = new Set();
    listeners.set(event, set);
  }
  const wrapped = handler as Handler;
  set.add(wrapped);
  return () => {
    const current = listeners.get(event);
    if (!current) return;
    current.delete(wrapped);
    if (current.size === 0) listeners.delete(event);
  };
}

/**
 * Subscribe to the next occurrence of an event, then unsubscribe automatically.
 * The returned function cancels the subscription if the event never fires.
 */
export function once<TPayload>(
  event: string,
  handler: (payload: TPayload) => void,
): () => void {
  const off = listen<TPayload>(event, (payload) => {
    off();
    handler(payload);
  });
  return off;
}

/**
 * Deliver a native event to its listeners. Exported for direct testing; the
 * runtime reaches it through the installed `__sleipnir_receive` global. Malformed
 * input and events with no listeners are dropped rather than thrown.
 */
export function receive(raw: string | EventMessage): void {
  let message: EventMessage;
  try {
    message = typeof raw === "string" ? (JSON.parse(raw) as EventMessage) : raw;
  } catch {
    console.error("[sleipnir] dropped malformed message from native:", raw);
    return;
  }

  if (!message || message.type !== "event") return;
  const set = listeners.get(message.event);
  if (!set) return;
  // Iterate a snapshot so a handler that unsubscribes (or that `once` removes)
  // during dispatch cannot disturb the iteration.
  for (const handler of [...set]) handler(message.payload);
}

// Install the receiver under the stable global name the runtime evaluates. In a
// browser `globalThis` is `window`, so this is the `window.__sleipnir_receive`
// the native side calls. Idempotent and side-effect-only.
(globalThis as unknown as Record<string, unknown>).__sleipnir_receive = receive;
