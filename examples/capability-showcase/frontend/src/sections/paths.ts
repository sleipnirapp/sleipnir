// Application directories section (wayfinder ticket 20, prompt §22 / §11).
//
// Resolve the app's four logical directories through the public `paths` SDK: data, config,
// cache (the identifier-scoped $APP_* XDG roots) and resources (the running executable's
// directory). This is pure path RESOLUTION — obtaining a path is not filesystem access
// (§11): the paths capability grants no read/write, so the strings shown here are what the
// filesystem scopes would be resolved against, nothing more. Requires the app identifier to
// be set (it is, in main.odin); without it the runtime returns CAPABILITY_UNAVAILABLE, which
// would render honestly as the structured error rather than a guessed path.

import { paths } from "@sleipnir/runtime";
import type { Application_Directories } from "@sleipnir/runtime";
import { describeError, errorBox, h } from "../ui.ts";
import { logEvent } from "../log.ts";
import type { WireContext } from "../section.ts";

export function wirePaths(ctx: WireContext): void {
  const btn = ctx.button("Get application directories");
  if (!btn) return;

  btn.addEventListener("click", () => {
    void (async () => {
      btn.disabled = true;
      try {
        const dirs = await paths.getApplicationDirectories();
        ctx.out.replaceChildren(renderDirs(dirs));
        logEvent("paths", "resolved application directories");
      } catch (err) {
        ctx.out.replaceChildren(errorBox(err));
        logEvent("error", `paths.getApplicationDirectories failed: ${describeError(err)}`);
      } finally {
        btn.disabled = false;
      }
    })();
  });
}

function renderDirs(dirs: Application_Directories): HTMLElement {
  const box = h("div", { class: "res ok list" }, h("div", { class: "cap" }, "Application directories"));
  const rows: [string, string][] = [
    ["data", dirs.data],
    ["config", dirs.config],
    ["cache", dirs.cache],
    ["resources", dirs.resources],
  ];
  for (const [k, v] of rows) {
    box.append(h("div", { class: "kv" }, h("span", { class: "k" }, k), h("span", { class: "v" }, v)));
  }
  return box;
}
