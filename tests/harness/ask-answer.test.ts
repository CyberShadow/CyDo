import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect } from "../../web/src/headless/locator";
import type { HarnessClient } from "../../web/src/headless/client";
import type {
  CydoItemEnrichedEvent,
  ItemResultEvent,
  ItemStartedEvent,
} from "../../web/src/generated/protocol";
import {
  follow,
  messageListView,
  taskView,
} from "../../web/src/headless/render";
import type { ToolResultContent } from "../../web/src/types";
import {
  getCydoTaskResultItems,
  extractResultText,
} from "../../web/src/toolResultFields";
import {
  type AgentType,
  supportsMcpCallCorrelation,
  waitsForCydoCalls,
} from "../lib/agent";
import {
  type ResultItem,
  waitForItem,
  waitForNonblockingReturn,
  waitForOutcome,
} from "../lib/cydo-outcome";
import { readGeminiRequests } from "../lib/gemini-capture";
import { queryLiveBackendDb } from "../lib/history";
import { harnessTest } from "../lib/harness";
import { killTask } from "../lib/session-lifecycle";
import {
  assistantText,
  currentMessageList,
  lastTaskTool,
  toolResult,
} from "../lib/rendered-fixtures";

import {
  assertStaleUndoRefused,
  confirmConversationUndo,
  previewUndo,
  waitForReplyBoundary,
  waitForUserHistoryAnchor,
} from "./history-actions";

function eventText(event: ItemStartedEvent) {
  return (
    event.text ??
    event.content
      ?.filter((block) => block.type === "text")
      .map((block) => block.text)
      .join("") ??
    ""
  );
}

function resultFrameText(event: ItemResultEvent) {
  const content = event.content;
  const contentText = Array.isArray(content)
    ? content
        .map((entry: unknown) =>
          typeof entry === "object" &&
          entry !== null &&
          "type" in entry &&
          entry.type === "text" &&
          "text" in entry
            ? String(entry.text ?? "")
            : JSON.stringify(entry),
        )
        .join("")
    : typeof content === "string"
      ? content
      : JSON.stringify(content);
  return [contentText, JSON.stringify(event.tool_result)].join("\n");
}

function frameItems(event: ItemResultEvent) {
  return (getCydoTaskResultItems({
    toolUseId: event.item_id,
    content: event.content as ToolResultContent,
    toolResult: event.tool_result,
  }) ?? []) as ResultItem[];
}

// On agy, whose calls return at once, an outcome renders as a system message and
// not in the call's result.
async function expectRenderedQuestion(
  view: Awaited<ReturnType<typeof taskView>>,
  agent: AgentType,
  question: string,
) {
  if (waitsForCydoCalls(agent))
    await expect(toolResult(view, "Task")).toContainText(question);
  else
    await expect(
      currentMessageList(view)
        .locator(".system-user-message", {
          has: view.locator(".system-user-heading", {
            hasText: /^Question from task$/,
          }),
        })
        .locator(".system-user-body"),
    ).toContainText(question);
}

// The results message is a collapsed divider: its content is asserted by
// waitForOutcome.
async function expectResultsDivider(
  view: Awaited<ReturnType<typeof taskView>>,
) {
  await expect(
    currentMessageList(view).locator(".system-user-label", {
      hasText: /^Sub-task results$/,
    }),
  ).toHaveCount(1);
}

async function waitForText(
  client: HarnessClient,
  tid: number,
  text: string,
  count = 1,
) {
  const replies = (await taskView(client, tid))
    .locator('[data-testid="assistant-text"]')
    .getByText(text, { exact: true });
  return client.waitFor(
    `task ${tid} settles after ${count} replies matching ${text}`,
    async () =>
      !client.tasks.get(tid)?.isProcessing && (await replies.count()) >= count,
  );
}

function waitForCompletion(client: HarnessClient, tid: number) {
  return client.waitFor(
    `task ${tid} status completed`,
    () => client.tasks.get(tid)?.status === "completed",
  );
}

function waitForFrame(
  client: HarnessClient,
  since: number,
  predicate: (frame: HarnessClient["frames"][number]) => boolean,
) {
  return client.waitFor("matching Ask/Answer protocol frame", () => {
    for (let index = since; index < client.frames.length; index++) {
      const frame = client.frames[index]!;
      if (predicate(frame)) return { index, frame };
    }
  });
}

// Events from different tasks have no fixed order. Anchor on the same task
// or on a mark taken before the action.
function waitForStart(
  client: HarnessClient,
  tid: number,
  since: number,
  predicate: (
    event: Extract<
      import("../../web/src/protocol").AgnosticEvent,
      { type: "item/started" }
    >,
  ) => boolean,
) {
  // master ask-answer.spec.ts:176
  return client.waitFor(`task ${tid} item start`, () => {
    for (let index = since; index < client.frames.length; index++) {
      const frame = client.frames[index]!;
      if (
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "item/started" &&
        predicate(frame.event)
      ) {
        return { index, event: frame.event };
      }
    }
  });
}

function waitForResultFrame(
  client: HarnessClient,
  tid: number,
  itemId: string,
  since: number,
) {
  // master ask-answer.spec.ts:263
  // master ask-answer.spec.ts:312
  return client.waitFor(`task ${tid} result for ${itemId}`, () => {
    for (let index = since; index < client.frames.length; index++) {
      const frame = client.frames[index]!;
      if (
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "item/result" &&
        frame.event.item_id === itemId
      ) {
        return { index, event: frame.event };
      }
    }
  });
}

async function completedChild(
  client: HarnessClient,
  agent: AgentType,
  summary: string,
) {
  const parent = await client.createTask(
    agent,
    `call task research reply with "${summary}"`,
  );
  const { match } = await waitForOutcome(client, agent, parent, "cydo:Task", {
    status: "success",
    summary,
  });
  assert.equal(typeof match.tid, "number");
  const child = match.tid!;
  await waitForText(client, parent, "Done.");
  return { parent, child };
}

