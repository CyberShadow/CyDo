import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest, waitForTurnAfterSystemMessage } from "../lib/harness";
import { currentMessageList } from "../lib/rendered-fixtures";

const waitingRow = '[data-testid="task-waiting"]';
const waitTaskLink = '[data-testid="cydo-waiting-task-link"]';

harnessTest(
  "Restart restores an idle waiting question until it is answered",
  {},
  async ({ client, agentType, backend }) => {
    const parent = await client.createTask(
      agentType,
      "call task research call ask restart-interrupted-question",
    );
    const child = await client.waitFor(
      "child is launched",
      () => client.childTids(parent, "subtask")[0],
    );
    const childMessages = currentMessageList(await taskView(client, child));
    await client.waitFor(
      "child's Ask is blocked and parent awaits the user",
      () =>
        client.tasks.get(child)?.status === "waiting" &&
        client.toolBlocks(child, "cydo:Ask").some((block) => !block.result) &&
        client.tasks.get(parent)?.status === "alive" &&
        client.tasks.get(parent)?.needsAttention === true &&
        client.tasks.get(parent)?.isProcessing === false,
    );
    await client.reloadHistory(child);
    await expect(childMessages.locator(waitingRow)).toHaveCount(0);

    client.disconnect();
    await backend.restart();
    await client.reconnect();
    await client.reloadHistory(child);
    await client.reloadHistory(parent);

    const waiting = currentMessageList(await taskView(client, child)).locator(
      waitingRow,
    );
    await client.waitFor(
      "restart restores the child's idle waiting row",
      async () => (await waiting.count()) > 0,
    );
    const question = waiting.locator('[data-testid="cydo-waiting-question"]');
    await expect(question).toContainText("Question ");
    const qid = (await question.textContent())?.match(/Question (\d+)/)?.[1];
    assert.ok(qid);
    await expect(question.locator(waitTaskLink)).toHaveAttribute(
      "href",
      `/task/${parent}?qid=${qid}&event=question_received`,
    );

    // The restored question and its reply anchor the parent's recovery turn.
    await waitForTurnAfterSystemMessage(client, parent, "Question from task");
    client.sendMessage(parent, `call answer ${qid} restart-reply`);
    await client.waitFor(
      "restored question is answered and child completes",
      () => client.tasks.get(child)?.status === "completed",
    );
    await client.waitForTurnIdle(child);
    await client.reloadHistory(child);
    await expect(waiting).toHaveCount(0);
  },
);
