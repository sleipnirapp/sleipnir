import { defineConfig } from "vite";
import { fileURLToPath, URL } from "node:url";

// base: "./" keeps asset URLs relative so the embedded (sleipnir://) production
// build resolves /assets/* correctly. See SLEIPNIR_POC.md > Production asset embedding.
//
// The frontend SDK is a standalone package under packages/runtime (ticket 08). The app
// consumes it by its package name; the alias resolves that to the package source so
// the embedded build bundles it in with no separate build step or published dist.
export default defineConfig({
  base: "./",
  resolve: {
    alias: {
      "@sleipnir/runtime": fileURLToPath(new URL("./packages/runtime/src/index.ts", import.meta.url)),
    },
  },
  server: {
    port: 5173,
    strictPort: true,
  },
});
