// Window controls section (wayfinder ticket 05, prompt §22 / §9 / §24).
//
// Exercise the synchronous window mutators and getters through the public `window` SDK
// and prove the honest-state centrepiece: the ops that ARE offered but report unavailable
// on Wayland — setPosition / getPosition / setAlwaysOnTop — render as their exact
// WINDOW_OPERATION_UNAVAILABLE error in the purple "present-but-unavailable" box (ticket
// 01 vocabulary), never a faked success (prompt §9 / §16). The working ops (setResizable +
// setSize + getSize, maximize / restore, minimize) visibly move the real window, and are
// the on-screen effects HITL-confirmed on the tested box.
//
// Every window op is a UI-thread command invoked over RPC; nothing here runs on a worker
// (prompt §24). The window id comes from window.current() — authoritative, resolved from
// the RPC transport, never spoofable from the page URL.

import { window as win } from "@sleipnir/runtime";
import { describeError, errorBox, h } from "../ui.ts";
import { logEvent } from "../log.ts";
import type { WireContext } from "../section.ts";

// The two sizes "Resize window" toggles between: the app's default and a compact frame,
// so a single click produces a visible, reversible resize.
const DEFAULT_SIZE = { width: 820, height: 900 };
const COMPACT_SIZE = { width: 600, height: 680 };

export function wireWindow(ctx: WireContext): void {
  const resize = ctx.button("Resize window");
  const minimize = ctx.button("Minimize");
  const maxRestore = ctx.button("Maximize / restore");
  const move = ctx.button("Move window");
  const onTop = ctx.button("Always on top");
  if (!resize || !minimize || !maxRestore || !move || !onTop) return;

  // Local toggles: the working ops have no getter for compact/maximized state, so the
  // section tracks what it last did to keep each button reversible.
  let compact = false;
  let maximized = false;

  // Resolve the calling window's authoritative id, rendering an honest error if the
  // reserved current-window command somehow fails. Returns null on failure so callers
  // early-out instead of proceeding without an id.
  const currentId = async (): Promise<string | null> => {
    try {
      const { id } = await win.current();
      return id;
    } catch (err) {
      ctx.out.replaceChildren(errorBox(err));
      logEvent("error", `window.current failed: ${describeError(err)}`);
      return null;
    }
  };

  // --- working ops: real, visible native effects (HITL-confirmed) ---------------

  onClick(resize, async () => {
    const id = await currentId();
    if (id === null) return;
    try {
      // setResizable → setSize → getSize: ensure the frame can resize, toggle its size,
      // then read the size back as proof the change took.
      await win.setResizable({ id, resizable: true });
      const target = compact ? DEFAULT_SIZE : COMPACT_SIZE;
      await win.setSize({ id, width: target.width, height: target.height });
      compact = !compact;
      const size = await win.getSize({ id });
      ctx.out.replaceChildren(
        h(
          "div",
          { class: "res ok" },
          h("div", {}, "Window resized — the frame changed on screen."),
          h("div", { class: "sub" }, `getSize confirms ${size.width} × ${size.height}.`),
        ),
      );
      logEvent("window", `resize → ${size.width}×${size.height}`);
    } catch (err) {
      ctx.out.replaceChildren(errorBox(err));
      logEvent("error", `window resize failed: ${describeError(err)}`);
    }
  });

  onClick(minimize, async () => {
    const id = await currentId();
    if (id === null) return;
    try {
      // Minimize hides the window, so it can't host its own restore button — restore it
      // automatically after a short beat. Both are real native effects (minimize, restore).
      await win.minimize({ id });
      logEvent("window", "minimized");
      ctx.out.replaceChildren(
        h(
          "div",
          { class: "res ok" },
          h("div", {}, "Window minimized — auto-restoring shortly."),
        ),
      );
      window.setTimeout(() => {
        void (async () => {
          try {
            await win.restore({ id });
            logEvent("window", "restored");
          } catch (err) {
            logEvent("error", `window restore failed: ${describeError(err)}`);
          }
        })();
      }, 1400);
    } catch (err) {
      ctx.out.replaceChildren(errorBox(err));
      logEvent("error", `window minimize failed: ${describeError(err)}`);
    }
  });

  onClick(maxRestore, async () => {
    const id = await currentId();
    if (id === null) return;
    try {
      if (maximized) {
        await win.restore({ id });
        maximized = false;
        ctx.out.replaceChildren(h("div", { class: "res ok" }, "Window restored to its previous size."));
        logEvent("window", "restored");
      } else {
        await win.maximize({ id });
        maximized = true;
        ctx.out.replaceChildren(h("div", { class: "res ok" }, "Window maximized — click again to restore."));
        logEvent("window", "maximized");
      }
    } catch (err) {
      ctx.out.replaceChildren(errorBox(err));
      logEvent("error", `window maximize/restore failed: ${describeError(err)}`);
    }
  });

  // --- present-but-unavailable ops: honest WINDOW_OPERATION_UNAVAILABLE ----------

  // Position (get + set) is offered by the typed API but unavailable under Wayland — the
  // compositor owns window placement. Both are attempted and rendered exactly as returned
  // in the purple "op" box; a fake move is never shown (§9 / §16). If a future platform
  // honours either, its success renders honestly instead.
  onClick(move, async () => {
    const id = await currentId();
    if (id === null) return;
    const boxes: Node[] = [
      h(
        "p",
        { class: "pendhint" },
        "Window position is part of the API but reports unavailable on this platform — shown exactly as returned, never faked:",
      ),
    ];
    const attempts: { label: string; run: () => Promise<unknown> }[] = [
      { label: "getPosition", run: () => win.getPosition({ id }) },
      { label: "setPosition", run: () => win.setPosition({ id, x: 120, y: 120 }) },
    ];
    for (const attempt of attempts) {
      try {
        await attempt.run();
        boxes.push(h("div", { class: "res ok" }, `${attempt.label} succeeded on this platform.`));
        logEvent("window", `${attempt.label} succeeded`);
      } catch (err) {
        boxes.push(errorBox(err, "op"));
        logEvent("window", `${attempt.label} unavailable: ${describeError(err)}`);
      }
    }
    ctx.out.replaceChildren(...boxes);
  });

  // Always-on-top is likewise an X11 hint the Wayland compositor does not honour for
  // clients — offered, but honestly WINDOW_OPERATION_UNAVAILABLE.
  onClick(onTop, async () => {
    const id = await currentId();
    if (id === null) return;
    try {
      await win.setAlwaysOnTop({ id, alwaysOnTop: true });
      ctx.out.replaceChildren(h("div", { class: "res ok" }, "Always-on-top enabled."));
      logEvent("window", "setAlwaysOnTop → true");
    } catch (err) {
      ctx.out.replaceChildren(
        h(
          "p",
          { class: "pendhint" },
          "Always-on-top is part of the API but reports unavailable on this platform:",
        ),
        errorBox(err, "op"),
      );
      logEvent("window", `setAlwaysOnTop unavailable: ${describeError(err)}`);
    }
  });
}

// Disable a button for the duration of its async handler, so a slow round-trip can't be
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
