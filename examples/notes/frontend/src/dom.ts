// Tiny DOM helpers so the views build elements without innerHTML — note titles and
// bodies are user content, and textContent keeps them from ever being parsed as
// markup. No framework, no virtual DOM (AGENTS.md: framework-agnostic).

import { SleipnirError } from "@sleipnir/runtime";

export function el<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  opts: { class?: string; text?: string } = {},
  children: (Node | string)[] = [],
): HTMLElementTagNameMap[K] {
  const node = document.createElement(tag);
  if (opts.class) node.className = opts.class;
  if (opts.text !== undefined) node.textContent = opts.text;
  for (const child of children) node.append(child);
  return node;
}

export function button(label: string, onClick: () => void, cls = ""): HTMLButtonElement {
  const b = el("button", { class: cls, text: label });
  b.type = "button";
  b.addEventListener("click", onClick);
  return b;
}

// A human-readable message for any rejection. A SleipnirError carries the runtime's
// message; anything else falls back to its string form.
export function errorMessage(err: unknown): string {
  if (err instanceof SleipnirError) return err.message;
  if (err instanceof Error) return err.message;
  return String(err);
}

// Format a unix-seconds timestamp for display in the local timezone.
export function formatTime(unixSeconds: number): string {
  return new Date(unixSeconds * 1000).toLocaleString();
}
