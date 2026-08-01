// The Sleipnir Tray Monitor frontend — the resident page of the 0.4.0 reference
// application (ticket 14, prompt §28). It is built ENTIRELY on the public frontend
// SDK (`@sleipnir/runtime`): window / application / tray control, the tasks API,
// and typed events. No low-level `invoke` for anything the SDK already wraps.
//
// This page stays resident while its window is hidden and drives the whole app:
//   - it reacts to the static tray menu's `sleipnir:menu:activated` events
//     (source "tray-menu") — Show / Hide / Run task / Cancel / Quit;
//   - it mirrors those same actions as in-window buttons, so the app is fully
//     drivable from the window too (and remains usable where the tray is
//     unavailable — e.g. a desktop with no StatusNotifier host, or dev mode);
//   - it displays live application / window / tray / task status and a rolling log
//     of lifecycle, window and task events.
//
// Honest degradation (prompt §16, ticket 09 checklist #6): if the tray is
// unavailable, hiding into it would strand the user, so the page shows its own
// window instead of hiding. This is correct behaviour for any resident tray app,
// not a workaround.

import "./style.css";
import * as sleipnir from "@sleipnir/runtime";
import type {
  Application_Info_Response,
  Window_Info,
  Tray_Info,
  Menu_Activated_Event,
  Application_Exit_Event,
  Window_Event,
} from "@sleipnir/runtime";
import type { Task, TaskProgress, TaskError } from "@sleipnir/runtime";

// The background task's result shape (app-specific; the Odin `monitor:work` task
// returns { processed }). There are no app commands, so no generated slice — this
// tiny type is declared locally.
interface WorkResult {
  processed: number;
}

const MAIN = "main"; // the implicit main window's stable id (runtime MAIN_WINDOW_ID)
const TOOLTIP_IDLE = "Sleipnir Tray Monitor";

// --- tiny DOM helpers ---------------------------------------------------------

function h<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  attrs: Record<string, string> = {},
  ...children: (Node | string)[]
): HTMLElementTagNameMap[K] {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) el.setAttribute(k, v);
  for (const c of children) el.append(c);
  return el;
}

function text(id: string, value: string): void {
  const el = document.getElementById(id);
  if (el) el.textContent = value;
}

// --- rolling event log --------------------------------------------------------

const MAX_LOG = 50;
const logLines: string[] = [];

function logEvent(message: string): void {
  logLines.unshift(message);
  if (logLines.length > MAX_LOG) logLines.length = MAX_LOG;
  const box = document.getElementById("log");
  if (box) box.textContent = logLines.join("\n");
}

// --- task tracking ------------------------------------------------------------

let currentTaskId: string | null = null;
let taskUnsubs: Array<() => void> = [];

function clearTaskSubs(): void {
  for (const off of taskUnsubs) off();
  taskUnsubs = [];
  currentTaskId = null;
}

function setTaskStatus(status: string, current = 0, total = 0): void {
  text("task-status", status);
  const pct = total > 0 ? Math.round((current / total) * 100) : 0;
  text("task-progress-label", total > 0 ? `${current}/${total} (${pct}%)` : "—");
  const bar = document.getElementById("task-bar-fill");
  if (bar) bar.style.width = `${pct}%`;
}

// --- tray helpers (best-effort; guarded so an unavailable tray never throws) ---

let trayAvailable = false;

async function setTrayTooltip(tooltip: string): Promise<void> {
  if (!trayAvailable) return;
  try {
    await sleipnir.tray.setTooltip({ tooltip });
    void refreshTray();
  } catch (err) {
    logEvent(`tray.setTooltip failed: ${describe(err)}`);
  }
}

function describe(err: unknown): string {
  if (err instanceof sleipnir.SleipnirError) return `${err.code}: ${err.message}`;
  if (err instanceof Error) return err.message;
  return String(err);
}

// --- live status refreshers ---------------------------------------------------

async function refreshApp(): Promise<void> {
  try {
    const info: Application_Info_Response = await sleipnir.application.getInfo();
    text("app-name", info.name);
    text("app-version", info.version);
    text("app-status", info.status);
    text("app-lifetime", info.lifetime);
    text("app-startup", info.startup);
  } catch (err) {
    logEvent(`application.getInfo failed: ${describe(err)}`);
  }
}

