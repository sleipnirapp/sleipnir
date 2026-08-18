// The Sleipnir Capability Showcase frontend — the resident page of the 0.5.0-alpha
// reference application (ticket 20, prompt §22). Built ENTIRELY on the public
// frontend SDK (`@sleipnir/runtime`): capability introspection, typed events, and
// the generated native-capability wrappers. No low-level bridge poking, no runtime
// internals (AGENTS.md: examples use public APIs only).
//
// SCOPE OF THIS FILE (wayfinder ticket 02 — the scaffold): stand up the locked
// Checklist layout (ticket 01) with EVERY capability declared and registered, the
// two always-on sections working end-to-end — live `listCapabilities()` availability
// and the shared event log — and each capability rendered as a validation step whose
// per-section NATIVE WIRING is deliberately stubbed until its own ticket (03–06).
// The honest-state vocabulary is implemented once in `ui.ts` and reused everywhere.

import "./style.css";
import { isSleipnir, listCapabilities, listen } from "@sleipnir/runtime";
import type {
  CapabilityInfo,
  Drag_Drop_Event,
  File_Watch_Event,
  Files_Dropped_Event,
  Notification_Activated_Event,
  Shortcut_Activated_Event,
} from "@sleipnir/runtime";
import { chip, describeError, h, mark, reasonNote, viewStateOf } from "./ui.ts";
import type { ViewState } from "./ui.ts";
import type { SectionWire } from "./section.ts";
import { wireNotifications } from "./sections/notifications.ts";
import { wireShortcuts } from "./sections/shortcuts.ts";
import { wireDragDrop } from "./sections/dragdrop.ts";
import { wireWatcher } from "./sections/watcher.ts";
import { wireWindow } from "./sections/window.ts";
import { wireDialogs } from "./sections/dialogs.ts";
import { wireExternal } from "./sections/external.ts";
import { wireDeepLinks } from "./sections/deeplinks.ts";
import { wirePaths } from "./sections/paths.ts";
import { wirePermissionErrors } from "./sections/permissions.ts";
import { logEvent, mountLog } from "./log.ts";

// --- section registry ---------------------------------------------------------

// One entry per §22 capability section. `ns` is the dotted namespace its
// capabilities live under in `listCapabilities()` (e.g. "notifications.show" →
// "notifications"); `match` optionally refines that to a subset (the watcher is the
// watch-only slice of the fs namespace). `pending` marks a section with no
// introspectable capability entry — drag-drop is event-only, proven by dropping a
// file, so its state is unknown until ticket 04 wires the drop handler. `actions`
// are the buttons the section will own; in the scaffold they are rendered disabled
// with the ticket that will wire them.
interface Section {
  title: string;
  ns: string;
  match?: (name: string) => boolean;
  pending?: boolean;
  ticket: string;
  blurb: string;
  actions: string[];
  // A section with a `wire` is LIVE: its buttons are enabled and `wire` gets a
  // per-section output area (see section.ts). Without it the buttons stay disabled
  // until the section's own ticket (04–06) wires them.
  wire?: SectionWire;
}

const SECTIONS: Section[] = [
  {
    title: "Notifications",
    ns: "notifications",
    ticket: "03",
    blurb: "Post a desktop notification, then receive the notification-activated event when the user clicks it.",
    actions: ["Send notification"],
    wire: wireNotifications,
  },
  {
    title: "Global shortcuts",
    ns: "shortcuts",
    ticket: "03",
    blurb: "Register a system-wide accelerator; it fires shortcut-activated even while the app is unfocused.",
    actions: ["Register global shortcut"],
    wire: wireShortcuts,
  },
  {
    title: "Drag and drop",
    ns: "dragDrop",
    pending: true,
    ticket: "04",
    blurb: "Drop files onto the window; each dropped path is granted temporary read access, proven by reading it back.",
    actions: [],
    wire: wireDragDrop,
  },
  {
    title: "Filesystem watcher",
    ns: "fs",
    match: (name) => name.toLowerCase().includes("watch"),
    ticket: "04",
    blurb: "Watch a directory; live create/modify/delete events stream in off the UI thread, marshalled back.",
    actions: ["Start watching", "Trigger a change", "Stop watching"],
    wire: wireWatcher,
  },
  {
    title: "Window controls",
    ns: "window",
    ticket: "05",
    blurb: "Resize, minimize and maximize the real window. Move / always-on-top are part of the API but report unavailable under Wayland — shown honestly, never faked.",
    actions: ["Resize window", "Minimize", "Maximize / restore", "Move window", "Always on top"],
    wire: wireWindow,
  },
  {
    title: "Dialogs",
    ns: "dialog",
    ticket: "05",
    blurb: "Show a native message dialog at each level and a confirmation dialog; the confirmation's boolean result is reported back (a cancel is a legitimate “no”, not an error).",
    actions: ["Message dialog", "Confirm dialog"],
    wire: wireDialogs,
  },
  {
    title: "External URLs",
    ns: "shell",
    ticket: "20",
    blurb: "Open an allowed https URL in the default browser via the safe external-URL path (no arbitrary shell execution). A second button asks for a blocked file:// scheme and shows the runtime's structured URL_SCHEME_DENIED denial.",
    actions: ["Open external URL", "Try a blocked URL"],
    wire: wireExternal,
  },
  {
    title: "Deep links",
    ns: "deepLinks",
    ticket: "20",
    blurb: "Show the deep link the app was launched with (relaunch the built binary with a showcase://… argument to see one); links delivered while running arrive in Recent events. Nothing is synthesised from the page.",
    actions: ["Show launch link"],
    wire: wireDeepLinks,
  },
  {
    title: "Application directories",
    ns: "paths",
    ticket: "20",
    blurb: "Inspect the resolved application directories (data, config, cache, resources). Requires the app identifier to be set — obtaining a path is not filesystem access.",
    actions: ["Get application directories"],
    wire: wirePaths,
  },
  {
    title: "Capability permission errors",
    ns: "clipboard",
    ticket: "20",
    blurb: "Clipboard is registered but NOT granted by this app. Its chip reads permission-denied, and invoking it returns the structured CAPABILITY_DENIED error — availability ≠ permission, deny-by-default, shown honestly.",
    actions: ["Invoke ungranted capability"],
    wire: wirePermissionErrors,
  },
];

