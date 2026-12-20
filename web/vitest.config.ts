import path from "node:path";
import { defineConfig } from "vitest/config";
import { hangTimeout } from "./src/test-support/hangTimeout";

const playwrightCore = process.env.CYDO_PLAYWRIGHT_CORE;
if (!playwrightCore) throw new Error("CYDO_PLAYWRIGHT_CORE is required");

export default defineConfig({
  resolve: {
    alias: {
      "cydo-playwright-core": playwrightCore,
      "./highlightBackend": path.resolve(
        __dirname,
        "src/highlightBackend.inProcess.ts",
      ),
    },
  },
  test: {
    testTimeout: hangTimeout,
    hookTimeout: hangTimeout,
    teardownTimeout: hangTimeout,
    expect: { poll: { timeout: hangTimeout } },
    runner: "./src/test-support/preactEffectRunner.ts",
    setupFiles: [
      "./src/test-support/dialogPolyfill.ts",
      "./src/test-support/referenceCapture.ts",
      "./src/test-support/preactCompat.ts",
      "./src/test-support/preactEffectSetup.ts",
      "./src/test-support/shikiFullTokenization.ts",
    ],
    include: ["src/**/*.test.ts", "src/**/*.test.tsx", "scripts/**/*.test.mjs"],
    css: {
      include: [/\/styles\.css(?:\?|$)/],
    },
  },
});