async function refreshWindow(): Promise<void> {
  try {
    const info: Window_Info = await sleipnir.window.get({ id: MAIN });
    text("win-status", info.status);
    text("win-visible", String(info.visible));
    text("win-participates", String(info.participatesInLifetime));
  } catch (err) {
    // WINDOW_NOT_FOUND means the main window was destroyed (see README: this is the
    // gap ticket 18 fixes — hide-on-close keeps it alive).
    text("win-status", "not found");
    text("win-visible", "—");
    logEvent(`window.get(main) failed: ${describe(err)}`);
  }
}

async function refreshTray(): Promise<Tray_Info | null> {
  try {
    const info: Tray_Info = await sleipnir.tray.get();
    trayAvailable = info.available;
    text("tray-id", info.id);
    text("tray-available", String(info.available));
    text("tray-visible", String(info.visible));
    text("tray-tooltip", info.tooltip || "—");
    return info;
  } catch (err) {
    trayAvailable = false;
    text("tray-available", "false");
    logEvent(`tray.get failed: ${describe(err)}`);
    return null;
  }
}

// --- actions (shared by the tray menu and the in-window buttons) --------------

async function doShow(): Promise<void> {
  // "Preventing duplicate main windows": the main window always exists (created
  // hidden at startup), so Show simply reveals and focuses the existing one — it
  // never mints a second window (the app holds no window.create grant).
  try {
    await sleipnir.window.show({ id: MAIN });
    await sleipnir.window.focus({ id: MAIN });
    logEvent("action: show window");
  } catch (err) {
    logEvent(`show failed: ${describe(err)}`);
  }
}

async function doHide(): Promise<void> {
  try {
    await sleipnir.window.hide({ id: MAIN });
    logEvent("action: hide window");
  } catch (err) {
    logEvent(`hide failed: ${describe(err)}`);
  }
}

async function doRun(): Promise<void> {
  if (currentTaskId) {
    logEvent("a background task is already running");
    return;
  }
  try {
    const task: Task = await sleipnir.tasks.start("monitor:work", { steps: 20 });
    currentTaskId = task.id;
    setTaskStatus("running", 0, 20);
    logEvent(`action: run task (${task.id})`);
    void setTrayTooltip("Sleipnir Tray Monitor — task running");

    taskUnsubs.push(
      sleipnir.tasks.onProgress(task.id, (p: TaskProgress) => {
        setTaskStatus("running", p.current, p.total);
        const pct = p.total > 0 ? Math.round((p.current / p.total) * 100) : 0;
        void setTrayTooltip(`Sleipnir Tray Monitor — task ${pct}%`);
      }),
    );
    taskUnsubs.push(
      sleipnir.tasks.onCompleted<WorkResult>(task.id, (result) => {
        setTaskStatus("completed", 20, 20);
        logEvent(`task completed (processed ${result.processed})`);
        clearTaskSubs();
        void setTrayTooltip(TOOLTIP_IDLE);
      }),
    );
    taskUnsubs.push(
      sleipnir.tasks.onFailed(task.id, (error: TaskError) => {
        setTaskStatus("failed");
        logEvent(`task failed: ${error.code}: ${error.message}`);
        clearTaskSubs();
        void setTrayTooltip(TOOLTIP_IDLE);
      }),
    );
    taskUnsubs.push(
      sleipnir.tasks.onCancelled(task.id, () => {
        setTaskStatus("cancelled");
        logEvent("task cancelled");
        clearTaskSubs();
        void setTrayTooltip(TOOLTIP_IDLE);
      }),
    );
  } catch (err) {
    logEvent(`run task failed: ${describe(err)}`);
    clearTaskSubs();
  }
}

async function doCancel(): Promise<void> {
  if (!currentTaskId) {
    logEvent("no task to cancel");
    return;
  }
  try {
    await sleipnir.tasks.cancel(currentTaskId);
    logEvent("action: cancel task");
  } catch (err) {
    logEvent(`cancel failed: ${describe(err)}`);
  }
}

async function doQuit(): Promise<void> {
  logEvent("action: quit (application.exit)");
  try {
    await sleipnir.application.exit({ code: 0 });
  } catch (err) {
    logEvent(`exit failed: ${describe(err)}`);
  }
}

// --- UI skeleton --------------------------------------------------------------

function statusRow(label: string, id: string): HTMLElement {
  return h("div", { class: "row" }, h("span", { class: "k" }, label), h("span", { class: "v", id }, "—"));
}

