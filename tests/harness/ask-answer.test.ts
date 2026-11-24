import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import type {
  ItemResultEvent,
  ItemStartedEvent,
} from "../../web/src/generated/protocol";
import { selectSystemUserMessageDisplay } from "../../web/src/systemUserMessageDisplay";
import { isTaskWaiting } from "../../web/src/taskStatus";
import type { TaskState, ToolResultContent } from "../../web/src/types";
import {
  getCydoTaskResultItems,
  extractResultText,
} from "../../web/src/toolResultFields";
import { harnessTest } from "../lib/harness";

const askAnswerTimeout = 90_000;

type Tool = "cydo:Task" | "cydo:Ask" | "cydo:Answer";
type ResultItem = {
  status: string;
  tid?: number;
  qid?: number;
  message?: string;
  summary?: string;
  note?: string;
  error?: string;
};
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

function waitForItem(
  client: HarnessClient,
  tid: number,
  tool: Tool,
  expected: Partial<ResultItem>,
  timeoutMs = askAnswerTimeout,
) {
  return client.waitFor(
    `task ${tid} ${tool} result ${JSON.stringify(expected)}`,
    () => {
      for (const block of client.toolBlocks(tid, tool)) {
        const result = (getCydoTaskResultItems(block.result) ??
          []) as ResultItem[];
        const match = result.find((item) =>
          Object.entries(expected).every(
            ([key, value]) => item[key as keyof ResultItem] === value,
          ),
        );
        if (match) return { match, result };
      }
    },
    timeoutMs,
  );
}

function waitForText(
  client: HarnessClient,
  tid: number,
  text: string,
  count = 1,
) {
  return client.waitForTurnIdle(
    tid,
    askAnswerTimeout,
    (task) =>
      [...task.blocks.values()].filter(
        (block) => block.type === "text" && block.text.trim() === text,
      ).length >= count,
  );
}

function hasLabel(task: TaskState, label: RegExp) {
  return task.messages.some(
    (message) =>
      message.type === "user" && label.test(message.cydoMeta?.label ?? ""),
  );
}

function waitForLabel(client: HarnessClient, tid: number, label: RegExp) {
  return client.waitFor(
    `task ${tid} system message ${label}`,
    () => {
      const task = client.tasks.get(tid);
      return task && hasLabel(task, label);
    },
    askAnswerTimeout,
  );
}

function waitForStatus(
  client: HarnessClient,
  tid: number,
  status: "waiting" | "completed",
) {
  return client.waitFor(
    `task ${tid} status ${status}`,
    () => {
      const task = client.tasks.get(tid);
      return status === "waiting"
        ? isTaskWaiting(task)
        : task?.status === status;
    },
    askAnswerTimeout,
  );
}

function waitForFrame(
  client: HarnessClient,
  since: number,
  predicate: (frame: HarnessClient["frames"][number]) => boolean,
) {
  return client.waitFor(
    "matching Ask/Answer protocol frame",
    () => {
      for (let index = since; index < client.frames.length; index++) {
        const frame = client.frames[index]!;
        if (predicate(frame)) return { index, frame };
      }
    },
    askAnswerTimeout,
  );
}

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
  return client.waitFor(
    `task ${tid} item start`,
    () => {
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
    },
    askAnswerTimeout,
  );
}

function waitForResultFrame(
  client: HarnessClient,
  tid: number,
  itemId: string,
  since: number,
) {
  return client.waitFor(
    `task ${tid} result for ${itemId}`,
    () => {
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
    },
    askAnswerTimeout,
  );
}

async function completedChild(
  client: HarnessClient,
  agent: string,
  summary: string,
) {
  const parent = await client.createTask(
    agent,
    `call task research reply with "${summary}"`,
    askAnswerTimeout,
  );
  const { match } = await waitForItem(client, parent, "cydo:Task", {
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
  parent: number,
  message: string,
) {
  const { match } = await waitForItem(client, parent, "cydo:Task", {
    status: "question",
    message,
  });
  assert.equal(typeof match.qid, "number");
  assert.equal(typeof match.tid, "number");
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
      ask.index + 1,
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
      answer.index + 1,
    );
    const answerResult = await waitForResultFrame(
      client,
      child,
      answer.event.item_id,
      answer.index + 1,
    );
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
        frame.type === "task_updated" &&
        frame.task.tid === child &&
        frame.task.status === "completed",
    );
    assert.ok(completion.index > Math.max(askResult.index, answerResult.index));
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
    await waitForItem(client, parent, "cydo:Ask", {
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
    await waitForLabel(client, child, /^Follow-up from parent$/);
    const replay = await client.reloadHistory(child, askAnswerTimeout);
    assert.ok(hasLabel(replay, /^Follow-up from parent$/));
  },
);

harnessTest(
  "Ask/Answer: child asks parent, parent answers",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task research call ask what approach should I use?",
      askAnswerTimeout,
    );
    const { qid, child } = await pendingQuestion(
      client,
      parent,
      "what approach should I use?",
    );
    assert.equal(client.childTids(parent, "subtask")[0], child);
    client.sendMessage(parent, `call answer ${qid} use approach A`);
    await waitForItem(client, parent, "cydo:Answer", {
      status: "success",
      tid: child,
    });
  },
);

