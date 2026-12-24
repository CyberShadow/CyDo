import type { TaskCreatedMessage } from "../../web/src/protocol";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
  anthropicPromptRequest,
} from "./fixtures";
import { waitsForCydoCalls } from "../lib/agent";

// Codex excluded: the original generic UI case was explicitly scheduled on
// the original default lane (7426e707).
test("first message renders as collapsed system-user-message with entry point label", { tag: "@no-codex" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);

  const messageText = 'Please reply with "system-msg-test"';
  await sendMessage(page, messageText);
  await expect(assistantText(page, "system-msg-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  if (agentType === "pi") {
    const request = anthropicPromptRequest((text) =>
      text.startsWith("[SYSTEM: Session start:"),
    );
    expect(request.userText).toContain(messageText);
  }

  const userMsg = page
    .locator(".message.user-message.system-user-message")
    .first();
  await expect(userMsg).toBeVisible();

  await expect(userMsg.locator(".system-user-header")).toHaveText(/\S/);

  const body = userMsg.locator(".system-user-body, .user-text");
  await expect(body.first()).toContainText(messageText);

  const details = userMsg.locator("details.system-user-full-text");
  await expect(details).toBeAttached();
  await expect(details).not.toHaveAttribute("open");

  await details.locator("summary").click();
  await expect(details).toHaveAttribute("open", "");

  const pre = details.locator("pre");
  await expect(pre).toContainText(messageText);
});

// Codex excluded: the original generic UI case was explicitly scheduled on
// the original default lane (9c0b0639).
test("system-user-message persists after agent confirms the message", { tag: "@no-codex" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);

  const messageText = 'Please reply with "system-msg-confirm-test"';
  await sendMessage(page, messageText);

  // Wait for the agent to respond — this means the is_replay confirmation echo
  // has replaced the pending message, which is where the cydoMeta bug triggers.
  await expect(assistantText(page, "system-msg-confirm-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // After the agent has responded, the user message must still render as a
  // system-user-message with a label and the original text.
  const userMsg = page
    .locator(".message.user-message.system-user-message")
    .first();
  await expect(userMsg).toBeVisible();

  await expect(userMsg.locator(".system-user-header")).toHaveText(/\S/);

  const body = userMsg.locator(".system-user-body, .user-text");
  await expect(body.first()).toContainText(messageText);
});

// Codex excluded: the original generic UI case was explicitly scheduled on
// the original default lane (3bacbe9b).
test("session-start system message stays collapsed after reload", { tag: "@no-codex" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);
  const messageText = 'Please reply with "session-start-replay"';
  await sendMessage(page, messageText);
  await expect(assistantText(page, "session-start-replay")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await page.reload();
  await expect(
    page.locator(".system-user-message", { hasText: "Session start:" }).first(),
  ).toBeVisible();
});

// Codex excluded: the original generic UI case was explicitly scheduled on
// the original default lane (3bacbe9b).
test("task prompt system message keeps task type label after reload", { tag: "@no-codex" }, async ({
  page,
  agentType,
}) => {
  const taskCreatedEvents: Array<Pick<TaskCreatedMessage, "tid"> & Partial<Pick<TaskCreatedMessage, "relation_type">>> = [];

  const returnFocusSources = new Set<number>();

  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (data.type === "task_created") {
          taskCreatedEvents.push({
            tid: data.tid,
            relation_type: data.relation_type,
          });
        } else if (data.type === "focus_hint" && data.to_tid === 1) {
          returnFocusSources.add(data.from_tid);
        }
      } catch {
        /* ignore non-JSON frames */
      }
    });
  });

  await enterSession(page);
  await sendMessage(page, 'call task research reply with "task-prompt-replay"');

  let childTid: number | null = null;
  await expect(async () => {
    childTid =
      taskCreatedEvents.find((event) => event.relation_type === "subtask")?.tid ??
      null;
    expect(childTid).not.toBeNull();
  }).toPass();

  // Wait for batch delivery so its return hint cannot undo the child click.
  await expect.poll(() => returnFocusSources.has(childTid!)).toBe(true);
  await expect(page.locator('.sidebar-item[data-tid="1"]')).toHaveClass(
    /\bactive\b/,
  );

  // The parent's reply to the batch result renders after the return hint,
  // even if the parent was still selected before the launch hint applied.
  // agy also replied to Task's immediate return.
  await expect(assistantText(page, /^Done\.$/)).toHaveCount(
    waitsForCydoCalls(agentType) ? 1 : 2,
  );

  await page.locator(`.sidebar-item[data-tid="${childTid}"]`).waitFor({
    state: "visible",
  });
  await page.locator(`.sidebar-item[data-tid="${childTid}"]`).click();
  await expect(
    page.locator(`.sidebar-item[data-tid="${childTid}"].active`),
  ).toBeVisible();
  await expect(
    page.locator('[style*="display: contents"] .message-list .system-user-message', {
      hasText: "Task prompt: research",
    }),
  ).toBeVisible();

  await page.reload();
  await page.locator(`.sidebar-item[data-tid="${childTid}"]`).click();
  await expect(
    page.locator(`.sidebar-item[data-tid="${childTid}"].active`),
  ).toBeVisible();
  await expect(
    page.locator('[style*="display: contents"] .message-list .system-user-message', {
      hasText: "Task prompt: research",
    }),
  ).toBeVisible();
});
