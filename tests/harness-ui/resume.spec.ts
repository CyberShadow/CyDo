import { readMockCapture } from "../../web/src/test-support/appendLogs";
import { getCydoTaskResultItems } from "../../web/src/toolResultFields";
import type { ToolResultContent } from "../../web/src/types";
import { requestPromptReader } from "../lib/outbox-requests";
import type {
  TaskUpdatedMessage,
  TaskCatalogRow,
  TaskEventEnvelope,
  AgnosticEvent,
  ItemResultEvent,
} from "../../web/src/protocol";
import type { Locator, Page } from "@playwright/test";
import { execFileSync, execSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import {
  test,
  expect,
  activeStatusBand,
  assistantText,
  currentTaskTid,
  enterSession,
  queryLiveBackendDb,
  sendMessage,
  steerMessage,
  observeDeliveredOutcomes,
  resultsDivider,
  waitForDeliveredOutcome,
} from "./fixtures";
import { waitsForCydoCalls } from "../lib/agent";
import { readBackendLog } from "../lib/backend";

const delayedSubmissionTest = test.extend({
  cydoConfig: async ({ agentType }, use) => {
    const relay = "/tmp/cydo-backend/codex-steer-relay.mjs";
    mkdirSync("/tmp/cydo-backend", { recursive: true });
    const realCodexBin = execFileSync("sh", ["-lc", "command -v codex"], {
      encoding: "utf8",
    }).trim();
    writeFileSync(
      relay,
      `#!${process.execPath}\n${readFileSync("codex-steer-relay.mjs", "utf8")}`,
      { mode: 0o755 },
    );
    await use(
      `default_agent: ${agentType}
log_level: trace
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  codex:
    sandbox:
      env:
        CYDO_CODEX_BIN: ${relay}
        CYDO_REAL_CODEX_BIN: ${realCodexBin}
        CYDO_DELAYED_START_PREFIX: rejected steer follow-up
`,
    );
  },
});

// Codex-only: the relay delivers the follow-up after the carrier completes.
delayedSubmissionTest(
  "delivers a follow-up once when the carrier completes before submission",
  { tag: "@codex-only" },
  async ({ page }) => {
    const carrier = "hold turn for rejected steer";
    const followUp = "rejected steer follow-up";
    const captured = () =>
      readMockCapture<{ userText: string | null }>("openai");
    const deliveries = () =>
      captured().filter(({ userText }) => userText === followUp).length;
    const outbound: string[] = [];
    const rejections: unknown[] = [];
    page.on("websocket", (ws) => {
      ws.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "draft_updated" && frame.op === "return") {
          rejections.push(frame);
        }
      });
      ws.on("framesent", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "seal_draft" && frame.text === followUp) {
          outbound.push(frame.item_id);
        }
      });
    });

    await page.goto("/");
    await page.locator('a[title="New task"]').first().click();
    const earlierReply = "FORK_BEFORE_DELAYED_STEER";
    await sendMessage(page, `Reply exactly with "${earlierReply}"`);
    const earlier = page
      .locator(".message-list:visible .message-wrapper", {
        has: page.locator(".assistant-message", { hasText: earlierReply }),
      })
      .last();
    const fork = earlier.locator(".fork-btn");
    await expect(earlier).toBeVisible();
    await earlier.hover();
    await expect(fork).toBeVisible();

    await sendMessage(page, carrier);
    await expect
      .poll(() => captured().some(({ userText }) => userText === carrier))
      .toBe(true);
    await expect(fork).toHaveCount(0);
    await steerMessage(page, followUp);

    const composer = page.locator(".input-textarea:visible").first();
    const transcript = page.locator(".message-list:visible").first();
    const submitted = transcript.getByText(followUp, { exact: true });
    const reply = transcript.getByText("manual steer retry reached model", {
      exact: true,
    });
    const carrierReply = transcript.getByText("original steer turn completed", {
      exact: true,
    });
    await expect(reply).toBeVisible();
    await expect(carrierReply).toBeVisible();
    await expect(submitted).toHaveCount(1);
    await expect(composer).toHaveValue("");
    const expectTranscriptOrder = async () => {
      const text = (await transcript.textContent())!;
      const carrierIndex = text.indexOf("original steer turn completed");
      const followUpIndex = text.indexOf(followUp);
      const replyIndex = text.indexOf("manual steer retry reached model");
      expect(carrierIndex).toBeGreaterThanOrEqual(0);
      expect(followUpIndex).toBeGreaterThan(carrierIndex);
      expect(replyIndex).toBeGreaterThan(followUpIndex);
    };
    await expectTranscriptOrder();
    expect(deliveries()).toBe(1);
    expect(outbound).toHaveLength(1);

    await page.reload();
    await expect(reply).toBeVisible();
    await expect(submitted).toHaveCount(1);
    await expect(composer).toHaveValue("");
    await expectTranscriptOrder();
    expect(deliveries()).toBe(1);
    expect(outbound).toHaveLength(1);
    expect(rejections).toHaveLength(0);
  },
);

