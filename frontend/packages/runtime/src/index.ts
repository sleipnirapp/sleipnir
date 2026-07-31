// @sleipnir/runtime — the framework-agnostic frontend SDK for the Sleipnir desktop
// runtime. Public surface only; internal helpers (bridge lookup, event receiver,
// error normalisation, test hooks) stay unexported.
//
//   invoke(command, payload?, options?)  call a registered Odin command
//   listen(event, handler)               subscribe to an Odin-emitted event
//   once(event, handler)                 subscribe to the next occurrence only
//   runtimeInfo()                        read the startup handshake facts
//   isSleipnir()                         true inside a Sleipnir WebView

export { invoke } from "./invoke.ts";
export { listen, once } from "./events.ts";
export { runtimeInfo } from "./runtime.ts";
export { isSleipnir } from "./bridge.ts";
export { SleipnirError } from "./errors.ts";
export { tasks } from "./tasks.ts";
export type { Task, TaskProgress, TaskError } from "./tasks.ts";
export type {
  EventMessage,
  InvokeOptions,
  ResponseMessage,
  RuntimeInfo,
} from "./types.ts";

// Generated native-capability wrappers (committed universal slice). These are the
// canonical `dialog` / `clipboard` / `fs` named exports; they call the same low-level
// `invoke`, so raw invoke and the wrappers hit the identical capability gate.
export { dialog, clipboard, fs } from "./generated/sleipnir-runtime-api.ts";
// Re-export every generated universal type (interfaces, enums, and the
// SleipnirErrorCode union) so consumers get them from the package root.
export type * from "./generated/sleipnir-runtime-contract.ts";
