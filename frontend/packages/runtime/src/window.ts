// The window namespace of the SDK (sleipnir.window.*). The capability-gated control methods —
// create / get / show / hide / focus / close / destroy — are GENERATED from the runtime registry
// (0.4.0 ticket 12) and re-exported here unchanged, so the wire names and typed payloads have a
// single source of truth. Two members stay hand-written because they are not plain capability
// wrappers:
//
//   - current(): resolves the calling window's identity via the reserved sleipnir:window:current
//     command — a per-window bridge command answered from the RPC transport, not a permission-gated
//     capability, so the generator does not emit it. The id is authoritative (never spoofable from
//     the page URL).
//   - list(): unwraps the generated { windows } envelope to a bare Window_Info[] for ergonomics.
//
// Everything the frontend receives is handle-free; the runtime owns all window logic.

import { invoke } from "./invoke.ts";
import { window as windowCapabilities } from "./generated/sleipnir-runtime-api.ts";
import type { Window_Info, Window_List_Response } from "./generated/sleipnir-runtime-contract.ts";

// The identity of the window the calling frontend runs in — id only this release.
export interface CurrentWindow {
  id: string;
}

// Resolve the current window's identity. Rejects with a SleipnirError (WINDOW_NOT_FOUND) if the
// invocation somehow reaches the runtime without an originating window.
function current(): Promise<CurrentWindow> {
  return invoke<CurrentWindow>("sleipnir:window:current");
}

// List the public metadata of every registered window, unwrapped from the generated { windows }
// envelope to a bare array. Requires window.read.
function list(): Promise<Window_Info[]> {
  return windowCapabilities.list().then((r: Window_List_Response) => r.windows ?? []);
}

// The generated capability methods, with current() added and list() replaced by the unwrapping
// variant. Aliased so the module body never shadows the browser's global `window`.
const windowApi = { ...windowCapabilities, current, list };
export { windowApi as window };
