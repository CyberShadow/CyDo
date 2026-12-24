import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { messageListView, taskView } from "../../web/src/headless/render";
import {
  extractResultText,
  getCydoTaskResultItems,
  parseCydoTaskResult,
} from "../../web/src/toolResultFields";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import type { AgentType } from "../lib/agent";
import { waitForOutcome } from "../lib/cydo-outcome";
import { harnessTest } from "../lib/harness";
import { killTask } from "../lib/session-lifecycle";
import { currentMessageList } from "../lib/rendered-fixtures";
import {
  confirmConversationUndo,
  previewUndo,
  taskFrames,
  waitForUserHistoryAnchor,
} from "./history-actions";

const waitingRow = '[data-testid="task-waiting"]';
const waitTaskLink = '[data-testid="cydo-waiting-task-link"]';

function events(client: HarnessClient, tid: number, cursor = 0) {
  return taskFrames(client, tid, cursor).flatMap((frame) =>
    "event" in frame ? [frame.event] : [],
  );
}

function isNonemptyWait(event: ReturnType<typeof events>[number]) {
  return (
    event.type === "cydo/task_waiting" &&
    (event.waiting.batches.length > 0 ||
      event.waiting.questions.length > 0)
  );
}

// agy declares toolCallWaitUnbounded = false, so its Task call is never blocked
// and its children start only after its turn ends. worktree-lock.test.ts covers
// that order ("returns agy's Task at once ...").
harnessTest(
  "Blocked first Task call never emits an idle wait",
  {
    except: ["agy"],
    because: "agy declares toolCallWaitUnbounded = false, so no call blocks",
  },
  async ({ client, agentType, backend }) => {
    const gate = join(backend.wsDir, `held-question-${randomUUID()}`);
    const parent = await client.createTask(
      agentType,
      `call task research run held-question gate ${gate}`,
    );
    await client.waitFor(
      "child is running while its parent's Task call is blocked",
      () =>
        client
          .childTids(parent, "subtask")
          .some((tid) => client.tasks.get(tid)?.isProcessing) &&
        client.toolBlocks(parent, "cydo:Task").some((block) => !block.result),
    );
    assert.ok(
      !events(client, parent).some((event) => event.type === "turn/result"),
    );

    writeFileSync(gate, "");
    await client.waitFor(
      "parent turn finishes after the child is released",
      () =>
        events(client, parent).some((event) => event.type === "turn/result"),
    );
    await client.waitForTurnIdle(parent);
    await client.reloadHistory(parent);
    assert.ok(
      !events(client, parent).some(isNonemptyWait),
      "A carrier that returns only after all work finishes must never publish an idle wait",
    );
  },
);

async function waitForHeldQuestion(
  client: HarnessClient,
  agentType: AgentType,
  parent: number,
) {
  const { match } = await waitForOutcome(
    client,
    agentType,
    parent,
    "cydo:Task",
    { status: "question", message: "am I doing this right?" },
  );
  assert.equal(typeof match.tid, "number");
  assert.equal(typeof match.qid, "number");
  return { tid: match.tid!, qid: match.qid! };
}

async function enterIdleWaitAfterKillingAsker(
  client: HarnessClient,
  agentType: AgentType,
  parent: number,
  expectedText: string,
) {
  const { tid: asker, qid } = await waitForHeldQuestion(
    client,
    agentType,
    parent,
  );
  await client.waitFor(
    "parent settles alive with needsAttention while owing the child's question",
    () =>
      client.tasks.get(parent)?.status === "alive" &&
      client.tasks.get(parent)?.needsAttention === true &&
      client.tasks.get(parent)?.isProcessing === false,
  );
  await expect((await messageListView(client, parent)).locator(waitingRow)).toHaveCount(
    0,
  );
  const killCursor = client.frames.length;
  await killTask(client, asker);
  await client.waitFor(
    "parent transitions to waiting and preserves attention once asker is withdrawn",
    () =>
      client.tasks.get(parent)?.status === "waiting" &&
      client.tasks.get(parent)?.needsAttention === true,
  );
  await expect(
    (await messageListView(client, parent)).locator(waitingRow),
  ).toContainText(expectedText);
  return { asker, qid, killCursor };
}

