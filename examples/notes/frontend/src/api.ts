// The Notes application's data layer, built ENTIRELY on Sleipnir's public
// TypeScript API (ticket N1). Application commands go through the generated
// `commands.notes.*` wrappers; native functionality (dialogs, clipboard, scoped
// filesystem, background tasks) goes through the SDK's `dialog` / `clipboard` /
// `fs` / `tasks` — never a low-level `invoke` for dialog/clipboard/fs anywhere in
// the frontend. The field names cross the wire as-is (do not rename one side only).

import { clipboard, dialog, fs, tasks, type Task } from "@sleipnir/runtime";
import { commands } from "./generated/sleipnir-api.ts";
import {
  Import_Source,
  type Import_Report,
  type Note,
  type Note_Summary,
} from "./generated/sleipnir-contract.ts";

export type NoteSummary = Note_Summary;
export type { Note, Import_Report };

// --- application commands (generated wrappers) --------------------------------

export function listNotes(): Promise<NoteSummary[]> {
  return commands.notes.list().then((r) => r.notes ?? []);
}

export function searchNotes(query: string): Promise<NoteSummary[]> {
  return commands.notes.search({ query }).then((r) => r.notes ?? []);
}

export function getNote(id: number): Promise<Note> {
  return commands.notes.get({ id }).then((r) => r.note);
}

export function createNote(title: string, body: string): Promise<Note> {
  return commands.notes.create({ title, body }).then((r) => r.note);
}

export function updateNote(id: number, title: string, body: string): Promise<Note> {
  return commands.notes.update({ id, title, body }).then((r) => r.note);
}

export function deleteNote(id: number): Promise<void> {
  return commands.notes.delete({ id });
}

// --- clipboard (native capability) -------------------------------------------

// Copy a note to the clipboard. Pure frontend now: fetch the note, then use the
// clipboard capability directly (the old notes:copy command was removed — N1).
export async function copyNote(id: number): Promise<void> {
  const note = await getNote(id);
  await clipboard.writeText({ text: `${note.title}\n\n${note.body}` });
}

// --- export (data-only command + native dialog + fs) -------------------------

export interface ExportResult {
  exported: boolean;
  path?: string;
}

// Export drives the whole write side from the frontend: ask Odin for the JSON,
// pick a destination, authorize that path for writing, write it, then revoke.
export async function exportNotes(): Promise<ExportResult> {
  const { content } = await commands.notes.export();
  const chosen = await dialog.saveFile({
    title: "Export notes",
    suggestedName: "notes.json",
    filters: [{ name: "Notes JSON", extensions: ["json"] }],
  });
  if (chosen.cancelled) return { exported: false };

  const auth = await fs.authorizePath({ path: chosen.path, access: "write" });
  try {
    await fs.writeText({ path: chosen.path, content, create: true, truncate: true });
    return { exported: true, path: chosen.path };
  } finally {
    await fs.revokePath({ id: auth.id });
  }
}

// --- import (dialog -> authorize -> background task) --------------------------

export interface ImportHandlers {
  onProgress?: (done: number, total: number) => void;
  onDone: (report: Import_Report) => void;
  onError: (message: string) => void;
}

export interface ImportHandle {
  taskId: string;
  cancel: () => Promise<void>;
}

// Start a JSON-file or Markdown-directory import. Returns null if the user cancels
// the dialog. Otherwise it authorizes the selected path for reading, starts the
// notes:import task, and wires progress/terminal callbacks — revoking the grant on
// the task's terminal event (shutdown revoke-all is the backstop).
export async function startImport(
  source: "json" | "markdown",
  handlers: ImportHandlers,
): Promise<ImportHandle | null> {
  let path: string;
  if (source === "json") {
    const result = await dialog.openFile({
      title: "Import notes",
      filters: [{ name: "Notes", extensions: ["json"] }],
    });
    if (result.cancelled || result.files.length === 0) return null;
    path = result.files[0].path;
  } else {
    const result = await dialog.openDirectory({ title: "Import Markdown directory" });
    if (result.cancelled) return null;
    path = result.path;
  }

  const auth = await fs.authorizePath({ path, access: "read" });
  const cleanup = (): Promise<void> => fs.revokePath({ id: auth.id });

  const task: Task = await tasks.start("notes:import", {
    source: source === "json" ? Import_Source.Json_File : Import_Source.Markdown_Directory,
    path,
    authId: auth.id,
  });

  const stops: Array<() => void> = [];
  const finish = () => {
    for (const stop of stops) stop();
    void cleanup();
  };

  if (handlers.onProgress) {
    stops.push(
      tasks.onProgress(task.id, (p) => handlers.onProgress!(p.current, p.total)),
    );
  }
  stops.push(
    tasks.onCompleted<Import_Report>(task.id, (report) => {
      finish();
      handlers.onDone(report);
    }),
  );
  stops.push(
    tasks.onFailed(task.id, (error) => {
      finish();
      handlers.onError(error.message);
    }),
  );

  return { taskId: task.id, cancel: () => tasks.cancel(task.id).then(() => undefined) };
}
