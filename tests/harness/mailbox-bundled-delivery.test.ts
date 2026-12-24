import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { type AgentType, waitsForCydoCalls } from "../lib/agent";
import { waitForNonblockingReturn, waitForOutcome } from "../lib/cydo-outcome";
import { harnessTest } from "../lib/harness";
import { currentMessageList } from "../lib/rendered-fixtures";
import { taskFrames } from "./history-actions";

function receiverEvents(client: HarnessClient, tid: number, cursor: number) {
  return taskFrames(client, tid, cursor).flatMap((frame) =>
    "event" in frame ? [frame.event] : []
  );
}

function userStarts(events: ReturnType<typeof receiverEvents>) {
  return events.flatMap((event) =>
    event.type === "item/started" && event.item_type === "user_message"
      ? [
          {
            event,
            text:
              event.text ??
              event.content
                ?.filter((block) => block.type === "text")
                .map((block) => block.text)
                .join("") ??
              "",
          },
        ]
      : []
  );
}

async function askWhileHeld(
  client: HarnessClient,
  agentType: AgentType,
  receiver: number,
  question: string
) {
  const asker = await client.createTask(
    agentType,
    `call ask ${receiver} ${question}`
  );
  if (waitsForCydoCalls(agentType))
    await client.waitFor(
      `task ${asker} is waiting on Ask`,
      () =>
        client.tasks.get(asker)?.status === "waiting" &&
        client.toolBlocks(asker, "cydo:Ask").some((block) => !block.result),
    );
  else await waitForNonblockingReturn(client, asker, "cydo:Ask");
  return asker;
}

async function waitForTurnResult(
  client: HarnessClient,
  tid: number,
  cursor: number
) {
  await client.waitFor(`task ${tid} emits a turn result`, () =>
    receiverEvents(client, tid, cursor).some(
      (event) => event.type === "turn/result"
    )
  );
  await client.waitForTurnIdle(tid);
}

async function expectDelivery(
  client: HarnessClient,
  tid: number,
  cursor: number,
  gate: string,
  first: string,
  second: string
) {
  const matchingStarts = () =>
    userStarts(receiverEvents(client, tid, cursor)).filter(
      ({ text }) => text.includes(first) || text.includes(second)
    );
  assert.deepEqual(matchingStarts(), [], "Mailbox delivery was held");
  writeFileSync(gate, "");

  const { event, text } = await client.waitForOne(
    "bundled user message",
    matchingStarts
  );
  assert.ok(
    text.includes(first) && text.indexOf(second) > text.indexOf(first),
    `Expected both mailbox events in order in one user message: ${text}`
  );
  const deliveryIndex = client.frames.findIndex(
    (frame) => "event" in frame && frame.event === event
  );
  await waitForTurnResult(client, tid, deliveryIndex + 1);
  assert.equal(matchingStarts().length, 1);
  return text;
}

const taskChip = '[data-testid="system-message-task-link"]';

async function expectMultipart(
  client: HarnessClient,
  tid: number,
  first: string,
  second: string,
  askerTids?: [number, number]
) {
  const list = currentMessageList(await taskView(client, tid));
  const bundle = list.locator(".multipart-user-message");
  assert.equal(await bundle.count(), 1, "Expected one multipart user message");
  const parts = bundle.locator(".user-content-items > .system-user-message");
  assert.equal(await parts.count(), 2, "Expected two system message parts");
  await expect(parts.nth(0).getByText(first, { exact: true })).toBeVisible();
  await expect(parts.nth(1).getByText(second, { exact: true })).toBeVisible();
  for (const [index, asker] of (askerTids ?? []).entries())
    await expect(parts.nth(index).locator(taskChip)).toHaveAttribute(
      "href",
      new RegExp(`/task/${asker}\\?qid=\\d+&event=question_sent$`)
    );
}

