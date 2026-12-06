import { randomUUID } from "node:crypto";
import { readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import type { Page } from "@playwright/test";
import {
  currentTaskTid,
  defaultBackendDbPath,
  enterSession,
  expect,
  historyPathForTask,
  queryLiveBackendDb,
  readHistoryFile,
  responseTimeout,
  sendMessage,
  taskPane,
  test,
} from "./fixtures";

const codex = test.extend({
  cydoConfig: `
default_agent: codex
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  codex:
    model_aliases:
      large: gpt-5.6-sol
`,
});

async function spawnChild(page: Page, prompt: string, timeout: number) {
  await enterSession(page);
  await page.locator("button.task-type-row", { hasText: "blank" }).click();
  await sendMessage(page, prompt);
  const owner = taskPane(page, currentTaskTid(page));
  const childRow = page.locator(".sidebar-item[data-tid]").filter({
    has: page.locator(".task-type-icon-conversation"),
  });
  await expect(childRow).toBeVisible({ timeout });
  await childRow.click();
  const childTid = currentTaskTid(page);
  return { owner, childTid, child: taskPane(page, childTid) };
}

// Codex-only: interrupts a native V2 child turn on its owner app-server.
codex(
  "interrupts the observed V2 child turn and preserves its native completion",
  { tag: "@codex-only" },
  async ({ page, agentType, backend }) => {
    const timeout = responseTimeout(agentType);
    const gate = join(backend.wsDir, `codex-child-${randomUUID()}.release`);
    try {
      const { child, owner } = await spawnChild(
        page,
        `spawn child run held-question gate ${gate}`,
        timeout,
      );
      await expect(
        child.locator(".tool-name", { hasText: "commandExecution" }),
      ).toBeVisible({ timeout });
      const interrupt = child.getByRole("button", {
        name: "Interrupt",
        exact: true,
      });
      await expect(interrupt).toBeVisible({ timeout });
      await expect(child.locator(".input-textarea")).toHaveCount(0);
      await interrupt.click();

      const result = child.locator(".message-wrapper").filter({
        has: page.getByTitle("Interrupted", { exact: true }),
      });
      await expect(result).toBeVisible({ timeout });
      await expect(interrupt).toHaveCount(0);
      await expect(child.locator(".input-textarea")).toHaveCount(0);
      await result.hover();
      await result.getByTitle("View source").click();
      const completion = child.locator(".source-view .source-event").filter({
        has: page.locator(".source-event-type", { hasText: /^turn\/result$/ }),
      });
      await completion.locator(".source-event-header").click();
      await completion.getByRole("button", { name: "Raw", exact: true }).click();
      await expect(async () => {
        const raw = JSON.parse(
          await completion.locator("pre").first().innerText(),
        );
        expect(raw).toMatchObject({
          method: "turn/completed",
          params: { turn: { status: "interrupted" } },
        });
      }).toPass({ timeout });

      await child.getByTestId("resource-owner-link").click();
      await expect(
        owner.locator(".assistant-message").getByText("spawn child done", {
          exact: true,
        }),
      ).toBeVisible({ timeout });
    } finally {
      rmSync(gate, { force: true });
    }
  },
);

type CapturedRequest = {
  userText: string | null;
  input: Array<{
    role?: string;
    content?: Array<{ text?: string }>;
  }>;
};

// Codex-only: forks a native V2 child thread and resumes it.
codex(
  "forks a completed V2 child turn into an ordinary Codex task",
  { tag: "@codex-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    const { child, childTid, owner } = await spawnChild(
      page,
      "spawn child",
      timeout,
    );
    const reply = "SPIKE_CHILD reply";
    const secondReply = "Second child reply";
    await expect(child.getByText(reply, { exact: true })).toBeVisible({ timeout });
    await child.getByTestId("resource-owner-link").click();
    await expect(owner.getByText("spawn child done", { exact: true })).toBeVisible({
      timeout,
    });
    await sendMessage(page, "follow up with child");
    await expect(
      owner.getByText("Child follow-up delegated", { exact: true }),
    ).toBeVisible({ timeout });
    await page.locator(`.sidebar-item[data-tid="${childTid}"]`).click();
    await expect(child.getByText(secondReply, { exact: true })).toBeVisible({
      timeout,
    });
    const message = child.locator(".message-wrapper").filter({
      has: page.locator(".assistant-message").getByText(reply, { exact: true }),
    });
    await expect(message).toBeVisible({ timeout });
    await message.hover();
    await message
      .getByRole("button", { name: "Fork session after this point" })
      .click();

    const forks = () =>
      queryLiveBackendDb<{ tid: number; resource_kind: string }>(
        defaultBackendDbPath,
        `SELECT tid, resource_kind FROM tasks WHERE parent_tid = ${childTid} AND relation_type = 'fork'`,
      );
    await expect.poll(forks, { timeout }).toEqual([
      { tid: expect.any(Number), resource_kind: "" },
    ]);
    const [{ tid: forkTid }] = forks();
    await page.locator(`.sidebar-item[data-tid="${forkTid}"]`).click();
    const fork = taskPane(page, forkTid);
    await expect(fork.locator(".assistant-message")).toHaveCount(1, { timeout });
    await expect(fork.locator(".assistant-message")).toContainText(reply);
    await expect(fork.getByText(secondReply, { exact: true })).toHaveCount(0);
    const [{ resource_id: childThreadId }] = queryLiveBackendDb<{
      resource_id: string;
    }>(
      defaultBackendDbPath,
      `SELECT resource_id FROM tasks WHERE tid = ${childTid}`,
    );
    const [meta] = readHistoryFile(historyPathForTask(forkTid)).split("\n");
    expect(JSON.parse(meta)).toMatchObject({
      type: "session_meta",
      payload: { forked_from_id: childThreadId },
    });

    await fork.getByRole("button", { name: "Resume", exact: true }).click();
    const followUp = `fork follow-up ${randomUUID()}`;
    await sendMessage(page, followUp);
    const capture = process.env.MOCK_OPENAI_CAPTURE;
    if (!capture) throw new Error("MOCK_OPENAI_CAPTURE is unset");
    await expect
      .poll(() => {
        const requests: CapturedRequest[] = readFileSync(capture, "utf8")
          .split("\n")
          .filter(Boolean)
          .map((line) => JSON.parse(line));
        return requests
          .find((request) => request.userText === followUp)
          ?.input.filter((item) => item.role === "assistant")
          .flatMap((item) => item.content?.flatMap(({ text }) => text ?? []) ?? []);
      }, { timeout })
      .toEqual([reply]);
  },
);
