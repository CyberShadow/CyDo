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
    const answerText = 'Exclude the old "West". Then: TAILMARKER';
    client.answerAskUserQuestion(tid, [
      { selectedOptions, customText: `${answerText}\n\n- first\n- second` },
    ]);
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
        [".ask-answer li", ["first", "second"]],
      ] as const) {
        const matches = view.locator(selector);
        await expect(matches).toHaveCount(texts.length);
        for (const [index, text] of texts.entries())
          await expect(matches.nth(index)).toHaveText(text);
      }
      await expect(view.locator(".ask-answer")).toContainText(answerText);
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
