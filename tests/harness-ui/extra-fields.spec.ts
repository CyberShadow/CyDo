import { test as base, expect } from "../playwright-fixtures";
import type { Page } from "@playwright/test";
import { spawn } from "child_process";
import { mkdirSync, cpSync, symlinkSync } from "fs";
import * as path from "path";
import { enterSession, sendMessage, responseTimeout } from "./fixtures";

type WorkerFixtures = {
  backend: { port: number; baseURL: string };
};

/**
 * Extended test fixture that starts a per-worker CyDo backend configured
 * to use the extra-fields wrapper as the claude binary. This injects
 * extra/unknown fields into every NDJSON line to verify they are surfaced in
 * the UI.
 *
 * Intentionally does NOT perform the standard post-test assertions for
 * .unknown-result-fields or "Unknown message type", since extra fields are
 * expected here.
 */
const test = base.extend<{}, WorkerFixtures>({
  backend: [
    async (
      {},
      use: (r: WorkerFixtures["backend"]) => Promise<void>,
    ) => {
      const workDir = "/tmp/cydo-extra-fields";
      mkdirSync(`${workDir}/data`, { recursive: true });
      symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);

      const wrapperPath = path.join(__dirname, "..", "extra-fields-wrapper.sh");

      const proc = spawn(process.env.CYDO_BIN!, [], {
        detached: true,
        cwd: workDir,
        env: {
          ...process.env,
          CYDO_AUTH: "disabled",
          CYDO_CLAUDE_BIN: wrapperPath,
          CYDO_REAL_CLAUDE_BIN: "claude",
          XDG_DATA_HOME: `${workDir}/data`,
        },
        stdio: ["ignore", "inherit", "inherit"],
      });

      // Poll for readiness
      const baseURL = "http://localhost:3940";
      for (let i = 0; i < 60; i++) {
        try {
          const res = await fetch(baseURL);
          if (res.ok || res.status < 500) break;
        } catch {}
        await new Promise((r) => setTimeout(r, 500));
      }

      await use({ port: 3940, baseURL });

      try {
        process.kill(-proc.pid!, "SIGTERM");
      } catch {}
      await new Promise<void>((r) => proc.on("exit", r));
    },
    { scope: "worker" },
  ],

  baseURL: async ({ backend }, use) => {
    await use(backend.baseURL);
  },

  page: async ({ page }, use) => {
    // No post-test assertions — extra fields are expected in this spec
    await use(page);
  },
});

// Claude only: uses a wrapper around Claude stdout to add a field to a
// native tool_result (a077fabe).
test("extra fields in tool_result are surfaced", { tag: "@claude-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);
  await sendMessage(page, "run command echo test-extra-fields");

  await expect(
    page.locator(".unknown-result-fields", { hasText: "_test_extra_result" }),
  ).toBeVisible({ timeout: responseTimeout(agentType) });
});

// Claude-only: injects fields into the Claude CLI's output stream through a
// wrapper (CYDO_CLAUDE_BIN).
test("extra fields on assistant message are surfaced", { tag: "@claude-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);
  await sendMessage(page, 'reply with "hello"');

  // Use "_test_extra:" (with colon) to avoid matching "_test_extra_block:"
  await expect(
    page.locator(".message.assistant-message .unknown-extra-fields", {
      hasText: "_test_extra:",
    }),
  ).toBeVisible({ timeout: responseTimeout(agentType) });
});

// Claude-only: injects fields into the Claude CLI's output stream through a
// wrapper (CYDO_CLAUDE_BIN).
test("extra fields on content blocks are surfaced", { tag: "@claude-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);
  await sendMessage(page, 'reply with "hello"');

  await expect(
    page.locator(".message.assistant-message .unknown-extra-fields", {
      hasText: "_test_extra_block",
    }),
  ).toBeVisible({ timeout: responseTimeout(agentType) });
});

// Claude-only: injects fields into the Claude CLI's output stream through a
// wrapper (CYDO_CLAUDE_BIN).
test("extra fields on result event are surfaced", { tag: "@claude-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);
  await sendMessage(page, 'reply with "hello"');

  // Result message starts collapsed as a divider; click to expand it
  const resultDivider = page.locator(".result-divider.result-success");
  await resultDivider.first().waitFor({ timeout: responseTimeout(agentType) });
  await resultDivider.first().click();

  await expect(
    page.locator(".message.result-message .unknown-extra-fields", {
      hasText: "_test_extra:",
    }),
  ).toBeVisible();
});
