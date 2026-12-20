import { withBackendProcess } from "../lib/backend";
import type { SpawnOptions } from "node:child_process";
import { test as isolatedTest } from "../playwright-fixtures";
import type { Locator } from "@playwright/test";

import { mkdirSync, rmSync, symlinkSync, writeFileSync } from "fs";
import { writeTestConfig } from "../lib/config";

import type { AgentType, Page } from "./fixtures";

import {
  test,
  expect,
  enterSession,
  sendMessage,
  killSession,
  responseTimeout,
  assistantText,
  lastAssistantText,
  currentTaskTid,
  historyPathForTask,
  readHistoryFile,
} from "./fixtures";

const BACKEND_URL = "http://localhost:3940";

function compactRawJson(rawJson: string): string {
  return JSON.stringify(JSON.parse(rawJson) as unknown);
}

async function openRawEditor(page: Page, messageText: string): Promise<string> {
  const assistantMsg = page
    .locator(".message-wrapper")
    .filter({
      has: assistantText(page, messageText),
    })
    .last();
  return openRawEditorForMessageWrapper(page, assistantMsg);
}

async function openRawEditorForUserMessage(
  page: Page,
  messageText: string,
): Promise<string> {
  const userMsg = page
    .locator(".message-wrapper")
    .filter({
      has: page.locator(".message.user-message", { hasText: messageText }),
    })
    .last();
  return openRawEditorForMessageWrapper(page, userMsg);
}

async function openRawEditorForMessageWrapper(
  page: Page,
  messageWrapper: Locator,
): Promise<string> {
  await messageWrapper.hover();

  const viewSourceBtn = messageWrapper.locator(".view-source-btn");
  await expect(viewSourceBtn).toBeVisible();
  await viewSourceBtn.click();

  const sourceView = page.locator(".source-view");
  await expect(sourceView).toBeVisible();

  const firstEventHeader = sourceView.locator(".source-event-header").first();
  await expect(firstEventHeader).toBeVisible();
  await firstEventHeader.click();

  const rawTab = sourceView.getByRole("button", { name: "Raw", exact: true });
  await expect(rawTab).toBeVisible();
  await rawTab.click();

  const rawBlock = sourceView.locator(".code-pre-wrap").first();
  await expect(rawBlock).toBeVisible();
  await rawBlock.hover();

  const editBtn = rawBlock.locator(".edit-btn");
  await expect(editBtn).toBeVisible();
  await editBtn.click();

  const textarea = page.locator(".raw-edit-textarea");
  await expect(textarea).toBeVisible();
  return textarea.inputValue();
}

function rewriteFirstMatchingString(
  value: unknown,
  needle: string,
  replacement: string,
): boolean {
  if (typeof value === "string") return false;
  if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i++) {
      const child = value[i];
      if (typeof child === "string" && child.includes(needle)) {
        value[i] = child.replace(needle, replacement);
        return true;
      }
      if (
        child &&
        typeof child === "object" &&
        rewriteFirstMatchingString(child, needle, replacement)
      )
        return true;
    }
    return false;
  }
  if (!value || typeof value !== "object") return false;
  for (const [key, child] of Object.entries(value)) {
    if (typeof child === "string" && child.includes(needle)) {
      (value as Record<string, unknown>)[key] = child.replace(
        needle,
        replacement,
      );
      return true;
    }
    if (
      child &&
      typeof child === "object" &&
      rewriteFirstMatchingString(child, needle, replacement)
    )
      return true;
  }
  return false;
}

function rewriteVisibleText(
  rawJson: string,
  originalText: string,
  replacement: string,
): string {
  const parsed = JSON.parse(rawJson) as unknown;
  if (!rewriteFirstMatchingString(parsed, originalText, replacement))
    throw new Error(`Could not find visible text ${originalText} in raw JSON`);
  return JSON.stringify(parsed, null, 2);
}