async function waitForSidebarTask(
  page: Page,
  labelText: string,
  timeoutMs = 540_000,
) {
  await expect(
    page.locator(".welcome-page .sidebar-item .sidebar-label", {
      hasText: labelText,
    }),
  ).toBeVisible({ timeout: timeoutMs });
}

function sidebarTaskByLabel(page: Page, labelText: string): Locator {
  return page.locator(".sidebar-item:not(.sidebar-new-task)", {
    has: page.locator(".sidebar-label", { hasText: labelText }),
  });
}

async function openSidebarTaskByLabel(
  page: Page,
  labelText: string,
  timeoutMs = 540_000,
): Promise<Locator> {
  const row = sidebarTaskByLabel(page, labelText);
  await expect(row).toBeVisible({ timeout: timeoutMs });
  await row.click();
  await expect(row).toHaveClass(/active/, { timeout: timeoutMs });
  return row;
}

async function expectVisibleToolCall(
  page: Page,
  commandText: string,
  timeoutMs = 540_000,
): Promise<void> {
  await expect(
    page.locator(".tool-call:visible", { hasText: commandText }),
  ).toBeVisible({ timeout: timeoutMs });
}

async function openRunningChildTask(
  page: Page,
  labelText: string,
  commandText: string,
  timeoutMs = 540_000,
): Promise<Locator> {
  const row = await openSidebarTaskByLabel(page, labelText, timeoutMs);
  await expect(row.locator(".task-type-icon.processing")).toBeVisible({
    timeout: timeoutMs,
  });
  await expectVisibleToolCall(page, commandText, timeoutMs);
  return row;
}

async function expectPersistedCompletion(dbPath: string, tid: number) {
  await expect
    .poll(
      () => {
        const [row] = queryLiveBackendDb<{ status: string }>(
          dbPath,
          `SELECT status FROM tasks WHERE tid = ${tid};`,
        );
        return row?.status;
      },
      { timeout: 540_000 },
    )
    .toBe("completed");
}

// Claude-only: preserves master's browser coverage of a partial batch restart.
test(
  "waiting parent retains pre-restart completed child in batch results",
  { tag: "@claude-only" },
  async ({ page, backend }, testInfo) => {
    await page.goto("/");
    await page.locator('a[title="New task"]').first().click();
    const input = page.locator(".input-textarea:visible").first();
    await expect(input).toBeEnabled();
    await input.fill("call partial-restart-batch");
    const sendBtn = page.locator(".btn-send:visible").first();
    await expect(sendBtn).toBeEnabled();
    await sendBtn.click();

    const allTaskItems = page.locator(".sidebar-item:not(.sidebar-new-task)");
    await expect(allTaskItems).toHaveCount(3);

    await openRunningChildTask(page, "Slow child", "sleep 20");
    const completedFastChild = sidebarTaskByLabel(page, "Fast child");
    const fastTid = Number(await completedFastChild.getAttribute("data-tid"));
    const dbPath = `${backend.workDir}/data/cydo/cydo.db`;
    await expectPersistedCompletion(dbPath, fastTid);
    const fastChildRow = await openSidebarTaskByLabel(page, "Fast child");
    await expect(
      fastChildRow.locator(
        ".task-type-icon.completed, .task-type-icon.resumable",
      ),
    ).toBeVisible();

    // Restart after one child has completed but before the slow child has.
    await backend.restart();
    await page.goto("/");

    const taskItems = page.locator(
      ".welcome-page .sidebar-item:not(.sidebar-new-task)",
    );
    await expect(taskItems).toHaveCount(1);
    await taskItems.last().click();

    const batchDivider = page.locator(".result-divider.system-user-message", {
      hasText: "Sub-task results",
    });
    await expect(batchDivider).toBeVisible();
    await batchDivider.click();

    const batchMessage = page.locator(
      ".message.user-message.system-user-expanded",
      {
        hasText: "Sub-task results",
      },
    );
    await expect(batchMessage.locator(".system-user-pre")).toContainText(
      "first-child-done",
    );
    await expect(batchMessage.locator(".system-user-pre")).toContainText(
      '"tid":2',
    );
    await expect(batchMessage.locator(".system-user-pre")).toContainText(
      '"tid":3',
    );
  },
);

