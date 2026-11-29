import { randomUUID } from "node:crypto";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test, expect, enterSession, sendMessage } from "./fixtures";
import type { Locator, Page } from "@playwright/test";

type TaskResultItem = Record<string, unknown>;
type TaskCreatedEventLike = {
  tid: number;
  parent_tid?: number;
  relation_type?: string;
};
type TaskReloadEventLike = {
  tid: number;
  reason?: string;
};
type ItemResultEventLike = {
  type?: string;
  tool_result?: unknown;
  content?: unknown;
};
type TaskEventLike = ItemResultEventLike & {
  item_id?: string;
  item_type?: string;
  name?: string;
  tool_server?: string;
  is_replay?: boolean;
  is_synthetic?: boolean;
  is_meta?: boolean;
  correlation_id?: string;
};
type ObservedTaskEvent = {
  index: number;
  tid: number;
  seq?: number;
  ts?: number;
  event: TaskEventLike;
};

function currentMessageList(page: Page): Locator {
  return page.locator('[style*="display: contents"] .message-list');
}

function lastTaskTool(page: Page): Locator {
  return currentMessageList(page)
    .locator(".message-wrapper")
    .filter({
      has: page.locator(".tool-call", {
        has: page.locator(".tool-name", { hasText: "Task" }),
      }),
    })
    .last();
}

function parseTaskResultItemsPayload(
  payload: unknown,
): TaskResultItem[] | null {
  if (Array.isArray(payload)) return payload as TaskResultItem[];
  if (payload && typeof payload === "object") {
    const obj = payload as Record<string, unknown>;
    if (obj.structuredContent !== undefined) {
      const structured = parseTaskResultItemsPayload(obj.structuredContent);
      if (structured) return structured;
    }
    if (Array.isArray(obj.tasks)) return obj.tasks as TaskResultItem[];
    return [obj];
  }
  return null;
}

function parseTaskResultItems(
  event: ItemResultEventLike,
): TaskResultItem[] | null {
  const structured = parseTaskResultItemsPayload(event.tool_result);
  if (structured) return structured;

  const content = event.content;
  const text =
    typeof content === "string"
      ? content
      : Array.isArray(content)
        ? content
            .filter(
              (block): block is { type: string; text: string } =>
                typeof block === "object" &&
                block !== null &&
                (block as { type?: unknown }).type === "text" &&
                typeof (block as { text?: unknown }).text === "string",
            )
            .map((block) => block.text)
            .join("")
        : null;
  if (!text) return null;

  try {
    return parseTaskResultItemsPayload(JSON.parse(text) as unknown);
  } catch {
    // Ignore non-JSON tool result text.
  }
  return null;
}

function eventText(event: ItemResultEventLike): string {
  const parts: string[] = [];
  for (const value of [event.tool_result, event.content]) {
    if (typeof value === "string") {
      parts.push(value);
    } else if (Array.isArray(value)) {
      parts.push(
        value
          .map((item) =>
            item && typeof item === "object" && "text" in item
              ? String((item as { text?: unknown }).text ?? "")
              : JSON.stringify(item),
          )
          .join(""),
      );
    } else if (value !== undefined) {
      parts.push(JSON.stringify(value));
    }
  }
  return parts.join("\n");
}

function observeTaskEvents(page: Page): ObservedTaskEvent[] {
  const taskEvents: ObservedTaskEvent[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (frame) => {
      try {
        const data = JSON.parse(frame.payload.toString()) as {
          tid?: number;
          seq?: number;
          ts?: number;
          event?: TaskEventLike;
        };
        if (typeof data.tid === "number" && data.event?.type) {
          taskEvents.push({
            index: taskEvents.length,
            tid: data.tid,
            seq: data.seq,
            ts: data.ts,
            event: data.event,
          });
        }
      } catch {
        // Ignore non-JSON frames and unrelated events.
      }
    });
  });
  return taskEvents;
}

function observeTaskStatuses(page: Page, tid: number): string[] {
  const statuses: string[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", ({ payload }) => {
      try {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "task_updated" && frame.task.tid === tid)
          statuses.push(frame.task.status);
      } catch {
        // Ignore non-JSON frames and unrelated events.
      }
    });
  });
  return statuses;
}

async function waitForTaskEvent(
  observed: ObservedTaskEvent[],
  predicate: (event: ObservedTaskEvent) => boolean,
  options: { sinceIndex?: number; timeout?: number } = {},
): Promise<ObservedTaskEvent> {
  const { sinceIndex = 0, timeout = 90_000 } = options;
  let matchedEvent: ObservedTaskEvent | undefined;
  await expect
    .poll(
      () => {
        matchedEvent = observed.find(
          (event) => event.index >= sinceIndex && predicate(event),
        );
        return matchedEvent !== undefined;
      },
      { timeout },
    )
    .toBe(true);
  return matchedEvent!;
}

function observeTaskResultEvents(page: Page, tid = 1): ItemResultEventLike[] {
  const taskEvents: ItemResultEventLike[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (frame) => {
      try {
        const data = JSON.parse(frame.payload.toString()) as {
          tid?: number;
          event?: ItemResultEventLike;
        };
        if (data.tid === tid && data.event?.type === "item/result") {
          taskEvents.push(data.event);
        }
      } catch {
        // Ignore non-JSON frames and unrelated events.
      }
    });
  });
  return taskEvents;
}

function observeTaskCreatedEvents(page: Page): TaskCreatedEventLike[] {
  const createdEvents: TaskCreatedEventLike[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (frame) => {
      try {
        const data = JSON.parse(frame.payload.toString()) as {
          type?: string;
          tid?: number;
          parent_tid?: number;
          relation_type?: string;
        };
        if (data.type === "task_created" && typeof data.tid === "number") {
          createdEvents.push({
            tid: data.tid,
            parent_tid: data.parent_tid,
            relation_type: data.relation_type,
          });
        }
      } catch {
        // Ignore non-JSON frames and unrelated events.
      }
    });
  });
  return createdEvents;
}

function observeTaskReloadEvents(page: Page): TaskReloadEventLike[] {
  const reloadEvents: TaskReloadEventLike[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (frame) => {
      try {
        const data = JSON.parse(frame.payload.toString()) as {
          type?: string;
          tid?: number;
          reason?: string;
        };
        if (data.type === "task_reload" && typeof data.tid === "number") {
          reloadEvents.push({ tid: data.tid, reason: data.reason });
        }
      } catch {
        // Ignore non-JSON frames and unrelated events.
      }
    });
  });
  return reloadEvents;
}

async function waitForTaskResultEventAfter(
  observed: ItemResultEventLike[],
  sinceIndex: number,
  options: { timeout?: number } = {},
): Promise<ItemResultEventLike> {
  const { timeout = 90_000 } = options;
  await expect
    .poll(() => observed.length, { timeout })
    .toBeGreaterThan(sinceIndex);
  return observed[observed.length - 1]!;
}

