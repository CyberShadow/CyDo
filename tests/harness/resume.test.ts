import { toolResult } from "../../web/src/headless/renderedTools";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  expect,
  rescope,
  type ProbeView,
} from "../../web/src/headless/locator";
import type { HarnessClient } from "../../web/src/headless/client";
import {
  follow,
  messageListView,
  taskView,
  welcomeView,
} from "../../web/src/headless/render";
import type { TaskCatalogRow } from "../../web/src/protocol";
import { computeStatusClass } from "../../web/src/taskStatus";
import {
  extractResultText,
  getCydoTaskResultItems,
  parseCydoTaskResult,
} from "../../web/src/toolResultFields";
import type { TaskState, ToolResultContent } from "../../web/src/types";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { type AgentType, waitsForCydoCalls } from "../lib/agent";
import { waitForOutcome } from "../lib/cydo-outcome";
import {
  codexRolloutRecordsIfPresent,
  defaultBackendDbPath,
  findTaskSession,
  historyPathForTask,
  historyRecordsIfPresent,
  opencodeAssistantRecords,
  queryLiveBackendDb,
  readHistoryFile,
} from "../lib/history";
import type { TestBackend } from "../lib/backend";
import { blockedCommand } from "../lib/blocked-command";
import {
  assertNoRequestBeforePrompt,
  originalGeminiPrompt,
  readGeminiRequests,
} from "../lib/gemini-capture";
import { harnessTest, waitForTurnAfterSystemMessage } from "../lib/harness";
import {
  assistantText,
  currentMessageList,
  expectVisibleToolCall,
  sidebarTaskByLabel,
  waitForSidebarTask,
} from "../lib/rendered-fixtures";
import { fillComposer } from "../lib/session-lifecycle";

async function reconnectAndRestore(client: HarnessClient, ...tids: number[]) {
  const cursor = client.frames.length;
  await client.reconnect();
  const restored = new Map<number, TaskCatalogRow>();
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
  if (agentType === "opencode")
    return (opencodeAssistantRecords(tid) ?? []).flatMap((row) =>
      row.content.filter(
        (block) => block.type === "text" && block.text?.includes("Done."),
      ),
    ).length;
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
      content?: string;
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
      case "agy":
        if (row.type === "PLANNER_RESPONSE" && row.content?.includes("Done."))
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
  await reconnectAndRestore(client, tid);
  return { priorReplies };
}

async function openRestoredTask(
  client: HarnessClient,
  tid: number,
  label: string,
) {
  const welcome = welcomeView(client);
  await waitForSidebarTask(welcome, label);
  return follow(
    welcome.locator(".sidebar-item .sidebar-label", { hasText: label }),
    tid,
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
      )[0]?.status === "completed",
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
  const row = sidebarTaskByLabel(await taskView(client, parent), title);
  // master resume.spec.ts:233
  await expect(row).toBeVisible();
  const tid = Number(await row.getAttribute("data-tid"));
  assert.ok(client.childTids(parent, "subtask").includes(tid));
  return { row, tid };
}

async function waitForRunningChild(
  client: HarnessClient,
  parent: number,
  title: string,
) {
  const { row, tid } = await waitForChildWithTitle(client, parent, title);
  // master resume.spec.ts:234
  // strengthen: S3 master resume.spec.ts:234
  const child = await follow(row, tid);
  // master resume.spec.ts:256
  await expect(row.locator(".task-type-icon.processing")).toBeVisible();
  // master resume.spec.ts:259
  await expectVisibleToolCall(child, "sleep 20");
  return tid;
}

function waitForSettlement(client: HarnessClient, tid: number) {
  return waitForTask(client, tid, `task ${tid} settles`, (task) =>
    ["completed", "resumable"].includes(computeStatusClass(task)),
  );
}

function repliesAfter(
  client: HarnessClient,
  view: ProbeView,
  tid: number,
  label: string,
) {
  const recovery = client.systemMessages(tid, label)[0];
  if (!recovery) return Promise.resolve(0);
  return view
    .locator(
      `#${CSS.escape(`msg-${recovery.id}`)} ~ .message-wrapper [data-testid="assistant-text"]`,
      { hasText: "Done." },
    )
    .count();
}

