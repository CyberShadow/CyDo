import { readFileSync, readdirSync } from "node:fs";
import { dirname } from "node:path";
import type { TaskUpdatedMessage } from "../../web/src/protocol";
import { liveEventPatches } from "../lib/history-wire";
import {
  test,
  expect,
  enterSession,
  openUndoMenu,
  chooseUndo,
  sendMessage,
  endSession,
  responseTimeout,
  type Page,
  assistantText,
  currentTaskTid,
  taskPane,
  historyPathForTask,
  readHistoryFile,
} from "./fixtures";

const userEventText = (event: any): string =>
  typeof event?.text === "string"
    ? event.text
    : Array.isArray(event?.content)
      ? event.content
          .filter((block: any) => block?.type === "text")
          .map((block: any) => block.text)
          .join("")
      : "";

async function openUndoMenuForTurn(page: Page, turnText: string) {
  const userMsg = page
    .locator(".message-wrapper", {
      has: page.locator(
        ".message.user-message:not(.pending):not(.meta-message)",
        {
          hasText: turnText,
        },
      ),
    })
    .last();
  await openUndoMenu(userMsg);
}

async function readUndoRemovalCount(page: Page): Promise<number> {
  const countText =
    (await page.locator(".undo-menu-count").textContent()) ?? "";
  const match = countText.match(/(\d+)/);
  expect(
    match,
    `Could not parse undo count from: "${countText}"`,
  ).not.toBeNull();
  return Number(match![1]);
}

function uniqueNormalized(texts: string[]) {
  return Array.from(
    new Set(texts.map((text) => text.replace(/\s+/g, " ").trim())),
  );
}

async function readVisibleTurnTexts(page: Page) {
  const userTexts = uniqueNormalized(
    await page
      .locator(".message.user-message:visible:not(.pending):not(.meta-message)")
      .allTextContents(),
  );
  const assistantTexts = uniqueNormalized(
    await page
      .locator('[data-testid="assistant-text"]:visible')
      .allTextContents(),
  );
  return { userTexts, assistantTexts };
}

function userPrompt(turn: string) {
  return `Please reply with "${turn}"`;
}

async function assertTurnPresence(
  page: Page,
  turns: string[],
  visible: boolean,
) {
  const { userTexts, assistantTexts } = await readVisibleTurnTexts(page);
  for (const turn of turns) {
    const userFound = userTexts.some(
      (text) => text.includes(userPrompt(turn)) || text.includes(turn),
    );
    const assistantFound = assistantTexts.includes(turn);
    if (visible) {
      expect(
        userFound,
        `Expected visible user turn for ${turn}. Saw: ${userTexts.join(" | ")}`,
      ).toBe(true);
      expect(
        assistantFound,
        `Expected visible assistant turn for ${turn}. Saw: ${assistantTexts.join(" | ")}`,
      ).toBe(true);
    } else {
      expect(
        userFound,
        `Unexpected visible user turn for ${turn}. Saw: ${userTexts.join(" | ")}`,
      ).toBe(false);
      expect(
        assistantFound,
        `Unexpected visible assistant turn for ${turn}. Saw: ${assistantTexts.join(" | ")}`,
      ).toBe(false);
    }
  }
}

