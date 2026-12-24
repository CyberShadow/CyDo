import { expect, test as base, type Page } from "@playwright/test";
import type {
  TaskCatalogRow,
  TaskCatalogUpdatedMessage,
  TaskCreatedMessage,
  TaskDeletedMessage,
  TaskDetailsMessage,
  TaskInputState,
  TasksListMessage,
  TasksResumeMessage,
  TaskUpdatedMessage,
} from "../web/src/protocol";

import { parseTestAgent, type AgentType } from "./lib/agent";
export type { AgentType } from "./lib/agent";

type ObservedTask = Pick<TaskCatalogRow, "alive"> & {
  inputState?: TaskInputState;
};

const taskSnapshots = new WeakMap<Page, Map<number, ObservedTask>>();
const taskCreations = new WeakMap<Page, TaskCreatedMessage[]>();

function observeTaskSnapshots(page: Page) {
  const creations: TaskCreatedMessage[] = [];
  taskCreations.set(page, creations);
  const tasks = new Map<number, ObservedTask>();
  taskSnapshots.set(page, tasks);
  const observeRow = (task: TaskCatalogRow) => {
    tasks.set(task.tid, { ...tasks.get(task.tid), alive: task.alive ?? false });
  };
  let connection = 0;
  let hasCatalog = false;
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname !== "/_/ws") return;
    const epoch = ++connection;
    const listed = new Set<number>();
    if (!hasCatalog) tasks.clear();
    else for (const task of tasks.values()) delete task.inputState;
    socket.on("framereceived", ({ payload }) => {
      if (epoch !== connection) return;
      const frame:
        | TasksListMessage
        | TasksResumeMessage
        | TaskCreatedMessage
        | TaskDeletedMessage
        | TaskUpdatedMessage
        | TaskCatalogUpdatedMessage
        | TaskDetailsMessage = JSON.parse(payload.toString());
      if (frame.type === "tasks_list") {
        for (const task of frame.tasks) {
          listed.add(task.tid);
          observeRow(task);
        }
        if (frame.complete) {
          for (const tid of tasks.keys()) {
            if (!listed.has(tid)) tasks.delete(tid);
          }
          hasCatalog = true;
        }
      }
      if (frame.type === "tasks_resume") {
        for (const tid of frame.deleted) tasks.delete(tid);
        for (const task of frame.tasks) observeRow(task);
        hasCatalog = true;
      }
      if (frame.type === "task_created") creations.push(frame);
      if (frame.type === "task_deleted") tasks.delete(frame.tid);
      if (
        frame.type === "task_updated" ||
        frame.type === "task_catalog_updated"
      )
        observeRow(frame.task);
      if (frame.type === "task_updated" || frame.type === "task_details") {
        const tid = frame.type === "task_updated" ? frame.task.tid : frame.tid;
        tasks.set(tid, {
          ...tasks.get(tid),
          inputState: frame.details.input_state ?? "stopped",
        });
      }
    });
  });
}

/** Return the fork's tid from its creation frame so callers can check navigation independently. */
export async function forkTask(
  page: Page,
  parentTid: number,
  fork: () => Promise<void>,
): Promise<number> {
  const creations = taskCreations.get(page)!;
  const start = creations.length;
  await fork();

  let child: TaskCreatedMessage | undefined;
  await expect
    .poll(() => {
      child = creations.slice(start).find(
        (frame) => frame.relation_type === "fork" && frame.parent_tid === parentTid,
      );
      return child?.tid;
    })
    .toBeDefined();
  const tid = child!.tid;
  await expect(page.locator(`.sidebar-item[data-tid="${tid}"]`)).toHaveCount(1);
  return tid;
}

export async function waitForObservedTaskAlive(
  page: Page,
  tid: number,
  alive: boolean,
) {
  const tasks = taskSnapshots.get(page)!;
  await expect
    .poll(
      () => {
        const task = tasks.get(tid);
        return (
          task?.alive === alive && (alive || task.inputState === "stopped")
        );
      },
      { message: `Task ${tid} should be ${alive ? "alive" : "stopped"}` },
    )
    .toBe(true);
}

export const test = base.extend<
  { validateAgentTags: void },
  { agentType: AgentType }
>({
  context: async ({ context }, use) => {
    context.on("page", observeTaskSnapshots);
    await use(context);
  },

  agentType: [
    async ({}, use) => {
      const agentType = parseTestAgent(process.env.CYDO_TEST_AGENT);
      await use(agentType);
    },
    { scope: "worker", auto: true },
  ],

  validateAgentTags: [
    async ({ agentType }, use, testInfo) => {
      const onlyTags = testInfo.tags.filter((tag) => tag.endsWith("-only"));
      if (
        (onlyTags.length > 0 && !onlyTags.includes(`@${agentType}-only`)) ||
        testInfo.tags.includes(`@no-${agentType}`)
      ) {
        throw new Error(
          `Test "${testInfo.title}" excludes agent ${agentType} via tags: ${testInfo.tags.join(", ")}`,
        );
      }
      await use();
    },
    { auto: true },
  ],
});

export { expect };
