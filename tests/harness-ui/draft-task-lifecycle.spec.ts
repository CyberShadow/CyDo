import type { ContentBlock, WsMessage } from "../../web/src/protocol";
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
import type { Page } from "./fixtures";

async function snapshotTids(page: Page): Promise<Set<string>> {
  const tids = await page
    .locator(".sidebar-item[data-tid]")
    .evaluateAll((els: Element[]) =>
      els.map((el) => el.getAttribute("data-tid")!),
    );
  return new Set(tids);
}

async function waitForNewTid(page: Page, before: Set<string>): Promise<string> {
  let newTid: string | undefined;
  await expect(async () => {
    const tids = await page
      .locator(".sidebar-item[data-tid]")
      .evaluateAll((els: Element[]) =>
        els.map((el) => el.getAttribute("data-tid")!),
      );
    newTid = tids.find((tid: string) => !before.has(tid));
    expect(newTid).toBeTruthy();
  }).toPass();
  return newTid!;
}

test("fast type and send before task_created", async ({ page, agentType }) => {
  const sends: Array<Pick<WsMessage, "type"> &
    Partial<Pick<WsMessage, "correlation_id">> & {
      content?: Pick<ContentBlock, "type" | "text">[];
    }> = [];
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname === "/_/ws") {
      socket.on("framesent", ({ payload }) =>
        sends.push(JSON.parse(payload.toString())),
      );
    }
  });
  await enterSession(page);

  const before = await snapshotTids(page);

  const input = page.locator(".input-textarea:visible").first();
  await input.click();

  const clockStart = new Date();
  await page.clock.install({ time: clockStart });
  await page.clock.pauseAt(new Date(clockStart.getTime() + 60_000));
  // Keep the draft-creation timer pending until this first send.
  await input.fill('Please reply with "fast-send-test"');
  await input.press("Enter");
  await page.clock.resume();
  await expect(page).toHaveURL(/\/task\/\d+/);
  await expect(page.locator(".task-type-picker:visible")).toHaveCount(0);
  await expect(input).toHaveValue("");
  await expect(
    page.locator(".message.user-message:visible", {
      hasText: "fast-send-test",
    }),
  ).toHaveCount(1);

  // Assert agent response arrives (the atomic create+send path handled it)
  await expect(assistantText(page, "fast-send-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const atomic = sends.find(
    (frame) =>
      frame.type === "create_task" &&
      frame.content?.some(
        (block) =>
          block.type === "text" && block.text?.includes("fast-send-test"),
      ),
  );
  expect(atomic?.correlation_id).toBeTruthy();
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
      .toBe(atomic?.correlation_id);
  }

  // Assert no zombie draft tasks remain — any new sidebar items should not
  // have .draft-label (the sent task becomes active, not a lingering draft).
  const current = await snapshotTids(page);
  const newTids = [...current].filter((tid) => !before.has(tid));
  for (const tid of newTids) {
    await expect(
      page.locator(`.sidebar-item[data-tid="${tid}"] .draft-label`),
    ).not.toBeAttached();
  }
});