harnessTest(
  "Ask/Answer: parent can answer child question after another Task call",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task research call ask interleaved question",
      askAnswerTimeout,
    );
    const { qid, child } = await pendingQuestion(
      client,
      parent,
      "interleaved question",
    );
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
    assert.ok(
      frameItems(interveningResult.event).some(
        (item) =>
          item.status === "success" &&
          item.tid === 3 &&
          item.summary === "interleaving-child-done",
      ),
    );
    await waitForText(client, parent, "Done.", 2);
    const beforeAnswer = client.frames.length;
    client.sendMessage(parent, `call answer ${qid} interleaved-answer`);
    assert.equal(child, 2);
    const success = await waitForFrame(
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
    for (const frame of client.frames.slice(beforeAnswer, success.index + 1)) {
      if (
        "event" in frame &&
        frame.tid === parent &&
        frame.event.type === "item/result"
      ) {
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
      askAnswerTimeout,
    );
    const { match } = await waitForItem(client, parent, "cydo:Task", {
      status: "success",
      summary: "structured-success",
      note: "Read the output file for findings.",
    });
    assert.equal(match.tid, 2);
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
      "call task invalid_type reproduce the bug",
      askAnswerTimeout,
    );
    const { match } = await waitForItem(client, parent, "cydo:Task", {
      status: "error",
    });
    assert.match(match.error ?? "", /invalid_type/);
    assert.match(match.error ?? "", /not in creatable_tasks/i);
  },
);

harnessTest(
  "Ask/Answer: task summaries preserve literal JSON-looking child final text",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task research reply with json-summary-fixture",
      askAnswerTimeout,
    );
    await waitForItem(client, parent, "cydo:Task", {
      status: "success",
      tid: 2,
      summary: '{"qid":3,"message":"**Summary**\\n\\nHello"}',
    });
  },
);

harnessTest(
  "Ask/Answer: batch with one completing child and one asking child",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call mixed batch research",
      askAnswerTimeout,
    );
    const { qid, child } = await pendingQuestion(
      client,
      parent,
      "what approach should I use?",
    );
    assert.equal(child, 3);
    const beforeAnswer = client.frames.length;
    client.sendMessage(parent, `call answer ${qid} use approach A`);
    const { result } = await waitForItem(client, parent, "cydo:Answer", {
      status: "success",
      tid: 3,
    });
    assert.deepEqual(
      result.map(({ status, tid }) => ({ status, tid })),
      [
        { status: "success", tid: 2 },
        { status: "success", tid: 3 },
      ],
    );
    await waitForFrame(
      client,
      beforeAnswer,
      (frame) =>
        "type" in frame &&
        frame.type === "focus_hint" &&
        frame.from_tid === child &&
        frame.to_tid === parent,
    );
    assert.equal(result[0]?.summary, "normal-child-done");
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
      askAnswerTimeout,
    );
    const { match } = await waitForItem(client, parent, "cydo:Task", {
      status: "success",
      summary: "check-tid",
    });
    assert.equal(match.tid, 2);
    assert.equal(match.tid, client.childTids(parent, "subtask")[0]);
  },
);

harnessTest(
  "Ask/Answer: parent returns to waiting after answering mid-batch",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call active-child-test",
      askAnswerTimeout,
    );
    const { qid, child } = await pendingQuestion(
      client,
      parent,
      "am I doing this right?",
    );
    assert.equal(child, 3);
    client.sendMessage(parent, `call answer ${qid} keep going`);
    await waitForStatus(client, child, "completed");
    await waitForStatus(client, parent, "waiting");
  },
);

