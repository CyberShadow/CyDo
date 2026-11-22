import {
  test,
  expect,
  enterSession,
  sendMessage,
  killSession,
  responseTimeout,
  assistantText,
  currentTaskTid,
} from "./fixtures";

test("server clears the persisted draft after accepting its first message", async ({
  page,
  agentType,
}) => {
  const sent: Array<{ type: string; tid?: number; content?: string }> = [];
  const received: Array<{ type: string; tid?: number; new_draft?: string }> =
    [];
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname !== "/ws") return;
    socket.on("framesent", ({ payload }) =>
      sent.push(JSON.parse(payload.toString())),
    );
    socket.on("framereceived", ({ payload }) =>
      received.push(JSON.parse(payload.toString())),
    );
  });
  await enterSession(page);

  const prompt = 'Please reply with "draft-clear-test"';
  const input = page.locator(".input-textarea:visible");
  await input.fill(prompt);
  await expect(page).toHaveURL(/\/task\/\d+/, { timeout: 15_000 });
  const tid = currentTaskTid(page);
  await expect
    .poll(() =>
      sent.some(
        (frame) =>
          frame.type === "set_draft" &&
          frame.tid === tid &&
          frame.content === prompt,
      ),
    )
    .toBe(true);

  await page.locator(".btn-send:visible").click();
  await expect
    .poll(() =>
      received.some(
        (frame) =>
          frame.type === "draft_updated" &&
          frame.tid === tid &&
          frame.new_draft === "",
      ),
    )
    .toBe(true);
  await expect(page.locator(".task-type-picker:visible")).toHaveCount(0);
  await expect(input).toHaveValue("");
  expect(
    sent.filter(
      (frame) =>
        frame.type === "set_draft" && frame.tid === tid && frame.content === "",
    ),
  ).toHaveLength(0);

  await expect(assistantText(page, "draft-clear-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  await page.reload();
  await expect(input).toHaveValue("");
});
