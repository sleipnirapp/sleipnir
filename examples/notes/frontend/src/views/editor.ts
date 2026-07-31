// The editor view: create a new note or edit an existing one. Save routes to
// notes:create or notes:update; an existing note also offers Delete (native-free)
// and Copy (drives the clipboard capability). A structured INVALID_NOTE error from
// the runtime is shown inline against the offending field rather than as a generic
// failure — the whole point of typed command errors with `details`.

import { SleipnirError } from "@sleipnir/runtime";
import { copyNote, createNote, deleteNote, getNote, updateNote } from "../api.ts";
import { navigate } from "../router.ts";
import { button, el, errorMessage } from "../dom.ts";

export function renderEditor(root: HTMLElement, id: number | null): void {
  const titleInput = el("input", { class: "title-input" });
  titleInput.type = "text";
  titleInput.placeholder = "Title";

  const titleError = el("p", { class: "field-error" });

  const bodyInput = el("textarea", { class: "body-input" });
  bodyInput.placeholder = "Write your note…";
  bodyInput.rows = 16;

  const status = el("p", { class: "status" });

  const actions = el("div", { class: "actions" });
  const back = button("← Back", () => navigate("#/"));
  const save = button("Save", () => runSave(), "primary");
  actions.append(back, el("div", { class: "spacer" }), save);

  // Delete and Copy only make sense for a persisted note.
  if (id !== null) {
    actions.append(
      button("Copy", () => runCopy(id, status)),
      button("Delete", () => runDelete(id, status)),
    );
  }

  root.replaceChildren(
    el("main", { class: "view editor" }, [
      titleInput,
      titleError,
      bodyInput,
      status,
      actions,
    ]),
  );

  if (id !== null) {
    status.textContent = "Loading…";
    getNote(id)
      .then((note) => {
        titleInput.value = note.title;
        bodyInput.value = note.body;
        status.textContent = "";
      })
      .catch((err) => {
        status.textContent =
          err instanceof SleipnirError && err.code === "NOTE_NOT_FOUND"
            ? "That note no longer exists."
            : `Could not load the note: ${errorMessage(err)}`;
      });
  }

  function runSave(): void {
    titleError.textContent = "";
    status.textContent = "Saving…";
    const title = titleInput.value;
    const body = bodyInput.value;
    const request = id === null ? createNote(title, body) : updateNote(id, title, body);
    request
      .then((note) => {
        status.textContent = "";
        // After creating, move to the persisted note's route so a second Save
        // updates rather than duplicates.
        navigate(`#/note/${note.id}`);
      })
      .catch((err) => showSaveError(err));
  }

  function showSaveError(err: unknown): void {
    status.textContent = "";
    if (err instanceof SleipnirError && err.code === "INVALID_NOTE") {
      const field = fieldOf(err.details);
      if (field === "title") {
        titleError.textContent = err.message;
        titleInput.focus();
        return;
      }
    }
    status.textContent = `Could not save: ${errorMessage(err)}`;
  }
}

function runCopy(id: number, status: HTMLElement): void {
  copyNote(id)
    .then(() => {
      status.textContent = "Copied to clipboard.";
    })
    .catch((err) => {
      status.textContent = `Copy failed: ${errorMessage(err)}`;
    });
}

function runDelete(id: number, status: HTMLElement): void {
  deleteNote(id)
    .then(() => navigate("#/"))
    .catch((err) => {
      status.textContent = `Delete failed: ${errorMessage(err)}`;
    });
}

// The runtime attaches `{ field: "<name>" }` to an INVALID_NOTE error's details;
// read it defensively (details is typed `unknown`).
function fieldOf(details: unknown): string | undefined {
  if (details && typeof details === "object" && "field" in details) {
    const value = (details as Record<string, unknown>).field;
    return typeof value === "string" ? value : undefined;
  }
  return undefined;
}
