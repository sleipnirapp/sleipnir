// External URLs section (wayfinder ticket 20, prompt §22).
//
// Open a validated external URL in the user's default browser through the public `shell`
// SDK. This is deliberately NOT arbitrary shell access: the runtime validates the URL and
// checks its scheme against the app's configured allow-list before handing it to the OS
// opener (capabilities/shell). Two buttons make both halves visible on the real backend:
//
//   - "Open external URL" opens an https:// URL — a scheme this app granted — so the
//     browser actually launches (the on-screen effect HITL-confirmed on the tested box).
//   - "Try a blocked URL" asks to open a file:// URL, a scheme this app did NOT grant. The
//     runtime rejects it with the structured URL_SCHEME_DENIED error, rendered exactly as
//     returned — proving the safe-URL gate is real and never silently downgraded (§16).

import { shell } from "@sleipnir/runtime";
import { describeError, errorBox, h } from "../ui.ts";
import { logEvent } from "../log.ts";
import type { WireContext } from "../section.ts";

// A real, well-known https URL (an allowed scheme) and a file:// URL (a scheme this app
// deliberately does not grant, so the gate denies it). Neither is ever passed to a shell.
const ALLOWED_URL = "https://odin-lang.org";
const BLOCKED_URL = "file:///etc/passwd";

export function wireExternal(ctx: WireContext): void {
  const open = ctx.button("Open external URL");
  const blocked = ctx.button("Try a blocked URL");
  if (!open || !blocked) return;

  onClick(open, async () => {
    try {
      await shell.openExternal({ url: ALLOWED_URL });
      ctx.out.replaceChildren(
        h(
          "div",
          { class: "res ok" },
          h("div", {}, "Opened in the default browser:"),
          h("div", { class: "sub" }, ALLOWED_URL),
        ),
      );
      logEvent("shell", `openExternal ${ALLOWED_URL}`);
    } catch (err) {
      ctx.out.replaceChildren(errorBox(err));
      logEvent("error", `shell.openExternal failed: ${describeError(err)}`);
    }
  });

  onClick(blocked, async () => {
    try {
      await shell.openExternal({ url: BLOCKED_URL });
      // Reaching here would mean the gate let a non-granted scheme through — that would be
      // the bug this button exists to catch, so report it plainly rather than as success.
      ctx.out.replaceChildren(
        h("div", { class: "res" }, `Unexpected: ${BLOCKED_URL} was opened — the scheme gate did not deny it.`),
      );
      logEvent("error", `openExternal unexpectedly allowed ${BLOCKED_URL}`);
    } catch (err) {
      // The expected, honest path: a structured URL_SCHEME_DENIED (or INVALID_URL) error,
      // shown exactly as the runtime returned it. This is a policy denial, not a crash.
      ctx.out.replaceChildren(
        h("div", { class: "sub" }, `Requested a blocked scheme (${BLOCKED_URL}) — the runtime denied it:`),
        errorBox(err),
      );
      logEvent("shell", `blocked ${BLOCKED_URL}: ${describeError(err)}`);
    }
  });
}

// Disable a button for the duration of its async handler so a slow round-trip can't be
// re-entered, then re-enable it. The handler owns all result / error rendering.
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
