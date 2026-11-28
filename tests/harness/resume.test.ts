import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { rmSync } from "node:fs";
import { setTimeout as delay } from "node:timers/promises";
import type { HarnessClient } from "../../web/src/headless/client";
import { TaskModel } from "../../web/src/headless/taskModel";
import { buildTree, flattenTree } from "../../web/src/sidebarLayout";
import type { TaskListEntry } from "../../web/src/protocol";
import {
  canKillTask,
  canResumeTask,
  computeStatusClass,
} from "../../web/src/taskStatus";
import {
  extractResultText,
  getCydoTaskResultItems,
  parseCydoTaskResult,
} from "../../web/src/toolResultFields";
import type { TaskState, ToolResultContent } from "../../web/src/types";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import type { AgentType } from "../lib/agent";
import { historyPathForTask, readHistoryFile } from "../lib/history";
import type { TestBackend } from "../lib/backend";
import { queryLiveBackendDb } from "../lib/history";
import { harnessTest } from "../lib/harness";

async function reconnectAndRestore(client: HarnessClient, ...tids: number[]) {
  const cursor = client.frames.length;
  await client.reconnect();
  const restored = new Map<number, TaskListEntry>();
  for (const frame of client.frames.slice(cursor)) {
    if (!("type" in frame) || frame.type !== "tasks_list") continue;
    for (const task of frame.tasks) restored.set(task.tid, task);
    if (frame.complete) break;
  }
  for (const tid of tids) {
    assert.ok(
      restored.has(tid),
      `task ${tid} missing from the reconnect task list`,
    );
  }
  await Promise.all(tids.map((tid) => client.reloadHistory(tid)));
  return restored;
}

async function restart(
  client: HarnessClient,
  backend: TestBackend,
  ...tids: number[]
) {
  client.disconnect();
  await backend.restart();
  return reconnectAndRestore(client, ...tids);
}

type NativeText = { type: string; text?: string };

function persistedReplyCount(tid: number, agentType: AgentType) {
  const raw = readHistoryFile(historyPathForTask(tid));
  const lines = raw.split("\n");
  // Like the rollout reader, omit a torn record at the end of a killed session.
  if (!raw.endsWith("\n")) lines.pop();
  let count = 0;
  for (const line of lines.filter(Boolean)) {
    const row = JSON.parse(line) as {
      type: string;
      isSidechain?: boolean;
      parent_tool_use_id?: string | null;
      message?: { content: NativeText[] };
      payload?: { type: string; role: string; content: NativeText[] };
      data?: { content: string };
    };
    switch (agentType) {
      case "claude":
        if (
          row.type === "assistant" &&
          !row.isSidechain &&
          !row.parent_tool_use_id
        )
          count += row.message!.content.filter(
            (block) => block.type === "text" && block.text?.includes("Done."),
          ).length;
        break;
      case "codex":
        if (
          row.type === "response_item" &&
          row.payload?.type === "message" &&
          row.payload.role === "assistant"
        )
          count += row.payload.content.filter(
            (block) =>
              block.type === "output_text" && block.text?.includes("Done."),
          ).length;
        break;
      case "copilot":
        if (
          row.type === "assistant.message" &&
          row.data!.content.includes("Done.")
        )
          count++;
        break;
    }
  }
  return count;
}

async function restartAndCountReplies(
  client: HarnessClient,
  backend: TestBackend,
  tid: number,
  agentType: AgentType,
) {
  client.disconnect();
  await backend.stop();
  const priorReplies = persistedReplyCount(tid, agentType);
  await backend.start();
  const restored = await reconnectAndRestore(client, tid);
  return { priorReplies, restored };
}

function assertRestoredTitle(
  restored: ReadonlyMap<number, TaskListEntry>,
  tid: number,
  label: string,
) {
  const matches = [...restored.values()].filter((task) =>
    task.title?.includes(label),
  );
  assert.deepEqual(
    matches.map((task) => task.tid),
    [tid],
    `restored title ${label}`,
  );
}