async function createEditableStoppedSession(page: Page, agentType: AgentType) {
  await enterSession(page);
  await sendMessage(page, "run command echo edit-raw-marker");

  const timeout = responseTimeout(agentType);
  await expect(
    page.locator(".tool-result", { hasText: "edit-raw-marker" }),
  ).toBeVisible({ timeout });
  await expect(lastAssistantText(page, "Done.")).toBeVisible({ timeout });
  await expect.poll(() => page.url()).toMatch(/\/task\/\d+(?:$|[/?#])/);

  const historyPath = historyPathForTask(currentTaskTid(page));

  await killSession(page, agentType);
  return { historyPath };
}

function backendOptions(workDir: string, workerHome: string): SpawnOptions {
  return {
    cwd: workDir,
    env: {
      ...process.env,
      CYDO_AUTH: "disabled",
      HOME: workerHome,
      CLAUDE_CONFIG_DIR: `${workerHome}/.claude`,
      XDG_DATA_HOME: `${workDir}/data`,
    },
    stdio: ["ignore", "inherit", "inherit"],
  };
}

function createImportWorkDir(suffix: string): {
  workDir: string;
  workerHome: string;
} {
  const workDir = `/tmp/cydo-edit-raw-import-${suffix}`;
  const workerHome = `${workDir}/home`;
  rmSync(workDir, { recursive: true, force: true });
  mkdirSync(`${workDir}/data`, { recursive: true });
  symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);
  mkdirSync(`${workerHome}/.config/cydo`, { recursive: true });
  return { workDir, workerHome };
}

// Raw events are edited in an agent's history file. Codex keeps its own
// history, which has no file for CyDo to edit, so these exclude it.
// Codex, Copilot, Pi, and agy do not support raw event editing.
// OpenCode stores history natively. This test edits a writable JSONL transcript.
test(
  "edit raw JSON event persists to disk across reload",
  { tag: ["@no-codex", "@no-copilot", "@no-pi", "@no-agy", "@no-opencode"] },
  async ({ page, agentType }) => {
    const { historyPath } = await createEditableStoppedSession(page, agentType);

    const marker = `EDIT_RAW_TEST_${Date.now()}`;
    const currentValue = await openRawEditor(page, "Done.");
    const parsed = JSON.parse(currentValue) as Record<string, unknown>;
    parsed._test_edit_marker = marker;
    await page
      .locator(".raw-edit-textarea")
      .fill(JSON.stringify(parsed, null, 2));

    await page
      .locator(".edit-actions")
      .getByRole("button", { name: "Save", exact: true })
      .click();

    await expect(lastAssistantText(page, "Done.")).toBeVisible();

    const currentFile = readHistoryFile(historyPath);
    expect(currentFile).toContain(marker);

    const reopenedValue = await openRawEditor(page, "Done.");
    expect(reopenedValue).toContain(marker);
  },
);

// Edits a writable JSONL transcript. Codex serves native conversation history.
// Codex, Copilot, Pi, and agy do not support raw event editing.
// OpenCode stores history natively. This test edits a writable JSONL transcript.
test(
  "clearing raw JSON deletes the source line instead of writing null",
  { tag: ["@no-codex", "@no-copilot", "@no-pi", "@no-agy", "@no-opencode"] },
  async ({ page, agentType }) => {
    const { historyPath } = await createEditableStoppedSession(page, agentType);
    const originalFile = readHistoryFile(historyPath);

    await openRawEditor(page, "Done.");
    await page.locator(".raw-edit-textarea").fill("");
    await page
      .locator(".edit-actions")
      .getByRole("button", { name: "Save", exact: true })
      .click();

    await expect(page.locator(".source-view")).toBeHidden();

    await expect(lastAssistantText(page, "Done.")).not.toBeVisible();

    const rewrittenFile = readHistoryFile(historyPath);
    expect(rewrittenFile).not.toContain("\nnull\n");
    expect(rewrittenFile).not.toContain("\nnull");
    expect(rewrittenFile.length).toBeLessThan(originalFile.length);
  },
);

// Edits a writable JSONL transcript. Codex serves native conversation history.
// Codex, Copilot, Pi, and agy do not support raw event editing.
// OpenCode stores history natively. This test edits a writable JSONL transcript.
test(
  "editing raw JSON to two top-level objects expands into two history lines",
  { tag: ["@no-codex", "@no-copilot", "@no-pi", "@no-agy", "@no-opencode"] },
  async ({ page, agentType }) => {
    const { historyPath } = await createEditableStoppedSession(page, agentType);

    const currentValue = await openRawEditor(page, "Done.");
    const firstText = `EDIT_RAW_MULTI_A_${Date.now()}`;
    const secondText = `EDIT_RAW_MULTI_B_${Date.now()}`;
    const firstObject = rewriteVisibleText(currentValue, "Done.", firstText);
    const secondObject = rewriteVisibleText(currentValue, "Done.", secondText);

    await page
      .locator(".raw-edit-textarea")
      .fill(`${firstObject}\n${secondObject}`);
    await page
      .locator(".edit-actions")
      .getByRole("button", { name: "Save", exact: true })
      .click();

    await expect(lastAssistantText(page, firstText)).toBeVisible();
    await expect(lastAssistantText(page, secondText)).toBeVisible();

    const rawLines = readHistoryFile(historyPath)
      .split("\n")
      .filter((line) => line.trim().length > 0);
    expect(rawLines.filter((line) => line.includes(firstText))).toHaveLength(1);
    expect(rawLines.filter((line) => line.includes(secondText))).toHaveLength(
      1,
    );
  },
);

// Edits a writable JSONL transcript. Codex serves native conversation history.
// Codex, Copilot, Pi, and agy do not support raw event editing.
// OpenCode stores history natively. This test edits a writable JSONL transcript.
test(
  "invalid raw JSON edit is rejected and leaves the JSONL file unchanged",
  { tag: ["@no-codex", "@no-copilot", "@no-pi", "@no-agy", "@no-opencode"] },
  async ({ page, agentType }) => {
    const { historyPath } = await createEditableStoppedSession(page, agentType);
    const originalFile = readHistoryFile(historyPath);

    await openRawEditor(page, "Done.");
    await page.locator(".raw-edit-textarea").fill("null");
    await page
      .locator(".edit-actions")
      .getByRole("button", { name: "Save", exact: true })
      .click();
    const dialog = page.locator(".command-error-dialog");
    await expect(dialog).toContainText(/Invalid JSON|JSON objects/);
    await dialog.getByRole("button", { name: "Dismiss" }).click();
    await expect(dialog).not.toBeVisible();

    expect(readHistoryFile(historyPath)).toBe(originalFile);
  },
);

// Claude-only: asserts on physical lines of Claude's JSONL history file.
isolatedTest(
  "editing the second identical raw line rewrites that physical JSONL line",
  { tag: "@claude-only" },
  async ({ page }) => {
    const { workDir, workerHome } = createImportWorkDir(
      `duplicate-${Date.now()}`,
    );
    const projectPath = "/tmp/cydo-test-workspace";
    const mangledPath = projectPath.replace(/\//g, "-");
    const sessionId = "99999999-aaaa-bbbb-cccc-dddddddddddd";
    const claudeProjectsDir = `${workerHome}/.claude/projects/${mangledPath}`;
    mkdirSync(claudeProjectsDir, { recursive: true });

    const duplicatePrompt = "duplicate imported line";
    const duplicatePromptText = (page: Page) =>
      page
        .locator(".message.user-message .user-text")
        .getByText(duplicatePrompt, {
          exact: true,
        });
    const duplicateRawLine = JSON.stringify({
      type: "user",
      cwd: projectPath,
      sessionId,
      message: { role: "user", content: duplicatePrompt },
    });
    const historyPath = `${claudeProjectsDir}/${sessionId}.jsonl`;
    writeFileSync(
      historyPath,
      [duplicateRawLine, duplicateRawLine].join("\n") + "\n",
    );
    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      ["workspaces:", "  testws:", `    root: ${projectPath}`].join("\n") +
        "\n",
    );

    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async () => {
          await page.goto(BACKEND_URL + "/");

          const importableLabel = page.locator(
            ".project-card-sessions .sidebar-item .sidebar-label",
            { hasText: duplicatePrompt },
          );
          await expect(importableLabel).toBeVisible();
          await importableLabel.click();

          await expect(duplicatePromptText(page)).toHaveCount(2);

          await page.getByRole("button", { name: "Import Session" }).click();
          await expect(page.locator(".btn-banner-resume")).toBeVisible();

          const duplicateValue = await openRawEditorForUserMessage(
            page,
            duplicatePrompt,
          );
          const rawLinesBefore = readHistoryFile(historyPath)
            .split("\n")
            .filter((line) => line.trim().length > 0);
          expect(
            rawLinesBefore.filter((line) => line === duplicateRawLine),
          ).toHaveLength(2);

          const replacement = `duplicate imported line fixed ${Date.now()}`;
          const rewrittenValue = rewriteVisibleText(
            duplicateValue,
            duplicatePrompt,
            replacement,
          );

          await page.locator(".raw-edit-textarea").fill(rewrittenValue);
          await page
            .locator(".edit-actions")
            .getByRole("button", { name: "Save", exact: true })
            .click();

          await expect(duplicatePromptText(page)).toHaveCount(1);
          await expect(
            page
              .locator(".message.user-message .user-text")
              .getByText(replacement, {
                exact: true,
              }),
          ).toBeVisible();

          const rewrittenLines = readHistoryFile(historyPath)
            .split("\n")
            .filter((line) => line.trim().length > 0);
          const originalIndex = rewrittenLines.indexOf(duplicateRawLine);
          const replacementIndex = rewrittenLines.findIndex((line) =>
            line.includes(replacement),
          );
          expect(
            rewrittenLines.filter((line) => line === duplicateRawLine),
          ).toHaveLength(1);
          expect(originalIndex).toBeGreaterThanOrEqual(0);
          expect(replacementIndex).toBeGreaterThanOrEqual(0);
          expect(originalIndex).toBeLessThan(replacementIndex);
        },
        { baseURL: BACKEND_URL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);

// Claude-only: asserts on physical lines of Claude's JSONL history file.
isolatedTest(
  "editing replayed steering raw JSON rewrites the earlier enqueue line",
  { tag: "@claude-only" },
  async ({ page }) => {
    const { workDir, workerHome } = createImportWorkDir(
      `steering-${Date.now()}`,
    );
    const projectPath = "/tmp/cydo-test-workspace";
    const mangledPath = projectPath.replace(/\//g, "-");
    const sessionId = "88888888-aaaa-bbbb-cccc-eeeeeeeeeeee";
    const claudeProjectsDir = `${workerHome}/.claude/projects/${mangledPath}`;
    mkdirSync(claudeProjectsDir, { recursive: true });

    const steeringPrompt = "queued imported steering";
    const assistantReply = "assistant after steering";
    const enqueueRawLine = JSON.stringify({
      type: "queue-operation",
      operation: "enqueue",
      timestamp: "2026-06-23T00:00:00Z",
      sessionId,
      content: steeringPrompt,
    });
    const dequeueRawLine = JSON.stringify({
      type: "queue-operation",
      operation: "dequeue",
      timestamp: "2026-06-23T00:00:01Z",
      sessionId,
    });
    const assistantRawLine = JSON.stringify({
      type: "assistant",
      message: {
        id: "msg-1",
        content: [{ type: "text", text: assistantReply }],
        model: "claude-3-5-sonnet-20241022",
        usage: { input_tokens: 1, output_tokens: 1 },
      },
    });
    const discoverabilityRawLine = JSON.stringify({
      type: "user",
      cwd: projectPath,
      sessionId,
      message: { role: "user", content: "import discovery anchor" },
    });
    const historyPath = `${claudeProjectsDir}/${sessionId}.jsonl`;
    writeFileSync(
      historyPath,
      [
        JSON.stringify({
          type: "file-history-snapshot",
        }),
        enqueueRawLine,
        dequeueRawLine,
        assistantRawLine,
        discoverabilityRawLine,
      ].join("\n") + "\n",
    );
    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      ["workspaces:", "  testws:", `    root: ${projectPath}`].join("\n") +
        "\n",
    );

    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async () => {
          await page.goto(BACKEND_URL + "/");

          const importableLabel = page
            .locator(".project-card-sessions .sidebar-item .sidebar-label")
            .first();
          await expect(importableLabel).toBeVisible();
          await importableLabel.click();

          await expect(
            page.locator(".message.user-message", { hasText: steeringPrompt }),
          ).toBeVisible();
          await expect(
            page.locator(".message.assistant-message", {
              hasText: assistantReply,
            }),
          ).toBeVisible();

          await page.getByRole("button", { name: "Import Session" }).click();
          await expect(page.locator(".btn-banner-resume")).toBeVisible();

          const currentValue = await openRawEditorForUserMessage(
            page,
            steeringPrompt,
          );
          expect(currentValue).toContain('"operation": "enqueue"');

          const replacement = `queued steering fixed ${Date.now()}`;
          const rewrittenValue = rewriteVisibleText(
            currentValue,
            steeringPrompt,
            replacement,
          );

          await page.locator(".raw-edit-textarea").fill(rewrittenValue);
          await page
            .locator(".edit-actions")
            .getByRole("button", { name: "Save", exact: true })
            .click();

          await expect(
            page.locator(".message.user-message", { hasText: steeringPrompt }),
          ).not.toBeVisible();
          await expect(
            page.locator(".message.user-message", { hasText: replacement }),
          ).toBeVisible();
          await expect(
            page.locator(".message.assistant-message", {
              hasText: assistantReply,
            }),
          ).toBeVisible();

          const rewrittenLines = readHistoryFile(historyPath)
            .split("\n")
            .filter((line) => line.trim().length > 0);
          expect(rewrittenLines).toHaveLength(5);
          expect(rewrittenLines[1]).toContain(replacement);
          expect(rewrittenLines[1]).toContain('"operation":"enqueue"');
          expect(rewrittenLines[2]).toBe(dequeueRawLine);
          expect(rewrittenLines[3]).toBe(assistantRawLine);
          expect(rewrittenLines[4]).toBe(discoverabilityRawLine);
        },
        { baseURL: BACKEND_URL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);
