// A minimal hash router — framework-agnostic, no state library (AGENTS.md). Hash
// routing deliberately sidesteps the runtime's navigation-security concern: there
// is no top-level navigation to intercept, and the embedded build needs no SPA
// server fallback because the URL path never changes.
//
// Routes:
//   #/            list + search
//   #/new         editor on a blank note
//   #/note/:id    editor on an existing note
//
// The views import navigate() to move between routes and refresh() to re-render the
// active route (used when an Odin `notes:changed` event arrives).

import { renderList } from "./views/list.ts";
import { renderEditor } from "./views/editor.ts";

let mount: HTMLElement | null = null;

export function startRouter(root: HTMLElement): void {
  mount = root;
  window.addEventListener("hashchange", refresh);
  refresh();
}

// Go to `hash`. If it is already the current hash, setting location.hash fires no
// hashchange event, so re-render explicitly to keep navigation idempotent.
export function navigate(hash: string): void {
  if (location.hash === hash) {
    refresh();
  } else {
    location.hash = hash;
  }
}

// Re-render whatever route is currently active.
export function refresh(): void {
  if (!mount) return;
  const hash = location.hash || "#/";

  const noteMatch = hash.match(/^#\/note\/(\d+)$/);
  if (noteMatch) {
    renderEditor(mount, Number(noteMatch[1]));
    return;
  }
  if (hash === "#/new") {
    renderEditor(mount, null);
    return;
  }
  renderList(mount);
}