function observeTaskResultItems(page: Page, tid = 1): TaskResultItem[][] {
  const taskResults: TaskResultItem[][] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (frame) => {
      try {
        const data = JSON.parse(frame.payload.toString()) as {
          tid?: number;
          event?: ItemResultEventLike;
        };
        if (data.tid === tid && data.event?.type === "item/result") {
          const items = parseTaskResultItems(data.event);
          if (items) taskResults.push(items);
        }
      } catch {
        // Ignore non-JSON frames and unrelated events.
      }
    });
  });
  return taskResults;
}

async function waitForTaskResultItem(
  observed: TaskResultItem[][],
  predicate: (item: TaskResultItem) => boolean,
  options: { sinceIndex?: number; timeout?: number } = {},
): Promise<TaskResultItem> {
  const { sinceIndex = 0, timeout = 90_000 } = options;
  let matchedItem: TaskResultItem | undefined;
  await expect
    .poll(
      () => {
        matchedItem = observed.slice(sinceIndex).flat().find(predicate);
        return matchedItem !== undefined;
      },
      { timeout },
    )
    .toBe(true);
  return matchedItem!;
}

async function waitForLatestTaskResultEvent(
  observed: ItemResultEventLike[],
): Promise<ItemResultEventLike> {
  await expect.poll(() => observed.length).toBeGreaterThan(0);
  return observed[observed.length - 1]!;
}

async function extractLatestQuestionQid(page: Page): Promise<number> {
  const questionMessage = page
    .locator(".system-user-message")
    .filter({ hasText: /Question from task.*qid=\d+/ })
    .last();
  const deadline = Date.now() + 90_000;
  while (Date.now() < deadline) {
    const text = await questionMessage.textContent();
    const qidMatch = text?.match(/qid=(\d+)/);
    if (qidMatch) return Number.parseInt(qidMatch[1]!, 10);
    await page.waitForTimeout(200);
  }
  throw new Error("Timed out waiting for injected question qid");
}

async function activeTid(page: Page): Promise<number> {
  await expect(page.locator(".sidebar-item.active").first()).toBeVisible();
  const rawTid = await page
    .locator(".sidebar-item.active")
    .first()
    .getAttribute("data-tid");
  expect(rawTid).not.toBeNull();
  return Number.parseInt(rawTid!, 10);
}

async function createTopLevelTask(page: Page): Promise<number> {
  const beforeTids = await sidebarTids(page);
  const beforeMaxTid = beforeTids[beforeTids.length - 1] ?? 0;
  const marker = `top-level-ready-${Date.now()}`;

  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  await sendMessage(page, `reply with "${marker}"`);
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText(marker, { exact: true })
      .last(),
  ).toBeVisible();

  await expect
    .poll(async () => {
      const tids = await sidebarTids(page);
      return tids[tids.length - 1] ?? 0;
    })
    .toBeGreaterThan(beforeMaxTid);

  return activeTid(page);
}

async function openTask(page: Page, tid: number): Promise<void> {
  await page.locator(`.sidebar-item[data-tid="${tid}"]`).click();
  await expect(
    page.locator(`.sidebar-item[data-tid="${tid}"].active`),
  ).toBeVisible();
}

async function sidebarTids(page: Page): Promise<number[]> {
  await expect
    .poll(async () => page.locator(".sidebar-item[data-tid]").count())
    .toBeGreaterThan(0);
  return page.locator(".sidebar-item[data-tid]").evaluateAll((nodes) =>
    nodes
      .map((node) =>
        Number.parseInt((node as HTMLElement).dataset.tid ?? "", 10),
      )
      .filter((tid) => Number.isInteger(tid))
      .sort((a, b) => a - b),
  );
}

test("Ask/Answer: follow-up to completed sub-task", async ({
  page,
  agentType,
}) => {
  const observedTaskEvents = observeTaskEvents(page);
  const taskCreatedEvents = observeTaskCreatedEvents(page);
  const reloadEvents = observeTaskReloadEvents(page);
  const completedTasks: { tid: number; eventIndex: number }[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (frame) => {
      const data = JSON.parse(frame.payload.toString()) as {
        type?: string;
        task?: { tid: number; status: string };
      };
      if (data.type === "task_updated" && data.task?.status === "completed") {
        completedTasks.push({
          tid: data.task.tid,
          eventIndex: observedTaskEvents.length,
        });
      }
    });
  });
  await enterSession(page);

  // Create a sub-task that completes normally.
  await sendMessage(page, 'call task research reply with "initial-result"');

  // Wait for the sub-task result to appear (marker text from sub-task).
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("initial-result", { exact: true })
      .last(),
  ).toBeVisible();

  // Wait for the parent's turn to complete (mock responds "Done." after seeing
  // the Task tool result). This ensures the session is in "alive" state before
  // sending the follow-up, avoiding a race where suggestions render mid-turn
  // and destabilize the send button layout.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  // L137's Task call drifts focus to the child. Wait for the corrective
  // focus_hint(child → parent) from delivery of the batch result
  // before sending the follow-up Ask, otherwise its sendMessage
  // may click the child's textarea, which gets hidden mid-action when
  // focus returns to parent.
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  let childTid: number | null = null;
  await expect(async () => {
    childTid =
      taskCreatedEvents.find(
        (event) => event.relation_type === "subtask" && event.parent_tid === 1,
      )?.tid ?? null;
    expect(childTid).not.toBeNull();
  }).toPass();

  const doneCountBeforeFollowUpAsk = await currentMessageList(page)
    .getByText("Done.", { exact: true })
    .count();
  const reloadCountBeforeFollowUpAsk = reloadEvents.length;
  const followUpStart = observedTaskEvents.length;

  // Parent calls Ask on the completed child with a follow-up question.
  await sendMessage(page, `call ask ${childTid} any follow-up?`);

  const parentAskStarted = await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === 1 &&
      event.type === "item/started" &&
      event.item_type === "tool_use" &&
      event.name === "Ask" &&
      event.tool_server === "cydo",
    { sinceIndex: followUpStart },
  );
  const parentAskItemId = parentAskStarted.event.item_id;
  expect(parentAskItemId).toEqual(expect.any(String));
  expect(parentAskItemId).not.toBe("");

  const childFollowUp = await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === childTid &&
      event.type === "item/started" &&
      event.item_type === "user_message" &&
      // Claude labels its live resumed user echo replay; the high-water
      // boundary still excludes historical events for that driver.
      (agentType === "claude" || !event.is_replay) &&
      !event.is_synthetic &&
      !event.is_meta &&
      eventText(event).includes(
        "[SYSTEM: Follow-up question from parent task (qid=",
      ) &&
      eventText(event).includes("any follow-up?"),
    { sinceIndex: parentAskStarted.index + 1 },
  );
  const childFollowUpText = eventText(childFollowUp.event);
  const qid = childFollowUpText.match(/qid=(\d+)/)?.[1];
  expect(qid).toBeDefined();
  if (agentType !== "claude") {
    expect(childFollowUp.event.correlation_id).toBe(`follow-up:${qid}`);
  }

  const childAnswerStarted = await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === childTid &&
      event.type === "item/started" &&
      event.item_type === "tool_use" &&
      event.name === "Answer" &&
      event.tool_server === "cydo",
    { sinceIndex: childFollowUp.index + 1 },
  );

  const parentAskResult = await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === 1 &&
      event.type === "item/result" &&
      event.item_id === parentAskItemId,
    { sinceIndex: childAnswerStarted.index + 1 },
  );
  expect(parseTaskResultItems(parentAskResult.event)).toEqual(
    expect.arrayContaining([
      expect.objectContaining({
        status: "answered",
        tid: childTid,
        message: "follow-up-answered",
      }),
    ]),
  );

  const childAnswerResult = await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === childTid &&
      event.type === "item/result" &&
      event.item_id === childAnswerStarted.event.item_id,
    { sinceIndex: childAnswerStarted.index + 1 },
  );
  expect(parseTaskResultItems(childAnswerResult.event)).toEqual(
    expect.arrayContaining([
      expect.objectContaining({ status: "delivered", tid: 1, qid: Number(qid) }),
    ]),
  );

  await expect
    .poll(
      () =>
        completedTasks.find(
          ({ tid, eventIndex }) =>
            tid === childTid && eventIndex > childAnswerStarted.index,
        )?.eventIndex,
    )
    .toBeGreaterThan(Math.max(parentAskResult.index, childAnswerResult.index));

  await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === 1 &&
      event.type === "item/started" &&
      event.item_type === "text" &&
      !event.is_replay &&
      !event.is_synthetic &&
      !event.is_meta,
    { sinceIndex: parentAskResult.index + 1 },
  );

  // Keep the rendered result assertion separate from the protocol evidence.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("follow-up-answered", { exact: true })
      .last(),
  ).toBeVisible();

  if (agentType === "claude") {
    await expect
      .poll(async () => {
        return currentMessageList(page)
          .getByText("Done.", { exact: true })
          .count();
      })
      .toBeGreaterThan(doneCountBeforeFollowUpAsk);
  }

  await openTask(page, childTid!);
  await expect(
    page.locator(
      '[style*="display: contents"] .message-list .message.user-message.system-user-message',
      { hasText: "Follow-up from parent" },
    ),
  ).toBeVisible();

  await expect
    .poll(() =>
      reloadEvents
        .slice(reloadCountBeforeFollowUpAsk)
        .some((event) => event.tid === childTid),
    )
    .toBe(true);

  await page.reload();
  await openTask(page, 1);
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();
  await openTask(page, childTid!);
  await expect(
    page.locator(
      '[style*="display: contents"] .message-list .message.user-message.system-user-message',
      { hasText: "Follow-up from parent" },
    ),
  ).toBeVisible();
});

