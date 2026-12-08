import { defineConfig } from "@playwright/test";
import { hangTimeout } from "../web/src/test-support/hangTimeout";

export default defineConfig({
  testMatch: "**/*.spec.ts",
  // The test timeout is a hang detector, not a performance expectation: many
  // check derivations run concurrently (nix max-jobs), so wall-clock budgets
  // sized for an idle machine turn correctness tests into de facto
  // performance tests that flake under contention. Assertions are
  // condition-based and return the moment they are satisfied, so generous
  // budgets cost nothing on passing runs; only genuine failures report
  // slower. Hitting these limits means "wedged", never "the machine was
  // busy".
  timeout: 600_000,
  // Nix provides effective reproducibility. As such, flaky tests are bugs.
  retries: 0, // Agents: you MAY NOT increase this value.
  fullyParallel: true,
  workers: 1, // One test per derivation — no Playwright-level parallelism
  reporter: [["list"]],
  expect: {
    // Assertion waits share one generous budget (see timeout above); keep it
    // under the test timeout so a failing assertion reports its own
    // expected/received detail instead of a generic test timeout.
    timeout: hangTimeout,
    toPass: { timeout: hangTimeout },
  },
  use: {
    headless: true,
    screenshot: "on",
    serviceWorkers: "block",
    actionTimeout: hangTimeout,
    navigationTimeout: hangTimeout,
    launchOptions: {
      timeout: hangTimeout,
      executablePath:
        process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH || undefined,
    },
  },
  projects: [
    { name: "harness-ui", testDir: "./harness-ui" },
    { name: "ui", testDir: "./ui" },
    { name: "failure", testDir: "./failure" },
  ],
});