// --- availability aggregation -------------------------------------------------

// Most-severe-first, so a section with any denied/unsupported entry surfaces that
// rather than an over-optimistic "available".
const SEVERITY: ViewState[] = ["permission-denied", "unsupported", "unavailable", "available"];

function entriesFor(section: Section, all: CapabilityInfo[]): CapabilityInfo[] {
  return all.filter((c) => {
    const namespace = c.name.split(".")[0];
    if (namespace !== section.ns) return false;
    return section.match ? section.match(c.name) : true;
  });
}

function aggregate(section: Section, entries: CapabilityInfo[]): ViewState {
  if (section.pending || entries.length === 0) return "pending";
  if (entries.every((c) => c.status === "available")) return "available";
  for (const s of SEVERITY) {
    if (entries.some((c) => c.status === s)) return s;
  }
  return "unavailable";
}

function firstReason(entries: CapabilityInfo[]): string {
  const bad = entries.find((c) => c.status !== "available");
  return bad?.reason ?? "";
}

// --- rendering ----------------------------------------------------------------

function renderStep(section: Section, all: CapabilityInfo[]): HTMLElement {
  const entries = entriesFor(section, all);
  const state = aggregate(section, entries);
  const reason = state === "pending" ? "" : firstReason(entries);
  const live = section.wire !== undefined;

  // Live sections get enabled buttons; the rest stay disabled with the ticket that
  // will wire them. `byLabel` lets a wire look its buttons up by label (section.ts).
  const byLabel = new Map<string, HTMLButtonElement>();
  const buttons = section.actions.map((label) => {
    const attrs: Record<string, string> = { class: "act" };
    if (!live) {
      attrs.disabled = "true";
      attrs.title = `Wired in ticket ${section.ticket}`;
    }
    const b = h("button", attrs, label);
    byLabel.set(label, b);
    return b;
  });

  // The per-section output area a live wire renders results / structured errors into.
  const out = h("div", { class: "out" });

  const body = h(
    "div",
    { class: "body" },
    h("div", { class: "rowtop" }, h("h2", {}, section.title), chip(state)),
    h("p", { class: "blurb" }, section.blurb),
    reasonNote(state, reason),
    h("div", { class: "actions" }, ...buttons),
    out,
  );
  if (!live) body.append(h("p", { class: "pendhint" }, `Native wiring lands in ticket ${section.ticket}.`));

  if (section.wire) {
    section.wire({ entries, state, button: (label) => byLabel.get(label), out });
  }

  return h("div", { class: "step" }, mark(state), body);
}

function renderProgress(sections: Section[], all: CapabilityInfo[]): HTMLElement {
  const available = sections.filter((s) => aggregate(s, entriesFor(s, all)) === "available").length;
  const pct = sections.length > 0 ? Math.round((available / sections.length) * 100) : 0;
  return h(
    "div",
    { class: "progress" },
    h(
      "div",
      { class: "meta" },
      h("span", {}, "Runtime validation run"),
      h("span", {}, h("b", {}, String(available)), ` / ${sections.length} available · ${pct}%`),
    ),
    h("div", { class: "bar" }, h("i", { style: `width:${pct}%` })),
  );
}

