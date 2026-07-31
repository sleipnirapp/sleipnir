// The list view: every note as a clickable summary row, a live search box, a "New
// note" action, and an Export action that drives the native save dialog. The search
// box shares one code path with the plain list — an empty query lists everything —
// mirroring the store's search()/list() split.

import {
  exportNotes,
  listNotes,
  searchNotes,
  startImport,
  type ImportHandle,
  type NoteSummary,
} from "../api.ts";
import { navigate } from "../router.ts";
import { button, el, errorMessage, formatTime } from "../dom.ts";

// Preserved across re-renders (a notes:changed refresh rebuilds the view) so the
// search box keeps its text and the list stays filtered.
let currentQuery = "";

export function renderList(root: HTMLElement): void {
  const status = el("p", { class: "status" });
  const rows = el("div", { class: "rows" });

  const search = el("input", { class: "search" });
  search.type = "search";
  search.placeholder = "Search notes…";
  search.value = currentQuery;
  search.addEventListener("input", () => {
    currentQuery = search.value;
    load(rows, status);
  });

  const bar = el("header", { class: "bar" }, [
    el("h1", { text: "Notes" }),
    el("div", { class: "spacer" }),
    button("Import JSON…", () => runImport("json", status)),
    button("Import Markdown…", () => runImport("markdown", status)),
    button("Export…", () => runExport(status)),
    button("New note", () => navigate("#/new"), "primary"),
  ]);

  root.replaceChildren(el("main", { class: "view list" }, [bar, search, status, rows]));
  load(rows, status);
}

function load(rows: HTMLElement, status: HTMLElement): void {
  const query = currentQuery.trim();
  const request = query === "" ? listNotes() : searchNotes(query);
  request
    .then((notes) => renderRows(rows, status, notes))
    .catch((err) => {
      status.textContent = `Could not load notes: ${errorMessage(err)}`;
    });
}

function renderRows(rows: HTMLElement, status: HTMLElement, notes: NoteSummary[]): void {
  status.textContent = "";
  if (notes.length === 0) {
    rows.replaceChildren(
      el("p", {
        class: "empty",
        text: currentQuery.trim() === "" ? "No notes yet. Create one." : "No matching notes.",
      }),
    );
    return;
  }

  const items = notes.map((note) => {
    const row = el("article", { class: "row" }, [
      el("h2", { text: note.title || "(untitled)" }),
      el("p", { class: "snippet", text: note.snippet || "" }),
      el("time", { class: "meta", text: formatTime(note.updated) }),
    ]);
    row.tabIndex = 0;
    row.addEventListener("click", () => navigate(`#/note/${note.id}`));
    row.addEventListener("keydown", (e) => {
      if (e.key === "Enter") navigate(`#/note/${note.id}`);
    });
    return row;
  });
  rows.replaceChildren(...items);
}

function runExport(status: HTMLElement): void {
  status.textContent = "Exporting…";
  exportNotes()
    .then((result) => {
      status.textContent = result.exported
        ? `Exported to ${result.path}`
        : "Export cancelled.";
    })
    .catch((err) => {
      status.textContent = `Export failed: ${errorMessage(err)}`;
    });
}

// Run an import: pick the source through a native dialog, then track the background
// task's progress with a live status line and a Cancel button. notes:changed (fired
// once by the task) triggers the list refresh; here we only report the outcome.
function runImport(source: "json" | "markdown", status: HTMLElement): void {
  status.textContent = "Opening…";
  startImport(source, {
    onProgress: (done, total) => {
      status.textContent = total > 0 ? `Importing ${done}/${total}…` : "Importing…";
    },
    onDone: (report) => {
      const parts = [`Imported ${report.added}`, `skipped ${report.skipped}`];
      if (report.warnings.length > 0) parts.push(`${report.warnings.length} warning(s)`);
      if (report.cancelled) parts.push("(cancelled)");
      status.replaceChildren(document.createTextNode(parts.join(", ")));
    },
    onError: (message) => {
      status.textContent = `Import failed: ${message}`;
    },
  })
    .then((handle: ImportHandle | null) => {
      if (!handle) {
        status.textContent = "Import cancelled.";
        return;
      }
      status.replaceChildren(
        document.createTextNode("Importing… "),
        button("Cancel", () => void handle.cancel()),
      );
    })
    .catch((err) => {
      status.textContent = `Import failed: ${errorMessage(err)}`;
    });
}
