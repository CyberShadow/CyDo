import { mkdirSync, mkdtempSync, rmSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Page } from "@playwright/test";
import { test, expect } from "../playwright-fixtures";
import { withBackendProcess } from "../lib/backend";
import { writeTestConfig } from "../lib/config";
import {
  provisionCopilotRotatedSession,
  rotatedTurns,
} from "../lib/copilotRotatedSession";
import {
  activeStatusBand,
  assistantText,
  chooseUndo,
  currentTaskTid,
  openUndoMenu,
  sendMessage,
} from "./fixtures";

function promptRow(page: Page, marker: string) {
  return page.locator(".message.user-message:visible", { hasText: marker });
}

async function expectRotatedTurns(page: Page, count: number) {
  for (const [index, { marker, reply }] of rotatedTurns.entries()) {
    await expect(promptRow(page, marker)).toHaveCount(index < count ? 1 : 0);
    await expect(assistantText(page, reply)).toHaveCount(index < count ? 1 : 0);
  }
}

const contextResults = /^context-check-(passed|failed)$/;

async function checkContext(page: Page, checks: string[], resultCount: number) {
  await sendMessage(page, checks.join("\n"));
  const results = assistantText(page, contextResults);
  await expect(results).toHaveCount(resultCount);
  expect(await results.last().textContent()).toBe("context-check-passed");
  await expect(activeStatusBand(page)).toHaveAttribute("data-status", "idle");
}

// Copilot only: exercises Copilot-specific event-log rotation.
test(
  "rotated history survives import, forks, undo and restart",
  { tag: "@copilot-only" },
  async ({ page }) => {
    const projectPath = "/tmp/cydo-test-workspace";
    const baseURL = "http://localhost:3940";
    const workDir = mkdtempSync(join(tmpdir(), "cydo-copilot-rotated-"));
    const workerHome = join(workDir, "home");
    const profile = join(workerHome, ".copilot");
    try {
      mkdirSync(join(workDir, "data"));
      mkdirSync(join(workerHome, ".config", "cydo"), { recursive: true });
      symlinkSync(join(projectPath, "defs"), join(workDir, "defs"));
      await provisionCopilotRotatedSession(profile, projectPath, workerHome);

      writeTestConfig(
        join(workerHome, ".config", "cydo", "config.yaml"),
        `default_agent: copilot
agents:
  copilot:
    driver: copilot
    sandbox:
      env:
        COPILOT_HOME: ${profile}
workspaces:
  testws:
    root: ${projectPath}
`,
      );

      await withBackendProcess(
        {
          cwd: workDir,
          env: {
            ...process.env,
            CYDO_AUTH: "disabled",
            HOME: workerHome,
            XDG_CONFIG_HOME: join(workerHome, ".config"),
            XDG_DATA_HOME: join(workDir, "data"),
          },
          stdio: ["ignore", "inherit", "inherit"],
        },
        async (backend) => {
          const [first, , third] = rotatedTurns;
          await page.goto(baseURL);
          const project = page.locator(".project-card").filter({
            has: page.locator(".project-card-title", {
              hasText: "cydo-test-workspace",
            }),
          });
          await project
            .locator(".project-card-sessions .sidebar-label", {
              hasText: first!.marker,
            })
            .click();
          const importButton = page.getByRole("button", {
            name: "Import Session",
          });
          await importButton.click();
          await expect(importButton).toHaveCount(0);
          await expect(page.locator(".btn-banner-resume")).toBeVisible();
          await expectRotatedTurns(page, 3);

          const sourceTid = currentTaskTid(page);
          const sourceURL = page.url();
          const source = page.locator(`.sidebar-item[data-tid="${sourceTid}"]`);
          const firstPrompt = page.locator(".message-wrapper:visible", {
            has: promptRow(page, first!.marker),
          });
          await firstPrompt.hover();
          await firstPrompt.locator(".fork-btn").click();
          await expect(page).not.toHaveURL(sourceURL);
          await expect(page.locator(".input-textarea:visible")).toHaveValue(
            new RegExp(`^${first!.marker} `),
          );
          await expect(
            page.locator(".message.user-message:visible"),
          ).toHaveCount(0);
          await expect(
            page.locator(".message.assistant-message:visible"),
          ).toHaveCount(0);
          await sendMessage(page, 'reply with "rotated-history-first-fork"');
          await expect(
            assistantText(page, "rotated-history-first-fork"),
          ).toBeVisible();

          await source.click();
          await expect(page).toHaveURL(sourceURL);
          const firstReply = page.locator(".message-wrapper:visible", {
            has: assistantText(page, first!.reply),
          });
          await firstReply.hover();
          await firstReply.locator(".fork-btn").click();
          await expect(page).not.toHaveURL(sourceURL);
          await expectRotatedTurns(page, 1);
          await expect(
            page.locator(".message.user-message:visible"),
          ).toHaveCount(1);
          await expect(
            page.locator(".message.assistant-message:visible"),
          ).toHaveCount(1);

          await source.click();
          await expect(page).toHaveURL(sourceURL);
          const removedMarkers = [third!.marker, third!.reply].map((marker) =>
            Buffer.from(marker).toString("base64"),
          );
          await checkContext(
            page,
            removedMarkers.map((marker) => `check context contains ${marker}`),
            1,
          );

          await openUndoMenu(
            page.locator(".message-wrapper:visible", {
              has: promptRow(page, third!.marker),
            }),
          );
          await chooseUndo(page, "Undo conversation");
          await expect(page.locator(".input-textarea:visible")).toHaveValue(
            new RegExp(`^${third!.marker} `),
          );
          await expectRotatedTurns(page, 2);
          await expect(assistantText(page, contextResults)).toHaveCount(0);
          // Native compaction carries turns 1 and 2 in a user-role summary.
          const retainedContext = [
            ...rotatedTurns
              .slice(0, 2)
              .flatMap(({ marker, reply }) =>
                [marker, reply].map(
                  (text) =>
                    `check context contains user ${Buffer.from(text).toString("base64")}`,
                ),
              ),
            ...removedMarkers.map((marker) => `check context omits ${marker}`),
          ];
          await checkContext(page, retainedContext, 1);

          const previousPid = backend.pid;
          await backend.restart();
          expect(backend.pid).not.toBe(previousPid);
          await page.reload();
          await expectRotatedTurns(page, 2);
          await expect(
            assistantText(page, /^context-check-passed$/),
          ).toHaveCount(1);
          await checkContext(page, retainedContext, 2);
        },
        { baseURL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);