function waitForTask(
  client: HarnessClient,
  tid: number,
  label: string,
  match: (task: TaskState) => boolean,
) {
  return client.waitFor(label, () => {
    const task = client.tasks.get(tid);
    return task && match(task) ? task : undefined;
  });
}

async function waitForRecoveredBatch(client: HarnessClient, tid: number) {
  const message = await client.waitForOne("Sub-task results", () =>
    client.systemMessages(tid, "Sub-task results"),
  );
  const body = canonicalUserTextFromDisplayMessage(message);
  const payload = /<task_results>\n([\s\S]*?)\n<\/task_results>/.exec(
    body,
  )?.[1];
  assert.ok(payload, "Expected a recovered task_results payload");
  const results = parseCydoTaskResult(payload);
  assert.ok(
    results &&
      results.some((item) =>
        hasResultField(item, "summary", "first-child-done"),
      ),
  );
  return results.map((item) => {
    assert.ok(
      item &&
        typeof item === "object" &&
        "tid" in item &&
        typeof item.tid === "number",
    );
    return item.tid;
  });
}

function database(backend: TestBackend, statement: string) {
  return execFileSync(
    "sqlite3",
    [`${backend.workDir}/data/cydo/cydo.db`, statement],
    { encoding: "utf8" },
  ).trim();
}

function waitForPersistedCompletion(
  client: HarnessClient,
  backend: TestBackend,
  tid: number,
) {
  return client.waitFor(
    `database marks task ${tid} completed`,
    () =>
      queryLiveBackendDb<{ status: string }>(
        `${backend.workDir}/data/cydo/cydo.db`,
        `SELECT status FROM tasks WHERE tid = ${tid}`,
      )[0]?.status ===
      "completed",
  );
}

function waitForChild(client: HarnessClient, parent: number) {
  return client.waitFor(
    `task ${parent} has a child`,
    () => client.childTids(parent, "subtask")[0],
  );
}

async function waitForChildWithTitle(
  client: HarnessClient,
  parent: number,
  title: string,
) {
  const [tid, task] = await client.waitForOne(title, () =>
    [...client.tasks].filter(([, task]) => task.title?.includes(title)),
  );
  assert.equal(task.parentTid, parent);
  return tid;
}

async function waitForRunningChild(
  client: HarnessClient,
  parent: number,
  title: string,
) {
  const child = await waitForChildWithTitle(client, parent, title);
  await waitForTask(
    client,
    child,
    `${title} is processing`,
    (task) => computeStatusClass(task) === "processing",
  );
  await client.waitForOne("sleep 20 shell call", () =>
    client.shellCommands(child, "sleep 20"),
  );
  return child;
}

function waitForSettlement(client: HarnessClient, tid: number) {
  return waitForTask(client, tid, `task ${tid} settles`, (task) =>
    ["completed", "resumable"].includes(computeStatusClass(task)),
  );
}

// Each cell configures one workspace with one test repository. WelcomePage
// renders its roots (and any unexpected ungrouped roots) on page.goto("/").
function assertHomeTasks(
  restored: ReadonlyMap<number, TaskListEntry>,
  ...expected: number[]
) {
  const roots = [...restored.values()]
    .filter((task) => !task.parent_tid)
    .map((task) => task.tid);
  assert.deepEqual(
    roots.sort((a, b) => a - b),
    expected.sort((a, b) => a - b),
  );
}

// The same single-project fixture makes the full task map the active project's
// Sidebar input. Pass it through the shared row projection before counting.
function sidebarRowIds(
  states: ReadonlyMap<number, TaskState>,
  selected: number,
) {
  const tasks = [...states]
    .sort(([a], [b]) => a - b)
    .map(([tid, task]) => ({ ...task, tid }));
  return flattenTree(buildTree(tasks), String(selected), [], false).flatMap(
    (row) => (row.kind === "ordinary" ? [row.id] : []),
  );
}

