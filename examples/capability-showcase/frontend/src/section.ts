// The section-wiring seam.
//
// The scaffold (ticket 02) renders every §22 section from the same `Section`
// descriptor, with its action buttons disabled until the section's own ticket wires
// them. A section becomes LIVE by providing a `wire` function: `renderStep` (main.ts)
// then enables its buttons, gives it a per-section output area, and calls `wire` once
// with this context. Build tickets 03–06 each add one `wire` per section under
// `sections/`, reusing the honest-state primitives in `ui.ts` — no section reaches
// into runtime internals (AGENTS.md: examples use public APIs only).

import type { CapabilityInfo } from "@sleipnir/runtime";
import type { ViewState } from "./ui.ts";

export interface WireContext {
  // This section's live `listCapabilities()` entries and their aggregated view state,
  // so a `wire` can reflect the introspected permission/platform state if it wants.
  entries: CapabilityInfo[];
  state: ViewState;
  // Look up one of the section's rendered action buttons by its label (the same
  // string listed in `Section.actions`); undefined if no such action exists.
  button(label: string): HTMLButtonElement | undefined;
  // The section's output container, below the action row: where a `wire` renders the
  // result of a real call or an honest structured error. Owned by the wire.
  out: HTMLElement;
}

export type SectionWire = (ctx: WireContext) => void;