function waitForReplyAfter(
  client: HarnessClient,
  view: ProbeView,
  tid: number,
  label: string,
  priorReplies: number,
  maxPriorReplies: 0 | 1,
) {
  assert.ok(
    priorReplies <= maxPriorReplies,
    `persisted pre-recovery reply count ${priorReplies} exceeds scenario limit ${maxPriorReplies}`,
  );
  const replies = view.locator('[data-testid="assistant-text"]', {
    hasText: "Done.",
  });
  return client.waitFor(`task ${tid} replies after ${label}`, async () => {
    if (client.systemMessages(tid, label).length === 0) return false;
    const after = await repliesAfter(client, view, tid, label);
    assert.equal(
      (await replies.count()) - after,
      priorReplies,
      "pre-recovery reply count matches persisted history",
    );
    assert.ok(after <= 1, "expected at most one recovery reply");
    return after === 1;
  });
}

function hasResultField(item: unknown, field: string, value: string | number) {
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
    let view = await taskView(client, tid);
    // master resume.spec.ts:297
    await expect(assistantText(view, "restart-alive")).toBeVisible();
    // master resume.spec.ts:300
    await expect(view.locator(".message.assistant-message")).toHaveCount(1);

    await client.waitFor("native restart-alive turn end", () => {
      if (agentType === "opencode")
        return opencodeAssistantRecords(tid)?.some((row) =>
          row.finish === "stop" && row.content.some(
            (block) => block.type === "text" && block.text?.includes("restart-alive"),
          ),
        );
      return historyRecordsIfPresent(tid)?.some((row) => {
        switch (agentType) {
          case "agy":
            return (
              row.type === "PLANNER_RESPONSE" &&
              row.content?.includes("restart-alive")
            );
          case "pi":
            return (
              row.type === "message" &&
              row.message.role === "assistant" &&
              row.message.stopReason === "stop" &&
              row.message.content.some((block: NativeText) =>
                block.text?.includes("restart-alive"),
              )
            );
          case "claude":
            return (
              row.type === "assistant" &&
              !row.isSidechain &&
              row.message.stop_reason === "end_turn" &&
              row.message.content.some((block: NativeText) =>
                block.text?.includes("restart-alive"),
              )
            );
          case "copilot":
          case "codex":
            return row.type === "assistant.turn_end";
        }
      });
    });
    if (agentType === "pi" || agentType === "agy" || agentType === "opencode")
      await client.waitForTurnIdle(tid);
    const beforeRestart = backend.pid;
    await restart(client, backend, tid);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    // master resume.spec.ts:311
    // master resume.spec.ts:312
    // strengthen: S3 master resume.spec.ts:312
    view = await openRestoredTask(client, tid, "restart-alive");
    const resumeBtn = view.locator(".btn-banner-resume");
    // master resume.spec.ts:319
    if (await resumeBtn.isVisible()) {
      await expect(resumeBtn).toBeEnabled();
      // master resume.spec.ts:323
      client.resumeTask(tid);
      // master resume.spec.ts:324
      await expect(view.locator(".btn-banner-stop")).toBeVisible();
    }
    // master resume.spec.ts:328
    await expect(assistantText(view, "restart-alive")).toBeVisible();
    // master resume.spec.ts:329
    await expect(view.locator(".message.assistant-message")).toHaveCount(1);

    const beforeResumeRestart = backend.pid;
    const restored = await restart(client, backend, tid);
    assert.notEqual(backend.pid, beforeResumeRestart, "backend must restart");
    assert.equal(
      restored.get(tid)!.isProcessing ?? false,
      false,
      "idle task must not be processing after restart",
    );
    // master resume.spec.ts:336
    // master resume.spec.ts:337
    // strengthen: S3 master resume.spec.ts:337
    view = await openRestoredTask(client, tid, "restart-alive");
    // master resume.spec.ts:342
    await expect(assistantText(view, "restart-alive")).toBeVisible();
    assert.equal(client.systemMessages(tid, "Restart nudge").length, 0);
    // master resume.spec.ts:349
    await expect(view.locator(".message.assistant-message")).toHaveCount(1);
  },
);