function assertSidebarTasks(
  client: HarnessClient,
  selected: number,
  ...expected: number[]
) {
  assert.deepEqual(
    sidebarRowIds(client.tasks, selected).sort(),
    expected.map(String).sort(),
  );
}

function repliesAfter(client: HarnessClient, tid: number, label: string) {
  const recovery = client.systemMessages(tid, label)[0];
  return recovery
    ? client
        .assistantTexts(tid, recovery)
        .filter((text) => text.includes("Done."))
    : [];
}

function waitForReplyAfter(
  client: HarnessClient,
  tid: number,
  label: string,
  priorReplies: number,
  maxPriorReplies: 0 | 1,
) {
  assert.ok(
    priorReplies <= maxPriorReplies,
    `persisted pre-recovery reply count ${priorReplies} exceeds scenario limit ${maxPriorReplies}`,
  );
  // Replay can include a legitimate pre-restart Done. Check that prefix
  // against the stopped agent's native history and require one recovery reply.
  return client.waitForOne(`task ${tid} replies after ${label}`, () => {
    if (client.systemMessages(tid, label).length === 0) return [];
    const after = repliesAfter(client, tid, label);
    const all = client
      .assistantTexts(tid)
      .filter((text) => text.includes("Done."));
    assert.equal(
      all.length - after.length,
      priorReplies,
      "pre-recovery reply count matches persisted history",
    );
    return after;
  });
}

function hasResultField(item: unknown, field: string, value: string) {
  return (
    typeof item === "object" &&
    item !== null &&
    (item as Record<string, unknown>)[field] === value
  );
}

function waitForTaskResult(
  client: HarnessClient,
  tid: number,
  summary: string,
) {
  return client.waitForOne(`task ${tid} gets child result ${summary}`, () =>
    client
      .toolBlocks(tid, "cydo:Task")
      .flatMap((block) => getCydoTaskResultItems(block.result) ?? [])
      .filter((item) => hasResultField(item, "summary", summary)),
  );
}

// Codex excluded: the original resume suite skipped Codex as a historical
// lane restriction (1623dc71).
harnessTest(
  "idle task is not nudged after resume + restart",
  {
    except: ["codex"],
    because: "Historical lane restriction from 1623dc71",
  },
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "restart-alive"',
    );
    await client.waitForAssistantText(tid, "restart-alive");
    assert.equal(client.assistantMessageCount(tid), 1);

    // The native writer can finish after the turn-complete notification.
    await delay(1_000);
    const beforeRestart = backend.pid;
    const restored = await restart(client, backend, tid);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    assertRestoredTitle(restored, tid, "restart-alive");
    const task = client.tasks.get(tid)!;
    if (canResumeTask(task)) client.resumeTask(tid);
    await waitForTask(
      client,
      tid,
      "task can be killed after resume",
      canKillTask,
    );
    await client.waitForAssistantText(tid, "restart-alive");
    assert.equal(client.assistantMessageCount(tid), 1);

    const beforeResumeRestart = backend.pid;
    const restoredAgain = await restart(client, backend, tid);
    assert.notEqual(backend.pid, beforeResumeRestart, "backend must restart");
    assertRestoredTitle(restoredAgain, tid, "restart-alive");
    await client.waitForAssistantText(tid, "restart-alive");
    await delay(5_000);
    assert.equal(client.systemMessages(tid, "Restart nudge").length, 0);
    assert.equal(client.assistantMessageCount(tid), 1);
  },
);

harnessTest(
  "MCP tools work after backend restart",
  {},
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(agentType, 'reply with "mcp-ready"');
    await client.waitForAssistantText(tid, "mcp-ready");
    const beforeRestart = backend.pid;
    const restored = await restart(client, backend, tid);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    assertRestoredTitle(restored, tid, "mcp-ready");
    client.sendMessage(tid, 'call task research reply with "sub-task-done"');
    await waitForTaskResult(client, tid, "sub-task-done");
  },
);

