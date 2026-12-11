import type { TaskCreatedMessage } from "../../web/src/protocol";
import { readFileSync } from "node:fs";
import type { TaskUpdatedMessage } from "../../web/src/protocol";
import {
  test,
  expect,
  enterSession,
  openUndoMenu,
  chooseUndo,
  sendMessage,
  killSession,
  endSession,
  assistantText,
  currentTaskTid,
  historyPathForTask,
} from "./fixtures";

type AnthropicMessage = {
  role: string;
  content: string | { type: string; text?: string }[];
};

function capturedConversation(prompt: string) {
  const capturePath = process.env.MOCK_ANTHROPIC_CAPTURE;
  if (!capturePath) throw new Error("MOCK_ANTHROPIC_CAPTURE is unset");
  const requests: {
    stream: boolean;
    userText: string;
    messages: AnthropicMessage[];
  }[] = readFileSync(capturePath, "utf8")
    .trimEnd()
    .split("\n")
    .map((line) => JSON.parse(line));
  const request = requests.findLast(
    (entry) => entry.stream && entry.userText === prompt
  );
  expect(request).toBeDefined();
  return request!.messages.map(({ role, content }) => ({
    role,
    text:
      typeof content === "string"
        ? content
        : content
            .filter((block) => block.type === "text")
            .map((block) => block.text)
            .join(""),
  }));
}

function appendedRewindMarker(path: string, before: Buffer) {
  const after = readFileSync(path);
  expect(after.length).toBeGreaterThan(before.length);
  expect(after.subarray(0, before.length).equals(before)).toBe(true);
  const rows: {
    type: string;
    rewound?: boolean;
    explicit?: boolean;
    cutUuid?: string;
    leafUuid?: string | null;
  }[] = after
    .subarray(before.length)
    .toString("utf8")
    .trim()
    .split("\n")
    .map((line) => JSON.parse(line));
  const markers = rows.filter(
    (row) => row.type === "last-prompt" && row.rewound === true
  );
  expect(markers).toHaveLength(1);
  return markers[0];
}