// Claude-only: exercises the Claude CLI's in-process rewind protocol and its
// message UUID anchors.
test(
  "claude live idle undo latest turn avoids UUID truncation alert",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    const frames: any[] = [];
    page.on("websocket", (ws) => {
      ws.on("framereceived", (event) => {
        try {
          frames.push(JSON.parse(event.payload.toString()));
        } catch {}
      });
    });
    const taskUpdates = () =>
      frames.filter(
        (frame): frame is TaskUpdatedMessage => frame.type === "task_updated",
      );
    await enterSession(page);

    await sendMessage(page, 'Please reply with "alert-one"');
    await expect(assistantText(page, "alert-one")).toBeVisible({ timeout });

    await sendMessage(page, 'Please reply with "alert-two"');
    await expect(assistantText(page, "alert-two")).toBeVisible({ timeout });

    await openUndoMenuForTurn(page, "alert-two");

    // The idle live session is offered the in-process rewind.
    await expect
      .poll(
        () =>
          frames.findLast((frame) => frame?.type === "history_operations")
            ?.history_operations?.undo?.user,
      )
      .toBe("claude_native");
    const tid = currentTaskTid(page);
    const historyPath = historyPathForTask(tid);
    const sessionFiles = () =>
      readdirSync(dirname(historyPath))
        .filter((name) => name.endsWith(".jsonl"))
        .sort();
    const filesBeforeUndo = sessionFiles();
    const updatesBeforeUndo = taskUpdates().length;
    const framesBeforeUndo = frames.length;
    await chooseUndo(page, "Undo conversation");

    const input = page.locator(".input-textarea:visible").first();
    await expect(input).toBeEnabled();
    await expect(async () => {
      await assertTurnPresence(page, ["alert-one"], true);
      await assertTurnPresence(page, ["alert-two"], false);
    }).toPass();
    // Rewound in-process: the Claude process was never stopped.
    expect(
      frames
        .slice(framesBeforeUndo)
        .filter(
          (frame) =>
            frame?.type === "task_updated" &&
            frame.task?.tid === tid &&
            !frame.task.alive,
        ),
    ).toHaveLength(0);

    await expect(
      page.locator(".command-error-dialog", {
        hasText: "UUID not found for truncation",
      }),
    ).toHaveCount(0);

    await expect(input).toHaveValue('Please reply with "alert-two"');

    const findView = () =>
      taskUpdates()
        .slice(updatesBeforeUndo)
        .find(
          ({ task }) =>
            task.parent_tid === tid &&
            task.relation_type === "undo-backup" &&
            task.resource_kind === "claude_pre_undo",
        )?.task;
    await expect.poll(() => findView()?.tid, { timeout }).toBeDefined();
    const view = findView()!;

    // Match the view to the marker and the abandoned turn in the raw journal.
    type MessageContent = string | { type: string; text?: string }[];
    const textOf = (content: MessageContent) =>
      typeof content === "string"
        ? content
        : content
            .filter((block) => block.type === "text")
            .map((block) => block.text)
            .join("");
    type JournalRow =
      | {
          type: "user" | "assistant";
          uuid: string;
          message: { content: MessageContent };
        }
      | {
          type: "last-prompt";
          rewound?: boolean;
          cutUuid?: string;
          leafUuid?: string | null;
        }
      | { type: "other" };
    const rows: JournalRow[] = readHistoryFile(historyPath)
      .trimEnd()
      .split("\n")
      .map((line) => JSON.parse(line));
    const abandonedUser = rows.find(
      (row) =>
        row.type === "user" &&
        textOf(row.message.content) === userPrompt("alert-two"),
    );
    const abandonedAssistant = rows.find(
      (row) =>
        row.type === "assistant" && textOf(row.message.content) === "alert-two",
    );
    expect(abandonedUser).toMatchObject({ uuid: view.resource_id });
    expect(abandonedAssistant).toBeDefined();
    const marker = rows.find(
      (row) => row.type === "last-prompt" && row.rewound === true,
    );
    expect(view.resource_id).toBeTruthy();
    expect(marker).toMatchObject({
      type: "last-prompt",
      rewound: true,
      cutUuid: view.resource_id,
      leafUuid: expect.any(String),
    });

    await input.fill("");
    await sendMessage(page, 'Please reply with "alert-three"');
    await expect(assistantText(page, "alert-three")).toBeVisible({ timeout });
    await page.reload();
    await expect(assistantText(page, "alert-three")).toBeVisible({ timeout });
    await expect(async () => {
      await assertTurnPresence(page, ["alert-one", "alert-three"], true);
      await assertTurnPresence(page, ["alert-two"], false);
    }).toPass();

    await page.locator(`.sidebar-item[data-tid="${view.tid}"]`).click();
    await expect(page).toHaveURL(new RegExp(`/task/${view.tid}$`));
    await expect(assistantText(page, "alert-two")).toBeVisible({ timeout });
    await assertTurnPresence(page, ["alert-one", "alert-two"], true);
    await assertTurnPresence(page, ["alert-three"], false);
    expect(sessionFiles()).toEqual(filesBeforeUndo);

    const boundary = taskPane(page, view.tid).locator(".message-wrapper", {
      has: assistantText(page, /^alert-two$/),
    });
    await boundary.hover();
    await boundary.locator(".fork-btn").click();
    await expect.poll(() => currentTaskTid(page)).not.toBe(view.tid);
    expect(currentTaskTid(page)).not.toBe(tid);
    await expect(assistantText(page, "alert-two")).toBeVisible({ timeout });

    const capturePath = process.env.MOCK_ANTHROPIC_CAPTURE;
    if (!capturePath) throw new Error("MOCK_ANTHROPIC_CAPTURE is unset");
    const forkPrompt = userPrompt("alert-fork");
    await page.locator(".btn-banner-resume:visible").click();
    await sendMessage(page, forkPrompt);
    await expect(assistantText(page, "alert-fork")).toBeVisible({ timeout });

    type CapturedRequest = {
      stream: boolean;
      userText: string;
      messages: { role: string; content: MessageContent }[];
    };
    const requests: CapturedRequest[] = readFileSync(capturePath, "utf8")
      .trimEnd()
      .split("\n")
      .map((line) => JSON.parse(line));
    const request = requests.findLast(
      (entry) => entry.stream && entry.userText === forkPrompt,
    );
    expect(request).toBeDefined();
    const messages = request!.messages.map(({ role, content }) => ({
      role,
      text: textOf(content),
    }));
    expect(messages).toEqual(
      expect.arrayContaining(
        ["alert-one", "alert-two"].flatMap((turn) => [
          { role: "user", text: expect.stringContaining(userPrompt(turn)) },
          { role: "assistant", text: turn },
        ]),
      ),
    );
    expect(messages).not.toContainEqual({
      role: "user",
      text: expect.stringContaining(userPrompt("alert-three")),
    });
    expect(messages).not.toContainEqual({
      role: "assistant",
      text: "alert-three",
    });
  },
);