// Codex only: reproduces interrupted Ask delivery in the Codex restart path
// (47035fc3).
harnessTest(
  "Answer a restored child question before asking the child a follow-up",
  {
    only: ["codex"],
    because: "Reproduces interrupted Ask delivery in the Codex restart path",
  },
  async ({ client, agentType, backend }) => {
    const parent = await client.createTask(
      agentType,
      "call task research call ask restart-interrupted-question",
    );
    const child = await waitForChild(client, parent);
    await client.waitFor("parent receives the original question", () =>
      client
        .toolBlocks(parent, "cydo:Task")
        .some((block) =>
          getCydoTaskResultItems(block.result)?.some((item) =>
            hasResultField(item, "message", "restart-interrupted-question"),
          ),
        ),
    );
    const beforeRestart = backend.pid;
    const restored = await restart(client, backend, parent, child);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    const restoredModel = new TaskModel();
    restoredModel.applyControl({
      type: "tasks_list",
      tasks: [...restored.values()],
      complete: true,
    });
    const rows = sidebarRowIds(restoredModel.tasks, parent);
    assert.ok(rows.includes(String(parent)) && rows.includes(String(child)));

    const start = client.frames.length;
    client.sendMessage(parent, `call ask ${child} restart-follow-up`);
    const qid = await client.waitFor("Ask refuses pending question", () => {
      for (const frame of client.frames.slice(start)) {
        if (!("event" in frame) || frame.tid !== parent) continue;
        const event = frame.event;
        if (event.type !== "item/result" || !event.is_error) continue;
        const text = extractResultText(event.content as ToolResultContent);
        const match = text?.match(
          /Sub-task has a pending question \(qid=(\d+)\)\. Use Answer/,
        );
        if (match) return match[1];
      }
      return undefined;
    });
    await client.waitForTurnIdle(parent, 540_000);
    client.sendMessage(parent, `call answer ${qid} restart-reply`);
    await waitForSettlement(client, child);
    await client.waitForTurnIdle(parent, 540_000);

    const updateStart = client.frames.length;
    client.sendMessage(parent, `call ask ${child} restart-follow-up`);
    await client.waitFor("parent processes follow-up Ask while waiting", () =>
      client.frames
        .slice(updateStart)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "task_updated" &&
            frame.task.tid === parent &&
            frame.task.status === "waiting" &&
            frame.task.isProcessing,
        ),
    );
    await client.waitFor("parent receives follow-up answer", () =>
      client
        .toolBlocks(parent, "cydo:Ask")
        .some((block) =>
          getCydoTaskResultItems(block.result)?.some((item) =>
            hasResultField(item, "message", "follow-up-answered"),
          ),
        ),
    );
  },
);

harnessTest(
  "active task receives nudge and continues after restart",
  {},
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(agentType, "run command sleep 20");
    await client.waitForOne("sleep 20 shell call", () =>
      client.shellCommands(tid, "sleep 20"),
    );
    assert.equal(
      queryLiveBackendDb<{ status: string }>(
        `${backend.workDir}/data/cydo/cydo.db`,
        `SELECT status FROM tasks WHERE tid = ${tid}`,
      )[0]?.status,
      "active",
    );
    assert.equal(client.tasks.get(tid)?.isProcessing, true);
    const beforeRestart = backend.pid;
    const { restored, priorReplies } = await restartAndCountReplies(
      client,
      backend,
      tid,
      agentType,
    );
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    assertHomeTasks(restored, tid);
    // The restart interrupts the active sleep before it can produce a reply.
    await waitForReplyAfter(client, tid, "Restart nudge", priorReplies, 0);
  },
);

