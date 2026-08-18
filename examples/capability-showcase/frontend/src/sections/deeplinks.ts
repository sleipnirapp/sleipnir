// Deep links section (wayfinder ticket 20, prompt §22 / §7).
//
// Deep-link reception has two honest halves in 0.5.0-alpha (tickets 06 / 13):
//
//   - getInitial(): the link the app was LAUNCHED with. The runtime captures argv at run()
//     and validates it against the app's configured schemes (here: "showcase://…"). Under
//     `sleipnir dev` or a bare launch there is no launch link, so this honestly shows
//     "launched without a deep link" — never a faked one. To see a real one, relaunch the
//     built binary with a URL argument:  ./build/sleipnir-capability-showcase showcase://demo?x=1
//   - onOpen(cb): links delivered WHILE the app runs. Full OS registration + second-instance
//     forwarding is documented-but-not-shipped this release (docs/deep-links.md, `planned`),
//     so on the tested box this subscription simply stays armed; any link the runtime does
//     deliver lands in the Recent-events feed. We never synthesise one from the page (that
//     would be simulating an unavailable capability — §16).

import { deepLinks } from "@sleipnir/runtime";
import type { Deep_Link } from "@sleipnir/runtime";
import { describeError, errorBox, h } from "../ui.ts";
import { logEvent } from "../log.ts";
import type { WireContext } from "../section.ts";

export function wireDeepLinks(ctx: WireContext): void {
  const show = ctx.button("Show launch link");
  if (!show) return;

  // Arm the running-app subscription once, for the whole session. Returns an unsubscribe we
  // do not need (the section lives as long as the page).
  deepLinks.onOpen((link: Deep_Link) => {
    ctx.out.replaceChildren(renderLink(link, "Received while running"));
    logEvent("deeplink", `opened ${link.url}`);
  });

  show.addEventListener("click", () => {
    void (async () => {
      show.disabled = true;
      try {
        const link = await deepLinks.getInitial();
        if (link) {
          ctx.out.replaceChildren(renderLink(link, "Launch deep link"));
          logEvent("deeplink", `launch link ${link.url}`);
        } else {
          ctx.out.replaceChildren(
            h(
              "div",
              { class: "res" },
              h("div", {}, "Launched without a deep link."),
              h(
                "div",
                { class: "sub" },
                "Relaunch the built binary with a URL argument to see one: ",
                h("code", {}, "./build/sleipnir-capability-showcase showcase://demo?x=1"),
              ),
            ),
          );
          logEvent("deeplink", "no launch deep link");
        }
      } catch (err) {
        ctx.out.replaceChildren(errorBox(err));
        logEvent("error", `deepLinks.getInitial failed: ${describeError(err)}`);
      } finally {
        show.disabled = false;
      }
    })();
  });
}

function renderLink(link: Deep_Link, caption: string): HTMLElement {
  return h(
    "div",
    { class: "res ok list" },
    h("div", { class: "cap" }, caption),
    h("div", { class: "kv" }, h("span", { class: "k" }, "url"), h("span", { class: "v" }, link.url)),
    h("div", { class: "kv" }, h("span", { class: "k" }, "scheme"), h("span", { class: "v" }, link.scheme)),
  );
}
