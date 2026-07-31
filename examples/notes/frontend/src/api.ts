// Typed wrappers over the Sleipnir SDK's invoke() for the Notes commands. Keeping
// them in one module means the views never build raw command names or payloads —
// they call listNotes(), createNote(...), etc. The shapes here mirror the Odin
// request/response structs in ../../main.odin and the store types; the field names
// ARE the wire contract (do not rename one side without the other).

import { invoke } from "@sleipnir/runtime";

export interface NoteSummary {
  id: number;
  title: string;
  updated: number;
  snippet: string;
}

export interface Note {
  id: number;
  title: string;
  body: string;
  created: number;
  updated: number;
}

export function listNotes(): Promise<NoteSummary[]> {
  return invoke<{ notes: NoteSummary[] }>("notes:list").then((r) => r.notes ?? []);
}

export function searchNotes(query: string): Promise<NoteSummary[]> {
  return invoke<{ notes: NoteSummary[] }>("notes:search", { query }).then(
    (r) => r.notes ?? [],
  );
}

export function getNote(id: number): Promise<Note> {
  return invoke<{ note: Note }>("notes:get", { id }).then((r) => r.note);
}

export function createNote(title: string, body: string): Promise<Note> {
  return invoke<{ note: Note }>("notes:create", { title, body }).then((r) => r.note);
}

export function updateNote(id: number, title: string, body: string): Promise<Note> {
  return invoke<{ note: Note }>("notes:update", { id, title, body }).then((r) => r.note);
}

export function deleteNote(id: number): Promise<void> {
  return invoke<Record<string, never>>("notes:delete", { id }).then(() => undefined);
}

export function copyNote(id: number): Promise<void> {
  return invoke<Record<string, never>>("notes:copy", { id }).then(() => undefined);
}

export interface ExportResult {
  path: string;
  exported: boolean;
}

export function exportNotes(): Promise<ExportResult> {
  return invoke<ExportResult>("notes:export");
}