test("Ask/Answer: child asks parent, parent answers", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = observeTaskResultItems(page);

  await enterSession(page);

  // Create a sub-task that calls Ask(question) with no tid (asks parent).
  // The parent's Task call returns with the question.
  // The mock sees "[SYSTEM:" in parent's turn-complete and returns "Done."
  // Parent stays alive (interactive) and waits.
  await sendMessage(
    page,
    "call task research call ask what approach should I use?",
  );

  // Wait for the child (tid=2) to appear in the sidebar (confirms auto-focus happened),
  // then navigate back to the parent (tid=1) to see the Task result with the question.
  await page.locator('.sidebar-item[data-tid="2"]').waitFor({
    state: "visible",
  });
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Wait for question to appear in parent's Task tool result.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("what approach should I use?")
      .last(),
  ).toBeVisible();

  const questionResult = await waitForTaskResultItem(
    observedTaskResults,
    (item) =>
      item["status"] === "question" &&
      item["tid"] === 2 &&
      item["message"] === "what approach should I use?",
  );
  const capturedQid = questionResult["qid"] as number;

  // Wait for parent's Turn 2 to complete (mock responds "Done." after seeing the
  // Task result with the question). This prevents a race where the Answer
  // arrives before Turn 2 finishes processing the Task result.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  await openTask(page, 2);
  const pendingAskTarget = page
    .locator('[style*="display: contents"] .message-list')
    .getByTestId("cydo-call-target-open");
  await expect(pendingAskTarget).toBeVisible();
  await expect(pendingAskTarget).toHaveAttribute("href", /\/task\/1$/);
  await expect(
    page
      .locator('[style*="display: contents"] .message-list .tool-call')
      .filter({ has: page.getByTestId("cydo-call-target-open") })
      .locator(".tool-result-section"),
  ).toHaveCount(0);

  await openTask(page, 1);
  // Parent answers the pending question using the observed qid.
  await sendMessage(page, `call answer ${capturedQid} use approach A`);

  // The child receives the answer, responds "Done." (isToolResult → mock), and exits.
  // Parent's Answer call returns with the batch completion result.
  await expect(
    page
      .locator(
        '[style*="display: contents"] .message-list .tool-result, [style*="display: contents"] .message-list .cydo-task-spec',
      )
      .last(),
  ).toBeVisible();
  await openTask(page, 1);
  const answerTarget = page
    .locator('[style*="display: contents"] .message-list')
    .getByTestId("cydo-call-target-open");
  await expect(answerTarget).toBeVisible();
  await expect(answerTarget).toHaveAttribute("href", /\/task\/2$/);
  await expect(page.locator(".toast-item-error")).toHaveCount(0);
});

test("Ask/Answer: parent can answer child question after another Task call", async ({
  page,
}) => {
  const observedTaskResults = observeTaskResultItems(page);
  const observedTaskEvents = observeTaskResultEvents(page);

  await enterSession(page);

  await sendMessage(page, "call task research call ask interleaved question");

  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("interleaved question")
      .last(),
  ).toBeVisible();

  const questionResult = await waitForTaskResultItem(
    observedTaskResults,
    (item) =>
      item["status"] === "question" &&
      item["tid"] === 2 &&
      item["message"] === "interleaved question",
  );
  const capturedQid = questionResult["qid"] as number;

  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  const beforeInterveningTaskResultIndex = observedTaskResults.length;
  await sendMessage(
    page,
    'call task research reply with "interleaving-child-done"',
  );
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("interleaving-child-done", { exact: true })
      .last(),
  ).toBeVisible();
  await waitForTaskResultItem(
    observedTaskResults,
    (item) => item["status"] === "success" && item["tid"] === 3,
    { sinceIndex: beforeInterveningTaskResultIndex },
  );

  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  const beforeAnswerTaskResultIndex = observedTaskResults.length;
  const beforeAnswerEventCount = observedTaskEvents.length;
  await sendMessage(page, `call answer ${capturedQid} interleaved-answer`);

  await waitForTaskResultItem(
    observedTaskResults,
    (item) => item["status"] === "success" && item["tid"] === 2,
    { sinceIndex: beforeAnswerTaskResultIndex },
  );

  const answerResult = await waitForTaskResultEventAfter(
    observedTaskEvents,
    beforeAnswerEventCount,
  );
  const answerText = eventText(answerResult);
  expect(answerText).not.toContain(
    "Internal batch routing error: no active batch while answering child question",
  );
  expect(answerText).not.toContain(
    "Internal batch routing error: batch mismatch while answering child question",
  );
});