// Claude-only: exercises the CLI background_tasks_changed event and restart
// nudge for an interrupted background command (520f5d2f).
harnessTest(
  "task waiting for a background command is nudged after restart",
  {
    only: ["claude"],
    because: "Exercises Claude background_tasks_changed and its restart nudge",
  },
  async ({ client, agentType, backend }) => {
    const fifo = `/tmp/bgw-${crypto.randomUUID()}`;
    try {
      const tid = await client.createTask(
        agentType,
        `run detached command mkfifo ${fifo} && read r < ${fifo}`,
      );
      await waitForTask(
        client,
        tid,
        "task waits for the background command",
        (task) => computeStatusClass(task) === "waiting",
      );
      await client.waitFor(
        "2 Done. texts",
        () =>
          client.assistantTexts(tid).filter((text) => text.includes("Done."))
            .length === 2,
      );
      const beforeRestart = backend.pid;
      const restored = await restart(client, backend, tid);
      assert.notEqual(backend.pid, beforeRestart, "backend must restart");
      assertHomeTasks(restored, tid);
      await client.waitFor(
        "reply after restart nudge",
        () => repliesAfter(client, tid, "Restart nudge").length > 0,
      );
      await client.waitFor(
        "3 Done. texts",
        () =>
          client.assistantTexts(tid).filter((text) => text.includes("Done."))
            .length === 3,
      );
      await waitForTask(
        client,
        tid,
        "task is idle after the nudge",
        (task) => computeStatusClass(task) === "alive",
      );
    } finally {
      rmSync(fifo, { force: true });
    }
  },
);

// Copilot's completeOneShot can leave its title-prompt session on disk
// across a restart. Discovery lists it as a second top-level task.
harnessTest(
  "sub-task result delivered to parent after backend restart",
  {
    except: ["copilot"],
    because:
      "Copilot title-prompt sessions can appear as additional top-level tasks after restart",
  },
  async ({ client, agentType, backend }) => {
    const parent = await client.createTask(
      agentType,
      "call task research run command sleep 10",
    );
    const child = await waitForChild(client, parent);
    await client.waitForOne("sleep 10 shell call", () =>
      client.shellCommands(child, "sleep 10"),
    );
    const beforeRestart = backend.pid;
    const { restored, priorReplies } = await restartAndCountReplies(
      client,
      backend,
      parent,
      agentType,
    );
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    // The parent can acknowledge the pending single child once before stop.
    await waitForReplyAfter(
      client,
      parent,
      "Sub-task results",
      priorReplies,
      1,
    );
    assertHomeTasks(restored, parent);
  },
);

// Codex 0.171 thread/items/list returns only the user message from the
// interrupted turn after restart, dropping the in-flight Task tool call.
// Copilot replay emits the Task start without a turn boundary, merging
// the resumed reply into the pre-restart assistant message (4a6a10bd).
harnessTest(
  "waiting parent receives batch results after restart",
  {
    only: ["claude"],
    because:
      "Codex loses the interrupted Task tool call and Copilot merges assistant messages",
  },
  async ({ client, agentType, backend }) => {
    const parent = await client.createTask(
      agentType,
      "call 2 tasks research run command sleep 20",
    );
    const first = await waitForRunningChild(client, parent, "Test task 1");
    const second = await waitForRunningChild(client, parent, "Test task 2");
    assertSidebarTasks(client, parent, parent, first, second);

    const beforeRestart = backend.pid;
    const { restored, priorReplies } = await restartAndCountReplies(
      client,
      backend,
      parent,
      agentType,
    );
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    // The waiting parent can acknowledge its pending batch once before stop.
    await waitForReplyAfter(
      client,
      parent,
      "Sub-task results",
      priorReplies,
      1,
    );
    assertHomeTasks(restored, parent);
    await delay(3_000);
    assert.equal(client.assistantMessageCount(parent), 2);
  },
);

// Copilot's completeOneShot destroys its SDK session only on completion.
// Restarting before then leaves the persisted title-prompt session visible
// to native-session discovery as an importable top-level task.
harnessTest(
  "waiting parent retains pre-restart completed child in batch results",
  {
    except: ["copilot"],
    because:
      "Copilot title-prompt sessions can appear as importable top-level tasks after restart",
  },
  async ({ client, agentType, backend }) => {
    const parent = await client.createTask(
      agentType,
      "call partial-restart-batch",
    );
    const slow = await waitForRunningChild(client, parent, "Slow child");
    const fast = await waitForChildWithTitle(client, parent, "Fast child");
    assertSidebarTasks(client, parent, parent, fast, slow);
    await waitForPersistedCompletion(client, backend, fast);
    await waitForSettlement(client, fast);

    const beforeRestart = backend.pid;
    const restored = await restart(client, backend, parent);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    const batch = await waitForRecoveredBatch(client, parent);
    assert.ok(batch.includes(fast));
    assert.ok(batch.includes(slow));
    assertHomeTasks(restored, parent);
  },
);

