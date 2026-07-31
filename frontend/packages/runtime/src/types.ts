// The wire contract shared with the Odin runtime, plus the public option and
// result types. Types only — no runtime code — so this module is erased at build
// time and can be imported freely without pulling in behaviour.
//
// Keep every shape here in sync with runtime/protocol.odin (request/response,
// PROTOCOL_VERSION) and runtime/handshake.odin (Runtime_Info). The field names
// are the contract; do not rename one side without the other.

/** A command response as delivered by the native bridge on the invoke promise. */
export interface ResponseMessage {
  protocol?: number;
  id: string;
  type: "response";
  ok: boolean;
  payload?: unknown;
  error?: { code: string; message: string; operation?: string; details?: unknown };
}

/** An Odin-emitted event as delivered to the `__sleipnir_receive` channel. */
export interface EventMessage {
  protocol?: number;
  type: "event";
  event: string;
  payload: unknown;
}

/** The runtime facts read at startup via the `sleipnir:runtime:info` handshake. */
export interface RuntimeInfo {
  /** The RPC protocol version the runtime speaks. */
  protocolVersion: number;
  /** The runtime's own (informational) version string. */
  runtimeVersion: string;
  /** Whether this build serves the Vite dev server or embedded assets. */
  mode: "development" | "embedded";
  /** The runtime's target platform, e.g. `"linux"`. */
  platform: string;
}

/** Per-call options for {@link invoke}. */
export interface InvokeOptions {
  /**
   * Milliseconds to wait for a response before rejecting with a `"timeout"`
   * {@link SleipnirError}. Omit (or pass `<= 0`) to wait indefinitely.
   */
  timeout?: number;
}