test("Ask/Answer: completed task result exposes success status and preserved fields", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = observeTaskResultItems(page);
  const observedTaskEvents = observeTaskResultEvents(page);

  await enterSession(page);
  await sendMessage(page, 'call task research reply with "structured-success"');

  const taskTool = lastTaskTool(page);
  await expect(taskTool).toContainText("structured-success");

  expect(
    await waitForTaskResultItem(
      observedTaskResults,
      (item) =>
        item["status"] === "success" &&
        item["tid"] === 2 &&
        item["summary"] === "structured-success",
    ),
  ).toMatchObject({
    status: "success",
    tid: 2,
    summary: "structured-success",
    note: "Read the output file for findings.",
  });
  if (agentType === "codex") {
    expect(
      parseTaskResultItems(
        await waitForLatestTaskResultEvent(observedTaskEvents),
      ),
    ).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          status: "success",
          tid: 2,
          summary: "structured-success",
        }),
      ]),
    );
  }
});

test("Ask/Answer: task validation errors expose error status and error field", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = observeTaskResultItems(page);

  await enterSession(page);
  await sendMessage(page, "call task invalid_type reproduce the bug");

  const taskTool = lastTaskTool(page);
  await expect(taskTool).toContainText(/not in creatable_tasks/i);

  expect(
    await waitForTaskResultItem(
      observedTaskResults,
      (item) =>
        item["status"] === "error" &&
        typeof item["error"] === "string" &&
        item["error"].includes("invalid_type"),
    ),
  ).toMatchObject({
    status: "error",
    error: expect.stringContaining("invalid_type"),
  });
});

test("Ask/Answer: task summaries preserve literal JSON-looking child final text", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = observeTaskResultItems(page);

  await enterSession(page);
  await sendMessage(page, "call task research reply with json-summary-fixture");

  const taskTool = lastTaskTool(page);
  await expect(taskTool).toContainText("qid");
  expect(
    await waitForTaskResultItem(
      observedTaskResults,
      (item) =>
        item["status"] === "success" &&
        item["tid"] === 2 &&
        item["summary"] === '{"qid":3,"message":"**Summary**\\n\\nHello"}',
    ),
  ).toMatchObject({
    status: "success",
    tid: 2,
    summary: '{"qid":3,"message":"**Summary**\\n\\nHello"}',
  });
});

test("Ask/Answer: batch with one completing child and one asking child", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = observeTaskResultItems(page);

  await enterSession(page);

  // "call mixed batch research" spawns two children:
  //   - child A: replies with "normal-child-done" (completes normally)
  //   - child B: calls Ask("what approach should I use?") (asks parent)
  // The first available question wakes the parent's Task call.
  await sendMessage(page, "call mixed batch research");

  // Capture the qid from child B's observed question result.
  const questionResult = await waitForTaskResultItem(
    observedTaskResults,
    (item) =>
      item["status"] === "question" &&
      item["tid"] === 3 &&
      item["message"] === "what approach should I use?",
  );
  const capturedQid = questionResult["qid"] as number;

  // The batch is still open while child B waits for an answer.
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(page.locator('.sidebar-item[data-tid="1"].active')).toBeVisible();

  // Wait for child B's question to appear in parent's result.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("what approach should I use?")
      .last(),
  ).toBeVisible();

  // Wait for the parent's turn to complete after returning the question.
  // Sending Answer while this turn is still finalizing can race and skip
  // the expected batch-result shape.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  // Parent answers child B using the observed qid.
  await sendMessage(page, `call answer ${capturedQid} use approach A`);

  // The batch result retains request order, whichever carrier receives it.
  await waitForTaskResultItem(
    observedTaskResults,
    (item) => item["status"] === "success" && item["tid"] === 2,
  );
  await waitForTaskResultItem(
    observedTaskResults,
    (item) => item["status"] === "success" && item["tid"] === 3,
  );
  await expect(page.locator('.sidebar-item[data-tid="1"].active')).toBeVisible();
  const finalSpecs = page
    .locator(
      '[style*="display: contents"] .message-list .tool-result-container',
    )
    .last()
    .locator(".cydo-task-spec");
  await expect(finalSpecs).toHaveCount(2);
  await expect(
    finalSpecs.nth(0).locator('[data-testid="cydo-task-spec-open"]'),
  ).toHaveAttribute("href", /\/task\/2$/);
  await expect(finalSpecs.nth(0)).toContainText("normal-child-done");
  await expect(
    finalSpecs.nth(1).locator('[data-testid="cydo-task-spec-open"]'),
  ).toHaveAttribute("href", /\/task\/3$/);
});

test("Ask/Answer: same-workspace top-level peer Ask succeeds", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, 'reply with "peer-root-ready"');
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("peer-root-ready", { exact: true })
      .last(),
  ).toBeVisible();
  const askerTid = await activeTid(page);

  // Create another top-level task.
  const targetTid = await createTopLevelTask(page);

  // Ask from one top-level peer to another.
  await openTask(page, askerTid);
  await sendMessage(page, `call ask ${targetTid} peer question`);

  await openTask(page, targetTid);
  const askerWaitingIcon = page.locator(
    `.sidebar-item[data-tid="${askerTid}"] .task-type-icon.waiting`,
  );
  const peerQuestion = page
    .locator(".system-user-message")
    .filter({ hasText: /Question from task.*qid=/ })
    .last();
  await expect
    .poll(async () => {
      if (await askerWaitingIcon.isVisible()) return "waiting";
      if (await peerQuestion.isVisible()) return "questioned";
      return "pending";
    })
    .not.toBe("pending");

  const qid = await extractLatestQuestionQid(page);
  await openTask(page, targetTid);
  await sendMessage(page, `call answer ${qid} peer-answer`);

  await openTask(page, askerTid);
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("peer-answer", { exact: true })
      .last(),
  ).toBeVisible();
  await expect(
    page.locator(
      `.sidebar-item[data-tid="${askerTid}"] .task-type-icon.waiting`,
    ),
  ).not.toBeVisible();
  const askTarget = page
    .locator('[style*="display: contents"] .message-list')
    .getByTestId("cydo-call-target-open");
  await expect(askTarget).toBeVisible();
  await expect(askTarget).toHaveAttribute(
    "href",
    new RegExp(`/task/${targetTid}$`),
  );
  await expect(page.locator(".toast-item-error")).toHaveCount(0);
});