// Exercises restart delivery of Claude-created questions and their native history.
harnessTest(
  "restart restores a partial batch and outstanding questions",
  {
    only: ["claude"],
    because:
      "Exercises restart delivery of Claude-created questions and their native history",
  },
  async ({ client, agentType, backend }) => {
    const parent = await client.createTask(
      agentType,
      'reply with "restart-parent-ready"',
    );
    await client.waitForAssistantText(parent, "restart-parent-ready");
    const answerer = await client.createTask(
      agentType,
      'reply with "restart-answerer-ready"',
    );
    await client.waitForAssistantText(answerer, "restart-answerer-ready");
    await client.createTask(
      agentType,
      `call ask ${parent} restart-unanswered-question`,
    );
    await client.waitFor(
      "parent has the unanswered question",
      () =>
        client.systemMessages(parent, "restart-unanswered-question").length ===
        1,
    );
    await waitForTask(
      client,
      parent,
      "parent is alive",
      (task) => computeStatusClass(task) === "alive",
    );
    client.sendMessage(parent, "call partial-restart-batch-with-ask");

    const waiting = await waitForChildWithTitle(
      client,
      parent,
      "Waiting child",
    );
    const fast = await waitForChildWithTitle(client, parent, "Fast child");
    await waitForTask(
      client,
      waiting,
      "waiting child is waiting",
      (task) => computeStatusClass(task) === "waiting",
    );
    await waitForSettlement(client, fast);
    await waitForTask(
      client,
      parent,
      "parent is waiting",
      (task) => computeStatusClass(task) === "waiting",
    );
    await client.waitForOne("answerer receives pending question", () =>
      client.systemMessages(answerer, "restart-answer-pending"),
    );

    // Pin the interruption between Answer write-through and delivery settlement.
    await waitForPersistedCompletion(client, backend, fast);
    const beforeRestart = backend.pid;
    client.disconnect();
    await backend.stop();
    let qid: string;
    try {
      qid = database(
        backend,
        `UPDATE questions SET answer = 'restart-recorded-answer'
      WHERE asker_tid = ${waiting} AND text = 'restart-answer-pending'
        AND answer IS NULL AND cancelled = 0 RETURNING qid;`,
      );
      assert.match(qid, /^\d+$/);
    } finally {
      await backend.start();
    }
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    await reconnectAndRestore(client, parent, waiting);
    await client.waitFor(
      "original and restored questions",
      () =>
        client.systemMessages(parent, "restart-unanswered-question").length ===
        2,
    );
    const batch = await waitForRecoveredBatch(client, parent);
    assert.equal(client.systemMessages(parent, "Sub-task results").length, 1);
    assert.deepEqual(batch, [waiting, fast]);
    assert.equal(client.systemMessages(parent, "Restart nudge").length, 0);
    const answerLabel = `Answer to your question ${qid}`;
    await client.waitFor(answerLabel, () =>
      client.systemMessages(waiting, answerLabel).some((message) =>
        canonicalUserTextFromDisplayMessage(message)
          .split("\n")
          .some((line) =>
            parseCydoTaskResult(line)?.some((item) =>
              hasResultField(item, "message", "restart-recorded-answer"),
            ),
          ),
      ),
    );
    assert.equal(client.systemMessages(waiting, answerLabel).length, 1);
  },
);