// The always-on Capability availability panel: the live, complete `listCapabilities()`
// output, grouped by namespace, every entry rendered through the same honest-state
// vocabulary — including the denied/unavailable ones (menu/tray are registered but
// ungranted here, and show as such — honest, not hidden).
function renderAvailability(all: CapabilityInfo[]): HTMLElement {
  const groups = new Map<string, CapabilityInfo[]>();
  for (const c of all) {
    const ns = c.name.split(".")[0];
    (groups.get(ns) ?? groups.set(ns, []).get(ns)!).push(c);
  }

  const panel = h("section", { class: "avail" }, h("h2", { class: "availability-heading" }, "Capability availability"));
  if (all.length === 0) {
    panel.append(h("p", { class: "blurb" }, "listCapabilities() returned nothing — run under `sleipnir dev`."));
    return panel;
  }
  for (const [ns, entries] of groups) {
    const group = h("div", { class: "ns" }, h("div", { class: "nshd" }, ns));
    for (const c of entries) {
      const state = viewStateOf(c.status);
      group.append(
        h("div", { class: "row" }, h("span", { class: "nm" }, c.name), chip(state)),
        reasonNote(state, c.reason),
      );
    }
    panel.append(group);
  }
  return panel;
}

function renderShell(all: CapabilityInfo[]): void {
  const root = document.getElementById("app");
  if (!root) return;
  root.replaceChildren();

  root.append(
    h(
      "header",
      {},
      h("h1", {}, "Sleipnir Capability Showcase"),
      h("p", { class: "sub" }, "Every 0.5.0-alpha capability, validated against the real backend — honest states, never faked."),
      h("p", { class: "env" }, "Bridge: ", h("b", {}, isSleipnir() ? "connected" : "not detected (run under `sleipnir dev`)")),
    ),
    renderProgress(SECTIONS, all),
    ...SECTIONS.map((s) => renderStep(s, all)),
    renderAvailability(all),
  );

  // Event log drawer (starts collapsed; the button toggles it).
  const logBox = h("div", { class: "log" });
  const drawer = h(
    "div",
    { class: "drawer" },
    h(
      "div",
      { class: "hd" },
      h("h2", {}, "Recent capability events"),
      buttonEl("Close", "act", () => drawer.classList.remove("open")),
    ),
    logBox,
  );
  const toggle = buttonEl("Events", "act primary drawer-toggle", () => drawer.classList.toggle("open"));
  document.body.append(drawer, toggle);
  mountLog(logBox);
}

function buttonEl(label: string, cls: string, onClick: () => void): HTMLButtonElement {
  const b = h("button", { class: cls }, label);
  b.addEventListener("click", onClick);
  return b;
}

// --- event wiring -------------------------------------------------------------

// Scaffold subscriptions: the lifecycle and window events prove the shared log pipe
// works end-to-end today. Capability-specific events (notification-activated,
// shortcut-activated, drag-drop, watcher, deep-link) are added by tickets 03–06.
function subscribeEvents(): void {
  for (const name of ["starting", "ready", "stopping", "stopped"]) {
    listen(`sleipnir:application:${name}`, () => logEvent("lifecycle", name));
  }
  for (const name of ["created", "ready", "shown", "hidden", "focused", "closed", "destroyed"]) {
    listen(`sleipnir:window:${name}`, () => logEvent("window", name));
  }

  // Ticket 03 — the native-effect round-trips this section exists to prove: a clicked
  // notification and a shortcut fired while unfocused each land here as a feed line.
  listen<Notification_Activated_Event>("sleipnir:notifications:activated", (p) =>
    logEvent("notif", `activated id=${p.id}`),
  );
  listen<Shortcut_Activated_Event>("sleipnir:shortcuts:activated", (p) =>
    logEvent("shortcut", `activated ${p.accelerator} (${p.id})`),
  );

  // Ticket 04 — the native-effect round-trips these sections prove: a real file drop,
  // and a watcher change event streaming off the watcher thread. The sections render
  // their own richer detail (drop-read proof, watcher status); these lines are the
  // canonical "it happened" evidence in the shared feed.
  listen<Drag_Drop_Event>("sleipnir:drag-drop:entered", () => logEvent("dnd", "drag entered window"));
  listen<Files_Dropped_Event>("sleipnir:drag-drop:dropped", (p) =>
    logEvent("dnd", `dropped ${p.files.length} path(s)`),
  );
  listen<File_Watch_Event>("sleipnir:fs:watch:event", (p) =>
    logEvent("watch", `${p.kind} ${p.path.split("/").pop() ?? p.path}`),
  );
}

// --- boot ---------------------------------------------------------------------

async function main(): Promise<void> {
  subscribeEvents();

  let capabilities: CapabilityInfo[] = [];
  try {
    capabilities = await listCapabilities();
  } catch (err) {
    // Honest failure: render the shell with an empty list and record why, rather
    // than pretending everything is available.
    logEvent("error", `listCapabilities failed: ${describeError(err)}`);
  }

  renderShell(capabilities);
  logEvent("lifecycle", `frontend ready — ${capabilities.length} capabilities introspected`);
}

void main();