async function pendingQuestion(
  client: HarnessClient,
  agent: AgentType,
  parent: number,
  message: string,
) {
  const { match, raw } = await waitForOutcome(
    client,
    agent,
    parent,
    "cydo:Task",
    { status: "question", message },
  );
  assert.equal(typeof match.qid, "number");
  assert.equal(typeof match.tid, "number");
  if (waitsForCydoCalls(agent))
    assert.match(extractResultText(raw?.content) ?? "", /"events"\s*:\s*\[/);
  await waitForText(client, parent, "Done.");
  return { qid: match.qid!, child: match.tid! };
}

harnessTest(
  "Ask/Answer: follow-up to completed sub-task",
  {},
  async ({ client, agentType }) => {
    const { parent, child } = await completedChild(
      client,
      agentType,
      "initial-result",
    );
    assert.equal(client.childTids(parent, "subtask")[0], child);
    await waitForFrame(
      client,
      0,
      (frame) =>
        "type" in frame &&
        frame.type === "focus_hint" &&
        frame.from_tid === child &&
        frame.to_tid === parent,
    );

    const start = client.frames.length;
    client.sendMessage(parent, `call ask ${child} any follow-up?`);
    const ask = await waitForStart(
      client,
      parent,
      start,
      (event) =>
        event.item_type === "tool_use" &&
        event.name === "Ask" &&
        event.tool_server === "cydo",
    );
    assert.ok(ask.event.item_id);
    const followUp = await waitForStart(
      client,
      child,
      start,
      (event) =>
        event.item_type === "user_message" &&
        (agentType === "claude" || !event.is_replay) &&
        !event.is_synthetic &&
        !event.is_meta &&
        /\[SYSTEM: Follow-up question from parent task \(qid=\d+/.test(
          eventText(event),
        ) &&
        eventText(event).includes("any follow-up?"),
    );
    const qid = eventText(followUp.event).match(/qid=(\d+)/)?.[1];
    assert.ok(qid);
    if (agentType !== "claude")
      assert.equal(followUp.event.correlation_id, `follow-up:${qid}`);
    const answer = await waitForStart(
      client,
      child,
      followUp.index + 1,
      (event) =>
        event.item_type === "tool_use" &&
        event.name === "Answer" &&
        event.tool_server === "cydo",
    );
    const askResult = await waitForResultFrame(
      client,
      parent,
      ask.event.item_id,
      (waitsForCydoCalls(agentType) ? answer : ask).index + 1,
    );
    const answerResult = await waitForResultFrame(
      client,
      child,
      answer.event.item_id,
      answer.index + 1,
    );
    assert.match(resultFrameText(askResult.event), /"events"\s*:\s*\[/);
    assert.doesNotMatch(resultFrameText(answerResult.event), /"events"\s*:/);
    if (waitsForCydoCalls(agentType))
      assert.ok(
        frameItems(askResult.event).some(
          (item) =>
            item.status === "answered" &&
            item.tid === child &&
            item.message === "follow-up-answered",
        ),
      );
    assert.ok(
      frameItems(answerResult.event).some(
        (item) =>
          item.status === "delivered" &&
          item.tid === parent &&
          item.qid === Number(qid),
      ),
    );
    const completion = await waitForFrame(
      client,
      answer.index + 1,
      (frame) =>
        "type" in frame &&
        (frame.type === "task_updated" ||
          frame.type === "task_catalog_updated") &&
        frame.task.tid === child &&
        frame.task.status === "completed",
    );
    // The child's completion follows its own Answer result. The parent's
    // agent process publishes the Ask result independently.
    assert.ok(completion.index > answerResult.index);
    await waitForStart(
      client,
      parent,
      askResult.index + 1,
      (event) =>
        event.item_type === "text" &&
        !event.is_replay &&
        !event.is_synthetic &&
        !event.is_meta,
    );
    await waitForOutcome(client, agentType, parent, "cydo:Ask", {
      status: "answered",
      tid: child,
      message: "follow-up-answered",
    });
    if (agentType === "claude") await waitForText(client, parent, "Done.", 2);
    await waitForFrame(
      client,
      start,
      (frame) =>
        "type" in frame && frame.type === "task_reload" && frame.tid === child,
    );
    const followUpLabel = currentMessageList(
      await taskView(client, child),
    ).locator(".message.user-message.system-user-message", {
      hasText: "Follow-up from parent task",
    });
    await expect(followUpLabel).toBeVisible();
    await client.reloadHistory(child);
    await expect(followUpLabel).toBeVisible();
  },
);

// Pi lacks conversation undo. See session_integration_test.d:1622–1652 and
// tools/backend.d:2620. End makes the child terminal and the ensuing follow-up
// reload clears the preview, so use a real parent Ask against the reopened idle child.
// Pi does not support conversation undo.
harnessTest(
  "undo scope includes the parent follow-up turn",
  {
    except: ["pi"],
    because: "Pi does not support conversation undo.",
  },
  async ({ client, agentType }) => {
    const initial = "undo-initial-result";
    const selected = "UNDO_SEL";
    const question = "restart-follow-up";
    const { parent, child } = await completedChild(client, agentType, initial);
    const view = await messageListView(client, child);
    await client.reloadHistory(child);
    await client.waitForTurnIdle(child);
    client.sendMessage(child, `reply with "${selected}"`);
    const anchor = await waitForUserHistoryAnchor(client, child, selected);
    await expect(assistantText(view, selected)).toBeVisible();
    await waitForReplyBoundary(client, child, view, selected);
    const original = await previewUndo(client, child, anchor);

    const start = client.frames.length;
    client.sendMessage(parent, `call ask ${child} ${question}`);
    const delivered = await waitForStart(
      client,
      child,
      start,
      (event) =>
        event.item_type === "user_message" &&
        (agentType === "claude" || !event.is_replay) &&
        !event.is_synthetic &&
        !event.is_meta &&
        eventText(event).includes(question),
    );
    assert.match(
      eventText(delivered.event),
      new RegExp(`\\[SYSTEM: Question from task ${parent} \\(qid=\\d+\\)\\]`),
    );
    const outcome = {
      status: "answered",
      tid: child,
      message: "follow-up-answered",
    };
    if (agentType === "agy")
      await waitForOutcome(client, agentType, parent, "cydo:Ask", outcome);
    else await waitForItem(client, parent, "cydo:Ask", outcome);
    const reply = assistantText(view, "Done.");
    await expect(reply).toBeVisible();
    await waitForReplyBoundary(client, child, view, "Done.");
    assert.equal(client.tasks.get(child)?.undoPending?.kind, "stale");
    await expect(
      view.locator('[aria-label="Undo conversation"]'),
    ).toBeDisabled();

    const followUp = view.locator(".message.user-message.system-user-message", {
      hasText: question,
    });
    const selectedPrompt = view.locator(".message.user-message", {
      hasText: selected,
    });
    await assertStaleUndoRefused(client, child, original);
    await expect(followUp).toBeVisible();
    await expect(reply).toBeVisible();
    await expect(selectedPrompt).toBeVisible();
    await expect(assistantText(view, selected)).toBeVisible();

    const fresh = await previewUndo(client, child, anchor);
    assert.ok(fresh.messagesRemoved > original.messagesRemoved);
    if (agentType === "codex")
      assert.equal(fresh.messagesRemoved, original.messagesRemoved + 1);
    await confirmConversationUndo(client, child, fresh);
    await expect(followUp).toHaveCount(0);
    await expect(reply).toHaveCount(0);
    await expect(selectedPrompt).toHaveCount(0);
    await expect(assistantText(view, selected)).toHaveCount(0);
    await expect(assistantText(view, initial)).toBeVisible();
  },
);

harnessTest(
  "Ask/Answer: child asks parent, parent answers",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task research call ask what approach should I use?",
    );
    const { qid, child } = await pendingQuestion(
      client,
      agentType,
      parent,
      "what approach should I use?",
    );
    assert.equal(client.childTids(parent, "subtask")[0], child);
    const view = await taskView(client, parent);
    await expect(
      view.locator(`.sidebar-item[data-tid="${child}"]`),
    ).toBeVisible();
    await expectRenderedQuestion(
      view,
      agentType,
      "what approach should I use?",
    );
    await expect(
      currentMessageList(view).getByText("Done.", { exact: true }).last(),
    ).toBeVisible();
    const childView = await taskView(client, child);
    const ask = currentMessageList(childView).locator(".tool-call", {
      has: childView.locator(".tool-name", { hasText: /^Ask$/ }),
    });
    // ACP toolCallId is not propagated to MCP, so agy has no child-task link.
    if (supportsMcpCallCorrelation(agentType)) {
      await expect(
        ask.locator('[data-testid="cydo-call-target-open"]'),
      ).toHaveAttribute(
        "href",
        new RegExp(`/task/1\\?qid=${qid}&event=question_received$`),
      );
      await expect(ask.locator('[data-testid="tool-result"]')).toHaveCount(0);
      const waiting = await client.waitFor(
        `task ${child} cydo:Ask waiting snapshot`,
        () => {
          const [call] = client.toolBlocks(child, "cydo:Ask");
          if (!call?.itemId || call.result) return;
          const task = client.tasks.get(child)!;
          return task.itemEnrichments.get(task.itemIdMap.get(call.itemId)!)
            ?.waiting;
        },
      );
      assert.deepEqual(waiting, {
        batches: [],
        questions: [{ qid, target_tid: parent }],
      });
      await expect(ask.locator('[data-testid="cydo-waiting"]')).toHaveCount(0);
    } else {
      await expect(ask).toBeVisible();
      await expect(
        ask.locator('[data-testid="cydo-call-target-open"]'),
      ).toHaveCount(0);
      // agy's Ask has already returned; OpenCode's is still waiting.
      await expect(ask.locator('[data-testid="tool-result"]')).toHaveCount(
        waitsForCydoCalls(agentType) ? 0 : 1,
      );
    }
    client.sendMessage(parent, `call answer ${qid} use approach A`);
    const later = await waitForOutcome(
      client,
      agentType,
      parent,
      "cydo:Answer",
      { status: "success", tid: child },
    );
    if (waitsForCydoCalls(agentType))
      assert.match(
        extractResultText(later.raw?.content) ?? "",
        /"events"\s*:\s*\[/,
      );
    await expect(toolResult(view, "Answer")).toBeVisible();
    // ACP toolCallId is not propagated to MCP, so agy has no child-task link.
    if (supportsMcpCallCorrelation(agentType)) {
      await expect(
        currentMessageList(view).locator(
          '[data-testid="cydo-call-target-open"]',
        ),
      ).toHaveAttribute(
        "href",
        new RegExp(`/task/2\\?qid=${qid}&event=answer_received$`),
      );
    } else {
      await expect(
        currentMessageList(view).locator(
          '[data-testid="cydo-call-target-open"]',
        ),
      ).toHaveCount(0);
    }
  },
);

harnessTest(
  "Ask/Answer: parent can answer child question after another Task call",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task research call ask interleaved question",
    );
    const { qid, child } = await pendingQuestion(
      client,
      agentType,
      parent,
      "interleaved question",
    );
    const view = await taskView(client, parent);
    // master ask-answer.spec.ts:710
    if (waitsForCydoCalls(agentType))
      await expect(
        currentMessageList(view).getByText("interleaved question").last(),
      ).toBeVisible();
    // strengthen: S1 master ask-answer.spec.ts:710
    await expectRenderedQuestion(view, agentType, "interleaved question");
    // master ask-answer.spec.ts:726
    await expect(
      currentMessageList(view).getByText("Done.", { exact: true }).last(),
    ).toBeVisible();
    const beforeInterveningTask = client.frames.length;
    client.sendMessage(
      parent,
      'call task research reply with "interleaving-child-done"',
    );
    const interveningTask = await waitForStart(
      client,
      parent,
      beforeInterveningTask,
      (event) =>
        event.item_type === "tool_use" &&
        event.name === "Task" &&
        event.tool_server === "cydo",
    );
    const interveningResult = await waitForResultFrame(
      client,
      parent,
      interveningTask.event.item_id,
      interveningTask.index + 1,
    );
    if (waitsForCydoCalls(agentType))
      assert.ok(
        frameItems(interveningResult.event).some(
          (item) =>
            item.status === "success" &&
            item.tid === 3 &&
            item.summary === "interleaving-child-done",
        ),
      );
    else {
      assert.match(
        resultFrameText(interveningResult.event),
        /"status":"in_progress".*This call did not wait/s,
      );
      await waitForOutcome(client, agentType, parent, "cydo:Task", {
        status: "success",
        tid: 3,
        summary: "interleaving-child-done",
      });
    }
    // master ask-answer.spec.ts:738
    if (waitsForCydoCalls(agentType))
      await expect(
        currentMessageList(view)
          .getByText("interleaving-child-done", { exact: true })
          .last(),
      ).toBeVisible();
    // strengthen: S1 master ask-answer.spec.ts:738
    if (waitsForCydoCalls(agentType))
      await expect(
        toolResult(view, "Task")
          .getByText("interleaving-child-done", { exact: true })
          .last(),
      ).toBeVisible();
    await waitForText(client, parent, "Done.", 2);
    // master ask-answer.spec.ts:750
    // strengthen: S3 master ask-answer.spec.ts:750
    await follow(view.locator('.sidebar-item[data-tid="1"]'), parent);
    const beforeAnswer = client.frames.length;
    client.sendMessage(parent, `call answer ${qid} interleaved-answer`);
    assert.equal(child, 2);
    let success: { index: number };
    if (waitsForCydoCalls(agentType))
      success = await waitForFrame(
        client,
        beforeAnswer,
        (frame) =>
          "event" in frame &&
          frame.tid === parent &&
          frame.event.type === "item/result" &&
          frameItems(frame.event).some(
            (item) => item.status === "success" && item.tid === child,
          ),
      );
    else {
      await waitForOutcome(client, agentType, parent, "cydo:Answer", {
        status: "success",
        tid: child,
      });
      success = { index: client.frames.length - 1 };
    }
    for (const frame of client.frames.slice(beforeAnswer, success.index + 1)) {
      if (
        "event" in frame &&
        frame.tid === parent &&
        frame.event.type === "item/result"
      ) {
        // master ask-answer.spec.ts:770
        // master ask-answer.spec.ts:773
        assert.doesNotMatch(
          resultFrameText(frame.event),
          /Internal batch routing error: (no active batch|batch mismatch) while answering child question/,
        );
      }
    }
  },
);

harnessTest(
  "Ask/Answer: completed task result exposes success status and preserved fields",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      'call task research reply with "structured-success"',
    );
    // master ask-answer.spec.ts:791
    const { match } = await waitForOutcome(
      client,
      agentType,
      parent,
      "cydo:Task",
      {
        status: "success",
        summary: "structured-success",
        note: "Read the output file for findings.",
      },
    );
    assert.equal(match.tid, 2);
    const view = await taskView(client, parent);
    // master ask-answer.spec.ts:789
    await expect(lastTaskTool(view)).toContainText("structured-success");
    // strengthen: S1 master ask-answer.spec.ts:789
    if (waitsForCydoCalls(agentType))
      await expect(toolResult(view, "Task")).toContainText(
        "structured-success",
      );
    else await expectResultsDivider(view);
    if (agentType === "codex") {
      const start = await waitForStart(
        client,
        parent,
        0,
        (event) => event.name === "Task" && event.tool_server === "cydo",
      );
      const result = await waitForResultFrame(
        client,
        parent,
        start.event.item_id,
        start.index + 1,
      );
      // master ask-answer.spec.ts:806
      assert.ok(
        frameItems(result.event).some(
          (item) =>
            item.status === "success" &&
            item.tid === 2 &&
            item.summary === "structured-success",
        ),
      );
    }
  },
);