// Claude only: checks the Claude native live-idle undo and prompt
// restoration (e172227e).
test(
  "claude live idle undo restores user message text into the textarea",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const prompt = 'Please reply with "reply-one"';
    const timeout = responseTimeout(agentType);
    const frames: any[] = [];
    page.on("websocket", (ws) => {
      ws.on("framereceived", (event) => {
        try {
          frames.push(JSON.parse(event.payload.toString()));
        } catch {}
      });
    });
    await enterSession(page);
    await sendMessage(page, prompt);
    await expect(assistantText(page, "reply-one")).toBeVisible({ timeout });

    await expect(() => {
      const originals = frames.filter(
        (frame) =>
          frame?.event?.type === "item/started" &&
          frame?.event?.item_type === "user_message" &&
          !frame?.event?.pending &&
          !frame?.event?.is_meta &&
          userEventText(frame.event).includes(prompt),
      );
      expect(originals).toHaveLength(1);
      const seq = originals[0].seq;
      expect(typeof seq).toBe("number");
      const canonicalUserFrames = liveEventPatches(frames).filter(
        ({ patch, target }) =>
          target === originals[0] &&
          patch.base === seq &&
          patch.event.boundary?.kind === "user" &&
          typeof patch.event.boundary.anchor === "string" &&
          patch.event.boundary.anchor.length > 0,
      );
      expect(canonicalUserFrames).toHaveLength(1);
      expect(
        frames.some(
          (frame) =>
            frame?.type === "history_operations" &&
            frame?.history_operations?.undo?.user === "jsonl",
        ),
      ).toBe(true);
    }).toPass({ timeout });

    const input = page.locator(".input-textarea:visible").first();
    await expect(input).toBeEnabled();

    await openUndoMenuForTurn(page, "reply-one");
    await chooseUndo(page, "Undo conversation");

    await expect(input).toBeEnabled();
    await expect(async () => {
      await assertTurnPresence(page, ["reply-one"], false);
    }).toPass();

    await expect(input).toHaveValue(prompt);
  },
);

// Claude only: checks Claude visible-turn anchors across live and replayed
// history (3d472691).
test(
  "claude undo preview targets the same turn before and after reload",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const turns = [
      "reload-one",
      "reload-two",
      "reload-three",
      "reload-four",
      "reload-five",
    ];
    const timeout = responseTimeout(agentType);

    await enterSession(page);
    for (const turn of turns) {
      await sendMessage(page, `Please reply with "${turn}"`);
      await expect(assistantText(page, turn)).toBeVisible({ timeout });
    }

    await expect(page.locator(".input-textarea:visible").first()).toBeEnabled();

    await openUndoMenuForTurn(page, "reload-three");
    await page.keyboard.press("Escape");
    await expect(page.locator(".undo-menu")).not.toBeVisible();

    await endSession(page);
    await expect(
      page.locator(".message.user-message:not(.pending):not(.meta-message)", {
        hasText: "reload-three",
      }),
    ).toBeVisible();

    await openUndoMenuForTurn(page, "reload-three");
    await chooseUndo(page, "Undo conversation");
    await expect(page.locator(".input-textarea:visible").first()).toBeEnabled();
    await expect(page.locator(".input-textarea:visible").first()).toHaveValue(
      /Please reply with "reload-three"/,
    );
    await expect(async () => {
      const { userTexts, assistantTexts } = await readVisibleTurnTexts(page);
      const survivingUserTurns = turns.filter((turn) =>
        userTexts.some(
          (text) => text.includes(userPrompt(turn)) || text.includes(turn),
        ),
      );
      const survivingAssistantTurns = turns.filter((turn) =>
        assistantTexts.includes(turn),
      );
      expect(survivingUserTurns).toHaveLength(2);
      expect(survivingAssistantTurns).toHaveLength(2);
      await assertTurnPresence(page, ["reload-one", "reload-two"], true);
      await assertTurnPresence(
        page,
        ["reload-three", "reload-four", "reload-five"],
        false,
      );
    }).toPass();
  },
);

