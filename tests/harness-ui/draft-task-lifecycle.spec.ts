import type { ContentBlock, WsRequest } from "../../web/src/protocol";
import {
  test,
  expect,
  enterSession,
  responseTimeout,
  assistantText,
  currentTaskTid,
  historyPathForTask,
  readHistoryFile,
} from "./fixtures";

test("fast typing must wait for task_created before Send", async ({ page, agentType }) => {
  const sends: WsRequest[] = [];
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname === "/_/ws") {
      socket.on("framesent", ({ payload }) =>
        sends.push(JSON.parse(payload.toString())),
      );
    }
  });
  await enterSession(page);

  const input = page.locator(".input-textarea:visible").first();
  await input.click();

  const clockStart = new Date();
  await page.clock.install({ time: clockStart });
  await page.clock.pauseAt(new Date(clockStart.getTime() + 60_000));
  // Keep the background draft creation timer pending.
  await input.fill('Please reply with "fast-send-test"');
  const send = page.locator(".btn-send:visible").first();
  await expect(send).toBeDisabled();
  await expect(input).toHaveValue('Please reply with "fast-send-test"');
  expect(sends.some(({ type }) => type === "seal_draft")).toBe(false);
  await page.clock.resume();
  await expect(page).toHaveURL(/\/task\/\d+/);
  await expect(send).toBeEnabled();
  await send.click();
  await expect(page.locator(".task-type-picker:visible")).toHaveCount(0);
  await expect(input).toHaveValue("");
  await expect(
    page.locator(".message.user-message:visible", {
      hasText: "fast-send-test",
    }),
  ).toHaveCount(1);

  await expect(assistantText(page, "fast-send-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await expect
    .poll(() => sends.map(({ type }) => type))
    .toEqual(expect.arrayContaining(["create_task", "seal_draft"]));
  const create = sends.find(({ type }) => type === "create_task");
  expect(create?.correlation_id).toBeTruthy();
  const seals = sends.filter((frame) => frame.type === "seal_draft");
  expect(seals).toHaveLength(1);
  const seal = seals[0]!;
  expect(seal.text).toBe('Please reply with "fast-send-test"');
  expect(seal.tid).toBe(currentTaskTid(page));
  expect(sends.indexOf(seal)).toBeGreaterThan(sends.indexOf(create!));
  expect(sends.some(({ type }) => type === "message")).toBe(false);
  if (agentType === "claude") {
    await expect
      .poll(
        () => {
          const rows: Array<{
            type: string;
            uuid?: string;
            message?: { content: string | ContentBlock[] };
          }> = readHistoryFile(historyPathForTask(currentTaskTid(page)))
            .split("\n")
            .filter(Boolean)
            .map((line) => JSON.parse(line));
          return rows.find(({ type, message }) => {
            if (type !== "user" || !message) return false;
            const { content } = message;
            return typeof content === "string"
              ? content.includes("fast-send-test")
              : content.some(
                  (block) =>
                    block.type === "text" &&
                    block.text?.includes("fast-send-test"),
                );
          })?.uuid;
        },
        { timeout: responseTimeout(agentType) },
      )
      .toBe(seal.item_id);
  }

  await expect(
    page.locator(`.sidebar-item[data-tid="${currentTaskTid(page)}"]`),
  ).toHaveCount(1);
  await expect(page.locator(".sidebar-item[data-tid] .draft-label")).toHaveCount(0);
});