// Exercises restart delivery of Claude-created questions and their native history.
test(
  "restart restores a partial batch and outstanding questions",
  { tag: "@claude-only" },
  async ({ page, backend }) => {
    const task = (tid: number) =>
      page.locator(`.sidebar-item[data-tid="${tid}"]`);
    const messages = page.locator(".message-list:visible");

    await enterSession(page);
    await sendMessage(page, 'reply with "restart-parent-ready"');
    await expect(assistantText(page, "restart-parent-ready")).toBeVisible();

    await enterSession(page);
    await sendMessage(page, 'reply with "restart-answerer-ready"');
    await expect(assistantText(page, "restart-answerer-ready")).toBeVisible();

    await enterSession(page);
    await sendMessage(page, "call ask 1 restart-unanswered-question");
    await task(1).click();
    await expect(task(1)).toHaveClass(/active/);
    const parentUrl = page.url();
    const question = messages.locator(".system-user-message", {
      hasText: "restart-unanswered-question",
    });
    await expect(question).toHaveCount(1);
    await expect(task(1).locator(".task-type-icon.alive")).toBeVisible();

    await sendMessage(page, "call partial-restart-batch-with-ask");
    const waitingChild = sidebarTaskByLabel(page, "Waiting child");
    const fastChild = sidebarTaskByLabel(page, "Fast child");
    await expect(waitingChild.locator(".task-type-icon.waiting")).toBeVisible();
    await expect(
      fastChild.locator(".task-type-icon.completed, .task-type-icon.resumable"),
    ).toBeVisible();
    await expect(task(1).locator(".task-type-icon.waiting")).toBeVisible();
    const waitingTid = Number(await waitingChild.getAttribute("data-tid"));
    const fastTid = Number(await fastChild.getAttribute("data-tid"));

    await waitingChild.click();
    await expect(waitingChild).toHaveClass(/active/);
    const waitingChildUrl = page.url();
    await task(2).click();
    await expect(
      messages.locator(".system-user-message", {
        hasText: "restart-answer-pending",
      }),
    ).toBeVisible();

    // Pin the crash window between Answer write-through and delivery settlement.
    // The D unittest covers write-through, and Claude created both questions.
    const dbPath = `${backend.workDir}/data/cydo/cydo.db`;
    await expectPersistedCompletion(dbPath, fastTid);
    await backend.stop();
    let answeredQid: string;
    try {
      answeredQid = execSync(
        `sqlite3 "${dbPath}" "UPDATE questions SET answer = 'restart-recorded-answer'
     WHERE asker_tid = ${waitingTid} AND text = 'restart-answer-pending'
       AND answer IS NULL AND cancelled = 0 RETURNING qid;"`,
        { encoding: "utf8" },
      ).trim();
      expect(answeredQid).toMatch(/^\d+$/);
    } finally {
      await backend.start();
    }

    await page.goto(parentUrl);
    // The original presentation remains in history, with one new system message.
    await expect(question).toHaveCount(2);
    const batch = messages.locator(".result-divider.system-user-message", {
      hasText: "Sub-task results",
    });
    await expect(batch).toHaveCount(1);
    await batch.click();
    const batchBody = messages
      .locator(".system-user-expanded", { hasText: "Sub-task results" })
      .locator(".system-user-pre");
    await expect(batchBody).toContainText("first-child-done");
    await expect
      .poll(async () =>
        Array.from(
          ((await batchBody.textContent()) ?? "").matchAll(
            /"tid"\s*:\s*(\d+)/g,
          ),
          (match) => Number(match[1]),
        ),
      )
      .toEqual([waitingTid, fastTid]);
    await expect(
      messages.locator(".system-user-message", { hasText: "Restart nudge" }),
    ).toHaveCount(0);

    // Completed batch children are hidden by default after restart.
    await page.goto(waitingChildUrl);
    const answer = messages.locator(".result-divider.system-user-message", {
      hasText: `Answer to your question ${answeredQid} from task`,
    });
    await expect(answer).toHaveCount(1);
    await answer.click();
    await expect(
      messages.locator(".system-user-expanded .system-user-pre"),
    ).toContainText("restart-recorded-answer");
  },
);

