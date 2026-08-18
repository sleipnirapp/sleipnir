// Capability permission errors section (wayfinder ticket 20, prompt §22).
//
// The clean demonstration of availability ≠ permission (§2). This app REGISTERS the clipboard
// capability (main.odin calls capabilities.register, which installs clipboard.readText) but
// deliberately does NOT grant it in sleipnir.json. So clipboard is present on this platform —
// its availability entry reads "permission-denied" in the panel above — yet invoking it is
// refused at the gate with the structured CAPABILITY_DENIED error, deny-by-default (§32).
//
// This is the section's whole point: a real, registered capability the app chose not to grant,
// invoked live, returning its exact structured error rather than a crash or a silent no-op. The
// section's own chip already shows permission-denied from listCapabilities(); this button proves
// the same fact dynamically, on the wire.

import { clipboard } from "@sleipnir/runtime";
import { describeError, errorBox, h } from "../ui.ts";
import { logEvent } from "../log.ts";
import type { WireContext } from "../section.ts";

export function wirePermissionErrors(ctx: WireContext): void {
  const btn = ctx.button("Invoke ungranted capability");
  if (!btn) return;

  btn.addEventListener("click", () => {
    void (async () => {
      btn.disabled = true;
      try {
        await clipboard.readText();
        // Reaching here would mean an ungranted capability was allowed through — exactly the
        // deny-by-default failure this section guards, so report it plainly, not as success.
        ctx.out.replaceChildren(
          h("div", { class: "res" }, "Unexpected: clipboard.readText was allowed despite no clipboard grant."),
        );
        logEvent("error", "clipboard.readText unexpectedly allowed without a grant");
      } catch (err) {
        // The expected, honest path: CAPABILITY_DENIED, shown exactly as the runtime returned it.
        // This is the section working correctly — a deny-by-default gate refusing an ungranted
        // capability — so it is logged under the "perm" source, not "error" (it is not a fault).
        ctx.out.replaceChildren(
          h(
            "div",
            { class: "sub" },
            "Invoked clipboard.readText — registered but not granted by this app. The gate denied it:",
          ),
          errorBox(err),
        );
        logEvent("perm", `clipboard.readText denied as expected: ${describeError(err)}`);
      } finally {
        btn.disabled = false;
      }
    })();
  });
}
