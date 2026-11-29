import { defineConfig } from "@playwright/test";

export default defineConfig({
  testDir: "./locator-parity",
  workers: 1,
  retries: 0,
  use: {
    browserName: "chromium",
    viewport: { width: 1280, height: 720 },
  },
});
