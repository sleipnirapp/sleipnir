// @sleipnir/runtime — the framework-agnostic frontend SDK for the Sleipnir desktop
// runtime. Public surface only; internal helpers (bridge lookup, event receiver,
// error normalisation, test hooks) stay unexported.
//
//   invoke(command, payload?, options?)  call a registered Odin command
//   listen(event, handler)               subscribe to an Odin-emitted event
//   once(event, handler)                 subscribe to the next occurrence only
//   runtimeInfo()                        read the startup handshake facts
//   isSleipnir()                         true inside a Sleipnir WebView
//   window.current()                     identify the window this frontend runs in
//   window.create/get/list/…             control application windows (capability-gated)
//   application.getInfo() / exit()        read application info / begin safe shutdown

export { invoke } from "./invoke.ts";
export { listen, once } from "./events.ts";
export { runtimeInfo } from "./runtime.ts";
export { isSleipnir } from "./bridge.ts";
export { SleipnirError } from "./errors.ts";
export { tasks } from "./tasks.ts";
export type { Task, TaskProgress, TaskError } from "./tasks.ts";
// The window namespace composes the generated capability methods with the two hand-written
// specials (current + list); its own extra type is CurrentWindow. The window/menu/tray/application
// payload types come from the generated contract slice (re-exported wholesale below).
export { window } from "./window.ts";
export type { CurrentWindow } from "./window.ts";
export type {
  EventMessage,
  InvokeOptions,
  ResponseMessage,
  RuntimeInfo,
} from "./types.ts";

// Generated native-capability wrappers (committed universal slice). These are the
// canonical named exports for the built-in reserved namespaces; they call the same
// low-level `invoke`, so raw invoke and the wrappers hit the identical capability gate.
// `window` is exported above (composed with its two hand-written specials); the rest come
// straight from the generated slice.
export {
  dialog,
  clipboard,
  fs,
  application,
  menu,
  tray,
} from "./generated/sleipnir-runtime-api.ts";
// Re-export every generated universal type (interfaces, enums, and the
// SleipnirErrorCode union) so consumers get them from the package root.
export type * from "./generated/sleipnir-runtime-contract.ts";
