// Notifications section (wayfinder ticket 03, prompt §22).
//
// Post a desktop notification through the public `notifications` SDK and prove the
// notification-activated event round-trips: clicking the notification raises
// `sleipnir:notifications:activated`, which main.ts logs into the Recent-events feed.
// The no-daemon host is handled HONESTLY via `isAvailable()` — we never post a fake
// notification when there is no notification server (prompt §16).

import { notifications } from "@sleipnir/runtime";
import { describeError, errorBox, h, reasonNote } from "../ui.ts";
import { logEvent } from "../log.ts";
import type { WireContext } from "../section.ts";

// Counter so each notification carries a distinct number, tag and (daemon) id, making
// repeated sends and their activations legible in the feed.
let counter = 0;

export function wireNotifications(ctx: WireContext): void {
  const btn = ctx.button("Send notification");
  if (!btn) return;
  btn.addEventListener("click", () => void send(btn, ctx.out));
}

async function send(btn: HTMLButtonElement, out: HTMLElement): Promise<void> {
  btn.disabled = true;
  try {
    // Honest availability check first: a host with no notification server must show
    // as such, not a simulated notification (ticket 03 / prompt §16).
    const { available } = await notifications.isAvailable();
    if (!available) {
      out.replaceChildren(
        reasonNote("unavailable", "No notification server is available on this host — nothing was shown."),
      );
      logEvent("notif", "unavailable: no notification server on this host");
      return;
    }

    const n = ++counter;
    const { id } = await notifications.show({
      title: "Sleipnir Capability Showcase",
      body: `Notification #${n} — click me to raise the activated event.`,
      icon: "",
      tag: `showcase-${n}`,
      silent: false,
    });
    out.replaceChildren(
      h(
        "div",
        { class: "res ok" },
        `Shown (id ${id}). Click the notification — the activated event lands in Recent events.`,
      ),
    );
    logEvent("notif", `shown id=${id}`);
  } catch (err) {
    out.replaceChildren(errorBox(err));
    logEvent("error", `notifications.show failed: ${describeError(err)}`);
  } finally {
    btn.disabled = false;
  }
}
