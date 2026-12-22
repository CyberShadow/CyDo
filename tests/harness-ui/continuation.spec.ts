import { existsSync } from "node:fs";
import { readMockCapture } from "../../web/src/test-support/appendLogs";
import type { TaskCreatedMessage, TaskCatalogRow, TaskReloadMessage } from "../../web/src/protocol";
import { blockedCommand } from "../lib/blocked-command";
import { assertPiContinuationHistory, lookupTaskSession } from "../lib/history";
import {
  test,
  expect,
  enterSession,
  taskPane,
  sendMessage,
  steerMessage,
  assistantText,
  anthropicPromptRequest,
  currentTaskTid,
  historyPathForTask,
  readHistoryFile,
  responseTimeout,
  killResumableTask,
} from "./fixtures";

type JsonRecord = Record<string, unknown>;
type ResponsesItem = {
  type: string;
  role?: string;
  name?: string;
  namespace?: string;
  call_id?: string;
  output?: unknown;
  content?: Array<{ text?: string }>;
};
type ResponsesRequest = {
  input: ResponsesItem[];
  threadId: string | null;
  userText: string | null;
};

function responsesCapture() {
  const read = () => readMockCapture<ResponsesRequest>("openai");
  const start = read().length;
  return () => read().slice(start);
}

type ContinuationTool = "SwitchMode" | "Handoff";
type ContinuationReload = Pick<TaskReloadMessage, "tid">;

const rejectedContinuationHistoryFragments = [
  "The user doesn't want to proceed with this tool use",
  "[Request interrupted by user",
  "aborted by user after",
  "<turn_aborted>",
  '"toolDenialKind"',
];

