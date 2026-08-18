import { defineConfig } from "vite";
import { fileURLToPath, URL } from "node:url";

// The Capability Showcase is its own self-contained Vite app (AGENTS.md example
// separation). It consumes the standalone frontend SDK by its package name; the
// alias resolves that to the SDK source in the main frontend workspace, so the
// embedded build bundles it with no separate dist step — exactly how the Notes and
// tray-monitor frontends do it.
//
// base: "./" keeps asset URLs relative so the embedded (sleipnir://) build resolves
// /assets/* correctly. `root` is this directory.
export default defineConfig({
  root: fileURLToPath(new URL(".", import.meta.url)),
  base: "./",
  resolve: {
    alias: {
      "@sleipnir/runtime": fileURLToPath(
        new URL("../../../frontend/packages/runtime/src/index.ts", import.meta.url),
      ),
    },
  },
  server: {
    port: 5173,
    strictPort: true,
  },
});