harnessTest(
  "Idle waiting row updates as children finish",
  {},
  async ({ client, agentType, backend }) => {
    const firstGate = join(backend.wsDir, `held-question-${randomUUID()}`);
    const secondGate = join(backend.wsDir, `held-question-${randomUUID()}`);
    const parent = await client.createTask(
      agentType,
      `call held-question-test ${firstGate} ${secondGate}`,
    );
    try {
      const view = await taskView(client, parent);
      const messages = currentMessageList(view);
      const waiting = messages.locator(waitingRow);
      const { asker, killCursor } = await enterIdleWaitAfterKillingAsker(
        client,
        agentType,
        parent,
        "1 of 3 finished",
      );
      const [firstBusy, secondBusy] = await client.waitFor<[number, number]>(
        "both busy children are launched",
        () => {
          const [first, second, ...extra] = client
            .childTids(parent, "subtask")
            .filter((tid) => tid !== asker);
          return first !== undefined &&
            second !== undefined &&
            extra.length === 0
            ? [first, second]
            : undefined;
        },
      );

      await expect(waiting.locator(waitTaskLink)).toHaveCount(2);
      await expect(
        messages
          .locator(".message-wrapper", { has: view.locator(waitingRow) })
          .locator('button[title="View source"]'),
      ).toHaveCount(1);

      assert.ok(
        events(client, parent, killCursor).some(isNonemptyWait),
        "The first nonempty wait must appear once the owed question is withdrawn",
      );

      const cursor = client.frames.length;
      client.sendMessage(parent, "reply with wait-row-follow-up");
      await client.waitFor(
        "follow-up finishes with both busy children still outstanding",
        () => events(client, parent, cursor).some(isNonemptyWait),
      );
      const followUpFrames = client.frames.slice(cursor);
      const cleared = followUpFrames.findIndex(
        (frame) =>
          "event" in frame &&
          frame.tid === parent &&
          frame.event.type === "cydo/task_waiting" &&
          !isNonemptyWait(frame.event),
      );
      const processing = followUpFrames.findIndex(
        (frame) =>
          "type" in frame &&
          (frame.type === "task_updated" ||
            frame.type === "task_catalog_updated") &&
          frame.task.tid === parent &&
          frame.task.isProcessing,
      );
      const result = followUpFrames.findIndex(
        (frame) =>
          "event" in frame &&
          frame.tid === parent &&
          frame.event.type === "turn/result",
      );
      const restored = followUpFrames.findIndex(
        (frame) =>
          "event" in frame && frame.tid === parent && isNonemptyWait(frame.event),
      );
      assert.ok(
        cleared >= 0 &&
          cleared < processing &&
          processing < result &&
          result < restored,
        `Expected wait clear, processing snapshot, turn result, then restored wait (indices: ${cleared}, ${processing}, ${result}, ${restored})`,
      );
      await expect(waiting).toContainText("1 of 3 finished");
      await expect(waiting.locator(waitTaskLink)).toHaveCount(2);

      // Release only the first busy child.
      writeFileSync(firstGate, "");
      await expect(waiting).toContainText("2 of 3 finished");
      await expect(waiting).toHaveCount(1);
      await expect(waiting.locator(waitTaskLink)).toHaveAttribute(
        "href",
        `/task/${secondBusy}`,
      );
      await expect(waiting.locator(`[href="/task/${firstBusy}"]`)).toHaveCount(
        0,
      );

      const finalCursor = client.frames.length;
      writeFileSync(secondGate, "");
      await client.waitFor(
        "releasing the second gate completes the last child",
        () => client.tasks.get(secondBusy)?.status === "completed",
      );
      await client.waitFor("parent receives the batch result", () =>
        events(client, parent, finalCursor).some(
          (event) => event.type === "turn/result",
        ),
      );
      await client.waitForTurnIdle(parent);
      await client.reloadHistory(parent);
      await expect(waiting).toHaveCount(0);
    } finally {
      writeFileSync(firstGate, "");
      writeFileSync(secondGate, "");
    }
  },
);

// Copilot emits unrecognized session.info events on native Stop.
harnessTest(
  "Stopping a follow-up does not restore an idle wait",
  {
    except: ["copilot"],
    because: "Copilot emits unrecognized session.info events on interrupt.",
  },
  async ({ client, agentType, backend }) => {
    const gate = join(backend.wsDir, `held-question-${randomUUID()}`);
    const parent = await client.createTask(
      agentType,
      `call held-question-test ${gate}`,
    );
    const waiting = (await messageListView(client, parent)).locator(waitingRow);
    try {
      await enterIdleWaitAfterKillingAsker(
        client,
        agentType,
        parent,
        "1 of 2 finished",
      );

      const followUpCursor = client.frames.length;
      client.sendMessage(parent, "stall session");
      await client.waitFor("interactive follow-up starts", () =>
        events(client, parent, followUpCursor).some(
          (event) => event.type === "turn/working",
        ),
      );

      const stopCursor = client.frames.length;
      client.interrupt(parent);
      await client.waitFor("the stopped follow-up returns a turn result", () =>
        events(client, parent, stopCursor).some(
          (event) => event.type === "turn/result",
        ),
      );
      await client.waitForTurnIdle(
        parent,
        (task) => task.status === "alive",
      );
      const settled = client.tasks.get(parent);
      assert.ok(settled?.workspace && settled.projectPath);
      // The next request crosses the idle settlement that publishes waiting events.
      await client.requestTaskTypes(settled.workspace, settled.projectPath);

      assert.deepEqual(
        events(client, parent, stopCursor).filter(isNonemptyWait),
        [],
        "Stop must not publish a nonempty idle wait while children are outstanding",
      );
      await expect(waiting).toHaveCount(0);
    } finally {
      writeFileSync(gate, "");
    }
  },
);

