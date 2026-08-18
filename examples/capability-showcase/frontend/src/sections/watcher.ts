// Filesystem watcher section (wayfinder ticket 04, prompt §22 / §8 / §24).
//
// Establish a watcher over the app's data directory ($APP_DATA) and prove LIVE change
// events reach the frontend. Why $APP_DATA and not a user-picked path: a watch is
// authorised ONLY through the configured `filesystem.watch` scopes — neither
// $USER_SELECTED nor the drag-drop temporary grants can ever cover a watch
// (capabilities/filesystem/paths.odin access_covers, runtime/watch_test.odin) — so the
// showcase watches a concrete, always-resolvable, app-owned directory it can also write
// into. The four fs.watch commands are exercised: start, get, list and stop.
//
// The live-event proof is the whole point: the watcher's inotify reader runs on its own
// thread and emits sleipnir:fs:watch:event OFF the UI thread; the runtime marshals it
// back through the thread-safe event channel (no WebView call from the watcher thread,
// prompt §24) and it lands in the Recent-events feed. "Trigger a change" writes a probe
// file into the watched directory so the effect is one click; editing any file in that
// directory by hand raises the same event.

import { fs, listen } from "@sleipnir/runtime";
import type { File_Watch_Event, File_Watcher } from "@sleipnir/runtime";
import { describeError, errorBox, h } from "../ui.ts";
import { logEvent } from "../log.ts";
import type { WireContext } from "../section.ts";

const WATCH_DIR = "$APP_DATA";
const PROBE = "$APP_DATA/watch-probe.txt";

// One watcher at a time; the section owns its lifecycle. Module-level because the
// section is wired once and these outlive individual click handlers.
let watcher: File_Watcher | null = null;
let changes = 0;
let probes = 0;

export function wireWatcher(ctx: WireContext): void {
  const start = ctx.button("Start watching");
  const trigger = ctx.button("Trigger a change");
  const stop = ctx.button("Stop watching");
  if (!start || !trigger || !stop) return;

  // Nothing to trigger or stop until a watcher is running.
  trigger.disabled = true;
  stop.disabled = true;

  // Split the output: a persistent status box, and a message slot for errors, so a
  // transient failure never wipes the running watcher's status.
  const statusEl = h("div", {});
  const msgEl = h("div", {});
  ctx.out.replaceChildren(statusEl, msgEl);

  const renderStatus = (): void => {
    if (!watcher) {
      statusEl.replaceChildren();
      return;
    }
    statusEl.replaceChildren(
      h(
        "div",
        { class: "res ok" },
        h("div", {}, "Watching ", h("code", {}, watcher.path)),
        h(
          "div",
          { class: "sub" },
          `id ${watcher.id} · recursive ${watcher.recursive} · live changes `,
          h("b", {}, String(changes)),
        ),
        h("div", { class: "sub" }, "Edit a file in that folder, or click “Trigger a change” — each change streams into Recent events."),
      ),
    );
  };

  start.addEventListener("click", () => {
    void (async () => {
      start.disabled = true;
      try {
        await ensureDir(WATCH_DIR);
        watcher = await fs.watch.start({ path: WATCH_DIR, recursive: false, events: [] });
        changes = 0;
        // Exercise get + list alongside start (all four fs.watch commands).
        const got = await fs.watch.get({ id: watcher.id });
        const list = await fs.watch.list();
        msgEl.replaceChildren();
        renderStatus();
        trigger.disabled = false;
        stop.disabled = false;
        logEvent("watch", `started id=${watcher.id}; get→${got.path}; ${list.watchers.length} active`);
      } catch (err) {
        watcher = null;
        start.disabled = false;
        msgEl.replaceChildren(errorBox(err));
        logEvent("error", `fs.watch.start failed: ${describeError(err)}`);
      }
    })();
  });

  trigger.addEventListener("click", () => {
    void (async () => {
      if (!watcher) return;
      trigger.disabled = true;
      try {
        probes++;
        await fs.writeText({
          path: PROBE,
          content: `probe #${probes} at ${new Date().toISOString()}\n`,
          create: true,
          truncate: true,
        });
        logEvent("watch", "wrote watch-probe.txt — expect a change event");
      } catch (err) {
        msgEl.replaceChildren(errorBox(err));
        logEvent("error", `fs.writeText failed: ${describeError(err)}`);
      } finally {
        trigger.disabled = false;
      }
    })();
  });

  stop.addEventListener("click", () => {
    void (async () => {
      if (!watcher) return;
      stop.disabled = true;
      const id = watcher.id;
      try {
        await fs.watch.stop({ id });
        watcher = null;
        statusEl.replaceChildren(h("div", { class: "res" }, `Watcher ${id} stopped.`));
        trigger.disabled = true;
        start.disabled = false;
        logEvent("watch", `stopped id=${id}`);
      } catch (err) {
        stop.disabled = false;
        msgEl.replaceChildren(errorBox(err));
        logEvent("error", `fs.watch.stop failed: ${describeError(err)}`);
      }
    })();
  });

  // Section-local live feedback: count change events for OUR watcher as they arrive.
  // The authoritative proof is the Recent-events feed (wired in main.ts); this just
  // keeps the in-section counter honest and immediate.
  listen<File_Watch_Event>("sleipnir:fs:watch:event", (p) => {
    if (!watcher || p.watcherId !== watcher.id) return;
    changes++;
    renderStatus();
  });
}

// Ensure the watched directory exists before starting (inotify watches an existing
// directory). fs.exists / fs.createDirectory are read/write ops on $APP_DATA, both
// declared scopes — a failure surfaces honestly to the caller rather than being swallowed.
async function ensureDir(path: string): Promise<void> {
  const { exists } = await fs.exists({ path });
  if (!exists) await fs.createDirectory({ path });
}
