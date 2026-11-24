import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import {
  extractResultText,
  getCydoTaskResultItems,
} from "../../web/src/toolResultFields";
import { isTaskWaiting } from "../../web/src/taskStatus";
import type { TaskState } from "../../web/src/types";
import { harnessTest } from "../lib/harness";

const askAnswerTimeout = 90_000;

type ResultTool = "cydo:Task" | "cydo:Ask" | "cydo:Answer";

interface ResultItem {
  status: string;
  tid?: number;
  qid?: number;
  message?: string;
  summary?: string;
}

function waitForReply(client: HarnessClient, tid: number, text: string) {
  return client.waitForTurnIdle(tid, askAnswerTimeout, (task) =>
    [...task.blocks.values()].some(
      (block) => block.type === "text" && block.text.trim() === text,
    ),
  );
}

function questionQid(task: TaskState | undefined, asker: number, text: string) {
  for (const message of task?.messages ?? []) {
    if (message.type !== "user") continue;
    const content = message.content
      .flatMap((block) => (block.type === "text" ? [block.text] : []))
      .join("\n");
    if (!content.includes(text)) continue;
    const qid = content.match(
      new RegExp(`\\[SYSTEM: Question from task ${asker} \\(qid=(\\d+)\\)`),
    )?.[1];
    if (qid !== undefined) return Number(qid);
  }
}

function toolResults(
  client: HarnessClient,
  tid: number,
  ...tools: ResultTool[]
) {
  return client
    .toolBlocks(tid, ...tools)
    .flatMap((block) => (block.result ? [block.result] : []));
}

function waitForResultItem(
  client: HarnessClient,
  tid: number,
  tools: ResultTool[],
  status: string,
  matches: (item: ResultItem) => boolean,
) {
  return client.waitFor(
    `task ${tid} ${tools.join("/")} result with status ${status}`,
    () => {
      for (const result of toolResults(client, tid, ...tools)) {
        if (result.isError) continue;
        const items = (getCydoTaskResultItems(result) ?? []) as ResultItem[];
        const match = items.find(
          (item) => item.status === status && matches(item),
        );
        if (match) return match;
      }
    },
    askAnswerTimeout,
  );
}

async function waitForError(
  client: HarnessClient,
  tid: number,
  tool: ResultTool,
  error: RegExp,
) {
  await client.waitFor(
    `task ${tid} ${tool} error ${error}`,
    () =>
      toolResults(client, tid, tool).some((result) =>
        error.test(extractResultText(result.content) ?? ""),
      ),
    askAnswerTimeout,
  );
}

harnessTest(
  "Ask/Answer: same-workspace top-level peer Ask succeeds",
  {},
  async ({ client, agentType }) => {
    const asker = await client.createTask(
      agentType,
      'reply with "peer-root-ready"',
      askAnswerTimeout,
    );
    await waitForReply(client, asker, "peer-root-ready");
    const target = await client.createTask(
      agentType,
      'reply with "top-level-peer-ready"',
      askAnswerTimeout,
    );
    await waitForReply(client, target, "top-level-peer-ready");
    assert.ok(target > asker);

    const question = () =>
      questionQid(client.tasks.get(target), asker, "peer question");
    client.sendMessage(asker, `call ask ${target} peer question`);
    await client.waitFor(
      "peer Ask waits or reaches the target",
      () => isTaskWaiting(client.tasks.get(asker)) || question() !== undefined,
      askAnswerTimeout,
    );
    const qid = await client.waitFor(
      "question delivered to top-level peer",
      question,
      askAnswerTimeout,
    );

    await waitForReply(client, target, "Done.");
    client.sendMessage(target, `call answer ${qid} peer-answer`);
    await waitForResultItem(
      client,
      asker,
      ["cydo:Ask"],
      "answered",
      (item) =>
        item.tid === target &&
        item.qid === qid &&
        item.message === "peer-answer",
    );
    await client.waitFor(
      "peer asker leaves waiting",
      () => !isTaskWaiting(client.tasks.get(asker)),
      askAnswerTimeout,
    );
  },
);