// Pi and agy do not support conversation undo.
test(
  "undo moves user message text to input box",
  { tag: ["@no-pi", "@no-agy"] },
  async ({ page, agentType }) => {
    const taskCreatedEvents: Array<Pick<TaskCreatedMessage, "tid"> & Partial<Pick<TaskCreatedMessage, "parent_tid" | "relation_type">>> = [];
    const taskUpdates: TaskUpdatedMessage[] = [];
    if (agentType === "codex" || agentType === "claude") {
      page.on("websocket", (ws) => {
        ws.on("framereceived", (event) => {
          try {
            const frame = JSON.parse(event.payload.toString());
            if (frame?.type === "task_created") taskCreatedEvents.push(frame);
            if (frame?.type === "task_updated") taskUpdates.push(frame);
          } catch {
            // Ignore non-JSON frames.
          }
        });
      });
    }

    await enterSession(page);

    await sendMessage(page, 'Please reply with "reply-one"');
    await expect(assistantText(page, "reply-one")).toBeVisible();

    await sendMessage(page, 'Please reply with "reply-two"');
    await expect(assistantText(page, "reply-two")).toBeVisible();

    await sendMessage(page, 'Please reply with "reply-three"');
    await expect(assistantText(page, "reply-three")).toBeVisible();

    await sendMessage(page, 'Please reply with "reply-four"');
    await expect(assistantText(page, "reply-four")).toBeVisible();

    await sendMessage(page, 'Please reply with "reply-five"');
    await expect(assistantText(page, "reply-five")).toBeVisible();

    await killSession(page, agentType);
    const tid = currentTaskTid(page);
    const path = agentType === "claude" ? historyPathForTask(tid) : undefined;
    const beforeUndo = path && readFileSync(path);

    const confirmedUser = page.locator(".message.user-message:not(.pending)");
    const replyUser = confirmedUser.filter({
      hasText: /reply-(one|two|three|four|five)/,
    });

    // Before undo: all 5 user messages must be visible (confirmed, not pending)
    for (const marker of [
      "reply-one",
      "reply-two",
      "reply-three",
      "reply-four",
      "reply-five",
    ]) {
      await expect(replyUser.filter({ hasText: marker })).toBeVisible();
    }

    // Undo at message 3
    const thirdUserMsg = page
      .locator(".message-wrapper", {
        has: page.locator(".user-message", { hasText: "reply-three" }),
      })
      .last();
    await openUndoMenu(thirdUserMsg);
    await chooseUndo(page, "Undo conversation");

    // After undo: exactly 2 confirmed user messages remain
    await expect(replyUser).toHaveCount(2);

    // After undo: exactly 2 assistant messages remain (reply-one and reply-two)
    await expect(page.locator(".message.assistant-message")).toHaveCount(2);

    // Messages 1 and 2 are still visible (user + assistant)
    await expect(replyUser.filter({ hasText: "reply-one" })).toBeVisible();
    await expect(replyUser.filter({ hasText: "reply-two" })).toBeVisible();
    await expect(assistantText(page, "reply-one")).toBeVisible();
    await expect(assistantText(page, "reply-two")).toBeVisible();

    // Messages 3, 4, 5 are gone
    for (const marker of ["reply-three", "reply-four", "reply-five"]) {
      await expect(replyUser.filter({ hasText: marker })).not.toBeVisible();
      await expect(assistantText(page, marker)).not.toBeVisible();
    }

    // Input box contains the undone message text
    const input = page.locator(".input-textarea:visible").first();
    await expect(input).toBeVisible();
    await expect(input).toHaveValue(
      'Please reply with "reply-three"\n\nPlease reply with "reply-four"\n\nPlease reply with "reply-five"'
    );

    if (path && beforeUndo) {
      const findView = () =>
        taskUpdates.find(
          ({ task }) =>
            task.parent_tid === tid &&
            task.relation_type === "undo-backup" &&
            task.resource_kind === "claude_pre_undo"
        )?.task;
      await expect.poll(() => findView()?.tid).toBeDefined();
      const view = findView()!;
      expect(appendedRewindMarker(path, beforeUndo)).toMatchObject({
        cutUuid: view.resource_id,
        leafUuid: expect.any(String),
      });

      const prompt = 'Please reply with "reply-after-undo"';
      await sendMessage(page, prompt);
      await expect(assistantText(page, "reply-after-undo")).toBeVisible();
      const messages = capturedConversation(prompt);
      for (const turn of ["reply-one", "reply-two"]) {
        expect(messages).toContainEqual({
          role: "user",
          text: expect.stringContaining(`Please reply with "${turn}"`),
        });
        expect(messages).toContainEqual({ role: "assistant", text: turn });
      }
      for (const turn of ["reply-three", "reply-four", "reply-five"]) {
        expect(messages).not.toContainEqual({
          role: "user",
          text: expect.stringContaining(`Please reply with "${turn}"`),
        });
        expect(messages).not.toContainEqual({ role: "assistant", text: turn });
      }
      const viewItem = page.locator(`.sidebar-item[data-tid="${view.tid}"]`);
      await expect(viewItem).toBeVisible();
      await viewItem.click();
      await expect(assistantText(page, "reply-five")).toBeVisible();
      await expect(assistantText(page, "reply-after-undo")).not.toBeVisible();
    }

    if (agentType === "codex") {
      await expect(async () => {
        expect(
          taskCreatedEvents.find(
            (event) => event.relation_type === "undo-backup"
          )
        ).toBeTruthy();
      }).toPass();

      const backupTid = taskCreatedEvents.find(
        (event) => event.relation_type === "undo-backup"
      )!.tid;
      await page.reload();
      const backup = page.locator(`.sidebar-item[data-tid="${backupTid}"]`);
      await expect(backup).toBeVisible();
      await backup.click();
      await expect(assistantText(page, "reply-five")).toBeVisible();
    }
  }
);