test("Ask/Answer: same-workspace non-direct Ask succeeds", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, 'reply with "non-direct-root-ready"');
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("non-direct-root-ready", { exact: true })
      .last(),
  ).toBeVisible();
  const rootTid = await activeTid(page);
  const observedRootTaskResults = observeTaskResultItems(page, rootTid);

  // Create a second top-level task and a child under the first one.
  const askerTid = await createTopLevelTask(page);
  await openTask(page, rootTid);
  await sendMessage(
    page,
    'call task research reply with "non-direct-leaf-ready"',
  );
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("non-direct-leaf-ready", { exact: true })
      .last(),
  ).toBeVisible();
  const leafTaskResult = await waitForTaskResultItem(
    observedRootTaskResults,
    (item) =>
      item["status"] === "success" &&
      item["summary"] === "non-direct-leaf-ready" &&
      typeof item["tid"] === "number",
  );
  const leafTid = leafTaskResult["tid"] as number;
  expect(leafTid).toBeGreaterThan(askerTid);
  await page.locator(`.sidebar-item[data-tid="${leafTid}"]`).waitFor({
    state: "visible",
  });

  // Ask from top-level peer to a non-direct task in the same workspace.
  await openTask(page, askerTid);
  await sendMessage(page, `call ask ${leafTid} non-direct question`);

  const askerWaitingIcon = page.locator(
    `.sidebar-item[data-tid="${askerTid}"] .task-type-icon.waiting`,
  );
  const nonDirectAnswer = page
    .locator('[style*="display: contents"] .message-list')
    .getByText("non-direct-answer", { exact: true })
    .last();
  await expect
    .poll(async () => {
      if (await askerWaitingIcon.isVisible()) return "waiting";
      if (await nonDirectAnswer.isVisible()) return "answered";
      return "pending";
    })
    .not.toBe("pending");

  await expect(nonDirectAnswer).toBeVisible();
  await expect(
    page.locator(`.sidebar-item[data-tid="${askerTid}"].active`),
  ).toBeVisible();

  await openTask(page, leafTid);
  await expect(
    page
      .locator(".system-user-message")
      .filter({ hasText: /Question from task.*qid=/ })
      .last(),
  ).toBeVisible();

  await openTask(page, askerTid);
  await expect(nonDirectAnswer).toBeVisible();
  await expect(
    page.locator(
      `.sidebar-item[data-tid="${askerTid}"] .task-type-icon.waiting`,
    ),
  ).not.toBeVisible();
});

test("Ask/Answer: wrong answerer gets Unknown question ID", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = observeTaskResultItems(page);
  await enterSession(page);

  await sendMessage(
    page,
    "call task research call ask what approach should I use?",
  );
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("what approach should I use?")
      .last(),
  ).toBeVisible();
  const questionResult = await waitForTaskResultItem(
    observedTaskResults,
    (item) =>
      item["status"] === "question" &&
      item["tid"] === 2 &&
      item["message"] === "what approach should I use?",
  );
  const capturedQid = questionResult["qid"] as number;
  const askerTid = await activeTid(page);

  // Create an unrelated top-level task that is not the answerer for the captured qid.
  const wrongAnswererTid = await createTopLevelTask(page);

  // Parent (tid=1) is the authorized answerer for the captured qid.
  await openTask(page, askerTid);

  // Wrong answerer cannot answer the captured qid.
  await openTask(page, wrongAnswererTid);
  await sendMessage(page, `call answer ${capturedQid} wrong`);
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText(/unknown question id/i)
      .last(),
  ).toBeVisible();

  // Authorized answerer responds and unblocks the waiting child.
  await openTask(page, askerTid);
  await sendMessage(page, `call answer ${capturedQid} recovered-answer`);

  await openTask(page, askerTid);
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("recovered-answer", { exact: true })
      .last(),
  ).toBeVisible();
});

test("Ask/Answer: self Ask is rejected", async ({ page, agentType }) => {
  await enterSession(page);
  await sendMessage(page, 'reply with "self-ask-root-ready"');
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("self-ask-root-ready", { exact: true })
      .last(),
  ).toBeVisible();
  const selfTid = await activeTid(page);

  await sendMessage(page, `call ask ${selfTid} hello`);

  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText(/ask target must be a different task/i)
      .last(),
  ).toBeVisible();
  await expect(
    page.locator(
      `.sidebar-item[data-tid="${selfTid}"] .task-type-icon.waiting`,
    ),
  ).not.toBeVisible();
});

test("Ask/Answer: invalid Ask target returns error", async ({
  page,
  agentType,
}) => {
  await enterSession(page);

  // Ask a nonexistent tid — should return an error.
  await sendMessage(page, "call ask 999 hello");

  // The error message should include "not found".
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText(/not found/i)
      .last(),
  ).toBeVisible();
});

test("Ask/Answer: tid field present in Task results", async ({
  page,
  agentType,
}) => {
  await enterSession(page);

  // Create a sub-task that completes with a known result.
  await sendMessage(page, 'call task research reply with "check-tid"');

  await page.locator('.sidebar-item[data-tid="2"]').waitFor({
    state: "visible",
  });

  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Wait for the result to appear in the parent transcript.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("check-tid", { exact: true })
      .last(),
  ).toBeVisible();

  // The tid field should be visible in the tool result display.
  // The task result item renders remaining fields (after summary/error) as key: value.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list .cydo-task-spec')
      .getByText(/tid/)
      .last(),
  ).toBeVisible();
});

test("Ask/Answer: two children asking simultaneously are queued", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = observeTaskResultItems(page);
  const taskCreatedEvents = observeTaskCreatedEvents(page);
  const events = observeTaskEvents(page);

  await enterSession(page);

  // Create two sub-tasks that both call Ask(question) with no tid (ask parent).
  // The first child's question is the next event returned by the parent's Task call.
  // The second question is queued and delivered after the first is answered.
  await sendMessage(page, "call 2 tasks research call ask what approach?");

  let secondChildTid: number | null = null;
  await expect(async () => {
    const subtaskTids = taskCreatedEvents
      .filter(
        (event) => event.relation_type === "subtask" && event.parent_tid === 1,
      )
      .map((event) => event.tid)
      .sort((a, b) => a - b);
    expect(subtaskTids.length).toBeGreaterThanOrEqual(2);
    secondChildTid = subtaskTids[1] ?? null;
    expect(secondChildTid).not.toBeNull();
  }).toPass();

  // Wait for both children to appear in the sidebar (confirms auto-focus to tid=2
  // has settled), then navigate back to the parent (tid=1) to see the Task result.
  await page.locator(`.sidebar-item[data-tid="${secondChildTid}"]`).waitFor({
    state: "visible",
  });
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Wait for parent's Turn 2 to complete (mock returns "Done." for the Task result).
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  // Capture qid of the first question from the observed task result.
  const firstQuestion = await waitForTaskResultItem(
    observedTaskResults,
    (item) =>
      item["status"] === "question" && item["message"] === "what approach?",
  );
  const firstQid = firstQuestion["qid"] as number;
  const secondQuestion = await waitForTaskEvent(
    events,
    ({ tid, event }) =>
      tid === 1 &&
      event.type === "item/started" &&
      event.item_type === "user_message" &&
      eventText(event).includes("[SYSTEM: Question from task ") &&
      eventText(event).includes("what approach?"),
  );
  const secondQid = Number(eventText(secondQuestion.event).match(/qid=(\d+)/)?.[1]);
  expect(secondQid).toBeGreaterThan(firstQid);

  // Answer the first child using the observed qid.
  await sendMessage(page, `call answer ${firstQid} answer one`);

  await waitForTaskResultItem(
    observedTaskResults,
    (item) =>
      item["status"] === "delivered" && item["qid"] === firstQid,
  );

  // The first Answer focuses its child. The batch is still open, so
  // select the parent to answer the other child.
  await expect(
    page.locator(`.sidebar-item[data-tid="${firstQuestion["tid"]}"].active`),
  ).toBeVisible();
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(page.locator('.sidebar-item[data-tid="1"].active')).toBeVisible();

  // Answer the second child using the observed qid.
  await sendMessage(page, `call answer ${secondQid} answer two`);

  await waitForTaskResultItem(
    observedTaskResults,
    (item) => item["status"] === "success" && item["tid"] === 2,
  );
  await waitForTaskResultItem(
    observedTaskResults,
    (item) => item["status"] === "success" && item["tid"] === secondChildTid,
  );
  await expect(page.locator('.sidebar-item[data-tid="1"].active')).toBeVisible();
});

