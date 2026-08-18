// Drag & drop section (wayfinder ticket 04, prompt §22 / §5 / §16).
//
// Drag & drop is EVENT-ONLY: the app cannot synthesise a drop, it can only react to
// one. We subscribe to the three reserved drag-drop events — entered/left drive the
// drop-zone highlight, and a completed drop mints a TEMPORARY, revocable Read grant for
// each dropped path (runtime/dragdrop.odin:131). We prove that grant is real by reading
// each dropped path straight back through the public `fs` SDK: a dropped file becomes
// readable via fs.readText, a dropped folder listable via fs.listDirectory — access the
// app holds for no other path on disk, and only because it was dropped. The grant is
// SCOPED to what was dropped (a file grant reads that file; a directory grant lists that
// tree), which the two branches below make visible. Nothing is faked: a path that will
// not read renders the runtime's exact structured error (§16).

import { fs, listen } from "@sleipnir/runtime";
import type { Drag_Drop_Event, Drag_Drop_File, Files_Dropped_Event } from "@sleipnir/runtime";
import { describeError, errorBox, h } from "../ui.ts";
import { logEvent } from "../log.ts";
import type { WireContext } from "../section.ts";

// Cap the previewed content so a large dropped file doesn't flood the section.
const SNIPPET = 140;

export function wireDragDrop(ctx: WireContext): void {
  // The drop zone lives in the section's output area; the section has no action button
  // (a drop cannot be triggered from script — the interaction IS the drag).
  const zone = h(
    "div",
    { class: "dropzone" },
    h("div", { class: "dz-title" }, "Drag files or a folder here"),
    h(
      "div",
      { class: "dz-hint" },
      "Drop a real item from your file manager — each dropped path is granted temporary read access, proven below.",
    ),
  );
  const results = h("div", { class: "dz-results" });
  ctx.out.replaceChildren(zone, results);

  // entered/left are window-level edges: they only toggle the drop affordance. The
  // completed drop carries the paths and is where the temporary grant is proven.
  listen<Drag_Drop_Event>("sleipnir:drag-drop:entered", () => zone.classList.add("hot"));
  listen<Drag_Drop_Event>("sleipnir:drag-drop:left", () => zone.classList.remove("hot"));
  listen<Files_Dropped_Event>("sleipnir:drag-drop:dropped", (p) => {
    zone.classList.remove("hot");
    void showDrop(p.files, results);
  });
}

async function showDrop(files: Drag_Drop_File[], out: HTMLElement): Promise<void> {
  if (files.length === 0) {
    out.replaceChildren(h("div", { class: "res" }, "The drop delivered no files."));
    return;
  }
  const box = h(
    "div",
    { class: "res list" },
    h("div", { class: "cap" }, `Dropped ${files.length} path(s) — reading each back through its temporary grant`),
  );
  out.replaceChildren(box);
  for (const f of files) box.append(await proveOne(f));
}

// Read one dropped path back to prove its temporary Read grant. A file is read as text;
// if that fails the path may be a directory, listed instead (a directory-scoped grant).
// Both failing surfaces the runtime's structured error — never a faked success.
async function proveOne(f: Drag_Drop_File): Promise<HTMLElement> {
  const head = h("div", { class: "kv" }, h("span", { class: "k" }, f.name), h("span", { class: "v" }, f.path));
  try {
    const { content } = await fs.readText({ path: f.path });
    logEvent("dnd", `read file ${f.name} (${content.length} chars) via temporary grant`);
    const entry = h(
      "div",
      { class: "res ok" },
      head,
      h("div", { class: "proof" }, `File · ${content.length} chars readable via the temporary Read grant`),
    );
    if (content.length > 0) {
      entry.append(h("pre", { class: "snip" }, content.length > SNIPPET ? `${content.slice(0, SNIPPET)}…` : content));
    }
    return entry;
  } catch (fileErr) {
    try {
      const { entries } = await fs.listDirectory({ path: f.path });
      logEvent("dnd", `listed folder ${f.name} (${entries.length} entries) via temporary grant`);
      return h(
        "div",
        { class: "res ok" },
        head,
        h(
          "div",
          { class: "proof" },
          `Directory · ${entries.length} ${entries.length === 1 ? "entry" : "entries"} listable via the temporary Read grant`,
        ),
      );
    } catch {
      logEvent("error", `drop read failed for ${f.name}: ${describeError(fileErr)}`);
      const wrap = h("div", {}, head);
      wrap.append(errorBox(fileErr));
      return wrap;
    }
  }
}
