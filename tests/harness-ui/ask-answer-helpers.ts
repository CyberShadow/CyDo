import { expect, sendMessage } from "./fixtures";
import type { Locator, Page } from "@playwright/test";

export type TaskResultItem = Record<string, unknown>;
export type TaskCreatedEventLike = {
  tid: number;
  parent_tid?: number;
  relation_type?: string;
};
export type TaskReloadEventLike = {
  tid: number;
  reason?: string;
};
export type ItemResultEventLike = {
  type?: string;
  tool_result?: unknown;
  content?: unknown;
};
export type TaskEventLike = ItemResultEventLike & {
  item_id?: string;
  item_type?: string;
  name?: string;
  tool_server?: string;
  is_replay?: boolean;
  is_synthetic?: boolean;
  is_meta?: boolean;
  correlation_id?: string;
};
export type ObservedTaskEvent = {
  index: number;
  tid: number;
  seq?: number;
  ts?: number;
  event: TaskEventLike;
};

export function currentMessageList(page: Page): Locator {
  return page.locator('[style*="display: contents"] .message-list');
}

export function lastTaskTool(page: Page): Locator {
  return currentMessageList(page)
    .locator(".message-wrapper")
    .filter({
      has: page.locator(".tool-call", {
        has: page.locator(".tool-name", { hasText: "Task" }),
      }),
    })
    .last();
}

export function parseTaskResultItemsPayload(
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

export function parseTaskResultItems(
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

export function eventText(event: ItemResultEventLike): string {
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

export function observeTaskEvents(page: Page): ObservedTaskEvent[] {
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

export function observeTaskStatuses(page: Page, tid: number): string[] {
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

export async function waitForTaskEvent(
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

export function observeTaskResultEvents(page: Page, tid = 1): ItemResultEventLike[] {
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

export function observeTaskCreatedEvents(page: Page): TaskCreatedEventLike[] {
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

export function observeTaskReloadEvents(page: Page): TaskReloadEventLike[] {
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

export async function waitForTaskResultEventAfter(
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

export function observeTaskResultItems(page: Page, tid = 1): TaskResultItem[][] {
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

export async function waitForTaskResultItem(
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

export async function waitForLatestTaskResultEvent(
  observed: ItemResultEventLike[],
): Promise<ItemResultEventLike> {
  await expect.poll(() => observed.length).toBeGreaterThan(0);
  return observed[observed.length - 1]!;
}

export async function extractLatestQuestionQid(page: Page): Promise<number> {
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

export async function activeTid(page: Page): Promise<number> {
  await expect(page.locator(".sidebar-item.active").first()).toBeVisible();
  const rawTid = await page
    .locator(".sidebar-item.active")
    .first()
    .getAttribute("data-tid");
  expect(rawTid).not.toBeNull();
  return Number.parseInt(rawTid!, 10);
}

export async function createTopLevelTask(page: Page): Promise<number> {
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

export async function openTask(page: Page, tid: number): Promise<void> {
  await page.locator(`.sidebar-item[data-tid="${tid}"]`).click();
  await expect(
    page.locator(`.sidebar-item[data-tid="${tid}"].active`),
  ).toBeVisible();
}

export async function sidebarTids(page: Page): Promise<number[]> {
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