harnessTest(
  "Ask/Answer: task validation errors expose error status and error field",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task invalid_type reproduce the bug expect-tool-error",
    );
    const { match } = await waitForItem(client, parent, "cydo:Task", {
      status: "error",
    });
    // master ask-answer.spec.ts:834
    assert.match(match.error ?? "", /invalid_type/);
    assert.match(match.error ?? "", /not in creatable_tasks/i);
    const view = await taskView(client, parent);
    // master ask-answer.spec.ts:832
    await expect(lastTaskTool(view)).toContainText(/not in creatable_tasks/i);
    // strengthen: S1 master ask-answer.spec.ts:832
    await expect(toolResult(view, "Task")).toContainText(
      /not in creatable_tasks/i,
    );
  },
);

harnessTest(
  "Ask/Answer: task summaries preserve literal JSON-looking child final text",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task research reply with json-summary-fixture",
    );
    // master ask-answer.spec.ts:859
    await waitForOutcome(client, agentType, parent, "cydo:Task", {
      status: "success",
      tid: 2,
      summary: '{"qid":3,"message":"**Summary**\\n\\nHello"}',
    });
    const view = await taskView(client, parent);
    // master ask-answer.spec.ts:858
    if (waitsForCydoCalls(agentType))
      await expect(lastTaskTool(view)).toContainText("qid");
    // strengthen: S1 master ask-answer.spec.ts:858
    if (waitsForCydoCalls(agentType))
      await expect(toolResult(view, "Task")).toContainText("qid");
    else await expectResultsDivider(view);
  },
);

