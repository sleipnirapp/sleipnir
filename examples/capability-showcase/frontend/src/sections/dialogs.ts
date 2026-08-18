// Dialogs section (wayfinder ticket 05, prompt §22 / §10).
//
// Present the two synchronous native dialogs through the public `dialog` SDK: a message
// alert shown at each level (info / warning / error) and a yes/no confirm whose boolean
// result round-trips into the UI. A cancelled confirm is confirmed=false — a legitimate
// answer, NOT an error (§10) — so it renders as an ordinary result, never an error box.
//
// windowId is left empty: the runtime parents the dialog to the main window
// (capabilities.odin resolve_owner_window). Both dialogs are UI-thread ops invoked over
// RPC; nothing here runs on a worker (§24). File-picker and clipboard dialogs are out of
// scope for this release (map: not in §22's validation list).

import { dialog } from "@sleipnir/runtime";
import { describeError, errorBox, h } from "../ui.ts";
import { logEvent } from "../log.ts";
import type { WireContext } from "../section.ts";

// The three message levels, cycled one per click so all of them are exercised on the real
// backend across successive clicks without stacking three modal dialogs at once.
const LEVELS = ["info", "warning", "error"] as const;

export function wireDialogs(ctx: WireContext): void {
  const message = ctx.button("Message dialog");
  const confirm = ctx.button("Confirm dialog");
  if (!message || !confirm) return;

  let levelIndex = 0;

  onClick(message, async () => {
    const level = LEVELS[levelIndex];
    const next = LEVELS[(levelIndex + 1) % LEVELS.length];
    try {
      await dialog.message({
        title: `Message dialog — ${level}`,
        message: `This is a native "${level}" message dialog from the Sleipnir capability showcase.`,
        level,
        windowId: "",
      });
      levelIndex = (levelIndex + 1) % LEVELS.length;
      ctx.out.replaceChildren(
        h(
          "div",
          { class: "res ok" },
          h("div", {}, `Shown a native "${level}" message dialog.`),
          h("div", { class: "sub" }, `Click again for the "${next}" level — all three are exercised in turn.`),
        ),
      );
      logEvent("dialog", `message shown (${level})`);
    } catch (err) {
      ctx.out.replaceChildren(errorBox(err));
      logEvent("error", `dialog.message failed: ${describeError(err)}`);
    }
  });

  onClick(confirm, async () => {
    try {
      const { confirmed } = await dialog.confirm({
        title: "Confirm dialog",
        message: "Choose an answer — either result is reported honestly. A cancel is a legitimate “no”, not an error.",
        confirmLabel: "Yes, proceed",
        cancelLabel: "No, cancel",
        windowId: "",
      });
      ctx.out.replaceChildren(
        h(
          "div",
          { class: "res ok" },
          h("div", {}, "Confirm dialog result:"),
          h("div", { class: "sub" }, `confirmed = ${confirmed} (${confirmed ? "affirmative" : "cancelled / declined"}).`),
        ),
      );
      logEvent("dialog", `confirm → confirmed=${confirmed}`);
    } catch (err) {
      ctx.out.replaceChildren(errorBox(err));
      logEvent("error", `dialog.confirm failed: ${describeError(err)}`);
    }
  });
}

// Disable a button for the duration of its async handler so a slow, modal round-trip
// can't be re-entered, then re-enable it. The handler owns all result / error rendering.
function onClick(btn: HTMLButtonElement, handler: () => Promise<void>): void {
  btn.addEventListener("click", () => {
    void (async () => {
      btn.disabled = true;
      try {
        await handler();
      } finally {
        btn.disabled = false;
      }
    })();
  });
}
