import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { conversationOverviewView, taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";

harnessTest(
  "round-trips structured AskUserQuestion answers",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call askuserquestion-multi Which regions?",
    );
    await client.waitFor(
      "pending AskUserQuestion",
      () => client.tasks.get(tid)?.pendingAskUser ?? undefined,
    );

    const selectedOptions = ["East, Central", 'Quote "this". Done'];
    const customText = 'Exclude the old "West". Then: TAILMARKER\n\n- first\n- second';
    const comment = 'Remember the "East" office. COMMENTMARKER';
    client.answerAskUserQuestion(
      tid,
      [{ selectedOptions, customText }],
      comment,
    );
    await client.waitFor("AskUserQuestion result", () =>
      client
        .toolBlocks(tid, "cydo:AskUserQuestion")
        .find((block) => block.result),
    );

    const view = taskView(client, tid);
    const expectAnswers = async () => {
      await expect(view.locator(".ask-option-selected")).toHaveCount(2);
      for (const [selector, texts] of [
        [".ask-option-selected .ask-option-label", selectedOptions],
        [".ask-answer-option", selectedOptions],
      ] as const) {
        const matches = view.locator(selector);
        await expect(matches).toHaveCount(texts.length);
        for (const [index, text] of texts.entries())
          await expect(matches.nth(index)).toHaveText(text);
      }
      await expect(view.locator(".ask-answer li")).toHaveCount(0);
      assert.equal(
        await view
          .locator(".ask-answer:not(.ask-comment) .user-text")
          .textContent(),
        customText,
      );
      assert.equal(
        await view.locator(".ask-comment .user-text").textContent(),
        comment,
      );
    };
    await expectAnswers();
    await client.waitForTurnIdle(tid, 540_000);

    const passed = view.locator('[data-testid="assistant-text"]', {
      hasText: "context-check-passed",
    });
    for (const [index, needle] of [
      "ask_user_question_answers",
      "TAILMARKER",
      "COMMENTMARKER",
    ].entries()) {
      client.sendMessage(
        tid,
        `check context contains ${Buffer.from(needle).toString("base64")}`,
      );
      await expect(passed).toHaveCount(index + 1);
      await client.waitForTurnIdle(tid, 540_000);
    }

    client.disconnect();
    await client.reconnect();
    await client.reloadHistory(tid);
    await expectAnswers();
  },
);

const draft = {
  answers: [
    {
      selectedOptions: ["East, Central"],
      other: true,
      customText: "Include remote offices",
    },
  ],
  comment: "Draft notes",
};

async function expectDraftView(client: HarnessClient, tid: number) {
  const view = taskView(client, tid);
  await expect(
    view.locator(".ask-option-btn.selected .ask-option-label"),
  ).toHaveText(draft.answers[0]!.selectedOptions[0]!);
  await expect(view.locator(".ask-option-btn.other.selected")).toBeVisible();
  await expect(view.locator(".ask-custom-input")).toHaveText(
    draft.answers[0]!.customText,
  );
  await expect(view.locator(".ask-comment-input")).toHaveText(draft.comment);
}

harnessTest(
  "mirrors an in-progress AskUserQuestion answer to another client",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call askuserquestion-multi Which regions?",
    );
    await client.waitFor(
      "pending AskUserQuestion",
      () => client.tasks.get(tid)?.pendingAskUser ?? undefined,
    );

    const subscriber = new HarnessClient();
    try {
      await subscriber.waitForTaskList();
      await subscriber.reloadHistory(tid);
      const pending = await subscriber.waitFor(
        "subscribed AskUserQuestion",
        () => subscriber.tasks.get(tid)?.pendingAskUser ?? undefined,
      );
      assert.deepEqual(pending.draft, {
        answers: [{ selectedOptions: [], other: false, customText: "" }],
        comment: "",
      });

      client.setAskUserDraft(tid, draft);
      await subscriber.waitFor(
        "mirrored AskUserQuestion draft",
        () =>
          subscriber.tasks.get(tid)?.pendingAskUser?.draft.comment ===
          draft.comment,
      );
      assert.deepEqual(subscriber.tasks.get(tid)?.pendingAskUser?.draft, draft);
      await expectDraftView(subscriber, tid);

      client.answerAskUserQuestion(tid, [
        {
          selectedOptions: draft.answers[0]!.selectedOptions,
          customText: draft.answers[0]!.customText,
        },
      ]);
      await subscriber.waitFor(
        "resolved AskUserQuestion",
        () => subscriber.tasks.get(tid)?.pendingAskUser === null,
      );
    } finally {
      subscriber.close();
    }
  },
);

harnessTest(
  "restores an in-progress AskUserQuestion answer after reconnect",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call askuserquestion-multi Which regions?",
    );
    const pending = await client.waitFor(
      "pending AskUserQuestion",
      () => client.tasks.get(tid)?.pendingAskUser ?? undefined,
    );

    client.setAskUserDraft(tid, draft);
    // Wait for a history request on the same socket before closing it. The
    // server processes the preceding draft request before completing replay.
    await client.reloadHistory(tid);
    client.disconnect();
    await client.reconnect();
    await client.reloadHistory(tid);

    const restored = await client.waitFor(
      "restored AskUserQuestion",
      () => client.tasks.get(tid)?.pendingAskUser ?? undefined,
    );
    assert.equal(restored.toolUseId, pending.toolUseId);
    assert.deepEqual(restored.draft, draft);
    await expectDraftView(client, tid);

    client.answerAskUserQuestion(tid, [
      {
        selectedOptions: restored.draft.answers[0]!.selectedOptions,
        customText: restored.draft.answers[0]!.customText,
      },
    ]);
    const result = await client.waitFor(
      "AskUserQuestion result",
      () =>
        client
          .toolBlocks(tid, "cydo:AskUserQuestion")
          .find((block) => block.result)?.result,
    );
    assert.ok(!result.isError);
  },
);

// All test agents support the CyDo MCP AskUserQuestion tool.
harnessTest(
  "shows AskUserQuestion and its answer in the conversation overview",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call askuserquestion-overview",
    );
    await client.waitFor(
      "pending AskUserQuestion with its tool call",
      () =>
        client.tasks.get(tid)?.pendingAskUser &&
        client.toolBlocks(tid, "cydo:AskUserQuestion").length > 0,
    );

    const view = conversationOverviewView(client, tid);
    const question = view.locator("li.overview-final").filter({
      has: view.locator(".overview-question"),
    });
    const followingUserRow = view.locator(
      "li.overview-final + li.overview-user",
    );
    await expect(question).toHaveCount(1);
    await expect(question.locator(".overview-preview")).toHaveText(
      "Which regions should we include in the quarterly planning report for the team?",
    );
    await expect(question.locator(".overview-question-count")).toHaveText(
      "(+1)",
    );
    await expect(followingUserRow).toHaveCount(0);

    client.answerAskUserQuestion(
      tid,
      [
        {
          selectedOptions: ["East, Central", "West"],
          customText: "Skip holidays",
        },
        { selectedOptions: ["Weekly"] },
      ],
      "Ping me",
    );
    await client.waitFor("AskUserQuestion result", () =>
      client
        .toolBlocks(tid, "cydo:AskUserQuestion")
        .find((block) => block.result),
    );
    await expect(followingUserRow).toHaveText(
      "East, Central · West · Skip holidays · Weekly · Ping me",
    );
  },
);