harnessTest(
  "Ask/Answer: batch with one completing child and one asking child",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call mixed batch research",
    );
    const { qid, child } = await pendingQuestion(
      client,
      agentType,
      parent,
      "what approach should I use?",
    );
    assert.equal(child, 3);
    const beforeAnswer = client.frames.length;
    client.sendMessage(parent, `call answer ${qid} use approach A`);
    const { result } = await waitForOutcome(
      client,
      agentType,
      parent,
      "cydo:Answer",
      { status: "success", tid: 3 },
    );
    const batch = [
      { status: "success", tid: 2, qid: undefined },
      { status: "success", tid: 3, qid: undefined },
    ];
    const statuses = result.map(({ status, tid, qid }) => ({
      status,
      tid,
      qid,
    }));
    if (waitsForCydoCalls(agentType)) {
      assert.deepEqual(statuses, [
        { status: "complete", tid: 3, qid },
        ...batch,
      ]);
      assert.equal(result[0]?.note, "Your answer was delivered to task 3.");
    } else {
      const answered = await waitForNonblockingReturn(
        client,
        parent,
        "cydo:Answer",
      );
      assert.deepEqual([answered.tid, answered.qid], [3, qid]);
      assert.deepEqual(statuses, batch);
    }
    await waitForFrame(
      client,
      beforeAnswer,
      (frame) =>
        "type" in frame &&
        frame.type === "focus_hint" &&
        frame.from_tid === child &&
        frame.to_tid === parent,
    );
    assert.equal(
      result.find((item) => item.status === "success" && item.tid === 2)
        ?.summary,
      "normal-child-done",
    );
    assert.deepEqual(
      client.childTids(parent, "subtask").sort((a, b) => a - b),
      [2, 3],
    );
  },
);

harnessTest(
  "Ask/Answer: tid field present in Task results",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      'call task research reply with "check-tid"',
    );
    const { match } = await waitForOutcome(
      client,
      agentType,
      parent,
      "cydo:Task",
      { status: "success", summary: "check-tid" },
    );
    assert.equal(match.tid, 2);
    assert.equal(match.tid, client.childTids(parent, "subtask")[0]);
    const current = await taskView(client, parent);
    // master ask-answer.spec.ts:1204
    await current
      .locator('.sidebar-item[data-tid="2"]')
      .waitFor({ state: "visible" });
    // master ask-answer.spec.ts:1208
    // strengthen: S3 master ask-answer.spec.ts:1208
    const view = await follow(
      current.locator('.sidebar-item[data-tid="1"]'),
      parent,
    );
    if (waitsForCydoCalls(agentType)) {
      // master ask-answer.spec.ts:1214
      await expect(
        currentMessageList(view).getByText("check-tid", { exact: true }).last(),
      ).toBeVisible();
      // master ask-answer.spec.ts:1223
      await expect(
        view
          .locator(`${view.pane} .message-list .cydo-task-spec`)
          .getByText(/tid/)
          .last(),
      ).toBeVisible();
      // strengthen: S1 master ask-answer.spec.ts:1214
      await expect(
        toolResult(view, "Task").getByText("check-tid", { exact: true }).last(),
      ).toBeVisible();
      // strengthen: S1 master ask-answer.spec.ts:1223
      await expect(
        toolResult(view, "Task")
          .locator(".cydo-task-spec")
          .getByText(/tid/)
          .last(),
      ).toBeVisible();
    } else await expectResultsDivider(view);
  },
);