// Codex supports a live in-place undo of a user turn in this waiting session.
harnessTest(
  "Live undo restores an unchanged idle wait",
  {
    only: ["codex"],
    because:
      "Exercises Codex live thread rollback while child tasks remain outstanding.",
  },
  async ({ client, agentType, backend }) => {
    const gate = join(backend.wsDir, `held-question-${randomUUID()}`);
    const parent = await client.createTask(
      agentType,
      `call held-question-test ${gate}`,
    );
    const messages = await messageListView(client, parent);
    const waiting = messages.locator(waitingRow);
    try {
      const { asker } = await enterIdleWaitAfterKillingAsker(
        client,
        agentType,
        parent,
        "1 of 2 finished",
      );
      const busyChild = client
        .childTids(parent, "subtask")
        .find((tid) => tid !== asker);
      assert.ok(busyChild !== undefined);

      const marker = "wait-row-undo-follow-up";
      const cursor = client.frames.length;
      client.sendMessage(parent, `reply with ${marker}`);
      await client.waitFor("follow-up turn result", () =>
        events(client, parent, cursor).some(
          (event) => event.type === "turn/result",
        ),
      );
      await client.waitForTurnIdle(parent);
      await expect(waiting).toContainText("1 of 2 finished");
      const anchor = await waitForUserHistoryAnchor(client, parent, marker);
      const preview = await previewUndo(client, parent, anchor);
      const { events: replay } = await confirmConversationUndo(
        client,
        parent,
        preview,
      );

      assert.ok(
        client.tasks.get(parent)?.alive,
        "Undo keeps the waiting session live",
      );
      assert.ok(
        replay.some(({ event }) => isNonemptyWait(event)),
        "The unchanged wait must appear in the replacement history",
      );
      await expect(
        messages.locator(".message.user-message", { hasText: marker }),
      ).toHaveCount(0);
      await expect(waiting).toHaveCount(1);
      await expect(waiting).toContainText("1 of 2 finished");
      await expect(waiting.locator(`[href="/task/${busyChild}"]`)).toHaveCount(
        1,
      );
    } finally {
      writeFileSync(gate, "");
    }
  },
);

harnessTest(
  "End now clears the idle wait before the session ends",
  {},
  async ({ client, agentType, backend }) => {
    const gate = join(backend.wsDir, `held-question-${randomUUID()}`);
    const parent = await client.createTask(
      agentType,
      `call held-question-test ${gate}`,
    );
    const waiting = (await messageListView(client, parent)).locator(waitingRow);
    try {
      await enterIdleWaitAfterKillingAsker(
        client,
        agentType,
        parent,
        "1 of 2 finished",
      );
      client.closeStdin(parent);
      await client.waitFor(
        "first End is held",
        () => client.tasks.get(parent)?.endRequested,
      );
      await expect(waiting).toHaveCount(1);

      const cursor = client.frames.length;
      client.closeStdin(parent);
      await client.waitFor("parent process exits", () =>
        events(client, parent, cursor).some(
          (event) => event.type === "process/exit",
        ),
      );
      const frames = client.frames.slice(cursor);
      const cleared = frames.findIndex(
        (frame) =>
          "event" in frame &&
          frame.tid === parent &&
          frame.event.type === "cydo/task_waiting" &&
          !isNonemptyWait(frame.event),
      );
      const ending = frames.findIndex(
        (frame) =>
          "type" in frame &&
          (frame.type === "task_updated" ||
            frame.type === "task_catalog_updated") &&
          frame.task.tid === parent &&
          frame.task.ending,
      );
      const exited = frames.findIndex(
        (frame) =>
          "event" in frame &&
          frame.tid === parent &&
          frame.event.type === "process/exit",
      );
      assert.ok(
        cleared >= 0 && cleared < ending && ending < exited,
        `Expected wait clear, ending snapshot, then process exit (indices: ${cleared}, ${ending}, ${exited})`,
      );
      await client.waitFor(
        "parent completes after End now",
        () => client.tasks.get(parent)?.status === "completed",
      );
      assert.deepEqual(
        events(client, parent, cursor).filter(isNonemptyWait),
        [],
      );
      await client.reloadHistory(parent);
      await expect(waiting).toHaveCount(0);

      const wakeCursor = client.frames.length;
      const delivered = client.systemMessages(
        parent,
        "Sub-task results",
      ).length;
      writeFileSync(gate, "");
      await client.waitFor("child results wake the completed parent", () =>
        events(client, parent, wakeCursor).some(
          (event) => event.type === "turn/result",
        ),
      );
      assert.equal(
        client.systemMessages(parent, "Sub-task results").length,
        delivered + 1,
      );
    } finally {
      writeFileSync(gate, "");
    }
  },
);