test("MCP tools work after backend restart", async ({
  page,
  backend,
  agentType,
}) => {
  const outcomes = observeDeliveredOutcomes(page);
  // Create a task and let it become idle
  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  const input = page.locator(".input-textarea:visible").first();
  await expect(input).toBeEnabled();
  await input.fill('reply with "mcp-ready"');
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  await expect(assistantText(page, "mcp-ready")).toBeVisible();
  // The mcp-ready reply anchors the turn that must finish before restart.
  await expect(activeStatusBand(page)).toHaveAttribute("data-status", "idle");

  // Restart — task is auto-resumed with the new MCP socket
  await backend.restart();
  await page.goto("/");
  await waitForSidebarTask(page, "mcp-ready");
  await page
    .locator(".welcome-page .sidebar-item .sidebar-label", {
      hasText: "mcp-ready",
    })
    .click();

  // Send a message that triggers an MCP tool call (Task tool).
  // If the MCP socket is broken, this will fail with "Backend connection failed".
  const input2 = page.locator(".input-textarea:visible").first();
  await expect(input2).toBeEnabled();
  await input2.fill('call task research reply with "sub-task-done"');
  const sendBtn2 = page.locator(".btn-send:visible").first();
  await expect(sendBtn2).toBeEnabled();
  await sendBtn2.click();

  // The sub-task should be created and complete. Its result ("sub-task-done")
  // appears in the tool result display, proving the MCP socket works.
  // Scope to the tool result section to avoid matching duplicates elsewhere.
  if (waitsForCydoCalls(agentType))
    await expect(
      page
        .locator("[data-testid='tool-result']")
        .getByText("sub-task-done", { exact: true }),
    ).toBeVisible();
  else {
    await waitForDeliveredOutcome(outcomes, {
      status: "success",
      summary: "sub-task-done",
    });
    await expect(resultsDivider(page)).toBeVisible();
  }
  await expect(
    page.locator('[style*="display: contents"] .system-user-message', {
      hasText: "Restart nudge",
    }),
  ).toHaveCount(0);
});

