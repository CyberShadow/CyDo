import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { follow, taskView } from "../../web/src/headless/render";
import {
  extractResultText,
  getCydoTaskResultItems,
} from "../../web/src/toolResultFields";
import { isTaskWaiting } from "../../web/src/taskStatus";
import type { TaskState } from "../../web/src/types";
import { harnessTest } from "../lib/harness";
import { killTask } from "../lib/session-lifecycle";
import { currentMessageList, toolResult } from "../lib/rendered-fixtures";

type ResultTool = "cydo:Task" | "cydo:Ask" | "cydo:Answer";

interface ResultItem {
  status: string;
  tid?: number;
  qid?: number;
  message?: string;
  summary?: string;
}

async function waitForReply(client: HarnessClient, tid: number, text: string) {
  const reply = (await taskView(client, tid))
    .locator('[data-testid="assistant-text"]')
    .getByText(text, { exact: true });
  return client.waitFor(
    `task ${tid} finishes with ${text}`,
    async () =>
      !client.tasks.get(tid)?.isProcessing && (await reply.count()) > 0,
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
  // master ask-answer.spec.ts:297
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
  );
}

async function waitForError(
  client: HarnessClient,
  tid: number,
  tool: "Ask" | "Answer",
  error: RegExp,
) {
  await client.waitFor(
    `task ${tid} ${tool} error ${error}`,
    () =>
      toolResults(client, tid, `cydo:${tool}`).some((result) =>
        error.test(extractResultText(result.content) ?? ""),
      ),
  );
  await expect(
    toolResult(await taskView(client, tid), tool).getByText(error).last(),
  ).toBeVisible();
}

