import { defineConfig } from "@playwright/test";
import { hangTimeout } from "../web/src/test-support/hangTimeout";

export default defineConfig({
  testDir: "./locator-parity",
  timeout: 600_000,
  workers: 1,
  retries: 0,
  expect: {
    timeout: hangTimeout,
    toPass: { timeout: hangTimeout },
  },
  use: {
    browserName: "chromium",
    viewport: { width: 1280, height: 720 },
    actionTimeout: hangTimeout,
    navigationTimeout: hangTimeout,
    launchOptions: { timeout: hangTimeout },
  },
});
