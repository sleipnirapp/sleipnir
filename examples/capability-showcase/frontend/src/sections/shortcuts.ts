// Global shortcuts section (wayfinder ticket 03, prompt §22).
//
// Register an application-scoped global shortcut through the public `shortcuts` SDK,
// list the registered shortcuts, and prove it fires while the app is unfocused:
// pressing the accelerator raises `sleipnir:shortcuts:activated`, which main.ts logs
// into the Recent-events feed. The compositor may bind a DIFFERENT effective trigger
// than requested (prompt §4), so we always surface the effective one it reports.
// Register failures / unavailability surface honestly as the runtime's structured
// error, never as a faked success.

import { shortcuts } from "@sleipnir/runtime";
import type { Shortcut_Info } from "@sleipnir/runtime";
import { describeError, errorBox, h } from "../ui.ts";
import { logEvent } from "../log.ts";
import type { WireContext } from "../section.ts";

const ID = "showcase-toggle";
const ACCEL = "Ctrl+Alt+K";

export function wireShortcuts(ctx: WireContext): void {
  const btn = ctx.button("Register global shortcut");
  if (!btn) return;
  btn.addEventListener("click", () => void register(btn, ctx.out));
}

async function register(btn: HTMLButtonElement, out: HTMLElement): Promise<void> {
  btn.disabled = true;
  try {
    // Re-register cleanly so a second click doesn't fail with SHORTCUT_ALREADY_REGISTERED:
    // unregister our own id first if it is already bound. A genuine failure (invalid
    // accelerator, conflict, portal unavailable) still surfaces through the catch.
    const before = await shortcuts.list();
    if (before.shortcuts.some((s) => s.id === ID)) {
      await shortcuts.unregister({ id: ID });
    }

    const info = await shortcuts.register({ id: ID, accelerator: ACCEL });
    const after = await shortcuts.list();
    out.replaceChildren(
      h(
        "div",
        { class: "res ok" },
        `Registered "${info.id}". Effective trigger: ${info.accelerator}. Press it while another window has focus — the activation lands in Recent events.`,
      ),
      renderList(after.shortcuts),
    );
    logEvent("shortcut", `registered ${info.id} -> ${info.accelerator}`);
  } catch (err) {
    out.replaceChildren(errorBox(err));
    logEvent("error", `shortcuts.register failed: ${describeError(err)}`);
  } finally {
    btn.disabled = false;
  }
}

function renderList(list: Shortcut_Info[]): HTMLElement {
  const box = h("div", { class: "res list" }, h("div", { class: "cap" }, `Registered shortcuts (${list.length})`));
  for (const s of list) {
    box.append(h("div", { class: "kv" }, h("span", { class: "k" }, s.id), h("span", { class: "v" }, s.accelerator)));
  }
  return box;
}