harnessTest(
  "Ask/Answer: same-workspace top-level peer Ask succeeds",
  {},
  async ({ client, agentType }) => {
    const asker = await client.createTask(
      agentType,
      'reply with "peer-root-ready"',
    );
    await waitForReply(client, asker, "peer-root-ready");
    const view = await taskView(client, asker);
    await expect(
      currentMessageList(view)
        .getByText("peer-root-ready", { exact: true })
        .last(),
    ).toBeVisible();
    const target = await client.createTask(
      agentType,
      'reply with "top-level-peer-ready"',
    );
    await waitForReply(client, target, "top-level-peer-ready");
    assert.ok(target > asker);

    const question = () =>
      questionQid(client.tasks.get(target), asker, "peer question");
    client.sendMessage(asker, `call ask ${target} peer question`);
    const waiting = view.locator(
      `.sidebar-item[data-tid="${asker}"] .task-type-icon.waiting`,
    );
    const delivered = (await taskView(client, target))
      .locator(".system-user-message")
      .filter({ hasText: /Question from task.*qid=/ })
      .last();
    await client.waitFor(
      "peer Ask waits or reaches the target",
      async () => (await waiting.isVisible()) || (await delivered.isVisible()),
    );
    const qid = await client.waitFor(
      "question delivered to top-level peer",
      question,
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
    await expect(
      toolResult(view, "Ask").getByText("peer-answer", { exact: true }).last(),
    ).toBeVisible();
    await expect(waiting).toHaveCount(0);
    await expect(
      currentMessageList(view).locator('[data-testid="cydo-call-target-open"]'),
    ).toHaveAttribute("href", new RegExp(`/task/${target}\\?qid=${qid}&event=question_received$`));
  },
);

harnessTest(
  "Ask/Answer: same-workspace non-direct Ask succeeds",
  {},
  async ({ client, agentType }) => {
    const root = await client.createTask(
      agentType,
      'reply with "non-direct-root-ready"',
    );
    await waitForReply(client, root, "non-direct-root-ready");
    const asker = await client.createTask(
      agentType,
      'reply with "top-level-asker-ready"',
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
    );
    await client.waitFor(
      "non-direct asker leaves waiting",
      () => !isTaskWaiting(client.tasks.get(asker)),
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
    const parentView = await taskView(client, parent);
    // master ask-answer.spec.ts:1106
    await expect(
      currentMessageList(parentView)
        .getByText("what approach should I use?")
        .last(),
    ).toBeVisible();
    // strengthen: S1 master ask-answer.spec.ts:1106
    await expect(toolResult(parentView, "Task")).toContainText(
      "what approach should I use?",
    );
    await waitForReply(client, parent, "Done.");
    const wrongAnswerer = await client.createTask(
      agentType,
      'reply with "wrong-answerer-ready"',
    );
    await waitForReply(client, wrongAnswerer, "wrong-answerer-ready");
    // master ask-answer.spec.ts:349
    await expect(
      currentMessageList(await taskView(client, wrongAnswerer))
        .getByText("wrong-answerer-ready", { exact: true })
        .last(),
    ).toBeVisible();
    assert.ok(wrongAnswerer > 2);

    // master ask-answer.spec.ts:1126
    // strengthen: S3 master ask-answer.spec.ts:1126
    await follow(
      parentView.locator(`.sidebar-item[data-tid="${parent}"]`),
      parent,
    );
    client.sendMessage(wrongAnswerer, `call answer ${qid} wrong`);
    // master ask-answer.spec.ts:1129
    // strengthen: S3 master ask-answer.spec.ts:1129
    const wrongView = await follow(
      parentView.locator(`.sidebar-item[data-tid="${wrongAnswerer}"]`),
      wrongAnswerer,
    );
    await waitForError(client, wrongAnswerer, "Answer", /unknown question id/i);
    // master ask-answer.spec.ts:1131
    await expect(
      currentMessageList(wrongView)
        .getByText(/unknown question id/i)
        .last(),
    ).toBeVisible();

    // master ask-answer.spec.ts:1139
    // strengthen: S3 master ask-answer.spec.ts:1139
    await follow(
      wrongView.locator(`.sidebar-item[data-tid="${parent}"]`),
      parent,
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
    // master ask-answer.spec.ts:1142
    // strengthen: S3 master ask-answer.spec.ts:1142
    const view = await follow(
      wrongView.locator(`.sidebar-item[data-tid="${parent}"]`),
      parent,
    );
    // master ask-answer.spec.ts:1143
    await expect(
      currentMessageList(view)
        .getByText("recovered-answer", { exact: true })
        .last(),
    ).toBeVisible();
    const childView = await taskView(client, 2);
    // strengthen: S1 master ask-answer.spec.ts:1143
    await expect(
      toolResult(childView, "Ask").getByText("recovered-answer", {
        exact: true,
      }),
    ).toBeVisible();
  },
);

harnessTest(
  "Ask/Answer: self Ask is rejected",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'reply with "self-ask-root-ready"',
    );
    await waitForReply(client, tid, "self-ask-root-ready");
    const view = await taskView(client, tid);
    // master ask-answer.spec.ts:1154
    await expect(
      currentMessageList(view)
        .getByText("self-ask-root-ready", { exact: true })
        .last(),
    ).toBeVisible();
    client.sendMessage(tid, `call ask ${tid} hello`);
    await waitForError(
      client,
      tid,
      "Ask",
      /ask target must be a different task/i,
    );
    // master ask-answer.spec.ts:1164
    await expect(
      currentMessageList(view)
        .getByText(/ask target must be a different task/i)
        .last(),
    ).toBeVisible();
    // strengthen: S4 master ask-answer.spec.ts:1170
    await expect(
      view.locator(`.sidebar-item[data-tid="${tid}"]`),
    ).toBeVisible();
    // master ask-answer.spec.ts:1170
    await expect(
      view.locator(`.sidebar-item[data-tid="${tid}"] .task-type-icon.waiting`),
    ).not.toBeVisible();
  },
);

harnessTest(
  "Ask/Answer: invalid Ask target returns error",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call ask 999 hello",
    );
    await waitForError(client, tid, "Ask", /not found/i);
    // master ask-answer.spec.ts:1187
    await expect(
      currentMessageList(await taskView(client, tid))
        .getByText(/not found/i)
        .last(),
    ).toBeVisible();
  },
);