// Codex only: reproduces interrupted Ask delivery in the Codex restart path
// (47035fc3).
test(
  "Answer a restored child question before asking the child a follow-up",
  { tag: "@codex-only" },
  async ({ page, backend }) => {
    const parentTaskUpdates: {
      status: string;
      isProcessing: boolean;
    }[] = [];
    let refusedQuestionId: string | undefined;
    let parentTurnResults = 0;
    let askRefusalAt: number | undefined;
    let answerSuccessAt: number | undefined;
    page.on("websocket", (ws) => {
      ws.on("framereceived", (frame) => {
        try {
          const data = JSON.parse(frame.payload.toString()) as Partial<
            Pick<TaskUpdatedMessage, "type"> & Pick<TaskEventEnvelope, "tid">
          > & {
            event?: Partial<
              Pick<AgnosticEvent, "type"> &
                Pick<ItemResultEvent, "is_error" | "content" | "tool_result">
            >;
            task?: Partial<
              Pick<TaskCatalogRow, "tid" | "status" | "isProcessing">
            >;
          };
          if (data.tid === 1 && data.event?.type === "turn/result") {
            ++parentTurnResults;
          }
          if (data.tid === 1 && data.event?.type === "item/result") {
            if (data.event.is_error) {
              const match = JSON.stringify(data.event.content)?.match(
                /Ask refused: you have not answered question qid=(\d+) from task \d+\. Answer that question first/,
              );
              if (match) {
                refusedQuestionId = match[1];
                askRefusalAt = parentTurnResults;
              }
            } else {
              const items = getCydoTaskResultItems({
                toolUseId: "",
                content: data.event.content as ToolResultContent,
                toolResult: data.event.tool_result,
              });
              if (
                items?.some((item) => {
                  const result = item as Record<string, unknown>;
                  return result.status === "success" && result.tid === 2;
                })
              ) {
                answerSuccessAt = parentTurnResults;
              }
            }
          }
          if (
            (data.type === "task_updated" ||
              data.type === "task_catalog_updated") &&
            data.task?.tid === 1 &&
            typeof data.task.status === "string"
          ) {
            parentTaskUpdates.push({
              status: data.task.status,
              isProcessing: data.task.isProcessing ?? false,
            });
          }
        } catch {
          // Ignore non-JSON frames and unrelated events.
        }
      });
    });

    await page.goto("/");
    await page.locator('a[title="New task"]').first().click();
    await sendMessage(
      page,
      "call task research call ask restart-interrupted-question",
    );

    await expect(page.locator('.sidebar-item[data-tid="2"]')).toBeVisible();
    await page.locator('.sidebar-item[data-tid="1"]').click();

    // The child is blocked in Ask with a live qid when the backend stops.
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("restart-interrupted-question", { exact: true })
        .last(),
    ).toBeVisible();
    // The question in the Task result anchors the parent's turn before restart.
    await expect(activeStatusBand(page)).toHaveAttribute("data-status", "idle");
    const parentUrl = page.url();
    await backend.restart();
    await page.goto(parentUrl);
    await expect(page.locator('.sidebar-item[data-tid="1"]')).toBeVisible();
    await expect(page.locator('.sidebar-item[data-tid="2"]')).toBeVisible();
    await page.locator('.sidebar-item[data-tid="1"]').click();

    const parentMessages = page.locator(
      '[style*="display: contents"] .message-list',
    );
    const questionRow = '.system-user-message:has-text("Question from task")';
    await expect(parentMessages.locator(questionRow)).toHaveCount(1);
    // The reply after the restored question anchors the recovery turn.
    await expect(
      parentMessages
        .locator(
          `.message-wrapper:has(${questionRow}) ~ .message-wrapper [data-testid="assistant-text"]`,
        )
        .getByText("Done.", { exact: true }),
    ).toBeVisible();
    await expect(activeStatusBand(page)).toHaveAttribute("data-status", "idle");
    await expect(
      parentMessages.locator(".system-user-message", {
        hasText: "Restart nudge",
      }),
    ).toHaveCount(0);

    // The restored question is presented to the parent and must be answered
    // before a follow-up Ask can reach the child.
    await sendMessage(page, "call ask 2 restart-follow-up");
    // Wait for the parent's turn result after the Ask refusal.
    await expect
      .poll(
        () => askRefusalAt !== undefined && parentTurnResults > askRefusalAt,
      )
      .toBe(true);
    await sendMessage(page, `call answer ${refusedQuestionId} restart-reply`);
    const child = page.locator('.sidebar-item[data-tid="2"]');
    await expect(
      child.locator(".task-type-icon.completed, .task-type-icon.resumable"),
    ).toBeVisible();
    await page.locator('.sidebar-item[data-tid="1"]').click();

    // Wait for the parent's turn result after the Answer carries the child's outcome.
    await expect
      .poll(
        () =>
          answerSuccessAt !== undefined && parentTurnResults > answerSuccessAt,
      )
      .toBe(true);

    const updateStart = parentTaskUpdates.length;
    await sendMessage(page, "call ask 2 restart-follow-up");
    await expect
      .poll(() =>
        parentTaskUpdates
          .slice(updateStart)
          .some((update) => update.status === "waiting" && update.isProcessing),
      )
      .toBe(true);

    const followUpAnswer = page
      .locator('[data-tid="1"] .message-list')
      .getByText("follow-up-answered", { exact: true })
      .last();
    await expect(followUpAnswer).toBeVisible();
  },
);

