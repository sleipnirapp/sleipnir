import { defineConfig } from "vite";

// base: "./" keeps asset URLs relative so the embedded (sleipnir://) production
// build resolves /assets/* correctly. See SLEIPNIR_POC.md > Production asset embedding.
export default defineConfig({
  base: "./",
  server: {
    port: 5173,
    strictPort: true,
  },
});