function isJsonRecord(value: unknown): value is JsonRecord {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function requireJsonRecord(value: unknown, label: string): JsonRecord {
  if (!isJsonRecord(value)) throw new Error(`${label} must be a JSON object`);
  return value;
}

function requireJsonString(value: unknown, label: string): string {
  if (typeof value !== "string" || value.length === 0)
    throw new Error(`${label} must be a non-empty string`);
  return value;
}

function parseHistoryJsonl(rawHistory: string): JsonRecord[] {
  return rawHistory
    .split("\n")
    .filter((line) => line.length > 0)
    .map((line, index) =>
      requireJsonRecord(JSON.parse(line) as unknown, `JSONL line ${index + 1}`),
    );
}

function exactlyOne<T>(items: T[], label: string): T {
  expect(items, label).toHaveLength(1);
  return items[0]!;
}

function continuationReloadFromFrame(
  frame: JsonRecord,
): ContinuationReload | undefined {
  if (
    frame.type !== "task_reload" ||
    frame.reason !== "continuation" ||
    typeof frame.tid !== "number"
  ) {
    return undefined;
  }
  return { tid: frame.tid };
}

function assertAcceptedContinuationText(text: string, prefix: string) {
  expect(text.startsWith(prefix), `Expected ${prefix} success text`).toBe(true);
  expect(text).toContain("' accepted.");
}

function assertClaudeContinuationResult(
  rows: JsonRecord[],
  tool: ContinuationTool,
  successPrefix: string,
) {
  const toolUses: JsonRecord[] = [];
  for (const row of rows) {
    if (row.type !== "assistant" || !isJsonRecord(row.message)) continue;
    const content = row.message.content;
    if (!Array.isArray(content)) continue;
    for (const block of content) {
      if (
        isJsonRecord(block) &&
        block.type === "tool_use" &&
        block.name === `mcp__cydo__${tool}`
      ) {
        toolUses.push(block);
      }
    }
  }

  const toolUse = exactlyOne(toolUses, `Expected one Claude ${tool} tool_use`);
  const toolUseId = requireJsonString(toolUse.id, `Claude ${tool} tool_use id`);
  const toolResults: JsonRecord[] = [];
  for (const row of rows) {
    if (row.type !== "user" || !isJsonRecord(row.message)) continue;
    const content = row.message.content;
    if (!Array.isArray(content)) continue;
    for (const block of content) {
      if (
        isJsonRecord(block) &&
        block.type === "tool_result" &&
        block.tool_use_id === toolUseId
      ) {
        toolResults.push(block);
      }
    }
  }

  const toolResult = exactlyOne(
    toolResults,
    `Expected one Claude ${tool} tool_result for ${toolUseId}`,
  );
  assertAcceptedContinuationText(
    requireJsonString(toolResult.content, `Claude ${tool} tool result content`),
    successPrefix,
  );
}

function assertCopilotSwitchModeCorrection(
  rawHistory: string,
  wrapper: string,
  preface: string,
  promptTemplate: string,
) {
  const rows = parseHistoryJsonl(rawHistory);
  const start = exactlyOne(
    rows.filter(
      (row) =>
        row.type === "tool.execution_start" &&
        isJsonRecord(row.data) &&
        row.data.toolName === "cydo-SwitchMode",
    ),
    "Expected one Copilot cydo-SwitchMode tool.execution_start",
  );
  const startData = requireJsonRecord(start.data, "Copilot SwitchMode start data");
  const toolCallId = requireJsonString(
    startData.toolCallId,
    "Copilot SwitchMode tool call id",
  );
  const successfulCompletion = rows.some(
    (row) =>
      row.type === "tool.execution_complete" &&
      isJsonRecord(row.data) &&
      row.data.toolCallId === toolCallId &&
      row.data.success === true,
  );
  const correction = rows.findIndex(
    (row) =>
      row.type === "user.message" &&
      isJsonRecord(row.data) &&
      typeof row.data.content === "string" &&
      row.data.content.includes("Your `SwitchMode` call") &&
      row.data.content.includes("was accepted and took effect"),
  );
  const prompt = rows.findIndex(
    (row) =>
      row.type === "user.message" &&
      isJsonRecord(row.data) &&
      typeof row.data.content === "string" &&
      row.data.content.startsWith(wrapper) &&
      row.data.content.includes(preface) &&
      row.data.content.includes(promptTemplate),
  );
  expect(
    successfulCompletion,
    "Copilot leaves the interrupted call unsuccessful",
  ).toBe(false);
  expect(
    correction,
    "Correction follows the interrupted SwitchMode call",
  ).toBeGreaterThan(rows.indexOf(start));
  expect(prompt, "Continuation prompt follows the correction").toBeGreaterThan(
    correction,
  );
}

function assertRepairedContinuationHistory(
  rawHistory: string,
  tool: ContinuationTool,
) {
  const rows = parseHistoryJsonl(rawHistory);
  const successPrefix =
    tool === "SwitchMode" ? "Mode switch to '" : "Handoff to '";

  assertClaudeContinuationResult(rows, tool, successPrefix);

  for (const fragment of rejectedContinuationHistoryFragments) {
    expect(
      rawHistory,
      `Unexpected stale continuation history: ${fragment}`,
    ).not.toContain(fragment);
  }
}

// Antigravity can lose a handed-off steer on hard Kill before native consumption.
test(
  "unsent steer is either recovered into input box or shown in history after kill",
  { tag: "@no-agy" },
  async ({ page, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "unsent-steer", "sleep 20");
    await enterSession(page);

    try {
      await sendMessage(page, gate.prompt);

      await expect(
        page.locator(".tool-call", { hasText: "sleep 20" }),
      ).toBeVisible();
      await expect.poll(() => existsSync(gate.started)).toBe(true);

      await steerMessage(page, "this should be recovered");
      if (agentType === "opencode") {
        await expect(
          page.locator(".user-message:not(.pending)", {
            hasText: "this should be recovered",
          }),
        ).toBeVisible();
      }

      await killResumableTask(page, currentTaskTid(page));
      await expect(page.locator(".btn-banner-resume")).toBeVisible();
    } finally {
      gate.release();
    }

    await page.locator(".btn-banner-resume").click();
    await expect(page.locator(".btn-banner-stop")).toBeVisible();

    const input = page.locator(".input-textarea:visible").first();
    const historyMessage = page.locator(".user-message:not(.pending):visible", {
      hasText: "this should be recovered",
    });

    // OpenCode holds admitted steering in its native inbox until execution wakes.
    if (agentType === "opencode") {
      if (await input.inputValue() === "this should be recovered") return;
      if (await historyMessage.isVisible()) return;
      await sendMessage(page, 'reply with "OpenCode resumed after kill"');
      await expect(historyMessage).toBeVisible();
      return;
    }

    await expect(async () => {
      const inputValue = await input.inputValue();
      const messageVisible = await historyMessage.isVisible();
      expect(inputValue === "this should be recovered" || messageVisible).toBe(
        true,
      );
    }).toPass();
  },
);

test("handoff continuation exit navigates to grandparent, not completed parent", async ({
  page,
  agentType,
}) => {
  const captured = agentType === "codex" ? responsesCapture() : null;
  const taskCreatedEvents: Array<Pick<TaskCreatedMessage, "tid" | "parent_tid"> & Partial<Pick<TaskCreatedMessage, "relation_type">>> = [];
  const continuationReloads: ContinuationReload[] = [];
  const taskStatusUpdates: Array<Pick<TaskCatalogRow, "tid" | "status">> = [];
  const focusHints: Array<{ fromTid: number; toTid: number }> = [];
  const routeTids: Array<number | null> = [];
  page.on("framenavigated", (frame) => {
    if (frame !== page.mainFrame()) return;
    const match = new URL(frame.url()).pathname.match(/\/task\/(\d+)$/);
    const tid = match ? Number(match[1]) : null;
    if (routeTids.at(-1) !== tid) routeTids.push(tid);
  });
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const frame = JSON.parse(event.payload.toString()) as unknown;
        if (!isJsonRecord(frame)) return;
        if (
          frame.type === "task_created" &&
          typeof frame.tid === "number" &&
          typeof frame.parent_tid === "number"
        ) {
          taskCreatedEvents.push({
            tid: frame.tid,
            parent_tid: frame.parent_tid,
            relation_type:
              typeof frame.relation_type === "string"
                ? frame.relation_type
                : undefined,
          });
        } else if (
          (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
          isJsonRecord(frame.task) &&
          typeof frame.task.tid === "number" &&
          typeof frame.task.status === "string"
        ) {
          taskStatusUpdates.push({
            tid: frame.task.tid,
            status: frame.task.status as TaskCatalogRow["status"],
          });
        } else if (
          frame.type === "focus_hint" &&
          typeof frame.from_tid === "number" &&
          typeof frame.to_tid === "number"
        ) {
          focusHints.push({ fromTid: frame.from_tid, toTid: frame.to_tid });
        }
        const continuationReload = continuationReloadFromFrame(frame);
        if (continuationReload) continuationReloads.push(continuationReload);
      } catch {
        /* ignore non-JSON frames */
      }
    });
  });

  // Create root task G and enter its session.
  await enterSession(page);

  // G calls Task to create subtask A (type test_handoff).
  // A's prompt is "call handoff done test-prompt" which triggers Handoff immediately.
  // G's fiber blocks waiting for A's result, keeping G alive throughout.
  // The task is created atomically with this first message (activeTaskId === null).
  await sendMessage(
    page,
    "call task test_handoff call handoff done test-prompt",
  );

  const rootTaskTid = () => routeTids.find((tid) => tid !== null);
  await expect
    .poll(rootTaskTid, { message: "G's task route is visited" })
    .toBeDefined();
  const tidG = rootTaskTid()!;
  expect(tidG).toBeGreaterThan(0);

  // task_created is broadcast before A receives the initial prompt that calls
  // Handoff, so retain A's tid before navigation can move to its successor.
  const handingOffTasks = () =>
    taskCreatedEvents.filter(
      (event) => event.relation_type === "subtask" && event.parent_tid === tidG,
    );
  await expect(async () => {
    expect(handingOffTasks()).toHaveLength(1);
  }).toPass();
  const handingOffTid = handingOffTasks()[0]!.tid;

  // Focus hints take the browser from G to A to C, then directly back to G.
  const successorTid = () =>
    taskCreatedEvents.find(
      (task) =>
        task.relation_type === "continuation" &&
        task.parent_tid === handingOffTid,
    )?.tid;
  await expect
    .poll(successorTid, { message: "A's continuation is created" })
    .toBeDefined();
  const tidC = successorTid()!;

  await expect
    .poll(
      () =>
        taskStatusUpdates.some(
          (update) =>
            update.tid === handingOffTid && update.status === "completed",
        ),
      { message: "A is completed" },
    )
    .toBe(true);

  const item = page.locator(`.sidebar-item[data-tid="${tidC}"]`);
  await expect(
    item.locator(".task-type-icon.completed, .task-type-icon.resumable"),
    "C reaches a terminal state",
  ).toBeVisible({ timeout: responseTimeout(agentType) });

  await expect
    .poll(
      () =>
        focusHints.some((hint) => hint.fromTid === tidC && hint.toTid === tidG),
      { message: "C's batch result returns focus to G" },
    )
    .toBe(true);

  await expect
    .poll(
      () => {
        const fromC = routeTids.indexOf(tidC);
        return fromC < 0 ? "C never visited" : routeTids.slice(fromC);
      },
      { message: "route from C" },
    )
    .toEqual([tidC, tidG]);
  await expect(page).toHaveURL(new RegExp(`/task/${tidG}$`));

  await expect
    .poll(
      () => continuationReloads.some((reload) => reload.tid === handingOffTid),
      { message: "A's continuation task_reload is received" },
    )
    .toBe(true);

  if (agentType === "codex") {
    const requests = captured!();
    const source = requests.find(
      (request) =>
        request.userText?.startsWith(
          "[SYSTEM: Task prompt: conversation -> test_handoff]",
        ) && request.userText.includes("\n[TASK PROMPT]\ncall handoff done test-prompt\n"),
    );
    const successor = requests.find(
      (request) =>
        request.userText?.startsWith(
          "[SYSTEM: Handoff: test_handoff -> done]",
        ) && request.userText.includes("\n[TASK PROMPT]\ntest-prompt\n"),
    );
    expect(source?.threadId).toBeTruthy();
    expect(successor?.threadId).toBeTruthy();
    expect(successor?.threadId).not.toBe(source?.threadId);
  } else if (agentType === "pi") {
    assertPiContinuationHistory(historyPathForTask(handingOffTid), "Handoff");
  } else if (agentType === "copilot" || agentType === "opencode") {
    const source = lookupTaskSession(handingOffTid);
    const successor = lookupTaskSession(tidC);
    expect(source.sessionId).toBeTruthy();
    expect(successor.sessionId).toBeTruthy();
    expect(successor.sessionId).not.toBe(source.sessionId);
  } else if (agentType !== "agy") {
    assertRepairedContinuationHistory(
      readHistoryFile(historyPathForTask(handingOffTid)),
      "Handoff",
    );
  }

  exactlyOne(
    continuationReloads.filter((reload) => reload.tid === handingOffTid),
    "Expected one source-task continuation task_reload",
  );
});