harnessTest(
  "waiting parent with completed children gets results after restart",
  {},
  async ({ client, agentType, backend }) => {
    const parent = await client.createTask(
      agentType,
      'reply with "parent-ready"',
    );
    await client.waitForAssistantText(parent, "parent-ready");
    const beforeRestart = backend.pid;
    client.disconnect();
    await backend.stop();
    const priorReplies = persistedReplyCount(parent, agentType);
    // Set up a completed child whose batch has not yet been delivered.
    database(
      backend,
      `UPDATE tasks SET status='waiting' WHERE tid=${parent};
    INSERT INTO tasks (workspace, project_path, agent_type, status, description, task_type, parent_tid, relation_type)
    VALUES ('local', '/tmp/cydo-test-workspace', 'claude', 'completed', 'fake child', 'research', ${parent}, 'subtask');
    INSERT OR IGNORE INTO task_deps (parent_tid, child_tid, batch_id, ordinal) VALUES (${parent}, last_insert_rowid(), 2, 0);`,
    );
    await backend.start();
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    const restored = await reconnectAndRestore(client, parent);
    assertRestoredTitle(restored, parent, "parent-ready");
    // The only initial reply is parent-ready, and the batch is seeded offline.
    await waitForReplyAfter(
      client,
      parent,
      "Sub-task results",
      priorReplies,
      0,
    );
  },
);

// Codex only: asserts the deferred history watermark for Codex session/init
// (435fff5c).
harnessTest(
  "deferred history: no duplicate session/init on Codex resume after restart",
  {
    only: ["codex"],
    because: "Asserts the deferred history watermark for Codex session/init",
  },
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(
      agentType,
      'reply with "deferred-history-check"',
    );
    await client.waitForAssistantText(tid, "deferred-history-check");
    const model = client.tasks.get(tid)?.sessionInfo?.model;
    assert.ok(model);

    await delay(2_000);
    const cursor = client.frames.length;
    const beforeRestart = backend.pid;
    const restored = await restart(client, backend, tid);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    assertRestoredTitle(restored, tid, "deferred-history-check");
    await client.waitForAssistantText(tid, "deferred-history-check");

    let replays = 0;
    let sessionInits = 0;
    let modelSeen = false;
    let replaying = false;
    for (const frame of client.frames.slice(cursor)) {
      if (!("tid" in frame) || frame.tid !== tid) continue;
      if ("type" in frame && frame.type === "task_history_start") {
        assert.equal(replaying, false);
        replaying = true;
        sessionInits = 0;
        modelSeen = false;
      } else if ("type" in frame && frame.type === "task_history_end") {
        assert.equal(replaying, true);
        // Driver history supplies the single session/init in replay.
        // The history pipeline drops the resumed session's duplicate.
        assert.equal(sessionInits, 1);
        assert.equal(modelSeen, true);
        replaying = false;
        replays++;
      } else if (replaying && "event" in frame) {
        if (frame.event.type === "session/init") sessionInits++;
        if (
          frame.event.type === "session/metadata" &&
          frame.event.model === model
        )
          modelSeen = true;
      }
    }
    assert.ok(replays > 0);
    assert.equal(replaying, false);
    assert.equal(client.tasks.get(tid)?.sessionInfo?.model, model);
  },
);

// Claude-only mock fixture: Anthropic alone finds the original prompt canary
// on the resume turn and spawns the follow-up child (0f80c1c6).
harnessTest(
  "resumed waiting parent can create a sub-task after batch delivery",
  {
    only: ["claude"],
    because:
      "Only the Anthropic mock finds the original prompt canary on the resume turn",
  },
  async ({ client, agentType, backend }) => {
    const parent = await client.createTask(
      agentType,
      "RESPAWN-AFTER-RESUME call 2 tasks research run command sleep 20",
    );
    const first = await waitForRunningChild(client, parent, "Test task 1");
    const second = await waitForRunningChild(client, parent, "Test task 2");
    assertSidebarTasks(client, parent, parent, first, second);

    const beforeRestart = backend.pid;
    await restart(client, backend, parent);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    await client.waitFor(
      "parent receives recovered batch",
      () => client.systemMessages(parent, "Sub-task results").length > 0,
    );
    await waitForTaskResult(client, parent, "respawn-child-done");
  },
);