harnessTest(
  "Ask/Answer: parent returns to waiting after answering mid-batch",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(agentType, "call active-child-test");
    const { qid, child } = await pendingQuestion(
      client,
      agentType,
      parent,
      "am I doing this right?",
    );
    assert.equal(child, 3);
    const current = await taskView(client, parent);
    // master ask-answer.spec.ts:1397
    await current
      .locator('.sidebar-item[data-tid="3"]')
      .waitFor({ state: "visible" });
    // master ask-answer.spec.ts:1400
    // strengthen: S3 master ask-answer.spec.ts:1400
    const view = await follow(
      current.locator('.sidebar-item[data-tid="1"]'),
      parent,
    );
    // master ask-answer.spec.ts:1407
    if (waitsForCydoCalls(agentType))
      await expect(
        currentMessageList(view).getByText("am I doing this right?").last(),
      ).toBeVisible();
    // strengthen: S1 master ask-answer.spec.ts:1407
    await expectRenderedQuestion(view, agentType, "am I doing this right?");
    // master ask-answer.spec.ts:1413
    await expect(
      currentMessageList(view).getByText("Done.", { exact: true }).last(),
    ).toBeVisible();
    client.sendMessage(parent, `call answer ${qid} keep going`);
    await waitForCompletion(client, child);
    // master ask-answer.spec.ts:1435
    if (waitsForCydoCalls(agentType))
      await expect(
        view.locator('.sidebar-item[data-tid="1"] .task-type-icon.waiting'),
      ).toBeVisible();
    else await waitForNonblockingReturn(client, parent, "cydo:Answer");

    const answerWait = async () =>
      currentMessageList(await taskView(client, parent)).locator(
        '.tool-call [data-testid="cydo-waiting"]',
      );
    // The enriched carrier needs an MCP tool ID. agy does not send one.
    if (supportsMcpCallCorrelation(agentType)) {
      // New waiting-on behavior, added independently of the master port.
      const taskCall = client.toolBlocks(parent, "cydo:Task").at(-1);
      assert.ok(taskCall);
      const task = client.tasks.get(parent)!;
      const taskMessage = task.messages.find((message) =>
        message.blockIds?.some((key) => task.blocks.get(key) === taskCall),
      );
      assert.ok(Array.isArray(taskMessage?.rawSource));
      const initialWait = (
        taskMessage.rawSource as CydoItemEnrichedEvent[]
      ).find(
        (event) =>
          event.type === "cydo/item_enriched" &&
          event.item_id === taskCall.itemId &&
          event.waiting,
      );
      assert.deepEqual(initialWait?.waiting?.batches, [
        { batch_id: 2, running: [2, 3], finished: 0 },
      ]);

      async function expectAnswerWait() {
        const waiting = await answerWait();
        await expect(waiting).toContainText(
          "Answer delivered, still waiting on",
        );
        const running = waiting.locator('[data-testid="cydo-waiting-running"]');
        await expect(running).toContainText("1 of 2 finished");
        const link = running.locator('[data-testid="cydo-waiting-task-link"]');
        await expect(link).toHaveCount(1);
        await expect(link).toHaveAttribute("href", "/task/2");
      }

      await expectAnswerWait();
      client.disconnect();
      await client.reconnect();
      await Promise.all([
        client.reloadHistory(parent),
        client.reloadHistory(2),
      ]);
      await expectAnswerWait();
    } else {
      await expect(await answerWait()).toHaveCount(0);
    }

    await killTask(client, 2);
    await waitForOutcome(client, agentType, parent, "cydo:Answer", { tid: 2 });
    await expect(await answerWait()).toHaveCount(0);
  },
);

harnessTest(
  "Ask/Answer: held question reaches a busy child at idle as a system message",
  {},
  async ({ client, agentType, backend }) => {
    const geminiOffset = agentType === "agy" ? readGeminiRequests().length : 0;
    if (agentType === "agy") {
      // Force agy's eager MCP fallback by blocking the lazy cache rename.
      mkdirSync(
        join(backend.env.ANTIGRAVITY_APP_DATA_DIR!, "mcp/cydo/Task.json"),
        {
          recursive: true,
        },
      );
    }
    const releasePath = join(backend.wsDir, `held-question-${randomUUID()}`);
    try {
      const parent = await client.createTask(
        agentType,
        `call held-question-test ${releasePath}`,
      );
      const child = 2;
      const current = await taskView(client, parent);
      // master ask-answer.spec.ts:1501
      await current
        .locator('.sidebar-item[data-tid="3"]')
        .waitFor({ state: "visible" });
      // master ask-answer.spec.ts:1504
      // strengthen: S3 master ask-answer.spec.ts:1504
      const childView = await follow(
        current.locator('.sidebar-item[data-tid="2"]'),
        child,
      );
      // master ask-answer.spec.ts:1505
      await expect(
        currentMessageList(childView).getByText(
          `run held-question gate ${releasePath}`,
          { exact: true },
        ),
      ).toBeVisible();
      // master ask-answer.spec.ts:1511
      // strengthen: S3 master ask-answer.spec.ts:1511
      const view = await follow(
        childView.locator('.sidebar-item[data-tid="1"]'),
        parent,
      );
      await pendingQuestion(
        client,
        agentType,
        parent,
        "am I doing this right?",
      );
      // master ask-answer.spec.ts:1518
      await expect(
        currentMessageList(view).getByText("Done.", { exact: true }).last(),
      ).toBeVisible();
      // master ask-answer.spec.ts:1524
      await client.waitFor(
        "parent awaits the user while owing child's question",
        () =>
          client.tasks.get(parent)?.status === "alive" &&
          client.tasks.get(parent)?.needsAttention === true,
      );
      const start = client.frames.length;
      client.sendMessage(parent, `call ask ${child} held non-direct question?`);
      if (waitsForCydoCalls(agentType)) {
        // master ask-answer.spec.ts:1526
        await waitForFrame(
          client,
          start,
          (frame) =>
            "type" in frame &&
            (frame.type === "task_updated" ||
              frame.type === "task_catalog_updated") &&
            frame.task.tid === parent &&
            frame.task.status === "waiting",
        );
        // master ask-answer.spec.ts:1527
        await expect(
          view.locator('.sidebar-item[data-tid="1"] .task-type-icon.waiting'),
        ).toBeVisible();
      } else await waitForNonblockingReturn(client, parent, "cydo:Ask");
      const qid = await client.waitFor(
        "queued question is persisted",
        () =>
          queryLiveBackendDb<{ qid: number }>(
            join(backend.workDir, "data/cydo/cydo.db"),
            `SELECT qid FROM questions WHERE asker_tid = ${parent} AND answerer_tid = ${child}`,
          )[0]?.qid,
      );
      const located = await client.locateQuestionEvent(child, {
        qid,
        event: "question_received",
      });
      assert.equal(located.origin, null);
      const turnFinished = (frame: HarnessClient["frames"][number]) =>
        "event" in frame &&
        frame.tid === child &&
        frame.event.type === "turn/result";
      const questionReached = (event: ItemStartedEvent) =>
        event.item_type === "user_message" &&
        eventText(event).includes("held non-direct question?");
      // master ask-answer.spec.ts:1539
      assert.ok(!client.frames.some(turnFinished));
      // master ask-answer.spec.ts:1540
      assert.ok(
        !client.frames
          .slice(start)
          .some(
            (frame) =>
              "event" in frame &&
              frame.tid === child &&
              frame.event.type === "item/started" &&
              questionReached(frame.event),
          ),
      );
      writeFileSync(releasePath, "");
      const stopped = await waitForFrame(client, start, turnFinished);
      const delivery = await waitForStart(
        client,
        child,
        start,
        (event) =>
          event.item_type === "user_message" &&
          eventText(event).includes("held non-direct question?"),
      );
      // master ask-answer.spec.ts:1548
      assert.ok(stopped.index < delivery.index);
      // master ask-answer.spec.ts:1549
      assert.ok(
        eventText(delivery.event).includes(
          `[SYSTEM: Question from task ${parent} (qid=`,
        ),
      );
      const { match } = await waitForOutcome(
        client,
        agentType,
        parent,
        "cydo:Ask",
        { status: "answered" },
      );
      assert.match(match.message ?? "", /^non-direct-answer/);
      assert.equal(match.qid, qid);
      if (agentType === "agy") {
        const requests = readGeminiRequests()
          .slice(geminiOffset)
          .filter(({ requestId }) => requestId?.startsWith("agent/"));
        assert.ok(requests.length, "Expected Gemini agent requests");
        for (const { requestId, declaredTools } of requests) {
          assert.ok(
            !declaredTools.includes("call_mcp_tool"),
            `${requestId} declared the lazy MCP wrapper`,
          );
          for (const tool of ["Task", "Ask", "Answer"]) {
            assert.ok(
              declaredTools.includes(`mcp_cydo_${tool}`),
              `${requestId} did not declare direct MCP tool ${tool}`,
            );
          }
        }
      }
    } finally {
      rmSync(releasePath, { force: true });
    }
  },
);