harnessTest(
  "Ask/Answer: same-workspace non-direct Ask succeeds",
  {},
  async ({ client, agentType }) => {
    const root = await client.createTask(
      agentType,
      'reply with "non-direct-root-ready"',
      askAnswerTimeout,
    );
    await waitForReply(client, root, "non-direct-root-ready");
    const asker = await client.createTask(
      agentType,
      'reply with "top-level-asker-ready"',
      askAnswerTimeout,
    );
    await waitForReply(client, asker, "top-level-asker-ready");
    assert.ok(asker > root);

    client.sendMessage(
      root,
      'call task research reply with "non-direct-leaf-ready"',
    );
    const { tid: leaf } = await waitForResultItem(
      client,
      root,
      ["cydo:Task"],
      "success",
      (item) =>
        item.summary === "non-direct-leaf-ready" &&
        typeof item.tid === "number",
    );
    assert.ok(leaf !== undefined && leaf > asker);
    await client.waitFor(
      "leaf belongs to the first top-level task",
      () => client.tasks.get(leaf)?.parentTid === root,
      askAnswerTimeout,
    );

    const beforeAsk = client.frames.length;
    client.sendMessage(asker, `call ask ${leaf} non-direct question`);
    const result = await waitForResultItem(
      client,
      asker,
      ["cydo:Ask"],
      "answered",
      (item) => item.tid === leaf && item.message === "non-direct-answer",
    );
    const qid = await client.waitFor(
      "question delivered to the non-direct child",
      () => questionQid(client.tasks.get(leaf), asker, "non-direct question"),
      askAnswerTimeout,
    );
    assert.equal(result.qid, qid);
    await client.waitFor(
      "focus returns to the non-direct asker",
      () =>
        client.frames
          .slice(beforeAsk)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "focus_hint" &&
              frame.from_tid === leaf &&
              frame.to_tid === asker,
          ),
      askAnswerTimeout,
    );
    await client.waitFor(
      "non-direct asker leaves waiting",
      () => !isTaskWaiting(client.tasks.get(asker)),
      askAnswerTimeout,
    );
  },
);

harnessTest(
  "Ask/Answer: wrong answerer gets Unknown question ID",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task research call ask what approach should I use?",
      askAnswerTimeout,
    );
    const { qid } = await waitForResultItem(
      client,
      parent,
      ["cydo:Task"],
      "question",
      (item) =>
        item.tid === 2 && item.message === "what approach should I use?",
    );
    assert.ok(typeof qid === "number");
    await waitForReply(client, parent, "Done.");
    const wrongAnswerer = await client.createTask(
      agentType,
      'reply with "wrong-answerer-ready"',
      askAnswerTimeout,
    );
    await waitForReply(client, wrongAnswerer, "wrong-answerer-ready");
    assert.ok(wrongAnswerer > 2);

    client.sendMessage(wrongAnswerer, `call answer ${qid} wrong`);
    await waitForError(
      client,
      wrongAnswerer,
      "cydo:Answer",
      /unknown question id/i,
    );

    client.sendMessage(parent, `call answer ${qid} recovered-answer`);
    await waitForResultItem(
      client,
      2,
      ["cydo:Ask"],
      "answered",
      (item) =>
        item.tid === parent &&
        item.qid === qid &&
        item.message === "recovered-answer",
    );
    await waitForResultItem(
      client,
      parent,
      ["cydo:Task", "cydo:Answer"],
      "success",
      (item) => item.tid === 2,
    );
  },
);

harnessTest(
  "Ask/Answer: self Ask is rejected",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'reply with "self-ask-root-ready"',
      askAnswerTimeout,
    );
    await waitForReply(client, tid, "self-ask-root-ready");
    client.sendMessage(tid, `call ask ${tid} hello`);
    await waitForError(
      client,
      tid,
      "cydo:Ask",
      /ask target must be a different task/i,
    );
    assert.ok(!isTaskWaiting(client.tasks.get(tid)));
  },
);