function render(root: HTMLElement): void {
  const card = (title: string, ...rows: Node[]) =>
    h("section", { class: "card" }, h("h2", {}, title), ...rows);

  root.append(
    h("header", {},
      h("h1", {}, "Sleipnir Tray Monitor"),
      h("p", { class: "sub" }, "Resident application — the window may hide; the app lives in the tray."),
    ),
    h("div", { class: "grid" },
      card("Application",
        statusRow("Name", "app-name"),
        statusRow("Version", "app-version"),
        statusRow("Status", "app-status"),
        statusRow("Lifetime", "app-lifetime"),
        statusRow("Startup", "app-startup"),
      ),
      card("Main window",
        statusRow("Status", "win-status"),
        statusRow("Visible", "win-visible"),
        statusRow("In lifetime", "win-participates"),
      ),
      card("Tray",
        statusRow("Id", "tray-id"),
        statusRow("Available", "tray-available"),
        statusRow("Visible", "tray-visible"),
        statusRow("Tooltip", "tray-tooltip"),
      ),
      card("Background task",
        statusRow("Status", "task-status"),
        statusRow("Progress", "task-progress-label"),
        h("div", { class: "bar" }, h("div", { class: "bar-fill", id: "task-bar-fill" })),
      ),
    ),
    h("section", { class: "controls" },
      button("Show window", doShow),
      button("Hide window", doHide),
      button("Run background task", doRun),
      button("Cancel task", doCancel),
      button("Quit", doQuit, "danger"),
    ),
    h("section", { class: "card log-card" },
      h("h2", {}, "Recent events"),
      h("pre", { id: "log", class: "log" }, "—"),
    ),
  );
}

function button(label: string, onClick: () => void, variant = ""): HTMLButtonElement {
  const b = h("button", variant ? { class: variant } : {}, label);
  b.addEventListener("click", onClick);
  return b;
}

// --- event wiring -------------------------------------------------------------

function subscribeEvents(): void {
  // Tray menu → actions. A tray action emits sleipnir:menu:activated with
  // source "tray-menu"; the itemId matches the static menu declared in Odin.
  sleipnir.listen<Menu_Activated_Event>("sleipnir:menu:activated", (e) => {
    if (e.source !== "tray-menu") return;
    logEvent(`tray menu: ${e.itemId}`);
    switch (e.itemId) {
      case "show": void doShow(); break;
      case "hide": void doHide(); break;
      case "run": void doRun(); break;
      case "cancel": void doCancel(); break;
      case "quit": void doQuit(); break;
    }
  });

  // Application lifecycle → status + log. starting/ready carry no payload;
  // stopping/stopped carry the exit reason.
  sleipnir.listen("sleipnir:application:starting", () => { logEvent("lifecycle: starting"); void refreshApp(); });
  sleipnir.listen("sleipnir:application:ready", () => { logEvent("lifecycle: ready"); void refreshApp(); });
  sleipnir.listen<Application_Exit_Event>("sleipnir:application:stopping", (e) => {
    logEvent(`lifecycle: stopping (${e.reason})`); void refreshApp();
  });
  sleipnir.listen<Application_Exit_Event>("sleipnir:application:stopped", (e) => {
    logEvent(`lifecycle: stopped (${e.reason})`);
  });

  // Window lifecycle → status + log.
  const winEvent = (name: string) =>
    sleipnir.listen<Window_Event>(`sleipnir:window:${name}`, (e) => {
      if (e.windowId !== MAIN) return;
      logEvent(`window: ${name}`);
      void refreshWindow();
    });
  for (const n of ["shown", "hidden", "focused", "closed", "destroyed", "ready", "created"]) winEvent(n);
}

// --- boot ---------------------------------------------------------------------

async function main(): Promise<void> {
  const root = document.getElementById("app");
  if (!root) return;
  render(root);
  setTaskStatus("idle");
  logEvent("frontend resident and ready");

  subscribeEvents();

  await Promise.all([refreshApp(), refreshWindow()]);
  const tray = await refreshTray();

  // Honest degradation: with no working tray there is nowhere to hide, so reveal
  // the window instead of leaving the user with an invisible resident app.
  if (!tray || !tray.available) {
    logEvent("tray unavailable — showing the window instead of hiding");
    void doShow();
  }
}

void main();