// Claude only: checks the Claude first-message undo after stopping
// (334c2686).
test(
  "a stopped Claude session can undo its first message and continue",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    await enterSession(page);

    await sendMessage(page, 'Please reply with "first-undo-removed"');
    await expect(assistantText(page, "first-undo-removed")).toBeVisible();
    await sendMessage(page, 'Please reply with "second-undo-removed"');
    await expect(assistantText(page, "second-undo-removed")).toBeVisible();

    await killSession(page, agentType);
    const path = historyPathForTask(currentTaskTid(page));
    const beforeUndo = readFileSync(path);

    const first = page
      .locator(".message-wrapper", {
        has: page.locator(".user-message", { hasText: "first-undo-removed" }),
      })
      .last();
    await openUndoMenu(first);
    await chooseUndo(page, "Undo conversation");
    await expect(assistantText(page, "first-undo-removed")).not.toBeVisible();
    await expect(assistantText(page, "second-undo-removed")).not.toBeVisible();
    expect(appendedRewindMarker(path, beforeUndo)).toMatchObject({
      explicit: true,
      leafUuid: null,
    });

    const prompt = 'Please reply with "after-first-undo"';
    await sendMessage(page, prompt);
    await expect(assistantText(page, "after-first-undo")).toBeVisible();
    const messages = capturedConversation(prompt);
    for (const turn of ["first-undo-removed", "second-undo-removed"]) {
      expect(messages).not.toContainEqual({
        role: "user",
        text: expect.stringContaining(`Please reply with "${turn}"`),
      });
      expect(messages).not.toContainEqual({ role: "assistant", text: turn });
    }
  }
);

// Codex excluded: checks the non-Codex JSONL undo path rather than Codex
// native rollback (15d7792c).
// Pi and agy do not support conversation undo.
test(
  "offline assistant undo retains its prompt",
  { tag: ["@no-codex", "@no-pi", "@no-agy"] },
  async ({ page }) => {
    const prompt = "ASSISTANT_UNDO_PROMPT";
    const selected = "ASSISTANT_UNDO_SELECTED";
    const later = "ASSISTANT_UNDO_LATER";

    await enterSession(page);
    await sendMessage(page, `Reply exactly with ${selected}. ${prompt}`);
    await expect(assistantText(page, selected)).toBeVisible();
    await sendMessage(page, `Reply exactly with ${later}`);
    await expect(assistantText(page, later)).toBeVisible();

    let assistant = page
      .locator(".message-wrapper", {
        has: page.locator(".assistant-message", { hasText: selected }),
      })
      .last();
    const liveMenu = await openUndoMenu(assistant);
    // Assistant boundaries never carry a file checkpoint, even during live
    // JSONL reconciliation.
    await expect(
      liveMenu.getByRole("menuitem", { name: "Undo files only", exact: true })
    ).toHaveCount(0);
    await page.keyboard.press("Escape");

    await endSession(page);
    await page.reload();
    await expect(assistantText(page, selected)).toBeVisible();
    assistant = page
      .locator(".message-wrapper", {
        has: page.locator(".assistant-message", { hasText: selected }),
      })
      .last();
    const endedMenu = await openUndoMenu(assistant);
    await expect(
      endedMenu.getByRole("menuitem", { name: "Undo files only", exact: true })
    ).toHaveCount(0);
    await expect(endedMenu).toContainText(
      "Remove this response and later history?"
    );
    await expect(endedMenu).toContainText("The preceding prompt will remain.");
    await chooseUndo(page, "Undo conversation");

    await expect(assistantText(page, selected)).toHaveCount(0);
    await expect(assistantText(page, later)).toHaveCount(0);
    await expect(
      page.locator(".message.user-message:not(.pending)", { hasText: prompt })
    ).toBeVisible();
  }
);
