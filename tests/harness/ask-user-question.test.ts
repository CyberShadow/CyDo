import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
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
    client.answerAskUserQuestion(tid, [{ selectedOptions, customText }]);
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
        await view.locator(".ask-answer .user-text").textContent(),
        customText,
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

const draft = [
  {
    selectedOptions: ["East, Central"],
    other: true,
    customText: "Include remote offices",
  },
];

async function expectDraftView(client: HarnessClient, tid: number) {
  const view = taskView(client, tid);
  await expect(
    view.locator(".ask-option-btn.selected .ask-option-label"),
  ).toHaveText(draft[0]!.selectedOptions[0]!);
  await expect(view.locator(".ask-option-btn.other.selected")).toBeVisible();
  await expect(view.locator(".ask-custom-input")).toHaveText(
    draft[0]!.customText,
  );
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
      assert.deepEqual(pending.draft, [
        { selectedOptions: [], other: false, customText: "" },
      ]);

      client.setAskUserDraft(tid, draft);
      await subscriber.waitFor(
        "mirrored AskUserQuestion draft",
        () =>
          subscriber.tasks.get(tid)?.pendingAskUser?.draft[0]?.customText ===
          draft[0]!.customText,
      );
      assert.deepEqual(subscriber.tasks.get(tid)?.pendingAskUser?.draft, draft);
      await expectDraftView(subscriber, tid);

      client.answerAskUserQuestion(tid, [
        {
          selectedOptions: draft[0]!.selectedOptions,
          customText: draft[0]!.customText,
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
        selectedOptions: restored.draft[0]!.selectedOptions,
        customText: restored.draft[0]!.customText,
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
