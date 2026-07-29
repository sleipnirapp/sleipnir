// @sleipnir/api — the framework-agnostic frontend SDK for the Sleipnir desktop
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
export type {
  EventMessage,
  InvokeOptions,
  ResponseMessage,
  RuntimeInfo,
  SleipnirErrorKind,
} from "./types.ts";
