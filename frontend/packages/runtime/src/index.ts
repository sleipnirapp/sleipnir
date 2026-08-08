// @sleipnir/runtime — the framework-agnostic frontend SDK for the Sleipnir desktop
// runtime. Public surface only; internal helpers (bridge lookup, event receiver,
// error normalisation, test hooks) stay unexported.
//
//   invoke(command, payload?, options?)  call a registered Odin command
//   listen(event, handler)               subscribe to an Odin-emitted event
//   once(event, handler)                 subscribe to the next occurrence only
//   runtimeInfo()                        read the startup handshake facts
//   runtime.getCapability(name)          inspect a capability's availability
//   runtime.listCapabilities()           list every capability's availability
//   isSleipnir()                         true inside a Sleipnir WebView
//   window.current()                     identify the window this frontend runs in
//   window.create/get/list/…             control application windows (capability-gated)
//   application.getInfo() / exit()        read application info / begin safe shutdown
//   shell.openExternal(url)               open a validated external URL (capability-gated)
//   shortcuts.register/unregister/list    application-scoped global keyboard shortcuts (capability-gated)
//   notifications.show/isAvailable        show desktop notifications (capability-gated)
//   paths.getApplicationDirectories()     read the app's logical directories (capability-gated)
//   deepLinks.getInitial() / onOpen(cb)   receive deep links the app is launched with / while running

export { invoke } from "./invoke.ts";
export { listen, once } from "./events.ts";
export { runtimeInfo, getCapability, listCapabilities, runtime } from "./runtime.ts";
export { isSleipnir } from "./bridge.ts";
export { SleipnirError } from "./errors.ts";
export { tasks } from "./tasks.ts";
export type { Task, TaskProgress, TaskError } from "./tasks.ts";
// The window namespace composes the generated capability methods with the two hand-written
// specials (current + list); its own extra type is CurrentWindow. The window/menu/tray/application
// payload types come from the generated contract slice (re-exported wholesale below).
export { window } from "./window.ts";
export type { CurrentWindow } from "./window.ts";
// The deepLinks namespace composes the generated getInitial capability (unwrapped to DeepLink | null) with
// the hand-written onOpen event subscription; its payload types come from the generated slice below.
export { deepLinks } from "./deeplinks.ts";
export type {
  CapabilityInfo,
  CapabilityStatus,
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
  shell,
  application,
  menu,
  tray,
  shortcuts,
  notifications,
  paths,
} from "./generated/sleipnir-runtime-api.ts";
// Re-export every generated universal type (interfaces, enums, and the
// SleipnirErrorCode union) so consumers get them from the package root.
export type * from "./generated/sleipnir-runtime-contract.ts";
