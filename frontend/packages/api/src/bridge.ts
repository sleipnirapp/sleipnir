// The native surface the runtime installs. The whole JS-reachable bridge is two
// globals bound by the Odin side (see runtime/bridge.odin and runtime/events.odin):
//
//   __sleipnir_invoke(json) -> Promise   request/response (used by invoke.ts)
//   __sleipnir_receive(message)          Odin -> JS events (installed by events.ts)
//
// Both live on the page's global object; in a browser `window` IS `globalThis`,
// so reading from `globalThis` works in the WebView and stays testable under Node.

/** The bound native function: takes the request JSON, returns the response promise. */
export type NativeInvoke = (json: string) => Promise<unknown>;

const INVOKE_KEY = "__sleipnir_invoke";

/**
 * Locate the native invoke function. When the bridge is absent (e.g. the app is
 * opened in an ordinary browser) this returns a stand-in that rejects, so callers
 * see a normal promise rejection — classified as a `"bridge"` error — rather than
 * a synchronous throw.
 */
export function nativeInvoke(): NativeInvoke {
  const host = globalThis as unknown as Record<string, unknown>;
  const bound = host[INVOKE_KEY];
  if (typeof bound === "function") {
    return (bound as NativeInvoke).bind(host);
  }
  return () =>
    Promise.reject(
      new Error(
        "Sleipnir native bridge not found. Are you running inside the Sleipnir WebView?",
      ),
    );
}

/** True when running inside a Sleipnir WebView (the native bridge is present). */
export function isSleipnir(): boolean {
  const host = globalThis as unknown as Record<string, unknown>;
  return typeof host[INVOKE_KEY] === "function";
}
