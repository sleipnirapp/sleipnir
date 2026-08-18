// Reusable honest-state UI primitives for the Capability Showcase.
//
// This module is the concrete implementation of the honest-state vocabulary locked
// in wayfinder ticket 01. Every capability section (tickets 03–06) renders its
// available / unavailable / unsupported / permission-denied — and the per-operation
// "present-but-unavailable" — states through THESE primitives, so the whole app
// speaks one visual language and never fakes an unavailable native capability.
//
// It is framework-agnostic and depends only on the public SDK's error type and the
// generated CapabilityStatus union — no runtime internals (AGENTS.md: examples use
// public APIs only).

import { SleipnirError } from "@sleipnir/runtime";
import type { CapabilityStatus } from "@sleipnir/runtime";

// The visual state a chip/mark can show. It is the runtime's CapabilityStatus plus
// "pending" — the honest label for a section whose native effect is only proven by
// invoking it (e.g. drag-drop), so its availability is unknown until then.
export type ViewState = CapabilityStatus | "pending";

interface StateMeta {
  cls: string; // matches the .chip.<cls> / .note.<cls> / .mark.<cls> style hooks
  chipIcon: string;
  markIcon: string;
  label: string;
}

// The single source of truth for how each state reads. The CSS classes carry the
// locked colours; this map carries the icons and labels.
const STATE: Record<ViewState, StateMeta> = {
  available: { cls: "available", chipIcon: "●", markIcon: "✓", label: "Available" },
  unavailable: { cls: "unavailable", chipIcon: "○", markIcon: "!", label: "Unavailable on this host" },
  unsupported: { cls: "unsupported", chipIcon: "▢", markIcon: "–", label: "Not on this platform" },
  "permission-denied": { cls: "denied", chipIcon: "✖", markIcon: "✖", label: "Permission denied" },
  pending: { cls: "pending", chipIcon: "•", markIcon: "…", label: "Validate by invoking" },
};

// --- tiny DOM helper ----------------------------------------------------------

export function h<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  attrs: Record<string, string> = {},
  ...children: (Node | string)[]
): HTMLElementTagNameMap[K] {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) el.setAttribute(k, v);
  for (const c of children) el.append(c);
  return el;
}

// --- honest-state primitives --------------------------------------------------

// A state chip: the small pill that labels a capability's current state.
export function chip(state: ViewState): HTMLElement {
  const m = STATE[state];
  return h("span", { class: `chip ${m.cls}` }, h("span", { class: "ic" }, m.chipIcon), m.label);
}

// The circular validation mark shown at the head of a step.
export function mark(state: ViewState): HTMLElement {
  const m = STATE[state];
  return h("div", { class: `mark ${m.cls}` }, m.markIcon);
}

// A reason note: the tinted inline box explaining a non-available state. Driven by
// the runtime's user-safe `reason` string (never a path or handle). Returns an empty
// text node when available, so callers can append it unconditionally.
export function reasonNote(state: ViewState, reason: string): Node {
  if (state === "available" || !reason) return document.createTextNode("");
  const m = STATE[state];
  return h("div", { class: `note ${m.cls}` }, h("span", { class: "msg" }, reason));
}

// A structured-error box for an INVOKE failure: the SleipnirError `code` + `message`
// exactly as the runtime returned them. `kind` picks the tint — "op" is the purple
// per-operation "present-but-unavailable" treatment (e.g. window.setPosition on
// Wayland → WINDOW_OPERATION_UNAVAILABLE); "denied" is the red access-failure tint.
// Sections built in tickets 03–06 call this when a real call fails.
export function structuredError(code: string, message: string, kind: "denied" | "op" = "denied"): HTMLElement {
  return h(
    "div",
    { class: `note ${kind}` },
    h("span", { class: "code" }, code),
    h("span", { class: "msg" }, `: ${message}`),
  );
}

// The honest-state box for a rejected capability call: a SleipnirError renders as its
// exact `code` + `message` (structuredError); any other thrown value degrades to a
// generic ERROR box rather than being swallowed. `kind` picks the tint — the purple
// "op" treatment for a present-but-unavailable operation (ticket 05), red "denied" by
// default. The one place tickets 03–06 turn a real invoke failure into UI.
export function errorBox(err: unknown, kind: "denied" | "op" = "denied"): HTMLElement {
  if (err instanceof SleipnirError) return structuredError(err.code, err.message, kind);
  return structuredError("ERROR", describeError(err), kind);
}

// Normalise any thrown value to a readable "CODE: message" (or plain message). Used
// wherever a real capability call may reject.
export function describeError(err: unknown): string {
  if (err instanceof SleipnirError) return `${err.code}: ${err.message}`;
  if (err instanceof Error) return err.message;
  return String(err);
}

// Map a CapabilityStatus to the ViewState (identity today; a seam so callers never
// hard-code the union and future statuses degrade gracefully to "unavailable").
export function viewStateOf(status: CapabilityStatus): ViewState {
  return status in STATE ? status : "unavailable";
}