test("Ask/Answer: Ask to active sub-task delivers follow-up message", async ({
  page,
  agentType,
}) => {
  await enterSession(page);

  // "call active-child-test" creates:
  //   - child tid=2: stalls (LLM connection kept open)
  //   - child tid=3: calls Ask("am I doing this right?") asking parent
  await sendMessage(page, "call active-child-test");

  // The UI auto-focuses to tid=2 (the stalling child, created first).
  // Since tid=2 never completes, the UI never auto-returns to the parent.
  // Wait for both children to appear in the sidebar (confirming they were
  // created and the auto-focus to tid=2 has settled), then navigate to tid=1.
  await page.locator('.sidebar-item[data-tid="3"]').waitFor({
    state: "visible",
  });
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Wait for child 3's question to appear in the parent's Task tool result.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("am I doing this right?")
      .last(),
  ).toBeVisible();

  // Wait for the parent's Turn 2 to complete: after the Task result with the
  // question is delivered, the mock responds "Done." which the parent outputs
  // as assistant text. This ensures Turn 2 is complete before we send a new
  // user message (otherwise it would race with the task result delivery).
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  // Parent asks the stalling (active) child tid=2 with a follow-up.
  // This should succeed now — asking an active child is allowed.
  // The old behavior would return "Cannot Ask active sub-task" error.
  await sendMessage(page, "call ask 2 hey are you done?");

  // Verify success: the parent enters "waiting" state (yellow dot in sidebar).
  // This means Ask was accepted and the parent is blocking on the batch loop.
  // The old behavior would have returned an error immediately without changing state.
  await expect(
    page.locator('.sidebar-item[data-tid="1"] .task-type-icon.waiting'),
  ).toBeVisible();
});

test("Ask/Answer: parent returns to waiting after answering mid-batch", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = observeTaskResultItems(page);

  await enterSession(page);

  // "call active-child-test" creates:
  //   - child tid=2: stalls (LLM connection kept open, stays in-flight)
  //   - child tid=3: calls Ask("am I doing this right?") asking parent
  await sendMessage(page, "call active-child-test");

  // Wait for both children, then navigate to the parent (auto-focus went to
  // the stalling tid=2, which never completes).
  await page.locator('.sidebar-item[data-tid="3"]').waitFor({
    state: "visible",
  });
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Wait for child 3's question in the parent's Task tool result, then for
  // the parent's turn to complete ("Done.").
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("am I doing this right?")
      .last(),
  ).toBeVisible();
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  const questionResult = await waitForTaskResultItem(
    observedTaskResults,
    (item) =>
      item["status"] === "question" &&
      item["tid"] === 3 &&
      item["message"] === "am I doing this right?",
  );
  const capturedQid = questionResult["qid"] as number;

  // Parent answers child 3. The answer completes child 3, but the stalling
  // child 2 keeps the batch live, so the parent's Answer call re-blocks on
  // the batch loop. The parent must return to "waiting" — before the fix it
  // stayed stuck in "active" (assistant-work activation was never undone
  // when Answer re-entered the batch).
  await sendMessage(page, `call answer ${capturedQid} keep going`);
  await expect(
    page.locator('.sidebar-item[data-tid="1"] .task-type-icon.waiting'),
  ).toBeVisible();
});

test("Ask/Answer: Ask to busy (waiting) sub-task is enqueued", async ({
  page,
  agentType,
}) => {
  const statuses = observeTaskStatuses(page, 1);
  const childResults = observeTaskResultItems(page, 2);
  await enterSession(page);

  // "call busy-child-test" creates two children:
  //   - child A (tid=2): creates grandchild (tid=4) that stalls → becomes "waiting"
  //   - child B (tid=3): asks parent → makes parent's Task return early with a question
  // Tids: 1=parent, 2=child A, 3=child B, 4=grandchild (created by child A).
  await sendMessage(page, "call busy-child-test");

  // Wait for grandchild (tid=4) to appear in sidebar — confirms child A (tid=2) has
  // created its sub-task and entered "waiting" status.
  await page.locator('.sidebar-item[data-tid="4"]').waitFor({
    state: "visible",
  });

  // Navigate to parent (tid=1) which should have the Task result.
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Wait for the parent's turn to finish (mock responds "Done." after task result).
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  // Parent asks the busy (waiting) child tid=2.
  const statusIndex = statuses.length;
  await sendMessage(page, "call ask 2 hey are you done?");

  // Ask is enqueued — parent enters "waiting" state (no error returned).
  await expect.poll(() => statuses.slice(statusIndex)).toContain("waiting");
  const question = await waitForTaskResultItem(
    childResults,
    (item) =>
      item["status"] === "question" &&
      item["tid"] === 1 &&
      String(item["message"]).startsWith("hey are you done?"),
  );
  expect(question["qid"]).toEqual(expect.any(Number));
});

