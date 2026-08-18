// The shared "Recent capability events" feed.
//
// One rolling, newest-first, timestamped log with colour-coded source tags. It is
// the single place every native effect surfaces — the notification-activated click,
// the shortcut that fired while unfocused, a file drop, a watcher change, a deep
// link. Tickets 03–06 call `logEvent(source, message)` from their event handlers;
// this module owns the buffer and the DOM rendering.

import { h } from "./ui.ts";

// The known event sources. Each maps to a `.log .src.<source>` colour in style.css;
// keeping the set closed means an unstyled tag can't slip in unnoticed.
export type LogSource =
  | "lifecycle"
  | "window"
  | "notif"
  | "shortcut"
  | "dnd"
  | "watch"
  | "deeplink"
  | "dialog"
  | "shell"
  | "paths"
  | "perm"
  | "error";

interface LogLine {
  ts: string;
  source: LogSource;
  message: string;
}

const MAX_LINES = 80;
const lines: LogLine[] = [];
let box: HTMLElement | null = null;

// Bind the log to its container element (called once at boot).
export function mountLog(el: HTMLElement): void {
  box = el;
  render();
}

// Append an event. Safe to call before mountLog (buffered) and from any handler.
export function logEvent(source: LogSource, message: string): void {
  lines.unshift({ ts: timestamp(), source, message });
  if (lines.length > MAX_LINES) lines.length = MAX_LINES;
  render();
}

function timestamp(): string {
  const d = new Date();
  const p = (n: number) => String(n).padStart(2, "0");
  return `${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
}

function render(): void {
  if (!box) return;
  box.replaceChildren();
  if (lines.length === 0) {
    box.append(h("div", { class: "empty" }, "No capability events yet — exercise a capability above."));
    return;
  }
  for (const l of lines) {
    box.append(
      h(
        "div",
        { class: "line" },
        h("span", { class: "ts" }, l.ts),
        h("span", { class: `src ${l.source}` }, l.source),
        h("span", { class: "msg" }, l.message),
      ),
    );
  }
}
