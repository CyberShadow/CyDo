import type {
  AgnosticEvent,
  CydoItemEnrichedEvent,
  ItemResultEvent,
  ItemStartedEvent,
  TaskCreatedMessage,
  TaskEventSeqEnvelope,
  TaskReloadMessage,
} from "../../web/src/protocol";
import { expect, sendMessage } from "./fixtures";
import type { Locator, Page } from "@playwright/test";
import { getCydoTaskResultItems } from "../../web/src/toolResultFields";
import type { ToolResultContent } from "../../web/src/types";
export type TaskResultItem = Record<string, unknown>;
export type TaskCreatedEventLike = Pick<TaskCreatedMessage, "tid"> &
  Partial<Pick<TaskCreatedMessage, "parent_tid" | "relation_type">>;
export type TaskReloadEventLike = Pick<TaskReloadMessage, "tid"> &
  Partial<Pick<TaskReloadMessage, "reason">>;
export type ItemResultEventLike = Partial<
  Pick<ItemResultEvent, "tool_result" | "content">
> &
  Partial<Pick<AgnosticEvent, "type">>;
export type TaskEventLike = ItemResultEventLike &
  Partial<
    Pick<
      ItemStartedEvent,
      | "item_id"
      | "item_type"
      | "name"
      | "tool_server"
      | "is_replay"
      | "is_synthetic"
      | "is_meta"
      | "correlation_id"
    >
  > &
  Pick<CydoItemEnrichedEvent, "waiting">;
type ObservedEnvelope = Pick<TaskEventSeqEnvelope, "tid"> &
  Partial<Pick<TaskEventSeqEnvelope, "seq" | "ts">>;
export type ObservedTaskEvent = ObservedEnvelope & {
  index: number;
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

export function parseTaskResultItems(
  event: ItemResultEventLike,
): TaskResultItem[] | null {
  return getCydoTaskResultItems({
    toolUseId: "",
    content: event.content as ToolResultContent,
    toolResult: event.tool_result,
  }) as TaskResultItem[] | null;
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
        const data = JSON.parse(frame.payload.toString()) as Partial<
          Omit<ObservedTaskEvent, "index">
        >;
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
        if ((frame.type === "task_updated" || frame.type === "task_catalog_updated") && frame.task.tid === tid)
          statuses.push(frame.task.status);
      } catch {
        // Ignore non-JSON frames and unrelated events.
      }
    });
  });
  return statuses;
}

// Events from different tasks have no fixed order. Anchor on the same task
// or on a mark taken before the action.
export async function waitForTaskEvent(
  observed: ObservedTaskEvent[],
  predicate: (event: ObservedTaskEvent) => boolean,
  { sinceIndex = 0 }: { sinceIndex?: number } = {},
): Promise<ObservedTaskEvent> {
  let matchedEvent: ObservedTaskEvent | undefined;
  await expect
    .poll(() => {
      matchedEvent = observed.find(
        (event) => event.index >= sinceIndex && predicate(event),
      );
      return matchedEvent !== undefined;
    })
    .toBe(true);
  return matchedEvent!;
}

export function observeTaskResultEvents(
  page: Page,
  tid = 1,
): ItemResultEventLike[] {
  const taskEvents: ItemResultEventLike[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (frame) => {
      try {
        const data = JSON.parse(
          frame.payload.toString(),
        ) as Partial<ObservedEnvelope> & { event?: ItemResultEventLike };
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
        const data = JSON.parse(
          frame.payload.toString(),
        ) as Partial<TaskCreatedMessage>;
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
        const data = JSON.parse(
          frame.payload.toString(),
        ) as Partial<TaskReloadMessage>;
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

export function observeTaskResultItems(
  page: Page,
  tid = 1,
): TaskResultItem[][] {
  const taskResults: TaskResultItem[][] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (frame) => {
      try {
        const data = JSON.parse(
          frame.payload.toString(),
        ) as Partial<ObservedEnvelope> & { event?: ItemResultEventLike };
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
  { sinceIndex = 0 }: { sinceIndex?: number } = {},
): Promise<TaskResultItem> {
  let matchedItem: TaskResultItem | undefined;
  await expect
    .poll(() => {
      matchedItem = observed.slice(sinceIndex).flat().find(predicate);
      return matchedItem !== undefined;
    })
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
  const latestQuestion = page
    .locator(".system-user-message")
    .filter({ hasText: /Question from task.*qid=\d+/ })
    .last();
  let qid: string | undefined;
  await expect
    .poll(async () => {
      qid = (await latestQuestion.textContent())?.match(/qid=(\d+)/)?.[1];
      return qid;
    })
    .toMatch(/^\d+$/);
  return Number(qid);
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

export async function observeSelectionHistory(page: Page) {
  const history = await page.evaluateHandle(() => {
    const tids: string[] = [];
    const record = () => {
      const tid = document.querySelector<HTMLElement>(".sidebar-item.active")
        ?.dataset.tid;
      if (tid && tid !== tids.at(-1)) tids.push(tid);
    };
    record();
    const observer = new MutationObserver(record);
    observer.observe(document.body, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ["class"],
    });
    return { observer, tids };
  });
  return {
    async returnedFrom(childTid: number | null | undefined) {
      const returned = await history.evaluate(
        ({ observer, tids }, childTid) => {
          const child = tids.indexOf(String(childTid));
          const returned = child >= 0 && tids.slice(child + 1).includes("1");
          if (returned) observer.disconnect();
          return returned;
        },
        childTid,
      );
      if (returned) await history.dispose();
      return returned;
    },
  };
}

// Exit ends the subscription. Load the child history before returning to the parent.
export async function retainCompletedChildHistory(
  page: Page,
  tid: number,
  reply: string,
  reloadEvents: TaskReloadEventLike[],
): Promise<void> {
  await expect
    .poll(() =>
      reloadEvents.some((event) => event.tid === tid && event.reason === "exit"),
    )
    .toBe(true);
  await openTask(page, tid);
  await expect(
    currentMessageList(page)
      .locator('[data-testid="assistant-text"]')
      .getByText(reply, { exact: true }),
  ).toBeVisible();
  await openTask(page, 1);
}