test("handoff replay rebuilds known system message metadata", async ({
  page,
  agentType,
}) => {
  const taskCreatedEvents: Array<Pick<TaskCreatedMessage, "tid"> & Partial<Pick<TaskCreatedMessage, "relation_type">>> = [];
  const returnFocusSources = new Set<number>();
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (data.type === "task_created") {
          taskCreatedEvents.push({
            tid: data.tid,
            relation_type: data.relation_type,
          });
        } else if (data.type === "focus_hint" && data.to_tid === 1) {
          returnFocusSources.add(data.from_tid);
        }
      } catch {
        /* ignore non-JSON frames */
      }
    });
  });

  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(
    page,
    "call task test_handoff call handoff done test-prompt",
  );

  await expect(async () => {
    const continuationTask = taskCreatedEvents.find(
      (e) => e.relation_type === "continuation",
    );
    expect(continuationTask).toBeTruthy();
  }).toPass({ timeout });

  const continuationTid = taskCreatedEvents.find(
    (e) => e.relation_type === "continuation",
  )!.tid;

  await expect(
    page.locator(
      `.sidebar-item[data-tid="${continuationTid}"] .task-type-icon.completed, ` +
        `.sidebar-item[data-tid="${continuationTid}"] .task-type-icon.resumable`,
    ),
  ).toBeVisible({ timeout });

  // Settlement returns focus to the batch owner after the terminal snapshot.
  await expect
    .poll(() => returnFocusSources.has(continuationTid), { timeout })
    .toBe(true);
  await expect(page.locator('.sidebar-item[data-tid="1"].active')).toBeVisible({
    timeout,
  });

  await page.locator(`.sidebar-item[data-tid="${continuationTid}"]`).click();
  await expect(
    page.locator(`.sidebar-item[data-tid="${continuationTid}"].active`),
  ).toBeVisible({ timeout });
  await expect(
    page.locator(".system-user-message", { hasText: "Handoff: done" }).last(),
  ).toBeVisible({ timeout });

  await page.reload();
  await page.locator(`.sidebar-item[data-tid="${continuationTid}"]`).click();
  await expect(
    page.locator(`.sidebar-item[data-tid="${continuationTid}"].active`),
  ).toBeVisible({ timeout });
  await expect(
    page.locator(".system-user-message", { hasText: "Handoff: done" }).last(),
  ).toBeVisible({ timeout });
});

