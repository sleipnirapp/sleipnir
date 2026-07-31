// Entry point. Mounts the hash router into #app and subscribes to the Odin-emitted
// `notes:changed` event so any mutation (from this window or, in principle, any
// source that changes the store) refreshes the active view — no client-side cache
// to keep in sync, which is what keeps the app framework- and state-library-free.

import "./style.css";
import { refresh, startRouter } from "./router.ts";
import { events } from "./generated/sleipnir-api.ts";

const root = document.querySelector<HTMLDivElement>("#app");
if (!root) throw new Error("missing #app mount point");

startRouter(root);

// The runtime emits notes:changed after every create/update/delete and once at the
// end of an import; re-render the current route so the list reflects the change.
// Using the generated, typed event wrapper (not raw listen) keeps the frontend on
// the public API surface.
events.notes.changed(() => refresh());