harnessTest(
  "MCP tools work after backend restart",
  {},
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(agentType, 'reply with "mcp-ready"');
    // master resume.spec.ts:366
    await expect(
      assistantText(await taskView(client, tid), "mcp-ready"),
    ).toBeVisible();
    // The mcp-ready reply anchors the turn that must finish before restart.
    await client.waitForTurnIdle(tid);
    const beforeRestart = backend.pid;
    await restart(client, backend, tid);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    const welcome = welcomeView(client);
    // master resume.spec.ts:371
    await waitForSidebarTask(welcome, "mcp-ready");
    // master resume.spec.ts:372
    // strengthen: S3 master resume.spec.ts:372
    const view = await follow(
      welcome.locator(".sidebar-item .sidebar-label", { hasText: "mcp-ready" }),
      tid,
    );
    // master resume.spec.ts:379
    await expect(view.locator(".input-textarea:visible").first()).toBeEnabled();
    const prompt = 'call task research reply with "sub-task-done"';
    await fillComposer(client, tid, prompt);
    // master resume.spec.ts:382
    await expect(view.locator(".btn-send:visible").first()).toBeEnabled();
    // Clear the draft saved by fillComposer before sending the raw message.
    client.saveDraft(tid, "");
    client.sendMessage(tid, prompt);
    if (waitsForCydoCalls(agentType)) {
      await waitForTaskResult(client, tid, "sub-task-done");
      // master resume.spec.ts:388
      await expect(
        view
          .locator("[data-testid='tool-result']")
          .getByText("sub-task-done", { exact: true }),
      ).toBeVisible();
    } else {
      await waitForOutcome(client, agentType, tid, "cydo:Task", {
        status: "success",
        summary: "sub-task-done",
      });
      // The results message is a collapsed divider; waitForOutcome read it.
      await expect(
        view.locator(".system-user-label", { hasText: /^Sub-task results$/ }),
      ).toBeVisible();
    }
    assert.equal(client.systemMessages(tid, "Restart nudge").length, 0);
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
    let view = await taskView(client, parent);
    // master resume.spec.ts:451
    await expect(view.locator('.sidebar-item[data-tid="2"]')).toBeVisible();
    // master resume.spec.ts:452
    // strengthen: S3 master resume.spec.ts:452
    view = await follow(view.locator('.sidebar-item[data-tid="1"]'), parent);
    await client.waitFor("parent receives the original question", () =>
      client
        .toolBlocks(parent, "cydo:Task")
        .some((block) =>
          getCydoTaskResultItems(block.result)?.some((item) =>
            hasResultField(item, "message", "restart-interrupted-question"),
          ),
        ),
    );
    // master resume.spec.ts:455
    await expect(
      currentMessageList(view)
        .getByText("restart-interrupted-question", { exact: true })
        .last(),
    ).toBeVisible();
    // The question arrived in the parent's Task result. Let that turn finish
    // so the parent restores alive and runs only the restored question turn.
    await client.waitForTurnIdle(parent);
    const beforeRestart = backend.pid;
    await restart(client, backend, parent, child);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    view = await taskView(client, parent);
    // master resume.spec.ts:464
    await expect(view.locator('.sidebar-item[data-tid="1"]')).toBeVisible();
    // master resume.spec.ts:465
    await expect(view.locator('.sidebar-item[data-tid="2"]')).toBeVisible();
    // master resume.spec.ts:466
    // strengthen: S3 master resume.spec.ts:466
    view = await follow(view.locator('.sidebar-item[data-tid="1"]'), parent);

    // The restored question and its reply anchor the recovery turn.
    await waitForTurnAfterSystemMessage(client, parent, "Question from task");
    assert.equal(
      client.systemMessages(parent, "Restart nudge").length,
      0,
      "parent must restore alive, without a nudge",
    );

    const start = client.frames.length;
    client.sendMessage(parent, `call ask ${child} restart-follow-up`);
    // master resume.spec.ts:471
    const qid = await client.waitFor("Ask refuses pending question", () => {
      for (const frame of client.frames.slice(start)) {
        if (!("event" in frame) || frame.tid !== parent) continue;
        const event = frame.event;
        if (event.type !== "item/result" || !event.is_error) continue;
        const text = extractResultText(event.content as ToolResultContent);
        const match = text?.match(
          /Ask refused: you have not answered question qid=(\d+) from task \d+\. Answer that question first/,
        );
        if (match) return match[1];
      }
      return undefined;
    });
    await client.waitForTurnIdle(parent);
    client.sendMessage(parent, `call answer ${qid} restart-reply`);
    // master resume.spec.ts:474
    await expect(
      view
        .locator('.sidebar-item[data-tid="2"]')
        .locator(".task-type-icon.completed, .task-type-icon.resumable"),
    ).toBeVisible();
    // master resume.spec.ts:477
    // strengthen: S3 master resume.spec.ts:477
    view = await follow(view.locator('.sidebar-item[data-tid="1"]'), parent);
    // The Answer result anchors the parent's turn with the child's outcome.
    await client.waitFor("parent receives the child's successful outcome", () =>
      client.toolBlocks(parent, "cydo:Answer").some((block) =>
        getCydoTaskResultItems(block.result)?.some((item) =>
          hasResultField(item, "status", "success") &&
          hasResultField(item, "tid", child),
        ),
      ),
    );
    await client.waitForTurnIdle(parent);

    const updateStart = client.frames.length;
    client.sendMessage(parent, `call ask ${child} restart-follow-up`);
    // master resume.spec.ts:481
    await client.waitFor("parent processes follow-up Ask while waiting", () =>
      client.frames
        .slice(updateStart)
        .some(
          (frame) =>
            "type" in frame &&
            (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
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
    const followUpAnswer = view
      .locator('[data-tid="1"] .message-list')
      .getByText("follow-up-answered", { exact: true })
      .last();
    // master resume.spec.ts:494
    await expect(followUpAnswer).toBeVisible();
    // strengthen: S1 master resume.spec.ts:494
    await expect(
      toolResult(view, "Ask")
        .getByText("follow-up-answered", { exact: true })
        .last(),
    ).toBeVisible();
  },
);

harnessTest(
  "active task receives nudge and continues after restart",
  {},
  async ({ client, agentType, backend }) => {
    const command = blockedCommand(backend.wsDir, "active-restart", "sleep 20");
    const { prompt } = command;
    const tid = await client.createTask(agentType, prompt);
    // master resume.spec.ts:515
    await expect(
      (await taskView(client, tid)).locator(".tool-call", {
        hasText: "sleep 20",
      }),
    ).toBeVisible();
    // strengthen: wait for the command-start marker before restarting
    await expect(
      (await taskView(client, tid)).locator(".tool-call", {
        hasText: command.started,
      }),
    ).toBeVisible();
    await command.waitForStart(client);
    assert.equal(
      queryLiveBackendDb<{ status: string }>(
        `${backend.workDir}/data/cydo/cydo.db`,
        `SELECT status FROM tasks WHERE tid = ${tid}`,
      )[0]?.status,
      "active",
    );
    assert.equal(client.tasks.get(tid)?.isProcessing, true);
    const beforeRestart = backend.pid;
    client.disconnect();
    await backend.stop();
    const capture =
      agentType === "agy"
        ? {
            ...originalGeminiPrompt(prompt),
            restartOffset: readGeminiRequests().length,
          }
        : undefined;
    const priorReplies = persistedReplyCount(tid, agentType);
    await backend.start();
    await reconnectAndRestore(client, tid);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    const welcome = welcomeView(client);
    // master resume.spec.ts:526
    await expect(welcome.locator(".sidebar-item")).toHaveCount(1);
    // master resume.spec.ts:529
    // strengthen: S3 master resume.spec.ts:529
    const view = await follow(welcome.locator(".sidebar-item").first(), tid);
    // The restart interrupts the blocked command before it can produce a reply.
    await waitForReplyAfter(
      client,
      view,
      tid,
      "Restart nudge",
      priorReplies,
      0,
    );
    // master resume.spec.ts:533
    await expect(assistantText(view, "Done.")).toBeVisible();
    if (capture)
      assertNoRequestBeforePrompt(
        capture.original,
        capture.restartOffset,
        "Restart nudge",
      );
  },
);

// Claude-only: exercises the CLI background_tasks_changed event and restart
// nudge for an interrupted background command (520f5d2f).
harnessTest(
  "task waiting for a background command is nudged after restart",
  {
    claudeProtocol: {
      expect: [
        "control_request/hook_callback",
        "system/task_started",
        "system/task_notification",
        "system/background_tasks_changed",
      ],
    },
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
      let view = await taskView(client, tid);
      // master resume.spec.ts:557
      await expect(
        view.locator(".sidebar-item .task-type-icon.waiting"),
      ).toBeVisible();
      // rescope: V1 master resume.spec.ts:560
      await expect(
        rescope(
          view.activePane.locator('[data-testid="assistant-text"]:visible', {
            hasText: "Done.",
          }),
          "restart-background-before",
        ),
      ).toHaveCount(2);
      const beforeRestart = backend.pid;
      await restart(client, backend, tid);
      assert.notEqual(backend.pid, beforeRestart, "backend must restart");
      const welcome = welcomeView(client);
      // master resume.spec.ts:564
      await expect(welcome.locator(".sidebar-item")).toHaveCount(1);
      // master resume.spec.ts:565
      // strengthen: S3 master resume.spec.ts:565
      view = await follow(welcome.locator(".sidebar-item").first(), tid);
      await client.waitFor(
        "reply after restart nudge",
        async () =>
          (await repliesAfter(client, view, tid, "Restart nudge")) > 0,
      );
      // rescope: V1 master resume.spec.ts:569
      await expect(
        rescope(
          view.activePane.locator('[data-testid="assistant-text"]:visible', {
            hasText: "Done.",
          }),
          "restart-background-after",
        ),
      ).toHaveCount(3);
      // master resume.spec.ts:570
      await expect(
        view.locator(".sidebar-item .task-type-icon.alive"),
      ).toBeVisible();
    } finally {
      rmSync(fifo, { force: true });
    }
  },
);

harnessTest(
  "sub-task result delivered to parent after backend restart",
  {},
  async ({ client, agentType, backend }) => {
    const command = blockedCommand(backend.wsDir, "child-restart", "sleep 10");
    const prompt = `call task research ${command.prompt}`;
    const parent = await client.createTask(agentType, prompt);
    const child = await waitForChild(client, parent);
    // master resume.spec.ts:596
    await expect(
      (await taskView(client, child)).locator(".tool-call:visible", {
        hasText: "sleep 10",
      }),
    ).toBeVisible();
    // strengthen: wait for the command-start marker before restarting
    await expect(
      (await taskView(client, child)).locator(".tool-call", {
        hasText: command.started,
      }),
    ).toBeVisible();
    await command.waitForStart(client);
    const beforeRestart = backend.pid;
    client.disconnect();
    await backend.stop();
    const capture =
      agentType === "agy"
        ? {
            parent: originalGeminiPrompt(prompt),
            child: originalGeminiPrompt(command.prompt),
            restartOffset: readGeminiRequests().length,
          }
        : undefined;
    const priorReplies = persistedReplyCount(parent, agentType);
    await backend.start();
    await reconnectAndRestore(client, parent);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    const taskItems = welcomeView(client).locator(
      ".sidebar-item:not(.sidebar-new-task)",
    );
    // master resume.spec.ts:609
    await expect(taskItems).toHaveCount(1);
    // master resume.spec.ts:610
    // strengthen: S3 master resume.spec.ts:610
    const view = await follow(taskItems.last(), parent);
    // master resume.spec.ts:613
    if (waitsForCydoCalls(agentType))
      await expect(assistantText(view, "Done.")).toBeVisible();
    else
      await waitForTurnAfterSystemMessage(client, parent, "Sub-task results");
    // The parent can acknowledge the pending single child once before stop.
    await waitForReplyAfter(
      client,
      view,
      parent,
      "Sub-task results",
      priorReplies,
      1,
    );
    if (capture) {
      // The parent receives the batch after the child's recovery turn completes.
      assertNoRequestBeforePrompt(
        capture.parent.original,
        capture.restartOffset,
        "Sub-task results",
      );
      assertNoRequestBeforePrompt(
        capture.child.original,
        capture.restartOffset,
        "Restart nudge",
      );
    }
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
    const command = blockedCommand(backend.wsDir, "batch-restart", "sleep 20");
    const parent = await client.createTask(
      agentType,
      `call 2 tasks research ${command.prompt}`,
    );
    // master resume.spec.ts:633
    await expect(
      (await taskView(client, parent)).locator(
        ".sidebar-item:not(.sidebar-new-task)",
      ),
    ).toHaveCount(3);
    // master resume.spec.ts:636
    await waitForRunningChild(client, parent, "Test task 1");
    // master resume.spec.ts:637
    await waitForRunningChild(client, parent, "Test task 2");

    const beforeRestart = backend.pid;
    const { priorReplies } = await restartAndCountReplies(
      client,
      backend,
      parent,
      agentType,
    );
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    const taskItems = welcomeView(client).locator(
      ".sidebar-item:not(.sidebar-new-task)",
    );
    // master resume.spec.ts:645
    await expect(taskItems).toHaveCount(1);
    // master resume.spec.ts:646
    // strengthen: S3 master resume.spec.ts:646
    const view = await follow(taskItems.last(), parent);
    // master resume.spec.ts:649
    await expect(assistantText(view, "Done.")).toBeVisible();
    // The waiting parent can acknowledge its pending batch once before stop.
    await waitForReplyAfter(
      client,
      view,
      parent,
      "Sub-task results",
      priorReplies,
      1,
    );
    // sendPreparedKnownSystemMessage moves the waiting parent to active
    // (app.d:4028) and turn completion publishes an intermediate active,
    // non-processing snapshot before settleIdle pumps the mailbox
    // (task_runner.d:3425-3428,4176-4181). Only after pump() finds nothing
    // queued does onTurnIdle transition the parent to alive
    // (tools/backend.d:2076-2079).
    await client.waitForTurnIdle(parent, (t) => t.status === "alive");
    // master resume.spec.ts:656
    await expect(view.locator(".message.assistant-message")).toHaveCount(2);
  },
);

harnessTest(
  "restart does not import an in-flight Copilot title session",
  {
    only: ["copilot"],
    because: "Copilot one-shots use a separate native state directory",
  },
  async ({ client, agentType, backend }) => {
    const titleFixture = "http://127.0.0.1:9001/held-restart-title";
    const tid = await client.createTask(
      agentType,
      'reply with "title-restart-isolation-fixture"',
    );
    await client.waitFor("held Copilot title one-shot", async () =>
      (await fetch(titleFixture)).status === 204 ? true : undefined,
    );
    client.disconnect();
    const stopped = backend.stop();
    await fetch(titleFixture, { method: "POST" });
    await stopped;

    await backend.start();
    const restored = await reconnectAndRestore(client, tid);
    assert.deepEqual([...restored.keys()], [tid]);
  },
);

harnessTest(
  "waiting parent retains pre-restart completed child in batch results",
  {},
  async ({ client, agentType, backend }) => {
    const parent = await client.createTask(
      agentType,
      "call partial-restart-batch",
    );
    const slow = await waitForRunningChild(client, parent, "Slow child");
    const { tid: fast } = await waitForChildWithTitle(
      client,
      parent,
      "Fast child",
    );
    await expect(
      (await taskView(client, parent)).locator(
        ".sidebar-item:not(.sidebar-new-task)",
      ),
    ).toHaveCount(3);
    await waitForPersistedCompletion(client, backend, fast);
    await waitForSettlement(client, fast);

    const beforeRestart = backend.pid;
    await restart(client, backend, parent);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    const batch = await waitForRecoveredBatch(client, parent);
    assert.ok(batch.includes(fast));
    assert.ok(batch.includes(slow));
    await expect(
      welcomeView(client).locator(".sidebar-item:not(.sidebar-new-task)"),
    ).toHaveCount(1);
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
    await expect(
      (await taskView(client, parent)).locator(
        '[data-testid="assistant-text"]',
        {
          hasText: "restart-parent-ready",
        },
      ),
    ).toBeVisible();
    const answerer = await client.createTask(
      agentType,
      'reply with "restart-answerer-ready"',
    );
    await expect(
      (await taskView(client, answerer)).locator(
        '[data-testid="assistant-text"]',
        {
          hasText: "restart-answerer-ready",
        },
      ),
    ).toBeVisible();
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

    const { tid: waiting } = await waitForChildWithTitle(
      client,
      parent,
      "Waiting child",
    );
    const { tid: fast } = await waitForChildWithTitle(
      client,
      parent,
      "Fast child",
    );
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
    const answerLabel = `Answer to your question ${qid} from task`;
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
    // master resume.spec.ts:838
    await expect(
      assistantText(await taskView(client, parent), "parent-ready"),
    ).toBeVisible();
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
    await reconnectAndRestore(client, parent);
    // master resume.spec.ts:861
    // master resume.spec.ts:862
    // strengthen: S3 master resume.spec.ts:862
    const view = await openRestoredTask(client, parent, "parent-ready");
    // The only initial reply is parent-ready, and the batch is seeded offline.
    await waitForReplyAfter(
      client,
      view,
      parent,
      "Sub-task results",
      priorReplies,
      0,
    );
    // master resume.spec.ts:867
    await expect(assistantText(view, "Done.")).toBeVisible();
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
    let view = await taskView(client, tid);
    // master resume.spec.ts:885
    await expect(assistantText(view, "deferred-history-check")).toBeVisible();
    // master resume.spec.ts:887
    const model = await view
      .locator(".task-bar:visible .banner-model")
      .textContent();
    // master resume.spec.ts:888
    assert.ok(model, "expected a non-empty rendered model before restart");

    await client.waitFor("native deferred-history-check turn completion", () =>
      codexRolloutRecordsIfPresent(
        tid,
        defaultBackendDbPath,
        "/tmp/codex-test-home",
      )?.some(
        (row) =>
          row.type === "event_msg" &&
          row.payload.type === "task_complete" &&
          row.payload.last_agent_message?.includes("deferred-history-check"),
      ),
    );
    const cursor = client.frames.length;
    const beforeRestart = backend.pid;
    await restart(client, backend, tid);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    // master resume.spec.ts:936
    // master resume.spec.ts:937
    // strengthen: S3 master resume.spec.ts:937
    view = await openRestoredTask(client, tid, "deferred-history-check");
    // master resume.spec.ts:944
    await expect(assistantText(view, "deferred-history-check")).toBeVisible();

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
        // master resume.spec.ts:955
        assert.equal(sessionInits, 1);
        // master resume.spec.ts:956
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
    // master resume.spec.ts:949
    // master resume.spec.ts:950
    assert.ok(replays > 0);
    assert.equal(replaying, false);
    // master resume.spec.ts:959
    await expect(view.locator(".task-bar:visible .banner-model")).toHaveText(
      model,
    );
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
    const command = blockedCommand(backend.wsDir, "respawn-restart", "sleep 20");
    const parent = await client.createTask(
      agentType,
      `RESPAWN-AFTER-RESUME call 2 tasks research ${command.prompt}`,
    );
    // master resume.spec.ts:987
    await expect(
      (await taskView(client, parent)).locator(
        ".sidebar-item:not(.sidebar-new-task)",
      ),
    ).toHaveCount(3);
    // master resume.spec.ts:988
    await waitForRunningChild(client, parent, "Test task 1");
    // master resume.spec.ts:989
    await waitForRunningChild(client, parent, "Test task 2");

    const beforeRestart = backend.pid;
    await restart(client, backend, parent);
    assert.notEqual(backend.pid, beforeRestart, "backend must restart");
    const welcome = welcomeView(client);
    const lastRow = welcome
      .locator(".sidebar-item:not(.sidebar-new-task)")
      .last();
    // master resume.spec.ts:1000
    await expect(lastRow).toBeVisible();
    // master resume.spec.ts:1001
    // strengthen: S3 master resume.spec.ts:1001
    const view = await follow(lastRow, parent);
    await client.waitFor(
      "parent receives recovered batch",
      () => client.systemMessages(parent, "Sub-task results").length > 0,
    );
    await waitForTaskResult(client, parent, "respawn-child-done");
    // master resume.spec.ts:1005
    await expect(
      view
        .locator(`${view.pane} .message-list`)
        .getByText("respawn-child-done", { exact: true }),
    ).toBeVisible();
    // strengthen: S1 master resume.spec.ts:1005
    await expect(
      toolResult(view, "Task").getByText("respawn-child-done", { exact: true }),
    ).toBeVisible();
  },
);

harnessTest(
  "reopening a task killed right after session init answers the follow-up",
  {},
  async ({ client, agentType }) => {
    let piTurnGate: string | undefined;
    if (agentType === "pi") {
      const agentDir = process.env.PI_CODING_AGENT_DIR;
      assert.ok(agentDir, "PI_CODING_AGENT_DIR is required");
      piTurnGate = join(agentDir, "early-kill-turn-started");
      const extensions = join(agentDir, "extensions");
      mkdirSync(extensions, { recursive: true });
      writeFileSync(join(extensions, "early-kill.ts"), `
        import { existsSync, writeFileSync } from "node:fs";
        export default function (pi) {
          pi.on("turn_start", () => {
            const gate = ${JSON.stringify(piTurnGate)};
            if (existsSync(gate)) return;
            writeFileSync(gate, "");
            return new Promise(() => {});
          });
        }
      `);
    }
    const tid = await client.createTask(
      agentType,
      "stall session before response headers",
    );
    await client.waitFor("first session init", () =>
      client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "session/init",
      ),
    );

    if (piTurnGate !== undefined) {
      const gate = piTurnGate;
      // The hook holds Pi's first turn after RPC acceptance and before journaling.
      // Wait for CyDo to record acceptance so Kill leaves an accepted, unsaved task.
      await client.waitFor("Pi first turn and recorded prompt acceptance", () =>
        existsSync(gate) && client.tasks.get(tid)?.firstSubmissionAccepted === true,
      );
    }

    const killCursor = client.frames.length;
    client.killTask(tid, "task");
    const deadTask = await client.waitFor(
      "terminal killed task update",
      () =>
        client.frames
          .slice(killCursor)
          .flatMap((frame) =>
            "type" in frame &&
            (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
            frame.task.tid === tid &&
            !frame.task.alive &&
            frame.task.status === "failed"
              ? [frame.task]
              : [],
          )[0],
    );

    if (agentType === "pi") assert.equal(deadTask.resumable ?? false, false);

    const view = await messageListView(client, tid);
    // The terminal task update can arrive before the history replay containing
    // the notice. Read the rendered history after that replay completes.
    const reopened = await client.reloadHistory(tid);
    const notice = deadTask.resumable
      ? view.getByText("Conversation not saved", { exact: true })
      : view.getByText(
          "The agent stopped before it saved this conversation. " +
            (reopened.error
              ? "The earlier prompt was not delivered."
              : "Your next message starts a new conversation without the earlier prompt."),
          { exact: true },
        );
    if (deadTask.resumable) await expect(notice).toHaveCount(0);
    else await expect(notice).toBeVisible();

    const sessionId = deadTask.resumable
      ? findTaskSession(tid, defaultBackendDbPath)?.sessionId
      : undefined;
    const reopenCursor = client.frames.length;
    const followUp = 'reply with "follow-up-replied"';
    client.seal(tid, client.tasks.get(tid)!.draftRev, followUp);
    const reopenedExit = () =>
      client.frames.slice(reopenCursor).flatMap((frame) =>
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "process/exit"
          ? [frame.event]
          : [],
      )[0];
    const returnedFollowUp = () =>
      client.frames.slice(reopenCursor).flatMap(
        (frame) =>
          "type" in frame &&
          frame.type === "draft_updated" &&
          frame.tid === tid &&
          frame.op === "return" &&
          frame.prefix === followUp
            ? [frame]
            : [],
      )[0];
    await client.waitFor("follow-up reply, composer return, or process exit", async () =>
      (await assistantText(view, /^follow-up-replied$/).count()) > 0 ||
      returnedFollowUp() !== undefined ||
      reopenedExit() !== undefined,
    );
    // Capture the refused session ID from each agent's diagnostic.
    const resumeRefusals: Partial<Record<AgentType, RegExp>> = {
      claude: /No conversation found with session ID: (\S+)/,
      codex: /rollout at \S+-([0-9a-f-]{36})\.jsonl is empty|no rollout found for thread id (\S+)/,
      copilot: /Session (\S+) has no saved events/,
    };
    const refusal = resumeRefusals[agentType];
    if ((reopenedExit() || returnedFollowUp()) && refusal) {
      assert.equal(
        deadTask.resumable,
        true,
        `only a stored session ID is refused: ${returnedFollowUp()?.reason}`,
      );
      assert.ok(sessionId, "expected a stored native session ID before reopening");
      const matchesRefusal = (message: string) => {
        const match = refusal.exec(message);
        return (match?.[1] ?? match?.[2]) === sessionId;
      };
      await client.waitFor("resume refusal returns the follow-up", () => {
        const task = client.tasks.get(tid);
        return task?.serverDraft === followUp && matchesRefusal(task.error ?? "");
      });
      const returned = client.frames
        .slice(reopenCursor)
        .filter(
          (frame) =>
            "type" in frame &&
            frame.type === "draft_updated" &&
            frame.tid === tid &&
            frame.op === "return",
        );
      assert.equal(returned.length, 1);
      const reloadCursor = client.frames.length;
      await client.reloadHistory(tid);
      assert.ok(
        client.frames.slice(reloadCursor).some((frame) => {
          if (!("event" in frame) || frame.tid !== tid) return false;
          const { event } = frame;
          if (event.type === "cydo/task_diagnostic") {
            // Startup diagnostics are escaped by markdownLiteral.
            const message = event.body.replace(/&#(\d+);/g, (_, code: string) =>
              String.fromCharCode(Number(code)),
            );
            return matchesRefusal(message);
          }
          return event.type === "turn/result" && event.errors?.some(matchesRefusal);
        }),
        "Reloaded history should retain the launch refusal",
      );
      return;
    }
    assert.equal(
      returnedFollowUp(),
      undefined,
      `follow-up returned to the composer: ${returnedFollowUp()?.reason}`,
    );
    assert.equal(reopenedExit(), undefined, "process exited before replying");
    await expect(assistantText(view, /^follow-up-replied$/)).toBeVisible();

    await client.waitForTurnIdle(tid);
    client.closeStdin(tid);
    const exit = await client.waitFor("reopened process exit", reopenedExit);
    assert.equal(exit.code, 0);
  },
);

harnessTest(
  "correlated Resume follows the started catalog row",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, 'Please reply with "Done."');
    await client.waitFor("assistant reply", () =>
      client.tasks
        .get(tid)
        ?.messages.some((message) => message.type === "result"),
    );
    await client.waitForTurnIdle(tid);
    client.closeStdin(tid);
    await client.waitFor("stopped resumable session", () => {
      const task = client.tasks.get(tid);
      return task?.resumable && !task.alive;
    });

    const start = client.frames.length;
    const correlation_id = crypto.randomUUID();
    client.send({ type: "resume", tid, correlation_id });
    const result = await client.waitFor("Resume result", () =>
      client.frames
        .slice(start)
        .find(
          (frame) =>
            "type" in frame &&
            frame.type === "task_write_result" &&
            frame.tid === tid &&
            frame.correlation_id === correlation_id,
        ),
    );
    assert.ok("type" in result && result.type === "task_write_result");
    assert.equal(result.error, undefined);
    const frames = client.frames.slice(start);
    const row = frames.findIndex(
      (frame) =>
        "type" in frame &&
        (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
        frame.task.tid === tid &&
        frame.task.alive &&
        frame.task.status === "alive",
    );
    assert.ok(row >= 0 && row < frames.indexOf(result));
  },
);
