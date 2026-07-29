// Sleipnir frontend SDK.
//
// This is the JavaScript side of the RPC contract described in SLEIPNIR_POC.md.
// It is transport-agnostic on purpose: outgoing messages are handed to a native
// bridge, and incoming messages arrive through a single global callback the
// native runtime invokes. The concrete WebView library (and therefore the exact
// bridge object) is still an open decision, so the bridge lookup below is
// deliberately defensive.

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

type IncomingMessage = ResponseMessage | EventMessage;

interface Pending {
  resolve: (value: unknown) => void;
  reject: (reason: Error) => void;
}

const pending = new Map<string, Pending>();
const listeners = new Map<string, Set<(payload: unknown) => void>>();

let nextId = 0;
function makeId(): string {
  nextId += 1;
  return `request-${nextId}`;
}

// Locate the native "post message to Odin" function. Common WebView bridges
// expose one of these; we pick whichever the host provided.
function postToNative(json: string): void {
  const w = window as unknown as Record<string, any>;
  if (typeof w.__sleipnir_post === "function") {
    w.__sleipnir_post(json);
    return;
  }
  // webkit-style bridge (WKWebView / WebKitGTK message handlers).
  const handler = w.webkit?.messageHandlers?.sleipnir;
  if (handler && typeof handler.postMessage === "function") {
    handler.postMessage(json);
    return;
  }
  throw new Error(
    "Sleipnir native bridge not found. Are you running inside the Sleipnir WebView?",
  );
}

/**
 * Invoke a registered Odin command and resolve with its typed response payload.
 * Rejects if the command returns a structured error or the bridge is missing.
 */
export function invoke<TResponse>(
  command: string,
  payload?: unknown,
): Promise<TResponse> {
  const id = makeId();
  const message = { id, type: "invoke", command, payload };

  return new Promise<TResponse>((resolve, reject) => {
    pending.set(id, {
      resolve: resolve as (value: unknown) => void,
      reject,
    });
    try {
      postToNative(JSON.stringify(message));
    } catch (err) {
      pending.delete(id);
      reject(err instanceof Error ? err : new Error(String(err)));
    }
  });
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

// Single entry point the native runtime calls to deliver responses and events.
function receive(raw: string | IncomingMessage): void {
  let message: IncomingMessage;
  try {
    message = typeof raw === "string" ? (JSON.parse(raw) as IncomingMessage) : raw;
  } catch {
    console.error("[sleipnir] dropped malformed message from native:", raw);
    return;
  }

  if (message.type === "response") {
    const entry = pending.get(message.id);
    if (!entry) return;
    pending.delete(message.id);
    if (message.ok) {
      entry.resolve(message.payload);
    } else {
      const e = message.error;
      entry.reject(new Error(e ? `${e.code}: ${e.message}` : "Command failed"));
    }
    return;
  }

  if (message.type === "event") {
    const set = listeners.get(message.event);
    if (!set) return;
    for (const handler of set) handler(message.payload);
  }
}

// Expose the receiver so the native side can reach it by a stable name.
(window as unknown as Record<string, unknown>).__sleipnir_receive = receive;

/** True when loaded from the Vite dev server rather than the embedded bundle. */
export function isDev(): boolean {
  return location.protocol === "http:" || location.protocol === "https:";
}
