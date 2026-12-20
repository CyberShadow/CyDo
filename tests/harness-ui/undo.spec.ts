import type { TaskCreatedMessage } from "../../web/src/protocol";
import { readFileSync } from "node:fs";
import type { TaskUpdatedMessage } from "../../web/src/protocol";
import {
  test,
  expect,
  enterSession,
  openUndoMenu,
  chooseUndo,
  expectReturnedPrompts,
  sendMessage,
  killSession,
  endSession,
  assistantText,
  currentTaskTid,
  historyPathForTask,
} from "./fixtures";
import { readBackendLog } from "../lib/backend";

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
// OpenCode does not support conversation undo.
test(
  "undo moves user message text to input box",
  { tag: ["@no-pi", "@no-agy", "@no-opencode"] },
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
      await page.locator(`.sidebar-item[data-tid="${tid}"]`).click();
    }

    const contextProbe = [
      ["contains", "user", "reply-one"],
      ["contains", "user", "reply-two"],
      ["omits", "assistant", "reply-three"],
      ["omits", "assistant", "reply-four"],
      ["omits", "assistant", "reply-five"],
    ]
      .map(
        ([operation, role, marker]) =>
          `check context ${operation} ${role} ${Buffer.from(marker).toString("base64")}`,
      )
      .join("\n");
    await sendMessage(page, contextProbe);
    await expect(assistantText(page, "context-check-passed")).toBeVisible();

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
    await expectReturnedPrompts(page, [
      'Please reply with "first-undo-removed"',
      'Please reply with "second-undo-removed"',
    ]);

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

// Codex does not support undo at an assistant boundary (15d7792c).
// Pi does not support conversation undo.
// Pi and agy do not support conversation undo.
// OpenCode does not support conversation undo.
test(
  "offline assistant undo retains its prompt",
  { tag: ["@no-codex", "@no-pi", "@no-agy", "@no-opencode"] },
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

test.describe("Copilot busy undo", () => {
  const backendLog = "/tmp/cydo-copilot-busy-undo.log";
  test.use({ backendLog });

  // Copilot only: its SDK emits an aborted turn end before any assistant message.
  test("stops before backing up", { tag: "@copilot-only" }, async ({ page }) => {
    const backups: number[] = [];
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "task_created" && frame.relation_type === "undo-backup")
          backups.push(frame.tid);
      });
    });
    const user = (marker: string) =>
      page.locator(".message.user-message:visible:not(.pending)", {
        hasText: marker,
      });
    await enterSession(page);
    await sendMessage(page, 'Please reply with "keep-busy-owner"');
    await expect(assistantText(page, "keep-busy-owner")).toBeVisible();
    await sendMessage(page, 'Please reply with "cut-busy-owner"');
    await expect(assistantText(page, "cut-busy-owner")).toBeVisible();
    const tid = currentTaskTid(page);
    await sendMessage(page, "stall session");
    await expect(user("stall session")).toBeVisible();

    const target = page.locator(".message-wrapper:visible", {
      has: user("cut-busy-owner"),
    });
    const menu = await openUndoMenu(target);
    await expect(target.locator(".fork-btn")).toHaveCount(0);
    await expect(menu.getByRole("menuitem", { name: "Undo conversation", exact: true })).toBeEnabled();
    await chooseUndo(page, "Undo conversation");
    await expect(assistantText(page, "keep-busy-owner")).toBeVisible();
    await expect(assistantText(page, "cut-busy-owner")).toHaveCount(0);
    await expectReturnedPrompts(page, [
      'Please reply with "cut-busy-owner"',
      "stall session",
    ]);
    await expect.poll(() => backups.length).toBe(1);
    await page.locator(`.sidebar-item[data-tid="${backups[0]}"]`).click();
    await expect(assistantText(page, "cut-busy-owner")).toBeVisible();
    await expect(user("stall session")).toHaveCount(1);

    await page.locator(`.sidebar-item[data-tid="${tid}"]`).click();
    const probe = (operation: string, role: string, marker: string) =>
      `check context ${operation} ${role} ${Buffer.from(marker).toString("base64")}`;
    await sendMessage(page, [
      probe("contains", "user", "keep-busy-owner"),
      probe("omits", "assistant", "cut-busy-owner"),
      probe("omits", "user", "stall session"),
    ].join("\n"));
    await expect(assistantText(page, /^context-check-passed$/)).toBeVisible();
    await expect
      .poll(() => /\[copilot\] > .*"method":"sessions\.fork"/.test(readBackendLog(backendLog)))
      .toBe(true);
    const lines = readBackendLog(backendLog).split("\n");
    // This task launches the first Copilot process, before any title or suggestion session.
    const sourcePid = lines
      .map((line) => /agent process spawned: copilot pid (\d+)$/.exec(line)?.[1])
      .find((pid) => pid !== undefined);
    expect(sourcePid).toBeDefined();
    const exited = lines.findIndex((line) =>
      line.includes(`agent process exited: copilot (pid ${sourcePid},`),
    );
    const requests = lines.flatMap((line, index) => {
      const prefix = "[copilot] > ";
      const offset = line.indexOf(prefix);
      return offset < 0
        ? []
        : [{ index, request: JSON.parse(line.slice(offset + prefix.length)) }];
    });
    const abort = requests.find(({ request }) => request.method === "session.abort");
    const backup = requests.find(
      ({ request }) => request.method === "sessions.fork" &&
        request.params.sessionId === abort?.request.params.sessionId,
    );
    expect(abort).toBeDefined();
    expect(exited).toBeGreaterThan(abort!.index);
    expect(backup).toBeDefined();
    expect(backup!.index).toBeGreaterThan(exited);
  });
});