harnessTest(
  "Ask/Answer: simultaneous questions from two children both arrive",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call 2 tasks research call ask what approach?",
    );
    const children = await client.waitFor(
      "both sub-tasks",
      () => {
        const children = client.childTids(parent, "subtask");
        return children.length === 2 ? children : undefined;
      },
    );
    await waitForReply(client, parent, "Done.");

    const first = await waitForResultItem(
      client,
      parent,
      ["cydo:Task"],
      "question",
      (item) => item.message === "what approach?",
    );
    assert.ok(
      toolResults(client, parent, "cydo:Task").some((result) =>
        /"events"\s*:\s*\[/.test(
          [extractResultText(result.content), JSON.stringify(result.toolResult)].join("\n"),
        ),
      ),
    );
    const carrierItems = toolResults(client, parent, "cydo:Task")
      .map(getCydoTaskResultItems)
      .find((items) =>
        items?.some(
          (item) =>
            (item as ResultItem).status === "question" &&
            (item as ResultItem).qid === first.qid,
        ),
      );
    const [firstLaunched, lastLaunched] = [...children].sort((a, b) => a - b);
    assert.deepEqual(carrierItems?.slice(0, 2), [
      {
        tasks: [firstLaunched, lastLaunched],
        status: "in_progress",
        note:
          `Sub-tasks ${firstLaunched} and ${lastLaunched} have started. Their results arrive together once all of them have finished, and ` +
          "will be returned by a later waiting CyDo call, " +
          "or delivered to you as a system message when you end your turn. " +
          "Ending your turn does not end your task while they are pending.",
      },
      first,
    ]);
    const { qid: firstQid, tid: firstChild } = first;
    assert.ok(typeof firstQid === "number" && typeof firstChild === "number");
    const secondChild = children.find((child) => child !== firstChild)!;
    const secondQid = await client.waitFor("second question delivered to parent", () => {
      const row = toolResults(client, parent, "cydo:Task")
        .flatMap((result) => (getCydoTaskResultItems(result) ?? []) as ResultItem[])
        .find((item) => item.status === "question" && item.tid === secondChild &&
          item.message === "what approach?");
      return row
        ? row.qid
        : questionQid(client.tasks.get(parent), secondChild, "what approach?");
    });
    assert.ok(secondQid > firstQid);
    await client.waitForTurnIdle(parent);

    client.sendMessage(parent, `call answer ${firstQid} answer one`);
    await waitForResultItem(
      client,
      parent,
      ["cydo:Answer"],
      "delivered",
      (item) => item.qid === firstQid,
    );
    await client.waitForTurnIdle(parent);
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
    );
    await client.waitFor(
      "questioning child exists",
      () => client.tasks.get(3)?.parentTid === parent,
    );
    const current = await taskView(client, parent);
    // master ask-answer.spec.ts:1342
    await current
      .locator('.sidebar-item[data-tid="3"]')
      .waitFor({ state: "visible" });
    // master ask-answer.spec.ts:1345
    // strengthen: S3 master ask-answer.spec.ts:1345
    const view = await follow(
      current.locator('.sidebar-item[data-tid="1"]'),
      parent,
    );
    await waitForResultItem(
      client,
      parent,
      ["cydo:Task"],
      "question",
      (item) => item.tid === 3 && item.message === "am I doing this right?",
    );
    // master ask-answer.spec.ts:1351
    await expect(
      currentMessageList(view).getByText("am I doing this right?").last(),
    ).toBeVisible();
    // strengthen: S1 master ask-answer.spec.ts:1351
    await expect(toolResult(view, "Task")).toContainText(
      "am I doing this right?",
    );
    await waitForReply(client, parent, "Done.");
    // master ask-answer.spec.ts:1362
    await expect(
      currentMessageList(view).getByText("Done.", { exact: true }).last(),
    ).toBeVisible();

    client.sendMessage(parent, "call ask 2 hey are you done?");
    // master ask-answer.spec.ts:1377
    await expect(
      view.locator('.sidebar-item[data-tid="1"] .task-type-icon.waiting'),
    ).toBeVisible();
    await killTask(client, 2);
  },
);

harnessTest(
  "Ask/Answer: Ask to busy (waiting) sub-task is enqueued",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call busy-child-test",
    );
    await client.waitFor(
      "grandchild exists under the waiting child",
      () => client.tasks.get(4)?.parentTid === 2,
    );
    const current = await taskView(client, parent);
    // master ask-answer.spec.ts:1456
    await current
      .locator('.sidebar-item[data-tid="4"]')
      .waitFor({ state: "visible" });
    // master ask-answer.spec.ts:1461
    // strengthen: S3 master ask-answer.spec.ts:1461
    const view = await follow(
      current.locator('.sidebar-item[data-tid="1"]'),
      parent,
    );
    await waitForReply(client, parent, "Done.");
    // master ask-answer.spec.ts:1467
    await expect(
      currentMessageList(view).getByText("Done.", { exact: true }).last(),
    ).toBeVisible();

    const beforeAsk = client.frames.length;
    client.sendMessage(parent, "call ask 2 hey are you done?");
    // master ask-answer.spec.ts:1479
    await client.waitFor(
      "parent enters waiting after asking the busy child",
      () =>
        client.frames
          .slice(beforeAsk)
          .some(
            (frame) =>
              "type" in frame &&
              (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
              frame.task.tid === parent &&
              frame.task.status === "waiting",
          ),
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
    // master ask-answer.spec.ts:1487
    assert.equal(typeof question.qid, "number");
    client.killTask(4, "task");
    await client.waitFor("stalled grandchild exits after Kill", () =>
      client.tasks.get(4)?.alive === false,
    );
  },
);

harnessTest(
  "Ask/Answer: Answer with invalid qid returns error",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call answer 999 hello",
    );
    await waitForError(client, tid, "Answer", /unknown question/i);
    // master ask-answer.spec.ts:1845
    await expect(
      currentMessageList(await taskView(client, tid))
        .getByText(/unknown question/i)
        .last(),
    ).toBeVisible();
  },
);