// Claude-only: exercises the Claude CLI's in-process rewind protocol and its
// message UUID anchors.
test(
  "claude undo protocol keeps reload barrier and stable seq assignments",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const frames: any[] = [];
    page.on("websocket", (ws) => {
      ws.on("framereceived", (event) => {
        try {
          frames.push(JSON.parse(event.payload.toString()));
        } catch {
          // ignore non-JSON frames
        }
      });
    });

    const turns = [
      "proto-one",
      "proto-two",
      "proto-three",
      "proto-four",
      "proto-five",
    ];
    const timeout = responseTimeout(agentType);

    await enterSession(page);

    for (const turn of turns) {
      await sendMessage(page, `Please reply with "${turn}"`);
      await expect(assistantText(page, turn)).toBeVisible({ timeout });
    }

    await openUndoMenuForTurn(page, "proto-three");
    const expectedRemoved = await readUndoRemovalCount(page);
    await chooseUndo(page, "Undo conversation");
    await expect(page.locator(".input-textarea:visible").first()).toBeEnabled();

    await expect(async () => {
      const undoIdx = frames.findIndex(
        (msg) =>
          msg?.type === "undo_preview" &&
          msg?.messages_removed === expectedRemoved,
      );
      expect(undoIdx).toBeGreaterThanOrEqual(0);

      const reloadIdx = frames.findIndex(
        (msg, idx) => idx > undoIdx && msg?.type === "task_reload",
      );
      expect(reloadIdx).toBeGreaterThan(undoIdx);

      const stateIdx = frames.findIndex(
        (msg, idx) =>
          idx > reloadIdx &&
          msg?.type === "task_state" &&
          msg?.history_operations?.fork?.user === "jsonl",
      );
      expect(stateIdx).toBeGreaterThan(reloadIdx);

      const historyEndIdx = frames.findIndex(
        (msg, idx) => idx > reloadIdx && msg?.type === "task_history_end",
      );
      expect(historyEndIdx).toBeGreaterThan(reloadIdx);
      expect(stateIdx).toBe(historyEndIdx - 1);
      expect(typeof frames[stateIdx - 1]?.seq).toBe("number");
    }).toPass();

    const seqToAnchor = new Map<number, string>();
    const conflicts: string[] = [];
    const anchoredPatches = liveEventPatches(frames).flatMap(
      ({ patch, target }) => {
        const boundary = patch.event.boundary;
        return boundary ? [{ patch, target, boundary }] : [];
      },
    );
    expect(anchoredPatches.length).toBeGreaterThan(0);
    for (const { patch, target, boundary } of anchoredPatches) {
      expect(typeof boundary.anchor).toBe("string");
      expect(target).toBeDefined();
      expect(patch.base).toBeLessThan(patch.seq);
      const prev = seqToAnchor.get(patch.base);
      if (prev && prev !== boundary.anchor) {
        conflicts.push(`seq ${patch.base}: ${prev} -> ${boundary.anchor}`);
      } else {
        seqToAnchor.set(patch.base, boundary.anchor);
      }
    }
    expect(
      conflicts,
      `Unexpected boundary patch conflicts: ${conflicts.join(", ")}`,
    ).toEqual([]);
    for (const anchor of seqToAnchor.values()) {
      expect(anchor).not.toEqual("");
    }
  },
);

