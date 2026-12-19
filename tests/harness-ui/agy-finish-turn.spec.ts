import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { Page } from "@playwright/test";
import type {
  AgnosticEvent,
  PermissionPromptControlMessage,
  TaskMessage,
} from "../../web/src/protocol";
import {
  currentTaskTid,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

function observeTaskEvents(page: Page) {
  const events: TaskMessage[] = [];
  const prompts: PermissionPromptControlMessage[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", ({ payload }) => {
      const frame: Partial<TaskMessage> | PermissionPromptControlMessage =
        JSON.parse(payload.toString());
      if (
        "type" in frame &&
        frame.type === "permission_prompt" &&
        frame.tool_use_id
      ) {
        prompts.push(frame);
      } else if ("event" in frame && frame.event && frame.tid !== undefined) {
        events.push({ tid: frame.tid, event: frame.event });
      }
    });
  });
  return {
    events: (tid: number) =>
      events.filter((frame) => frame.tid === tid).map((frame) => frame.event),
    prompts: (tid: number) => prompts.filter((frame) => frame.tid === tid),
  };
}

async function endTwice(page: Page) {
  await page.getByRole("button", { name: "End", exact: true }).click();
  await page.getByRole("button", { name: "End now", exact: true }).click();
}

async function expectNormalExit(
  page: Page,
  taskEvents: () => AgnosticEvent[],
  timeout: number,
) {
  await expect(
    page.getByRole("button", { name: "Archive", exact: true }),
  ).toBeVisible({
    timeout,
  });
  await expect
    .poll(() => taskEvents().some((event) => event.type === "process/exit"), {
      timeout,
    })
    .toBe(true);
  const events = taskEvents();
  const exitIndex = events.findIndex((event) => event.type === "process/exit");
  expect(events[exitIndex]).toMatchObject({ type: "process/exit", code: 0 });
  expect(
    events.slice(0, exitIndex).filter((event) => event.type === "turn/result"),
  ).toMatchObject([
    {
      type: "turn/result",
      subtype: "success",
      is_error: false,
      stop_reason: "end_turn",
      result: "Done.",
    },
  ]);
}

test.describe("ACP permission", () => {
  test.use({
    cydoConfig: `default_agent: agy
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: ask
      prompt_timeout: 3600
`,
  });

  // Antigravity requests ACP permission for a native command.
  test(
    "repeated End lets an approved command finish",
    { tag: "@agy-only" },
    async ({ page, agentType, backend }) => {
      const { events } = observeTaskEvents(page);
      const timeout = responseTimeout(agentType);
      const marker = join(backend.wsDir, "approved-after-end");
      await enterSession(page);
      await sendMessage(page, `run command printf %s approved > '${marker}'`);
      const allow = page.locator(
        ".permission-prompt-form .permission-allow-btn",
      );
      await expect(allow).toBeVisible({ timeout });
      const tid = currentTaskTid(page);
      expect(existsSync(marker)).toBe(false);

      await endTwice(page);
      await allow.click();

      await expectNormalExit(page, () => events(tid), timeout);
      expect(readFileSync(marker, "utf8")).toBe("approved");
    },
  );
  // Antigravity runs a native command after receiving ACP permission.
  test(
    "Interrupt cancels a running native command after Allow",
    { tag: "@agy-only" },
    async ({ page, agentType, backend }) => {
      const { events } = observeTaskEvents(page);
      const timeout = responseTimeout(agentType);
      const started = join(backend.wsDir, "approved-command-started");
      const release = `${started}.release`;
      await enterSession(page);
      await page
        .locator(".task-type-row")
        .filter({ has: page.getByText("direct", { exact: true }) })
        .click();
      try {
        await sendMessage(
          page,
          `run command with timeout 600000 touch '${started}' && until test -f '${release}'; do sleep 0.1; done`,
        );
        const allow = page.locator(
          ".permission-prompt-form .permission-allow-btn",
        );
        await expect(allow).toBeVisible({ timeout });
        const tid = currentTaskTid(page);
        expect(existsSync(started)).toBe(false);
        await allow.click();
        await expect.poll(() => existsSync(started), { timeout }).toBe(true);

        const interrupt = page.getByRole("button", {
          name: "Interrupt",
          exact: true,
        });
        await expect(interrupt).toBeVisible({ timeout });
        await interrupt.click();
        await expect
          .poll(() => events(tid).find((event) => event.type === "turn/result"), {
            timeout,
          })
          .toMatchObject({ subtype: "interrupted", stop_reason: "cancelled" });
      } finally {
        writeFileSync(release, "");
      }
    },
  );
});

test.describe("MCP command", () => {
  test.use({
    backendEnv: { SHELL: "/bin/sh" },
    cydoConfig: `default_agent: agy
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: ask
    sandbox:
      unsandboxed_command_execution: ask
`,
  });

  // Antigravity keeps its ACP turn open while the CyDo MCP command runs.
  test(
    "repeated End lets an active MCP command finish",
    { tag: "@agy-only" },
    async ({ page, agentType, backend }) => {
      const { events, prompts } = observeTaskEvents(page);
      const timeout = responseTimeout(agentType);
      const started = join(backend.wsDir, "mcp-command-started");
      const release = `${started}.release`;
      await enterSession(page);
      try {
        await sendMessage(
          page,
          `run unsandboxed command touch '${started}' && until test -f '${release}'; do sleep 0.1; done && printf %s mcp-command-done`,
        );
        const form = page.locator(".permission-prompt-form");
        await expect(form.locator(".permission-prompt-tool")).toHaveText(
          "UnsandboxedCommand",
          { timeout },
        );
        const tid = currentTaskTid(page);
        expect(existsSync(started)).toBe(false);
        await expect.poll(() => prompts(tid).length, { timeout }).toBe(1);
        await form.locator(".permission-allow-btn").click();
        await expect
          .poll(() => existsSync(started) || prompts(tid).length > 1, {
            timeout,
          })
          .toBe(true);
        expect(prompts(tid)).toHaveLength(1);
        expect(existsSync(started)).toBe(true);

        await endTwice(page);
        writeFileSync(release, "");

        await expectNormalExit(page, () => events(tid), timeout);
        expect(prompts(tid)).toHaveLength(1);
        const result = events(tid).find(
          (event) => event.type === "item/result",
        );
        expect(result?.content).toBe("mcp-command-done");
        expect(result?.is_error ?? false).toBe(false);
      } finally {
        writeFileSync(release, "");
      }
    },
  );
});