harnessTest(
  "Ask/Answer: held question reaches a busy child at idle as a system message",
  {},
  async ({ client, agentType, backend }) => {
    const releasePath = join(backend.wsDir, `held-question-${randomUUID()}`);
    try {
      const parent = await client.createTask(
        agentType,
        `call held-question-test ${releasePath}`,
        askAnswerTimeout,
      );
      const child = 2;
      await client.waitFor(
        "busy child's prompt",
        () =>
          client.tasks
            .get(child)
            ?.messages.some(
              (message) =>
                message.type === "user" &&
                message.cydoMeta !== undefined &&
                selectSystemUserMessageDisplay(message.cydoMeta)?.body?.text ===
                  `run held-question gate ${releasePath}`,
            ),
        askAnswerTimeout,
      );
      await pendingQuestion(client, parent, "am I doing this right?");
      assert.ok(!isTaskWaiting(client.tasks.get(parent)));
      const start = client.frames.length;
      client.sendMessage(parent, `call ask ${child} held non-direct question?`);
      await waitForStatus(client, parent, "waiting");
      const turnFinished = (frame: HarnessClient["frames"][number]) =>
        "event" in frame && frame.tid === child && frame.event.type === "turn/result";
      const questionReached = (event: ItemStartedEvent) =>
        event.item_type === "user_message" &&
        eventText(event).includes("held non-direct question?");
      assert.ok(!client.frames.some(turnFinished));
      assert.ok(!client.frames.slice(start).some((frame) =>
        "event" in frame && frame.tid === child &&
        frame.event.type === "item/started" && questionReached(frame.event),
      ));
      writeFileSync(releasePath, "");
      const stopped = await waitForFrame(
        client,
        start,
        turnFinished,
      );
      const delivery = await waitForStart(
        client,
        child,
        start,
        (event) =>
          event.item_type === "user_message" &&
          eventText(event).includes("held non-direct question?"),
      );
      assert.ok(stopped.index < delivery.index);
      assert.ok(
        eventText(delivery.event).includes(
          `[SYSTEM: Question from task ${parent} (qid=`,
        ),
      );
      const { match } = await waitForItem(client, parent, "cydo:Ask", {
        status: "answered",
      });
      assert.match(match.message ?? "", /^non-direct-answer/);
      assert.equal(typeof match.qid, "number");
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
    assert.match(
      eventText(event),
      /\[SYSTEM: Follow-up question from parent task \(qid=/,
    );
    const { match } = await waitForItem(client, parent, "cydo:Ask", {
      status: "answered",
      message: "follow-up-answered",
    });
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
      askAnswerTimeout,
    );
    const parent = await client.waitFor(
      "subtask",
      () => client.childTids(root, "subtask")[0],
      askAnswerTimeout,
    );
    await client.waitFor(
      "grandchild",
      () => client.childTids(parent, "subtask")[0],
      askAnswerTimeout,
    );
    await waitForLabel(client, parent, /sub-task waiting for answer/i);
    const replay = await client.reloadHistory(parent, askAnswerTimeout);
    assert.ok(hasLabel(replay, /sub-task waiting for answer/i));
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
    const { match } = await waitForItem(client, parent, "cydo:Ask", {
      status: "answered",
      tid: child,
      message: "deferred-answer-result",
    });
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
    await client.waitFor(
      "trailing Bash output",
      () =>
        client
          .toolBlocks(parent, "claude/Bash")
          .some(
            (block) =>
              extractResultText(block.result?.content) === "post-ask-work\n" ||
              extractResultText(block.result?.content) === "post-ask-work",
          ),
      askAnswerTimeout,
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
      askAnswerTimeout,
    );
    const child = await client.waitFor(
      "child",
      () => client.childTids(root, "subtask")[0],
      askAnswerTimeout,
    );
    const grandchild = await client.waitFor(
      "grandchild",
      () => client.childTids(child, "subtask")[0],
      askAnswerTimeout,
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
    const { match } = await waitForItem(
      client,
      root,
      "cydo:Task",
      { status: "question", message: question, tid: grandchild },
      15_000,
    );
    assert.equal(typeof match.qid, "number");
    await client.waitForTurnIdle(root, askAnswerTimeout);
    client.sendMessage(root, `call answer ${match.qid} skip-level-reply`);
    const { match: answer } = await waitForItem(
      client,
      grandchild,
      "cydo:Ask",
      { status: "answered", qid: match.qid },
    );
    assert.match(answer.message ?? "", /^skip-level-reply/);
    await waitForItem(client, root, "cydo:Answer", {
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
      askAnswerTimeout,
    );
    await waitForStart(
      client,
      parent,
      0,
      (event) => event.name === "SwitchMode",
    );
    await waitForLabel(client, parent, /Mode switch: plan/i);
    await waitForStart(client, parent, 0, (event) => event.name === "Answer");
    await waitForStatus(client, 2, "completed");
    await waitForItem(client, parent, "cydo:Answer", {
      status: "success",
      tid: 2,
    });
    const replay = await client.reloadHistory(parent, askAnswerTimeout);
    assert.ok(hasLabel(replay, /Mode switch: plan/i));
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
      "call task test_handoff_with_children handoff while child asks",
      askAnswerTimeout,
    );
    const child = await client.waitFor(
      "child",
      () => client.childTids(parent, "subtask")[0],
      askAnswerTimeout,
    );
    const grandchild = await client.waitFor(
      "grandchild",
      () => client.childTids(child, "subtask")[0],
      askAnswerTimeout,
    );
    await waitForStatus(client, grandchild, "completed");
    await waitForStatus(client, child, "completed");
    assert.deepEqual(client.childTids(child, "continuation"), []);
  },
);