// Antigravity and OpenCode MCP calls carry no item ID, so a call cannot be addressed.
harnessTest(
  "Backgrounding a blocked Task delivers child results after the turn",
  {
    except: ["agy", "opencode"],
    because:
      "Antigravity and OpenCode MCP calls carry no item ID, so a call cannot be addressed.",
  },
  async ({ client, agentType, backend }) => {
    const gate = join(backend.wsDir, `held-question-${randomUUID()}`);
    const parent = await client.createTask(
      agentType,
      `call task research run held-question gate ${gate}`
    );
    try {
      const { child, block } = await client.waitFor(
        "child is running and the Task call has a waiting enrichment",
        () => {
          const task = client.tasks.get(parent);
          const child = client
            .childTids(parent, "subtask")
            .find((tid) => client.tasks.get(tid)?.isProcessing);
          if (!task || child === undefined) return;
          const block = client.toolBlocks(parent, "cydo:Task").find((item) => {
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
      if (agentType === "claude") assert.equal(block.nativeTask, undefined);
      const buttons = (await taskView(client, parent)).locator(
        `.tool-call[id=${JSON.stringify(`tool-${block.itemId}`)}] button.btn-background`
      );
      await expect(buttons).toHaveCount(1);

      client.backgroundToolCall(parent, block.itemId);
      const result = await client.waitFor(
        "backgrounded Task result",
        () =>
          client
            .toolBlocks(parent, "cydo:Task")
            .find((item) => item.itemId === block.itemId)?.result
      );
      assert.ok(!result.isError);
      const items = getCydoTaskResultItems(result);
      assert.ok(items);
      assert.deepEqual(items, [
        { interruption: "This call was manually backgrounded by the user." },
        {
          tasks: [child],
          status: "in_progress",
          note:
            `Sub-task ${child} has started. Its result will be returned by a later waiting CyDo call, ` +
            "or delivered to you as a system message when you end your turn. " +
            "Ending your turn does not end your task while it is pending.",
        },
      ]);
      const raw = extractResultText(result.content);
      assert.ok(raw);
      assert.deepEqual(JSON.parse(raw).events, []);
      await expect(buttons).toHaveCount(0);

      await client.waitFor(
        "parent turn finishes before the child is released",
        () =>
          events(client, parent).some((event) => event.type === "turn/result")
      );
      assert.equal(client.tasks.get(child)?.isProcessing, true);
      const waiting = (await messageListView(client, parent)).locator(waitingRow);
      await expect(waiting).toHaveCount(1);

      const cursor = client.frames.length;
      writeFileSync(gate, "");
      const message = await client.waitForOne("Sub-task results", () =>
        client.systemMessages(parent, "Sub-task results")
      );
      const body = canonicalUserTextFromDisplayMessage(message);
      const payload = /<task_results>\n([\s\S]*?)\n<\/task_results>/.exec(
        body
      )?.[1];
      assert.ok(payload);
      assert.ok(
        parseCydoTaskResult(payload)?.some(
          (item) =>
            item &&
            typeof item === "object" &&
            "tid" in item &&
            item.tid === child &&
            "summary" in item &&
            item.summary === "Done."
        ),
        body
      );
      await client.waitFor("parent processes the sub-task results", () =>
        events(client, parent, cursor).some(
          (event) => event.type === "turn/result"
        )
      );
      assert.equal(client.systemMessages(parent, "Sub-task results").length, 1);
      assert.equal(
        client.toolBlocks(parent, "cydo:Task").filter((item) => item.result)
          .length,
        1
      );

      const refused = client.expectServerError(
        parent,
        agentType === "claude"
          ? "The tool call is no longer running in the foreground"
          : "This tool call cannot be moved to the background"
      );
      client.backgroundToolCall(parent, block.itemId);
      await refused;
    } finally {
      writeFileSync(gate, "");
    }
  }
);