// Claude's provider capture identifies which prompt reached the agent.
test(
  "a restart after the write delivers once and resends nothing",
  { tag: "@claude-only" },
  async ({ page, backend }) => {
    const prompt = 'reply with "restart-dedup-reply"';

    await enterSession(page);
    await sendMessage(page, prompt);
    await expect(assistantText(page, "restart-dedup-reply")).toBeVisible();
    const tid = currentTaskTid(page);

    const sends: string[] = [];
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framesent", ({ payload }) => {
        const { type } = JSON.parse(payload.toString());
        if (type === "seal_draft" || type === "message") sends.push(type);
      });
    });
    await backend.stop();
    await backend.start();

    await page.reload();
    await expect(page).toHaveURL(new RegExp(`/task/${tid}$`));
    await expect(assistantText(page, "restart-dedup-reply")).toBeVisible();
    await expect(
      page.locator(".message.user-message:visible", { hasText: prompt }),
    ).toHaveCount(1);
    expect(sends).toEqual([]);

    const readPrompts = requestPromptReader([prompt]);
    const deliveries = readMockCapture("anthropic").flatMap(readPrompts);
    expect(deliveries).toEqual([prompt]);
  },
);

const gracefulRestartTest = test.extend({
  backendLog: "/tmp/cydo-backend/backend.log",
  cydoConfig: async ({ agentType }, use) => {
    await use(`default_agent: ${agentType}
log_level: trace
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`);
  },
});

