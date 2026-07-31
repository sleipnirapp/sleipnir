import { defineConfig } from "vite";
import { fileURLToPath, URL } from "node:url";

// The Notes example is its own Vite app (self-contained under examples/notes,
// AGENTS.md example separation). It consumes the standalone frontend SDK by its
// package name; the alias resolves that to the SDK source in the main frontend
// workspace, so the embedded build bundles it with no separate dist step — exactly
// how the hello frontend does it.
//
// base: "./" keeps asset URLs relative so the embedded (sleipnir://) build resolves
// /assets/* correctly. `root` is this directory; the build toolchain (vite, tsc) is
// reused from the main frontend's install, so the example needs no second npm
// install of its own.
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