// Codex can exit successfully on this stall before the test clicks Kill.
test(
  "on_yield stays dormant after a failed child resumes and Ends",
  { tag: "@no-codex" },
  async ({ page, agentType }) => {
    // Keep Codex skipped for now: in this mocked stall path, Codex/mock behavior
    // is not yet deterministic enough to keep the child stalled until kill assertion.

    const taskCreatedEvents: Array<Pick<TaskCreatedMessage, "tid" | "parent_tid" | "relation_type">> = [];
    const taskUpdatedEvents: Array<Pick<TaskCatalogRow, "tid" | "alive" | "status" | "resumable">> = [];
    const returnFocusSources = new Set<number>();
    const messageTargets: number[] = [];
    page.on("websocket", (ws) => {
      ws.on("framesent", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "seal_draft") messageTargets.push(frame.tid);
      });
      ws.on("framereceived", (event) => {
        try {
          const data = JSON.parse(event.payload.toString());
          if (data.type === "task_created") {
            taskCreatedEvents.push({
              tid: data.tid,
              parent_tid: data.parent_tid,
              relation_type: data.relation_type,
            });
          } else if (data.type === "focus_hint" && data.to_tid === 1) {
            returnFocusSources.add(data.from_tid);
          } else if ((data.type === "task_updated" || data.type === "task_catalog_updated")) {
            taskUpdatedEvents.push({
              tid: data.task.tid,
              alive: data.task.alive ?? false,
              status: data.task.status,
              resumable: data.task.resumable,
            });
          }
        } catch {}
      });
    });

    await enterSession(page);

    // Create a sub-task of type test_on_yield with a stalling LLM response so
    // the sub-task stays alive long enough for us to kill it.
    await sendMessage(page, "call task test_on_yield stall session");

    // Wait for the sub-task to be created (task_created is broadcast to all clients).
    await expect(async () => {
      const subTask = taskCreatedEvents.find(
        (e) => e.relation_type === "subtask",
      );
      expect(subTask).toBeTruthy();
    }).toPass();
    const subTaskTid = taskCreatedEvents.find(
      (e) => e.relation_type === "subtask",
    )!.tid;

    await expect(
      page.locator(`.sidebar-item[data-tid="${subTaskTid}"]`),
    ).toHaveClass(/\bactive\b/);

    // Other task panes stay mounted while hidden, so scope Kill to the child.
    await killResumableTask(taskPane(page, subTaskTid), subTaskTid);

    // Wait for the sub-task to show as dead via broadcast task_updated.
    await expect(async () => {
      const deadUpdate = taskUpdatedEvents.find(
        (e) => e.tid === subTaskTid && !e.alive,
      );
      expect(deadUpdate).toBeTruthy();
    }).toPass();

    // No task_created with relation_type "continuation" should have appeared.
    const continuationCreated = taskCreatedEvents.find(
      (e) => e.relation_type === "continuation",
    );
    expect(continuationCreated).toBeFalsy();

    await expect
      .poll(() =>
        taskUpdatedEvents.some(
          (e) =>
            e.tid === subTaskTid &&
            !e.alive &&
            e.status === "failed" &&
            e.resumable,
        ),
      )
      .toBe(true);
    const item = page.locator(`.sidebar-item[data-tid="${subTaskTid}"]`);
    const child = taskPane(page, subTaskTid);
    await expect.poll(() => returnFocusSources.has(subTaskTid)).toBe(true);
    await item.click();
    await expect(item).toHaveClass(/\bactive\b/);
    await sendMessage(child, 'reply with "follow-up-replied"');
    await expect.poll(() => messageTargets.at(-1)).toBe(subTaskTid);
    await expect(
      child.getByText("follow-up-replied", { exact: true }),
    ).toBeVisible();
    await expect(item.locator(".task-type-icon.alive")).toBeVisible();
    const end = child.getByRole("button", { name: "End", exact: true });
    await expect(end).toBeVisible();
    expect(
      taskCreatedEvents.some((e) => e.relation_type === "continuation"),
    ).toBe(false);

    await end.click();
    await expect
      .poll(() =>
        taskUpdatedEvents.some(
          (e) => e.tid === subTaskTid && !e.alive && e.status === "completed",
        ),
      )
      .toBe(true);
    expect(
      taskCreatedEvents.some((e) => e.relation_type === "continuation"),
    ).toBe(false);
  },
);