test("Ask/Answer: held question reaches a busy child at idle as a system message", async ({
  page,
  backend,
}) => {
  const releasePath = join(backend.wsDir, `held-question-${randomUUID()}`);
  const statuses = observeTaskStatuses(page, 1);
  const childEvents = observeTaskEvents(page);
  const parentResults = observeTaskResultItems(page);
  try {
    await enterSession(page);
    await sendMessage(page, `call held-question-test ${releasePath}`);
    await page
      .locator('.sidebar-item[data-tid="3"]')
      .waitFor({ state: "visible" });
    await openTask(page, 2);
    await expect(
      currentMessageList(page).getByText(
        `run held-question gate ${releasePath}`,
        { exact: true },
      ),
    ).toBeVisible();
    await openTask(page, 1);
    await waitForTaskResultItem(
      parentResults,
      (item) =>
        item["status"] === "question" &&
        item["message"] === "am I doing this right?",
    );
    await expect(
      currentMessageList(page).getByText("Done.", { exact: true }).last(),
    ).toBeVisible();

    const statusIndex = statuses.length;
    const askIndex = childEvents.length;
    expect(statuses.at(-1)).not.toBe("waiting");
    await sendMessage(page, "call ask 2 held non-direct question?");
    await expect.poll(() => statuses.slice(statusIndex)).toContain("waiting");
    await expect(
      page.locator('.sidebar-item[data-tid="1"] .task-type-icon.waiting'),
    ).toBeVisible();
    // Claude emits a turn/stop at the end of each model response, including
    // the tool-use response. The driver uses turn/result to signal idle.
    const busyTurnFinished = ({ tid, event }: ObservedTaskEvent) =>
      tid === 2 && event.type === "turn/result";
    const questionReached = ({ tid, event }: ObservedTaskEvent) =>
      tid === 2 &&
      event.type === "item/started" &&
      event.item_type === "user_message" &&
      eventText(event).includes("held non-direct question?");
    expect(childEvents.find(busyTurnFinished)).toBeUndefined();
    expect(childEvents.slice(askIndex).find(questionReached)).toBeUndefined();
    writeFileSync(releasePath, "");
    const busyTurnEnd = await waitForTaskEvent(childEvents, busyTurnFinished, {
      sinceIndex: askIndex,
    });
    const delivered = await waitForTaskEvent(childEvents, questionReached, {
      sinceIndex: askIndex,
    });
    expect(busyTurnEnd.index).toBeLessThan(delivered.index);
    expect(eventText(delivered.event)).toContain(
      "[SYSTEM: Question from task 1 (qid=",
    );
    await waitForTaskResultItem(
      parentResults,
      (item) =>
        item["status"] === "answered" &&
        String(item["message"]).startsWith("non-direct-answer") &&
        item["qid"] !== undefined,
    );
  } finally {
    rmSync(releasePath, { force: true });
  }
});

test("Ask/Answer: question for a completed child arrives as a system message", async ({
  page,
}) => {
  const childEvents = observeTaskEvents(page);
  const parentResults = observeTaskResultItems(page);
  await enterSession(page);
  await sendMessage(page, 'call task research reply with "idle-child-ready"');
  await expect(
    currentMessageList(page)
      .getByText("idle-child-ready", { exact: true })
      .last(),
  ).toBeVisible();
  await openTask(page, 1);
  await expect(
    currentMessageList(page).getByText("Done.", { exact: true }).last(),
  ).toBeVisible();

  const boundary = childEvents.length;
  await sendMessage(page, "call ask 2 idle-child-question?");
  const delivered = await waitForTaskEvent(
    childEvents,
    ({ tid, event }) =>
      tid === 2 &&
      event.type === "item/started" &&
      event.item_type === "user_message" &&
      eventText(event).includes("idle-child-question?"),
    { sinceIndex: boundary },
  );
  expect(eventText(delivered.event)).toContain(
    "[SYSTEM: Follow-up question from parent task (qid=",
  );
  await waitForTaskResultItem(
    parentResults,
    (item) =>
      item["status"] === "answered" &&
      item["message"] === "follow-up-answered" &&
      item["qid"] !== undefined,
  );
});

test("Ask/Answer: yield enforcement steers parent with unanswered child question", async ({
  page,
  agentType,
}) => {
  const taskCreatedEvents = observeTaskCreatedEvents(page);

  await enterSession(page);

  // Grandparent (tid=1) creates parent (tid=2) which creates child (tid=3).
  // Child (tid=3) calls Ask with no tid → asks parent (tid=2).
  // Parent (tid=2) is non-interactive: mock sees "[SYSTEM:" → returns "Done." and
  // tries to yield (close stdin). Yield enforcement detects the unanswered question
  // and sends a steering message instead of closing stdin.
  await sendMessage(
    page,
    "call task research call task research call ask what approach?",
  );

  let parentTid: number | null = null;
  let childTid: number | null = null;
  await expect(async () => {
    parentTid =
      taskCreatedEvents.find(
        (event) => event.relation_type === "subtask" && event.parent_tid === 1,
      )?.tid ?? null;
    childTid =
      taskCreatedEvents.find(
        (event) =>
          event.relation_type === "subtask" && event.parent_tid === parentTid,
      )?.tid ?? null;
    expect(parentTid).not.toBeNull();
    expect(childTid).not.toBeNull();
  }).toPass();

  // Wait for the child sidebar item to settle before switching focus back to
  // the parent; otherwise the auto-focus chain can still move from parent→child
  // after the click and leave the shared visible transcript selector on the
  // wrong task.
  await page.locator(`.sidebar-item[data-tid="${childTid}"]`).waitFor({
    state: "visible",
  });

  // Navigate to the parent task to see its message list.
  await openTask(page, parentTid!);

  // Yield enforcement sends a system message with label "Sub-task waiting for answer"
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText(/sub-task waiting for answer/i)
      .last(),
  ).toBeVisible();

  await page.reload();
  await openTask(page, parentTid!);
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText(/sub-task waiting for answer/i)
      .last(),
  ).toBeVisible();
});

test("Ask/Answer: answer reaches the parent's Ask", async ({
  page,
  agentType,
}) => {
  const events = observeTaskEvents(page);
  await enterSession(page);

  // Create a child that completes normally.
  await sendMessage(page, 'call task research reply with "initial-result"');
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("initial-result", { exact: true })
      .last(),
  ).toBeVisible();
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  // L713's Task call drifts focus to the child. Wait for the corrective
  // focus_hint(child → parent) from delivery of the batch result
  // before sending the follow-up Ask, otherwise its sendMessage
  // may click the child's textarea, which gets hidden mid-action when
  // focus returns to parent.
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // The child Answers and then runs a separate Bash tool.
  await sendMessage(page, "call ask 2 deferred-test");

  await waitForTaskEvent(
    events,
    ({ tid, event }) =>
      tid === 1 &&
      event.type === "item/result" &&
      parseTaskResultItems(event)?.some(
        (item) =>
          item["status"] === "answered" &&
          item["tid"] === 2 &&
          item["message"] === "deferred-answer-result" &&
          typeof item["qid"] === "number",
      ) === true,
  );
});