harnessTest(
  "Ask/Answer: question for a completed child arrives as a system message",
  {},
  async ({ client, agentType }) => {
    const { parent, child } = await completedChild(
      client,
      agentType,
      "idle-child-ready",
    );
    const childView = await taskView(client, child);
    // master ask-answer.spec.ts:1571
    await expect(
      currentMessageList(childView)
        .getByText("idle-child-ready", { exact: true })
        .last(),
    ).toBeVisible();
    // master ask-answer.spec.ts:1576
    // strengthen: S3 master ask-answer.spec.ts:1576
    const view = await follow(
      childView.locator('.sidebar-item[data-tid="1"]'),
      parent,
    );
    // master ask-answer.spec.ts:1577
    await expect(
      currentMessageList(view).getByText("Done.", { exact: true }).last(),
    ).toBeVisible();
    const start = client.frames.length;
    client.sendMessage(parent, `call ask ${child} idle-child-question?`);
    const { event } = await waitForStart(
      client,
      child,
      start,
      (event) =>
        event.item_type === "user_message" &&
        eventText(event).includes("idle-child-question?"),
    );
    // master ask-answer.spec.ts:1592
    assert.match(
      eventText(event),
      /\[SYSTEM: Follow-up question from parent task \(qid=/,
    );
    const { match } = await waitForOutcome(
      client,
      agentType,
      parent,
      "cydo:Ask",
      { status: "answered", message: "follow-up-answered" },
    );
    assert.equal(typeof match.qid, "number");
  },
);

harnessTest(
  "Ask/Answer: yield enforcement steers parent with unanswered child question",
  {},
  async ({ client, agentType }) => {
    const root = await client.createTask(
      agentType,
      "call task research call task research call ask what approach?",
    );
    // master ask-answer.spec.ts:1624
    // master ask-answer.spec.ts:1634
    const parent = await client.waitFor(
      "subtask",
      () => client.childTids(root, "subtask")[0],
    );
    // master ask-answer.spec.ts:1635
    const grandchild = await client.waitFor(
      "grandchild",
      () => client.childTids(parent, "subtask")[0],
    );
    const view = await taskView(client, root);
    // master ask-answer.spec.ts:1642
    await view
      .locator(`.sidebar-item[data-tid="${grandchild}"]`)
      .waitFor({ state: "visible" });
    const row = view.locator(`.sidebar-item[data-tid="${parent}"]`);
    // master ask-answer.spec.ts:1647
    // strengthen: S3 master ask-answer.spec.ts:1647
    const first = await follow(row, parent);
    // master ask-answer.spec.ts:1650
    await expect(
      currentMessageList(first)
        .getByText(/question pending from sub-task/i)
        .last(),
    ).toBeVisible();
    client.disconnect();
    await client.reconnect();
    await Promise.all([
      client.reloadHistory(root),
      client.reloadHistory(parent),
    ]);
    const rootView = await taskView(client, root);
    const restoredRow = rootView.locator(`.sidebar-item[data-tid="${parent}"]`);
    // master ask-answer.spec.ts:1658
    // strengthen: S3 master ask-answer.spec.ts:1658
    const reloaded = await follow(restoredRow, parent);
    // master ask-answer.spec.ts:1659
    await expect(
      currentMessageList(reloaded)
        .getByText(/question pending from sub-task/i)
        .last(),
    ).toBeVisible();
  },
);

harnessTest(
  "Ask/Answer: answer reaches the parent's Ask",
  {},
  async ({ client, agentType }) => {
    const { parent, child } = await completedChild(
      client,
      agentType,
      "initial-result",
    );
    await waitForFrame(
      client,
      0,
      (frame) =>
        "type" in frame &&
        frame.type === "focus_hint" &&
        frame.from_tid === child &&
        frame.to_tid === parent,
    );
    client.sendMessage(parent, `call ask ${child} deferred-test`);
    const { match } = await waitForOutcome(
      client,
      agentType,
      parent,
      "cydo:Ask",
      { status: "answered", tid: child, message: "deferred-answer-result" },
    );
    assert.equal(typeof match.qid, "number");
  },
);

// Claude dispatches a tool call before its assistant message has finished streaming.
harnessTest(
  "Ask/Answer: answer delivery tolerates an eagerly dispatched Ask",
  {
    only: ["claude"],
    because:
      "Claude dispatches a tool call before its assistant message has finished streaming.",
  },
  async ({ client, agentType }) => {
    const { parent, child } = await completedChild(
      client,
      agentType,
      "initial-result",
    );
    await waitForFrame(
      client,
      0,
      (frame) =>
        "type" in frame &&
        frame.type === "focus_hint" &&
        frame.from_tid === child &&
        frame.to_tid === parent,
    );
    client.sendMessage(parent, `call eager ask ${child} deferred-test`);
    await waitForItem(client, parent, "cydo:Ask", {
      status: "answered",
      message: "deferred-answer-result",
    });
    await client.waitFor("trailing Bash output", () =>
      client
        .toolBlocks(parent, "claude/Bash")
        .some(
          (block) =>
            extractResultText(block.result?.content) === "post-ask-work\n" ||
            extractResultText(block.result?.content) === "post-ask-work",
        ),
    );
  },
);

harnessTest(
  "Ask/Answer: grandchild Ask reaches grandparent's pending Task",
  {},
  async ({ client, agentType }) => {
    const question = "grandchild-to-grandparent-question";
    const root = await client.createTask(
      agentType,
      `call task research call task research call ask 1 ${question}`,
    );
    // master ask-answer.spec.ts:1786
    // master ask-answer.spec.ts:1794
    const child = await client.waitFor(
      "child",
      () => client.childTids(root, "subtask")[0],
    );
    // master ask-answer.spec.ts:1795
    const grandchild = await client.waitFor(
      "grandchild",
      () => client.childTids(child, "subtask")[0],
    );
    await waitForStart(
      client,
      grandchild,
      0,
      (event) =>
        event.item_type === "tool_use" &&
        event.name === "Ask" &&
        event.tool_server === "cydo",
    );
    // master ask-answer.spec.ts:1813
    const { match } = await waitForOutcome(
      client,
      agentType,
      root,
      "cydo:Task",
      { status: "question", message: question, tid: grandchild },
    );
    assert.equal(typeof match.qid, "number");
    await client.waitForTurnIdle(root);
    // master ask-answer.spec.ts:1820
    // strengthen: S3 master ask-answer.spec.ts:1820
    await follow(
      (await taskView(client, root)).locator('.sidebar-item[data-tid="1"]'),
      root,
    );
    client.sendMessage(root, `call answer ${match.qid} skip-level-reply`);
    const { match: answer } = await waitForOutcome(
      client,
      agentType,
      grandchild,
      "cydo:Ask",
      { status: "answered", qid: match.qid },
    );
    assert.match(answer.message ?? "", /^skip-level-reply/);
    await waitForOutcome(client, agentType, root, "cydo:Answer", {
      status: "success",
      tid: child,
    });
  },
);

// Anthropic alone scripts SwitchMode and answers after the resume reminder.
harnessTest(
  "Ask/Answer: SwitchMode preserves unanswered child question",
  {
    only: ["claude"],
    because:
      "Anthropic alone scripts SwitchMode and answers after the resume reminder (b00b65f0).",
  },
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "switchmode after child asks",
    );
    await waitForStart(
      client,
      parent,
      0,
      (event) => event.name === "SwitchMode",
    );
    const view = await taskView(client, parent);
    // master ask-answer.spec.ts:1869
    await expect(
      view
        .locator(`${view.pane} .message-list .tool-name`, {
          hasText: "SwitchMode",
        })
        .last(),
    ).toBeVisible();
    const label = view
      .locator(`${view.pane} .message-list .system-user-message`, {
        hasText: /Mode switch: plan/i,
      })
      .last();
    // master ask-answer.spec.ts:1878
    await expect(label).toBeVisible();
    await waitForStart(client, parent, 0, (event) => event.name === "Answer");
    // master ask-answer.spec.ts:1891
    await expect(
      view
        .locator(`${view.pane} .message-list .tool-name`, { hasText: "Answer" })
        .last(),
    ).toBeVisible();
    await waitForCompletion(client, 2);
    await waitForItem(client, parent, "cydo:Answer", {
      status: "success",
      tid: 2,
    });
    // master ask-answer.spec.ts:1901
    await expect(
      view.locator(
        '.sidebar-item[data-tid="2"] .task-type-icon.completed, .sidebar-item[data-tid="2"] .task-type-icon.resumable',
      ),
    ).toBeVisible();
    // master ask-answer.spec.ts:1908
    await expect(
      view.locator(`${view.pane} .message-list .cydo-task-spec`).last(),
    ).toBeVisible();
    // strengthen: S1 master ask-answer.spec.ts:1908
    await expect(
      toolResult(view, "Answer").locator(".cydo-task-spec").last(),
    ).toBeVisible();
    await client.reloadHistory(parent);
    await expect(label).toBeVisible();
  },
);