harnessTest(
  "Ask/Answer: invalid Ask target returns error",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call ask 999 hello",
      askAnswerTimeout,
    );
    await waitForError(client, tid, "cydo:Ask", /not found/i);
  },
);

harnessTest(
  "Ask/Answer: two children asking simultaneously are queued",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call 2 tasks research call ask what approach?",
      askAnswerTimeout,
    );
    const children = await client.waitFor(
      "both sub-tasks",
      () => {
        const children = client.childTids(parent, "subtask");
        return children.length === 2 ? children : undefined;
      },
      askAnswerTimeout,
    );
    await waitForReply(client, parent, "Done.");

    const first = await waitForResultItem(
      client,
      parent,
      ["cydo:Task"],
      "question",
      (item) => item.message === "what approach?",
    );
    const { qid: firstQid, tid: firstChild } = first;
    assert.ok(typeof firstQid === "number" && typeof firstChild === "number");
    const secondQid = await client.waitFor(
      "queued question delivered to parent",
      () =>
        questionQid(
          client.tasks.get(parent),
          children.find((child) => child !== firstChild)!,
          "what approach?",
        ),
      askAnswerTimeout,
    );
    assert.ok(secondQid > firstQid);

    client.sendMessage(parent, `call answer ${firstQid} answer one`);
    await waitForResultItem(
      client,
      parent,
      ["cydo:Answer"],
      "delivered",
      (item) => item.qid === firstQid,
    );
    await client.waitForTurnIdle(parent, askAnswerTimeout);
    const beforeSecondAnswer = client.frames.length;
    client.sendMessage(parent, `call answer ${secondQid} answer two`);
    for (const child of children) {
      await waitForResultItem(
        client,
        parent,
        ["cydo:Task", "cydo:Answer"],
        "success",
        (item) => item.tid === child,
      );
    }
    await client.waitFor(
      "focus returns to the parent at batch completion",
      () =>
        client.frames
          .slice(beforeSecondAnswer)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "focus_hint" &&
              children.includes(frame.from_tid) &&
              frame.to_tid === parent,
          ),
      askAnswerTimeout,
    );
  },
);

harnessTest(
  "Ask/Answer: Ask to active sub-task delivers follow-up message",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call active-child-test",
      askAnswerTimeout,
    );
    await client.waitFor(
      "questioning child exists",
      () => client.tasks.get(3)?.parentTid === parent,
      askAnswerTimeout,
    );
    await waitForResultItem(
      client,
      parent,
      ["cydo:Task"],
      "question",
      (item) => item.tid === 3 && item.message === "am I doing this right?",
    );
    await waitForReply(client, parent, "Done.");

    client.sendMessage(parent, "call ask 2 hey are you done?");
    await client.waitFor(
      "parent waits after asking the active child",
      () => isTaskWaiting(client.tasks.get(parent)),
      askAnswerTimeout,
    );
  },
);

harnessTest(
  "Ask/Answer: Ask to busy (waiting) sub-task is enqueued",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call busy-child-test",
      askAnswerTimeout,
    );
    await client.waitFor(
      "grandchild exists under the waiting child",
      () => client.tasks.get(4)?.parentTid === 2,
      askAnswerTimeout,
    );
    await waitForReply(client, parent, "Done.");

    client.sendMessage(parent, "call ask 2 hey are you done?");
    await client.waitFor(
      "parent waits after asking the busy child",
      () => isTaskWaiting(client.tasks.get(parent)),
      askAnswerTimeout,
    );
    const question = await waitForResultItem(
      client,
      2,
      ["cydo:Task"],
      "question",
      (item) =>
        item.tid === parent &&
        item.message?.startsWith("hey are you done?") === true,
    );
    assert.equal(typeof question.qid, "number");
  },
);

harnessTest(
  "Ask/Answer: Answer with invalid qid returns error",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call answer 999 hello",
      askAnswerTimeout,
    );
    await waitForError(client, tid, "cydo:Answer", /unknown question/i);
  },
);