// Codex does not support assistant-boundary undo (40647c8e).
// Pi and agy do not support conversation undo.
// Follow-ups are sent as soon as reply text appears. OpenCode can deliver
// both prompts in one execution, leaving the follow-up without an undo boundary.
test(
  "non-Codex live idle undo removes selected user or assistant history",
  { tag: ["@no-codex", "@no-pi", "@no-agy", "@no-opencode"] },
  async ({ page, agentType }) => {
    const backups: number[] = [];
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        const backup =
          frame.type === "task_created"
            ? frame
            : frame.type === "task_updated" &&
                frame.task.resource_kind === "claude_pre_undo"
              ? frame.task
              : undefined;
        if (
          backup?.relation_type === "undo-backup" &&
          !backups.includes(backup.tid)
        )
          backups.push(backup.tid);
      });
    });

    const turns = [
      "live-one",
      "live-two",
      "live-three",
      "live-four",
      "live-five",
    ];
    const timeout = responseTimeout(agentType);
    await enterSession(page);
    for (const turn of turns) {
      await sendMessage(page, `Please reply with "${turn}"`);
      await expect(assistantText(page, turn)).toBeVisible({ timeout });
    }

    const input = page.locator(".input-textarea:visible").first();
    await expect(input).toBeEnabled();
    await openUndoMenuForTurn(page, "live-three");
    await chooseUndo(page, "Undo conversation");
    await expect(input).toBeEnabled();
    await expect(async () => {
      const { userTexts, assistantTexts } = await readVisibleTurnTexts(page);
      const survivingUserTurns = turns.filter((turn) =>
        userTexts.some(
          (text) => text.includes(userPrompt(turn)) || text.includes(turn),
        ),
      );
      const survivingAssistantTurns = turns.filter((turn) =>
        assistantTexts.includes(turn),
      );
      expect(survivingUserTurns).toHaveLength(2);
      expect(survivingAssistantTurns).toHaveLength(2);
      await assertTurnPresence(page, ["live-one", "live-two"], true);
      await assertTurnPresence(
        page,
        ["live-three", "live-four", "live-five"],
        false,
      );
    }).toPass();

    await expect(input).toHaveValue(
      'Please reply with "live-three"\n\nPlease reply with "live-four"\n\nPlease reply with "live-five"',
    );

    await sendMessage(page, 'Please reply with "live-six"');
    await expect(assistantText(page, "live-six")).toBeVisible({ timeout });

    await enterSession(page);
    await sendMessage(page, 'Please reply with "assistant-undo-prefix"');
    await expect(assistantText(page, "assistant-undo-prefix")).toBeVisible({
      timeout,
    });
    await sendMessage(page, 'Please reply with "assistant-undo-selected"');
    await expect(assistantText(page, "assistant-undo-selected")).toBeVisible({
      timeout,
    });
    await sendMessage(page, 'Please reply with "assistant-undo-later"');
    await expect(assistantText(page, "assistant-undo-later")).toBeVisible({
      timeout,
    });
    const selectedAssistant = page
      .locator(".message-wrapper", {
        has: page.locator(".assistant-message", {
          hasText: "assistant-undo-selected",
        }),
      })
      .last();
    const menu = await openUndoMenu(selectedAssistant);
    await expect(menu).toContainText("Remove this response and later history?");
    await expect(menu).toContainText("The preceding prompt will remain.");
    await chooseUndo(page, "Undo conversation");
    await expect(async () => {
      await assertTurnPresence(page, ["assistant-undo-prefix"], true);
      await expect(
        page.locator(
          ".message.user-message:visible:not(.pending):not(.meta-message)",
          { hasText: "assistant-undo-selected" },
        ),
      ).toBeVisible();
      await expect(assistantText(page, "assistant-undo-selected")).toHaveCount(
        0,
      );
      await assertTurnPresence(page, ["assistant-undo-later"], false);
    }).toPass();
    if (agentType === "copilot") {
      await expect(page.locator(".input-textarea:visible")).toHaveValue(
        'Please reply with "assistant-undo-later"',
      );
      const marker = Buffer.from("assistant-undo-selected").toString("base64");
      await sendMessage(page, [
        `check context contains user ${marker}`,
        `check context omits assistant ${marker}`,
      ].join("\n"));
      await expect(assistantText(page, "context-check-passed")).toBeVisible({
        timeout,
      });
    }
    await sendMessage(page, 'Please reply with "assistant-undo-follow-up"');
    await expect(assistantText(page, "assistant-undo-follow-up")).toBeVisible({
      timeout,
    });

    // Copilot truncates an idle owner in place. Claude keeps its backups.
    if (agentType === "copilot") {
      expect(backups).toHaveLength(0);
      return;
    }
    await expect.poll(() => backups.length).toBe(2);
    await page.locator(`.sidebar-item[data-tid="${backups[1]}"]`).click();
    for (const turn of [
      "assistant-undo-prefix",
      "assistant-undo-selected",
      "assistant-undo-later",
    ]) {
      await expect(assistantText(page, turn)).toBeVisible();
    }
  },
);