// Anthropic alone scripts Handoff and answers the question after rejection.
harnessTest(
  "Ask/Answer: Handoff rejected while child question is pending",
  {
    only: ["claude"],
    because:
      "Anthropic alone scripts Handoff and answers the question after rejection (b00b65f0).",
  },
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task test_handoff_with_children handoff while child asks expect-tool-error",
    );
    const child = await client.waitFor(
      "child",
      () => client.childTids(parent, "subtask")[0],
    );
    const grandchild = await client.waitFor(
      "grandchild",
      () => client.childTids(child, "subtask")[0],
    );
    const view = await taskView(client, parent);
    // master ask-answer.spec.ts:1936
    await view
      .locator('.sidebar-item[data-tid="3"]')
      .waitFor({ state: "visible" });
    // strengthen: S4 master ask-answer.spec.ts:1943
    await expect(view.locator('.sidebar-item[data-tid="3"]')).toBeVisible();
    // master ask-answer.spec.ts:1943
    await expect(view.locator('.sidebar-item[data-tid="4"]')).not.toBeVisible();
    await waitForCompletion(client, grandchild);
    await waitForCompletion(client, child);
    // master ask-answer.spec.ts:1949
    await expect(
      view.locator(
        '.sidebar-item[data-tid="3"] .task-type-icon.completed, .sidebar-item[data-tid="3"] .task-type-icon.resumable',
      ),
    ).toBeVisible();
    // master ask-answer.spec.ts:1956
    await expect(
      view.locator(
        '.sidebar-item[data-tid="2"] .task-type-icon.completed, .sidebar-item[data-tid="2"] .task-type-icon.resumable',
      ),
    ).toBeVisible();
    assert.deepEqual(client.childTids(child, "continuation"), []);
  },
);

async function copilotResponseGate(name: string, method: "GET" | "POST") {
  const response = await fetch(
    new URL(`/response-gate/${name}`, process.env.HTTPS_PROXY!),
    { method },
  );
  assert.equal(response.status, 204);
}

// The response gate is supplied by the Copilot HTTPS proxy.
harnessTest(
  "Ask/Answer: Copilot can launch a second Task while it owes a child answer",
  { only: ["copilot"], because: "Uses the Copilot proxy response gate" },
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task research call ask interleaved question",
    );
    const { qid, child } = await pendingQuestion(
      client,
      agentType,
      parent,
      "interleaved question",
    );
    await waitForText(client, parent, "Done.");
    client.sendMessage(
      parent,
      'call task research reply with "interleaving-child-done" copilot-ack-gate=second-task',
    );
    await waitForCompletion(client, 3);
    await waitForItem(client, parent, "cydo:Task", {
      status: "success",
      summary: "interleaving-child-done",
    });
    await waitForText(client, parent, "Done.", 2);
    client.sendMessage(parent, `call answer ${qid} interleaved-answer`);
    await waitForCompletion(client, child);
  },
);

// The response gate is supplied by the Copilot HTTPS proxy.
harnessTest(
  "Ask/Answer: Copilot waits after answering while a sibling response is held",
  { only: ["copilot"], because: "Uses the Copilot proxy response gate" },
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call active-child-test with held sibling",
    );
    const { qid, child } = await pendingQuestion(
      client,
      agentType,
      parent,
      "am I doing this right?",
    );
    await copilotResponseGate("answer-sibling", "GET");
    try {
      await waitForText(client, parent, "Done.");
      const beforeAnswer = client.frames.length;
      client.sendMessage(
        parent,
        `call answer ${qid} keep going copilot-ack-gate=mid-batch-answer`,
      );
      await waitForItem(client, child, "cydo:Ask", { status: "answered" });
      await waitForCompletion(client, child);
      const answer = await waitForStart(
        client,
        parent,
        beforeAnswer,
        (event) => event.item_type === "tool_use" && event.name === "Answer",
      );
      await waitForFrame(
        client,
        answer.index + 1,
        (frame) =>
          "event" in frame &&
          frame.tid === parent &&
          frame.event.type === "item/delta" &&
          frame.event.item_id === answer.event.item_id,
      );
      const waiting = (await taskView(client, parent)).locator(
        `.sidebar-item[data-tid="${parent}"] .task-type-icon.waiting`,
      );
      assert.ok(
        await waiting.isVisible(),
        `Expected waiting icon after child ${child} completed with sibling held, parent status is ${client.tasks.get(parent)?.status}`,
      );
    } finally {
      await copilotResponseGate("answer-sibling", "POST");
    }
    await waitForItem(client, parent, "cydo:Answer", {
      status: "success",
      summary: "held-sibling-done",
    });
  },
);