test(
  "Ask/Answer: answer delivery tolerates an eagerly dispatched Ask",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    // Claude Code ≥2.1.2xx dispatches a completed tool_use block as soon as
    // its input finishes streaming, before the rest of the assistant message
    // has arrived. The Ask result must still arrive while that stream runs.
    await enterSession(page);

    // Create a child that completes normally.
    await sendMessage(page, 'call task research reply with "initial-result"');
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("initial-result", { exact: true })
        .last(),
    ).toBeVisible();
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("Done.", { exact: true })
        .last(),
    ).toBeVisible();

    // Wait for the batch result’s focus_hint (child → parent) before
    // sending the follow-up Ask.
    await expect(
      page.locator('.sidebar-item[data-tid="1"].active'),
    ).toBeVisible();

    // The mock streams the Ask as block 0 of a message whose block 1 keeps
    // trickling for ~25s. The child answers and then does post-answer work.
    await sendMessage(page, "call eager ask 2 deferred-test");

    // The answer must reach the parent as the Ask tool result.
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("deferred-answer-result", { exact: true })
        .last(),
    ).toBeVisible();

    // The parent's trailing Bash tool call must also run to completion —
    // the turn survives the mid-stream answer delivery.
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("post-ask-work", { exact: true })
        .last(),
    ).toBeVisible();
  },
);

test("Ask/Answer: grandchild Ask reaches grandparent's pending Task", async ({
  page,
}) => {
  const grandparentResults = observeTaskResultItems(page, 1);
  const grandchildResults = observeTaskResultItems(page, 3);
  const events = observeTaskEvents(page);
  const created = observeTaskCreatedEvents(page);
  const question = "grandchild-to-grandparent-question";

  await enterSession(page);
  await sendMessage(
    page,
    `call task research call task research call ask 1 ${question}`,
  );

  let childTid: number | undefined;
  let grandchildTid: number | undefined;
  await expect(async () => {
    childTid = created.find(
      (event) => event.relation_type === "subtask" && event.parent_tid === 1,
    )?.tid;
    grandchildTid = created.find(
      (event) =>
        event.relation_type === "subtask" && event.parent_tid === childTid,
    )?.tid;
    expect(childTid).toBeDefined();
    expect(grandchildTid).toBeDefined();
  }).toPass();

  await waitForTaskEvent(
    events,
    ({ tid, event }) =>
      tid === grandchildTid &&
      event.type === "item/started" &&
      event.item_type === "tool_use" &&
      event.name === "Ask" &&
      event.tool_server === "cydo",
  );

  const returnedQuestion = await waitForTaskResultItem(
    grandparentResults,
    (item) => item["status"] === "question" && item["message"] === question,
    { timeout: 15_000 },
  );
  expect(returnedQuestion).toMatchObject({
    status: "question",
    tid: grandchildTid,
    qid: expect.any(Number),
    message: question,
  });

  await openTask(page, 1);
  await sendMessage(
    page,
    `call answer ${returnedQuestion["qid"]} skip-level-reply`,
  );

  await waitForTaskResultItem(
    grandchildResults,
    (item) =>
      item["status"] === "answered" &&
      item["qid"] === returnedQuestion["qid"] &&
      String(item["message"]).startsWith("skip-level-reply"),
  );
  await waitForTaskResultItem(
    grandparentResults,
    (item) => item["tid"] === childTid && item["status"] === "success",
  );
});

test("Ask/Answer: Answer with invalid qid returns error", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, "call answer 999 hello");
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText(/unknown question/i)
      .last(),
  ).toBeVisible();
});

test(
  "Ask/Answer: SwitchMode preserves unanswered child question",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    // Claude-specific: only the Anthropic mock can reliably return SwitchMode
    // after a Task tool result in a deterministic sequence.

    await enterSession(page);

    // "switchmode after child asks" creates a research child that calls Ask.
    // When the parent receives the Task result (child question), the mock returns SwitchMode(plan).
    // The backend must allow the mode switch and send a Sub-task waiting for answer reminder
    // in the new mode. The new mode then answers with Answer(qid, switch-mode-answer).
    await sendMessage(page, "switchmode after child asks");

    // Wait for the SwitchMode tool call to appear in parent's message list.
    await expect(
      page
        .locator('[style*="display: contents"] .message-list .tool-name', {
          hasText: "SwitchMode",
        })
        .last(),
    ).toBeVisible();

    // Wait for the mode-switch system message divider.
    await expect(
      page
        .locator(
          '[style*="display: contents"] .message-list .system-user-message',
          {
            hasText: /Mode switch: plan/i,
          },
        )
        .last(),
    ).toBeVisible();

    // The resumed plan_mode receives the Sub-task waiting reminder and calls Answer.
    // Wait for the Answer tool call to appear — confirms the fix is working.
    await expect(
      page
        .locator('[style*="display: contents"] .message-list .tool-name', {
          hasText: "Answer",
        })
        .last(),
    ).toBeVisible();

    // Wait for the child task (tid=2) to show as completed in the sidebar.
    // Research sub-tasks are resumable after completion, so accept either status class.
    await expect(
      page.locator(
        '.sidebar-item[data-tid="2"] .task-type-icon.completed, .sidebar-item[data-tid="2"] .task-type-icon.resumable',
      ),
    ).toBeVisible();

    // Wait for the final Task tool result (batch completed) to appear in the parent.
    await expect(
      page
        .locator('[style*="display: contents"] .message-list .cydo-task-spec')
        .last(),
    ).toBeVisible();
  },
);

test(
  "Ask/Answer: Handoff rejected while child question is pending",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    // Claude-specific: only the Anthropic mock can reliably return Handoff then Answer
    // after a Task tool result in a deterministic multi-step sequence.

    await enterSession(page);

    // Create a test_handoff_with_children sub-task whose prompt is "handoff while child asks".
    // The sub-task (tid=2) creates a research grandchild (tid=3) that calls Ask.
    // When tid=2 receives the Task result with the pending question, the mock calls Handoff.
    // The backend must reject Handoff with a recoverable error and NOT create a continuation.
    // The mock then answers the pending question, which lets the grandchild complete.
    await sendMessage(
      page,
      "call task test_handoff_with_children handoff while child asks",
    );

    // Wait for the grandchild (tid=3) to appear in the sidebar.
    await page.locator('.sidebar-item[data-tid="3"]').waitFor({
      state: "visible",
    });

    // No continuation (tid=4) should be created — Handoff must be rejected.
    // not.toBeVisible() is satisfied the moment tid=4 is absent, so this
    // returns immediately unless the backend incorrectly accepted Handoff.
    await expect(page.locator('.sidebar-item[data-tid="4"]')).not.toBeVisible();

    // After the Handoff rejection, the mock calls Answer which fulfills the
    // grandchild's Ask. Wait for tid=3 to complete: this proves the recovery
    // path worked (Handoff rejected → child answered the pending question).
    // Research sub-tasks are resumable after completion, so accept either status class.
    await expect(
      page.locator(
        '.sidebar-item[data-tid="3"] .task-type-icon.completed, .sidebar-item[data-tid="3"] .task-type-icon.resumable',
      ),
    ).toBeVisible();

    // Wait for the child task (tid=2) to complete — confirms it recovered fully.
    await expect(
      page.locator(
        '.sidebar-item[data-tid="2"] .task-type-icon.completed, .sidebar-item[data-tid="2"] .task-type-icon.resumable',
      ),
    ).toBeVisible();
  },
);