harnessTest(
  "Two queued questions render as separate system messages live and after restart",
  {},
  async ({ client, agentType, backend }) => {
    const gate = join(backend.wsDir, `held-question-${randomUUID()}`);
    const first = "first bundled question?";
    const second = "second bundled question?";
    const receiver = await client.createTask(
      agentType,
      `run held-question gate ${gate}`
    );
    await client.waitFor(
      "receiver starts the gated turn",
      () => client.tasks.get(receiver)?.isProcessing === true
    );
    const cursor = client.frames.length;
    const firstAsker = await askWhileHeld(client, agentType, receiver, first);
    const secondAsker = await askWhileHeld(client, agentType, receiver, second);
    const firstHeader = `[SYSTEM: Question from task ${firstAsker} (qid=`;
    const secondHeader = `[SYSTEM: Question from task ${secondAsker} (qid=`;
    const delivered = await expectDelivery(
      client,
      receiver,
      cursor,
      gate,
      firstHeader,
      secondHeader
    );
    await expectMultipart(client, receiver, first, second, [
      firstAsker,
      secondAsker,
    ]);

    // Startup redelivers unanswered questions. Settle both asks before
    // restarting so replay shows the original delivery.
    for (const [asker, header] of [
      [firstAsker, firstHeader],
      [secondAsker, secondHeader],
    ] as const) {
      const match = delivered
        .slice(delivered.indexOf(header) + header.length)
        .match(/^\d+/);
      assert.ok(match);
      const answerCursor = client.frames.length;
      client.sendMessage(
        receiver,
        `call answer ${match[0]} bundled replay answer`
      );
      await waitForTurnResult(client, receiver, answerCursor);
      if (waitsForCydoCalls(agentType))
        await client.waitFor(`task ${asker} receives its answer`, () =>
          client.toolBlocks(asker, "cydo:Ask").some((block) => block.result),
        );
      else
        await waitForOutcome(client, agentType, asker, "cydo:Ask", {
          status: "answered",
          message: "bundled replay answer",
        });
      await client.waitForTurnIdle(asker);
    }

    client.disconnect();
    await backend.restart();
    const replay = new HarnessClient();
    try {
      await replay.waitForTaskList();
      const replayCursor = replay.frames.length;
      await replay.reloadHistory(receiver);

      if (agentType === "agy") {
        const starts = userStarts(
          receiverEvents(replay, receiver, replayCursor)
        );
        const questions = starts.filter(({ text }) =>
          [firstHeader, secondHeader, first, second].some((marker) =>
            text.includes(marker)
          )
        );
        // Antigravity can replay one user event per native chunk. Each chunk
        // must carry a complete framing and render as its own system row.
        const diagnostic = JSON.stringify(starts, null, 2);
        const closingTag = "\n\n[/SYSTEM]";
        const [firstStart, secondStart] = questions;
        if (questions.length === 1) {
          const { text } = firstStart!;
          const boundary = text.indexOf(secondHeader);
          assert.ok(boundary > 0, diagnostic);
          const firstPart = text.slice(0, boundary).trimEnd();
          const secondPart = text.slice(boundary);
          assert.ok(
            firstPart.startsWith(firstHeader) &&
              firstPart.includes(first) &&
              firstPart.endsWith(closingTag),
            diagnostic
          );
          assert.ok(
            secondPart.includes(second) && secondPart.endsWith(closingTag),
            diagnostic
          );
        } else {
          assert.equal(questions.length, 2, diagnostic);
          assert.ok(
            firstStart!.text.startsWith(firstHeader) &&
              firstStart!.text.includes(first) &&
              firstStart!.text.endsWith(closingTag),
            diagnostic
          );
          assert.ok(
            secondStart!.text.startsWith(secondHeader) &&
              secondStart!.text.includes(second) &&
              secondStart!.text.endsWith(closingTag),
            diagnostic
          );

          const list = currentMessageList(await taskView(replay, receiver));
          await expect(list.locator(".multipart-user-message")).toHaveCount(0);
          const rows = list.locator(".message-wrapper");
          const rowCount = await rows.count();
          const systemRow = (index: number) =>
            rows.nth(index).locator(".user-message.system-user-message");
          let firstIndex = 0;
          while (
            firstIndex < rowCount &&
            (await systemRow(firstIndex)
              .getByText(first, { exact: true })
              .count()) === 0
          ) {
            firstIndex++;
          }
          assert.ok(
            firstIndex + 1 < rowCount,
            "Expected two consecutive system rows"
          );
          const firstRow = systemRow(firstIndex);
          const secondRow = systemRow(firstIndex + 1);
          await expect(
            firstRow.getByText(first, { exact: true })
          ).toBeVisible();
          await expect(
            secondRow.getByText(second, { exact: true })
          ).toBeVisible();
          await expect(firstRow.locator(taskChip)).toHaveAttribute(
            "href",
            new RegExp(`/task/${firstAsker}\\?qid=\\d+&event=question_sent$`)
          );
          await expect(secondRow.locator(taskChip)).toHaveAttribute(
            "href",
            new RegExp(`/task/${secondAsker}\\?qid=\\d+&event=question_sent$`)
          );
          return;
        }
      }

      await expectMultipart(replay, receiver, first, second, [
        firstAsker,
        secondAsker,
      ]);
    } finally {
      replay.close();
    }
  }
);

// Antigravity and OpenCode MCP calls carry no item ID for backgrounding.
harnessTest(
  "A queued question and child results render as separate system messages",
  {
    except: ["agy", "opencode"],
    because:
      "Antigravity and OpenCode MCP calls carry no item ID for backgrounding.",
  },
  async ({ client, agentType, backend }) => {
    const childGate = join(backend.wsDir, `held-question-${randomUUID()}`);
    const receiverGate = join(backend.wsDir, `held-question-${randomUUID()}`);
    const receiver = await client.createTask(
      agentType,
      `call task research run held-question gate ${childGate}`
    );
    const { child, block } = await client.waitFor(
      "child is running and the Task call can be backgrounded",
      () => {
        const task = client.tasks.get(receiver);
        const child = client
          .childTids(receiver, "subtask")
          .find((tid) => client.tasks.get(tid)?.isProcessing);
        if (!task || child === undefined) return;
        const block = client.toolBlocks(receiver, "cydo:Task").find((item) => {
          const key = task.itemIdMap.get(item.itemId);
          return (
            !item.result &&
            key !== undefined &&
            task.itemEnrichments.get(key)?.waiting !== undefined
          );
        });
        return block && { child, block };
      }
    );
    const backgroundCursor = client.frames.length;
    client.backgroundToolCall(receiver, block.itemId);
    await waitForTurnResult(client, receiver, backgroundCursor);

    client.sendMessage(receiver, `run held-question gate ${receiverGate}`);
    await client.waitFor(
      "receiver starts the gated turn",
      () => client.tasks.get(receiver)?.isProcessing === true
    );
    const cursor = client.frames.length;
    const question = "bundled question alongside child results?";
    const asker = await askWhileHeld(client, agentType, receiver, question);
    writeFileSync(childGate, "");
    await client.waitFor(
      "backgrounded child completes while receiver is held",
      () => client.tasks.get(child)?.status === "completed"
    );
    await expectDelivery(
      client,
      receiver,
      cursor,
      receiverGate,
      `[SYSTEM: Question from task ${asker} (qid=`,
      "[SYSTEM: Sub-task results]"
    );
    await expectMultipart(client, receiver, question, "Sub-task results");
  }
);