// The Copilot proxy emits two native MCP calls in one model response.
harnessTest(
  "Ask/Answer: only one parallel Answer waits for the outstanding child",
  {
    only: ["copilot"],
    because:
      "Uses Copilot's native parallel MCP calls in a single SSE response.",
  },
  async ({ client, agentType, backend }) => {
    const releasePath = join(backend.wsDir, `parallel-answers-${randomUUID()}`);
    try {
      const parent = await client.createTask(
        agentType,
        `call task research run held-question gate ${releasePath}`,
      );
      const { child, itemId } = await client.waitFor(
        "parent's Task is waiting for its child",
        () => {
          const child = client.childTids(parent, "subtask")[0];
          const block = client.toolBlocks(parent, "cydo:Task")[0];
          const task = client.tasks.get(parent);
          const key = block && task?.itemIdMap.get(block.itemId);
          return child &&
            block &&
            key &&
            task?.itemEnrichments.get(key)?.waiting
            ? { child, itemId: block.itemId }
            : undefined;
        },
      );
      // Leave the child running so the parent can take both peer questions.
      client.backgroundToolCall(parent, itemId);
      await client.waitFor(
        "backgrounded Task returns",
        () =>
          client
            .toolBlocks(parent, "cydo:Task")
            .find((block) => block.itemId === itemId)?.result,
      );
      await client.waitForTurnIdle(parent);

      const questions = [];
      for (const suffix of ["first", "second"]) {
        const message = `parallel-question-${suffix}`;
        const peer = await client.createTask(
          agentType,
          `call ask ${parent} ${message}`,
        );
        const header = new RegExp(
          `Question from task ${peer} \\(qid=(\\d+)\\)`,
        );
        const qid = await client.waitFor(
          `parent receives question from task ${peer}`,
          () => {
            for (const prompt of client.tasks.get(parent)?.messages ?? []) {
              if (prompt.type !== "user") continue;
              const content = prompt.content
                .flatMap((block) => (block.type === "text" ? [block.text] : []))
                .join("\n");
              if (!content.includes(message)) continue;
              const match = content.match(header);
              if (match) return Number(match[1]);
            }
          },
        );
        questions.push({ peer, qid });
        await client.waitForTurnIdle(parent);
      }

      client.sendMessage(
        parent,
        `call parallel answers ${questions.map(({ qid }) => qid).join(" ")}`,
      );
      for (const { peer, qid } of questions) {
        await waitForItem(client, peer, "cydo:Ask", {
          status: "answered",
          qid,
          message: `parallel-reply-${qid}`,
        });
        await client.waitForTurnIdle(peer);
      }
      await waitForItem(client, parent, "cydo:Answer", { status: "delivered" });
      const answers = client.toolBlocks(parent, "cydo:Answer");
      assert.equal(answers.length, 2);
      assert.equal(answers.filter((block) => block.result).length, 1);
      assert.ok(client.tasks.get(parent)?.isProcessing);

      writeFileSync(releasePath, "");
      await waitForCompletion(client, child);
      await waitForItem(client, parent, "cydo:Answer", {
        status: "success",
        tid: child,
      });
      await client.waitForTurnIdle(parent);
      assert.equal(
        client.toolBlocks(parent, "cydo:Answer").filter((block) => block.result)
          .length,
        2,
      );
    } finally {
      writeFileSync(releasePath, "");
    }
  },
);

// Claude exits 1 on EOF after an interrupted turn.
harnessTest(
  "Stop completes an awaited child while its shell tool is running",
  {
    only: ["codex"],
    because:
      "Covers Codex shell interruption. Claude exits 1 on EOF after an interrupted turn.",
  },
  async ({ client, agentType, backend }) => {
    // The mock model keeps polling Codex's exec session for this gate.
    const releasePath = join(backend.wsDir, `end-hold-${randomUUID()}`);
    const command = `until test -f '${releasePath}'; do sleep 0.1; done && echo end-hold-done`;
    try {
      const parent = await client.createTask(
        agentType,
        `call task research run command ${command}`,
      );
      const child = await client.waitFor(
        "parent's awaited child",
        () => client.childTids(parent, "subtask")[0],
      );
      await client.waitFor("child's shell tool is running", () =>
        client
          .toolBlocks(child, "codex/commandExecution")
          .some((block) => !block.result),
      );

      const cursor = client.frames.length;
      client.interrupt(child);
      await waitForFrame(
        client,
        cursor,
        (frame) =>
          "event" in frame &&
          frame.tid === child &&
          frame.event.type === "turn/result" &&
          frame.event.end_reason === "interrupted",
      );
      await waitForCompletion(client, child);
      await waitForItem(client, parent, "cydo:Task", {
        tid: child,
        status: "success",
      });
    } finally {
      writeFileSync(releasePath, "");
    }
  },
);

// Copilot emits its SDK abort before the idle result that settles the child.
harnessTest(
  "Stop settles a child with an outstanding Ask",
  {
    only: ["copilot"],
    because:
      "Checks Copilot native session.abort while an SDK tool is pending.",
    allowUnknownAgentData: true,
  },
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task research call ask copilot-stop-pending",
    );
    const { child, qid } = await pendingQuestion(
      client,
      agentType,
      parent,
      "copilot-stop-pending",
    );
    await client.waitForTurnIdle(parent);
    assert.equal(client.tasks.get(child)?.status, "waiting");

    const cursor = client.frames.length;
    client.interrupt(child);
    await waitForFrame(
      client,
      cursor,
      (frame) =>
        "event" in frame &&
        frame.tid === child &&
        frame.event.type === "turn/result",
    );
    await waitForCompletion(client, child);
    await waitForStart(
      client,
      parent,
      cursor,
      (event) =>
        event.item_type === "user_message" &&
        eventText(event).includes("Sub-task results"),
    );

    client.sendMessage(parent, `call answer ${qid} late-after-stop`);
    await client.waitFor("late answer reports cancelled question", () =>
      client
        .toolBlocks(parent, "cydo:Answer")
        .some((block) =>
          extractResultText(block.result?.content)?.includes(
            `Question ${qid} was cancelled`,
          ),
        ),
    );
    const diagnostics = client.unknownAgentData();
    assert.ok(
      diagnostics.every((item) =>
        ["abort", "session.info"].some(
          (event) =>
            item ===
            `Task ${child}: Unrecognized agent data: "unknown copilot event: ${event}"`,
        ),
      ),
      diagnostics.join("\n"),
    );
  },
);
