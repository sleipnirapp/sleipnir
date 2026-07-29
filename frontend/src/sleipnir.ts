// Sleipnir frontend SDK.
//
// The JavaScript side of the RPC contract in SLEIPNIR_POC.md. The whole bridge
// surface is two globals the native runtime installs:
//
//   window.__sleipnir_invoke(json) -> Promise   request/response (this file's invoke)
//   window.__sleipnir_receive(json)             Odin -> JS events (this file's receive)
//
// invoke() rides the native Promise returned by __sleipnir_invoke: the WebView
// correlates each call with its response, so there is no hand-rolled id map here.

export interface ResponseMessage {
  id: string;
  type: "response";
  ok: boolean;
  payload?: unknown;
  error?: { code: string; message: string };
}

export interface EventMessage {
  type: "event";
  event: string;
  payload: unknown;
}

const listeners = new Map<string, Set<(payload: unknown) => void>>();

let nextId = 0;
function makeId(): string {
  nextId += 1;
  return `request-${nextId}`;
}

type NativeInvoke = (json: string) => Promise<unknown>;

// Locate the single native function the runtime binds. Missing bridge → a
// rejected call, so callers see a normal Promise rejection rather than a throw.
function nativeInvoke(): NativeInvoke {
  const w = window as unknown as Record<string, any>;
  if (typeof w.__sleipnir_invoke === "function") {
    return w.__sleipnir_invoke.bind(w) as NativeInvoke;
  }
  return () =>
    Promise.reject(
      new Error(
        "Sleipnir native bridge not found. Are you running inside the Sleipnir WebView?",
      ),
    );
}

/**
 * Invoke a registered Odin command and resolve with its typed response payload.
 * Rejects with an Error if the command returns a structured error, the request
 * is malformed, or the bridge is unavailable.
 */
export function invoke<TResponse>(
  command: string,
  payload?: unknown,
): Promise<TResponse> {
  const id = makeId();
  const request = JSON.stringify({ id, type: "invoke", command, payload });

  // The bound call resolves with the parsed response on success (native status
  // 0) and rejects with it on error (non-zero). Normalise both into the caller's
  // typed payload or a thrown Error.
  return nativeInvoke()(request).then(
    (resolved) => unwrap<TResponse>(resolved),
    (rejected) => {
      throw toError(rejected);
    },
  );
}

function unwrap<T>(value: unknown): T {
  const response = value as ResponseMessage | undefined;
  if (response && response.ok) {
    return response.payload as T;
  }
  throw toError(value);
}

function toError(value: unknown): Error {
  if (value instanceof Error) return value;
  const error = (value as Partial<ResponseMessage> | undefined)?.error;
  if (error) return new Error(`${error.code}: ${error.message}`);
  return new Error(typeof value === "string" ? value : "Command failed");
}

/**
 * Subscribe to an Odin-emitted event. Returns an unsubscribe function.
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
  const wrapped = handler as (payload: unknown) => void;
  set.add(wrapped);
  return () => {
    set?.delete(wrapped);
  };
}

// The single entry point the native runtime calls to deliver events. Responses
// no longer arrive here — the WebView delivers them as the invoke() Promise.
function receive(raw: string | EventMessage): void {
  let message: EventMessage;
  try {
    message = typeof raw === "string" ? (JSON.parse(raw) as EventMessage) : raw;
  } catch {
    console.error("[sleipnir] dropped malformed message from native:", raw);
    return;
  }

  if (message.type !== "event") return;
  const set = listeners.get(message.event);
  if (!set) return;
  for (const handler of set) handler(message.payload);
}

// Expose the receiver so the native side can reach it by a stable name.
(window as unknown as Record<string, unknown>).__sleipnir_receive = receive;

/** True when loaded from the Vite dev server rather than the embedded bundle. */
export function isDev(): boolean {
  return location.protocol === "http:" || location.protocol === "https:";
}
