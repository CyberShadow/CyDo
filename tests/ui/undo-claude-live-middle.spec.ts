import {
  test,
  expect,
  enterSession,
  openUndoMenu,
  chooseUndo,
  sendMessage,
  killSession,
  responseTimeout,
  type Page,
  assistantText,
  currentTaskTid,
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

// Codex excluded: the generic JSONL undo coverage excludes native Codex
// rollback, tested separately (40647c8e).
test(
  "non-Codex live idle undo removes selected user or assistant history",
  async ({ page, agentType }) => {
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
    await expect(menu).toContainText(
      "Remove this response and later history?",
    );
    await expect(menu).toContainText(
      "The preceding prompt will remain.",
    );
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
    await sendMessage(page, 'Please reply with "assistant-undo-follow-up"');
    await expect(assistantText(page, "assistant-undo-follow-up")).toBeVisible({
      timeout,
    });
  },
);
