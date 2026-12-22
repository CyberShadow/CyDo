import { randomUUID } from "node:crypto";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  currentTaskTid,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  taskPane,
  test,
} from "./fixtures";

function codexChildTest(model: string) {
  return test.extend({
    cydoConfig: `
default_agent: codex
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  codex:
    model_aliases:
      large: ${model}
`,
  });
}

const v2 = codexChildTest("gpt-5.6-sol");
const v1 = codexChildTest("codex-mini-latest");

// Codex-only: exercises V2 child threads and their live app-server output.
v2(
  "a Codex V2 child streams live and retains its task after its owner ends and the backend restarts",
  { tag: "@codex-only" },
  async ({ page, agentType, backend }) => {
    const timeout = responseTimeout(agentType);
    const gate = join(backend.wsDir, `codex-child-${randomUUID()}.release`);
    const childIcon = page.locator(".task-type-icon-conversation");
    const childRow = page
      .locator(".sidebar-item[data-tid]")
      .filter({ has: childIcon });

    try {
      await enterSession(page);
      await page.locator("button.task-type-row", { hasText: "blank" }).click();
      await sendMessage(page, `spawn child run held-question gate ${gate}`);
      const ownerTid = currentTaskTid(page);
      const owner = taskPane(page, ownerTid);
      const ownerRow = page.locator(`.sidebar-item[data-tid="${ownerTid}"]`);
      const spawnChip = owner
        .locator(".tool-call")
        .filter({
          has: page.locator(".tool-name", { hasText: "subAgentActivity" }),
        })
        .filter({
          has: page.locator(".tool-subtitle", { hasText: /^started / }),
        })
        .getByTestId("codex-child-open");

      await expect(
        childRow.locator(".task-type-icon-conversation.processing"),
      ).toBeVisible({ timeout });
      await expect(childRow).not.toHaveClass(/\btop-level\b/);
      const childHref = await childRow.getAttribute("href");
      if (childHref === null) throw new Error("Child sidebar item has no link");
      await expect(spawnChip).toHaveAttribute("href", childHref, { timeout });
      await spawnChip.click();
      const childTid = currentTaskTid(page);
      const child = taskPane(page, childTid);
      const command = child.locator(".tool-name", {
        hasText: "commandExecution",
      });
      const reply = child
        .locator(".assistant-message")
        .getByText("Done.", { exact: true });
      const readOnly = child.locator(".resume-bar", { hasText: "read-only" });
      const ownerLink = readOnly.getByTestId("resource-owner-link");

      const editControls = child.locator(".input-textarea, .undo-btn");

      await expect(command).toBeVisible({ timeout });
      await expect(editControls).toHaveCount(0);
      await expect(child.locator(".fork-btn")).toHaveCount(0);
      await expect(async () => {
        const [noticeTitle, sidebarTitle] = await Promise.all([
          ownerLink.locator(".task-link-title").textContent(),
          ownerRow.locator(".sidebar-label").textContent(),
        ]);
        expect(noticeTitle).toBe(sidebarTitle);
      }).toPass({ timeout });
      await expect(reply).toHaveCount(0);

      writeFileSync(gate, "");
      await expect(reply).toBeVisible({ timeout });
      await expect(
        childRow.locator(".task-type-icon-conversation.completed"),
      ).toBeVisible({ timeout });
      await expect(editControls).toHaveCount(0);

      await ownerLink.click();
      expect(currentTaskTid(page)).toBe(ownerTid);
      await expect(
        owner.locator(".assistant-message").getByText("spawn child done", {
          exact: true,
        }),
      ).toBeVisible({ timeout });
      await owner.getByRole("button", { name: "End", exact: true }).click();
      await expect(
        owner.getByRole("button", { name: "Resume", exact: true }),
      ).toBeVisible({ timeout });

      await backend.restart();
      await page.reload();
      await expect(childRow).toBeVisible({ timeout });
      await expect(childRow).not.toHaveClass(/\btop-level\b/);
      await childRow.click();
      expect(currentTaskTid(page)).toBe(childTid);
      await expect(command).toBeVisible({ timeout });
      await expect(reply).toBeVisible({ timeout });
      await expect(editControls).toHaveCount(0);
      await expect(child.locator(".fork-btn")).toHaveCount(0);
      await ownerLink.click();
      expect(currentTaskTid(page)).toBe(ownerTid);
      await spawnChip.click();
      expect(currentTaskTid(page)).toBe(childTid);
    } finally {
      rmSync(gate, { force: true });
    }
  },
);

// Codex-only: exercises the V1 child thread replay.
v1(
  "a Codex V1 child retains its delegated prompt and reply after reload",
  { tag: "@codex-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    await enterSession(page);
    await page.locator("button.task-type-row", { hasText: "blank" }).click();
    await sendMessage(page, "spawn child");

    const childRow = page.locator(".sidebar-item[data-tid]").filter({
      has: page.locator(".task-type-icon-conversation"),
    });
    await expect(childRow).toBeVisible({ timeout });
    await expect(childRow).not.toHaveClass(/\btop-level\b/);
    await childRow.click();
    const childTid = currentTaskTid(page);
    const child = taskPane(page, childTid);
    const prompt = child
      .locator(".user-message")
      .getByText("SPIKE_CHILD", { exact: true });
    const reply = child
      .locator(".assistant-message")
      .getByText("SPIKE_CHILD reply", { exact: true });

    const editControls = child.locator(".input-textarea, .undo-btn");

    await expect(prompt).toBeVisible({ timeout });
    await expect(reply).toBeVisible({ timeout });
    await expect(editControls).toHaveCount(0);

    const messages = child.locator(
      ".message-wrapper .message:not(.meta-message)",
    );
    const history = await messages.allTextContents();

    await page.reload();
    expect(currentTaskTid(page)).toBe(childTid);
    await expect(prompt).toBeVisible({ timeout });
    await expect(reply).toBeVisible({ timeout });
    await expect(editControls).toHaveCount(0);
    expect(await messages.allTextContents()).toEqual(history);
  },
);