// Claude exposes its native transcript and protocol controls.
gracefulRestartTest(
  "graceful shutdown preserves the waiting parent transcript",
  { tag: "@claude-only" },
  async ({ page, backend }, testInfo) => {
    await page.goto("/");
    await page.locator('a[title="New task"]').first().click();
    const fifo = `${backend.workDir}/graceful-restart.fifo`;
    execFileSync("mkfifo", [fifo]);
    const childCommand = `read -r line < ${fifo}`;
    await sendMessage(
      page,
      `call 2 tasks research run command ${childCommand}`,
    );

    const taskItems = page.locator(".sidebar-item:not(.sidebar-new-task)");
    await expect(taskItems).toHaveCount(3);
    await openRunningChildTask(page, "Test task 1", childCommand);
    await openRunningChildTask(page, "Test task 2", childCommand);

    const { workDir } = backend;
    const parentSessionId = execFileSync(
      "sqlite3",
      [
        `${workDir}/data/cydo/cydo.db`,
        "SELECT agent_session_id FROM tasks WHERE tid = 1",
      ],
      { encoding: "utf8" },
    ).trim();
    expect(parentSessionId).not.toBe("");
    const historyPath = `${process.env.CLAUDE_CONFIG_DIR}/projects/-tmp-cydo-test-workspace/${parentSessionId}.jsonl`;

    await backend.stop();
    const logPath = `${workDir}/backend.log`;
    await testInfo.attach("backend shutdown log", {
      path: logPath,
      contentType: "text/plain",
    });
    await expect
      .poll(() => readBackendLog(logPath).includes("shutdown() complete"))
      .toBe(true);
    const log = readBackendLog(logPath);
    const start = log.indexOf("shutdown() called");
    const complete = log.indexOf("shutdown() complete");
    expect(start).toBeGreaterThanOrEqual(0);
    expect(complete).toBeGreaterThan(start);
    const shutdown = log.slice(start, complete);
    type HistoryBlock = {
      type: string;
      name?: string;
      id?: string;
      tool_use_id?: string;
      text?: string;
      content?: unknown;
    };
    type HistoryRecord = {
      type: string;
      message?: { content: string | HistoryBlock[] };
    };
    const records = readFileSync(historyPath, "utf8")
      .trimEnd()
      .split("\n")
      .map((line): HistoryRecord => JSON.parse(line));
    const blocks = (record: HistoryRecord): HistoryBlock[] =>
      Array.isArray(record.message?.content) ? record.message.content : [];
    const interruptMarker =
      /^\[Request interrupted by user(?: for tool use)?\]$/;
    const userInterrupts = records
      .filter((record) => record.type === "user")
      .flatMap((record) =>
        typeof record.message?.content === "string"
          ? [record.message.content]
          : blocks(record)
              .filter((block) => block.type === "text")
              .map((block) => block.text ?? ""),
      )
      .filter((text) => interruptMarker.test(text));
    expect(userInterrupts, "cooperative shutdown history").toEqual([]);
    const taskUse = records.findIndex(
      (record) =>
        record.type === "assistant" &&
        blocks(record).some(
          (block) =>
            block.type === "tool_use" && block.name === "mcp__cydo__Task",
        ),
    );
    expect(taskUse).toBeGreaterThanOrEqual(0);
    const taskTool = blocks(records[taskUse]).find(
      (block) => block.type === "tool_use" && block.name === "mcp__cydo__Task",
    )!;
    expect(taskTool.id).toMatch(/.+/);
    const tail = records.slice(taskUse + 1);
    expect(tail.filter((record) => record.type === "assistant")).toEqual([]);
    const results = tail
      .flatMap(blocks)
      .filter(
        (block) =>
          block.type === "tool_result" && block.tool_use_id === taskTool.id,
      );
    expect(results).toHaveLength(1);
    expect(results[0].content).toContain(
      "The session was interrupted while this call was waiting",
    );
    expect(results[0]).not.toHaveProperty("is_error");

    type ClaudeRequestProbe = {
      type: string;
      request?: { subtype: string };
    };
    const controls = [...shutdown.matchAll(/\[claude\] > ([^\r\n]+)/g)].filter(
      (trace) => {
        const message: ClaudeRequestProbe = JSON.parse(trace[1]);
        return (
          message.type === "control_request" &&
          ["interrupt", "stop_task"].includes(message.request?.subtype ?? "")
        );
      },
    );
    const exits = [
      ...shutdown.matchAll(
        /agent process exited: claude \(pid \d+, status (-?\d+), age /g,
      ),
    ];
    const signals = [
      ...shutdown.matchAll(/\bsignal (SIG[A-Z0-9]+) to (.+) pid (\d+)\b/g),
    ];
    expect(controls).toHaveLength(0);
    expect(signals.map(([, signal, label]) => [signal, label])).toEqual([
      ["SIGTERM", "claude"],
      ["SIGTERM", "claude"],
      ["SIGTERM", "claude"],
    ]);
    expect(new Set(signals.map((signal) => signal[3])).size).toBe(3);
    expect(exits).toHaveLength(3);
    expect(exits.map((exit) => Number(exit[1]))).not.toContain(-15);

    await backend.start();
    await page.goto("/");
    const welcomeTaskItems = page.locator(
      ".welcome-page .sidebar-item:not(.sidebar-new-task)",
    );
    await expect(welcomeTaskItems).toHaveCount(1);
    await welcomeTaskItems.last().click();
    const batch = page.locator(".result-divider.system-user-message", {
      hasText: "Sub-task results",
    });
    await expect(batch).toHaveCount(1);
    await batch.click();
    const batchBody = page
      .locator(".system-user-expanded", { hasText: "Sub-task results" })
      .locator(".system-user-pre");
    await expect
      .poll(async () => {
        const body = await batchBody.textContent();
        const payload = /<task_results>\n([\s\S]*?)\n<\/task_results>/.exec(
          body ?? "",
        )?.[1];
        if (!payload) return;
        const results: { tid: number }[] = JSON.parse(payload);
        return results.map((result) => result.tid);
      })
      .toEqual([2, 3]);
    const reply = assistantText(page, "Done.");
    await expect(reply).toBeVisible();
    const resumedRequest = readMockCapture<{
      priorUserTextBlocks: string[];
      lastUserTextBlocks: string[];
    }>("anthropic").find((request) =>
      request.lastUserTextBlocks.some((text) =>
        text.includes("Sub-task results"),
      ),
    );
    expect(resumedRequest).toBeDefined();
    expect(
      [
        ...resumedRequest!.priorUserTextBlocks,
        ...resumedRequest!.lastUserTextBlocks,
      ].filter((text) => interruptMarker.test(text)),
    ).toEqual([]);

    const batchElement = await batchBody.elementHandle();
    expect(
      await reply.evaluate(
        (element, batch) =>
          Boolean(
            batch.compareDocumentPosition(element) &
            Node.DOCUMENT_POSITION_FOLLOWING,
          ),
        batchElement,
      ),
    ).toBe(true);
    await expect(batch).toHaveCount(0);
    await expect(
      page.locator(".system-user-expanded", { hasText: "Sub-task results" }),
    ).toHaveCount(1);
    await expect(page.locator(".message.assistant-message")).toHaveCount(2);
  },
);