test("input box stays empty after mode switch", async ({ page, agentType }) => {
  const continuationReloads: ContinuationReload[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const frame = JSON.parse(event.payload.toString()) as unknown;
        if (!isJsonRecord(frame)) return;
        const continuationReload = continuationReloadFromFrame(frame);
        if (continuationReload) continuationReloads.push(continuationReload);
      } catch {
        /* ignore non-JSON frames */
      }
    });
  });

  await enterSession(page);

  await sendMessage(page, "call switchmode plan");

  await expect(
    page.locator(".result-divider.system-user-message", {
      hasText: "Mode switch: plan",
    }),
  ).toBeVisible();

  const input = page.locator(".input-textarea:visible").first();
  await expect(input).toBeEnabled();
  await expect(input).toHaveValue("");

  await expect
    .poll(() => continuationReloads.length, {
      message: "Expected one continuation task_reload",
    })
    .toBe(1);

  await page.reload();
  await expect(
    page.locator(".result-divider.system-user-message", {
      hasText: "Mode switch: plan",
    }),
  ).toBeVisible();
  const reloadedInput = page.locator(".input-textarea:visible").first();
  await expect(reloadedInput).toBeEnabled();
  await expect(reloadedInput).toHaveValue("");
});

test("keep_context continuation injects prompt template", async ({
  page,
  agentType,
}) => {
  const captured = agentType === "codex" ? responsesCapture() : null;
  await enterSession(page);

  await sendMessage(page, "call switchmode plan");

  // Verify MCP tool call shows correct tool name (not "cydo__SwitchMode" or "unknown").
  // Codex does not keep a tool call its session's end cut short: the call
  // is on screen only until the continuation reloads the history.
  if (agentType !== "codex")
    await expect(
      page.locator(".tool-name", { hasText: "SwitchMode" }),
    ).toBeVisible();

  await expect(
    page.locator(".result-divider.system-user-message", {
      hasText: "Mode switch: plan",
    }),
  ).toBeVisible();

  await expect(
    assistantText(page, "SwitchMode to plan successful."),
  ).toBeVisible();

  const wrapper = "[SYSTEM: Mode switch:";
  const preface = "`SwitchMode` to `plan` successful.";
  const promptTemplate = "Get the initial draft";
  if (agentType === "codex") {
    const first = captured!().find((request) =>
      request.userText?.startsWith(wrapper),
    );
    expect(
      first,
      "Expected the first SwitchMode continuation request",
    ).toBeDefined();
    const { input } = first!;
    const call = exactlyOne(
      input.filter(
        (item) =>
          item.type === "function_call" &&
          item.namespace === "mcp__cydo" &&
          item.name === "SwitchMode",
      ),
      "Expected one SwitchMode function call",
    );
    expect(call.call_id).toBeTruthy();
    const abort = exactlyOne(
      input.filter(
        (item) =>
          item.type === "function_call_output" && item.call_id === call.call_id,
      ),
      "Expected one native output for the SwitchMode call",
    );
    expect(JSON.stringify(abort.output)).toMatch(/aborted by user/i);
    const correction = input.findIndex(
      (item) =>
        item.type === "message" &&
        item.role === "developer" &&
        item.content?.some(
          (span) =>
            span.text?.includes("Your `SwitchMode` call") &&
            span.text.includes("was accepted and took effect"),
        ),
    );
    const prompt = input.findIndex(
      (item) =>
        item.type === "message" &&
        item.role === "user" &&
        item.content?.some(
          (span) =>
            span.text?.startsWith(wrapper) &&
            span.text.includes(preface) &&
            span.text.includes(promptTemplate),
        ),
    );
    expect(
      correction,
      "Expected the developer correction after the native abort",
    ).toBeGreaterThan(input.indexOf(abort));
    expect(
      prompt,
      "Expected the wrapped continuation prompt after the correction",
    ).toBeGreaterThan(correction);
    return;
  }

  if (agentType === "pi") {
    assertPiContinuationHistory(
      historyPathForTask(currentTaskTid(page)),
      "SwitchMode",
    );
    return;
  }

  if (agentType === "opencode") {
    const request = anthropicPromptRequest((text) => text.startsWith(wrapper));
    expect(request.userText).toContain(preface);
    expect(request.userText).toContain(promptTemplate);
    return;
  }

  if (agentType === "agy") return;
  const history = readHistoryFile(historyPathForTask(currentTaskTid(page)));
  if (agentType === "copilot") {
    assertCopilotSwitchModeCorrection(history, wrapper, preface, promptTemplate);
  } else {
    assertRepairedContinuationHistory(history, "SwitchMode");
    const encodedNeedle = Buffer.from(
      "The user doesn't want to proceed",
    ).toString("base64");
    await sendMessage(page, `check context contains ${encodedNeedle}`);
    await expect(assistantText(page, "context-check-failed")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
  }
});
