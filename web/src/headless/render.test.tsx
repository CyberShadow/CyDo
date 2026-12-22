import { afterAll, describe, expect, it, vi } from "vitest";
import { createOrdinaryDraftStore } from "../ordinaryDraftStore";
import {
  reduceTaskEvent,
  applyTaskControl,
  enqueueHistoryRequest,
} from "../taskFrames";
import {
  makeTaskState as makeBaseTaskState,
  type Block,
  type TaskState,
} from "../types";
import type { HarnessClient } from "./client";
import { closeSnapshots } from "./snapshot";
import { follow, messageListView, taskView, welcomeView } from "./render";
import { testTaskActionRefusals } from "../testFixtures/taskActionRefusals";

function makeTaskState(
  ...args: Parameters<typeof makeBaseTaskState>
): ReturnType<typeof makeBaseTaskState> {
  return {
    ...makeBaseTaskState(...args),
    actionRefusals: testTaskActionRefusals,
  };
}

const waitFor: HarnessClient["waitFor"] = async (label, find) => {
  const result = await find();
  if (result === false || result === undefined)
    throw new Error(
      `Unsatisfied view assertion: ${typeof label === "string" ? label : label()}`,
    );
  return result;
};

function fixture(
  {
    frames = [],
    devMode,
  }: Pick<HarnessClient, "devMode"> & Partial<Pick<HarnessClient, "frames">> = {
    devMode: true,
  },
) {
  const task = makeTaskState(1);
  const client = {
    connected: true,
    devMode,
    draftStore: createOrdinaryDraftStore(),
    tasks: new Map([[1, task]]),
    frames,
    waitFor,
  };
  return { client: client as HarnessClient, task };
}

describe("taskView", () => {
  it("queries the real stopped-task Archive button", async () => {
    const { client, task } = fixture();
    task.historyLoaded = true;
    expect(
      await (await taskView(client, 1)).locator(".btn-banner-archive").count(),
    ).toBe(1);
  });

  it("enables the visible Archive and Resume actions once session history loads", async () => {
    const { client, task } = fixture();
    Object.assign(task, {
      alive: false,
      resumable: true,
      historyLoaded: false,
      historyRequests: ["replace"],
    });
    const view = await taskView(client, 1);
    const loading = view.locator(".session-loading");
    const archive = view.locator(".btn-banner-archive");
    const resume = view.locator(".btn-banner-resume");

    expect(await loading.count()).toBe(1);
    expect(await archive.getAttribute("disabled")).toBe("");
    expect(await resume.getAttribute("disabled")).toBe("");

    task.historyRequests = [];
    expect(await loading.count()).toBe(0);
    expect(await archive.getAttribute("disabled")).toBe("");
    expect(await resume.getAttribute("disabled")).toBe("");

    task.historyLoaded = true;
    expect(await loading.count()).toBe(0);
    expect(await archive.getAttribute("disabled")).toBeNull();
    expect(await resume.getAttribute("disabled")).toBeNull();
  });

  it("queries Task results and nested user rows before tool input completes", async () => {
    const { client, task } = fixture();
    const block: Block = {
      type: "tool_use",
      name: "Task",
      toolServer: "cydo",
      itemId: "call",
      input: {},
      text: "",
      completed: false,
      creationOrder: 0,
      result: {
        toolUseId: "call",
        content: [],
        toolResult: { tasks: [{ tid: 2, summary: "Done." }] },
      },
    };
    task.historyLoaded = true;
    task.blocks = new Map([[block.itemId, block]]);
    task.messages = [
      { type: "assistant", id: "outer", content: [], blockIds: [block.itemId] },
      {
        type: "user",
        id: "inner",
        parentToolUseId: block.itemId,
        content: [{ type: "text", text: "Nested user" }],
      },
    ];
    const view = await taskView(client, 1);
    const result = view.locator(".tool-result-container .text-content", {
      hasText: "Done.",
    });
    const user = view.locator(".sub-agent-messages .message.user-message");
    expect(await result.count()).toBe(1);
    expect(await user.filter({ hasText: "Nested user" }).count()).toBe(1);
  });

  it("fails fast when server status has not arrived", async () => {
    const { client } = fixture({ devMode: undefined });
    await expect(
      (await taskView(client, 1)).activePane.count(),
    ).rejects.toThrow("server_status");
  });
});

it("renders the ordinary task label in the real Sidebar", async () => {
  const { client, task } = fixture();
  task.title = "Restored task";
  const view = await taskView(client, 1);
  const label = view.locator(".sidebar-item .sidebar-label", {
    hasText: "Restored task",
  });
  expect(await label.textContent()).toBe("Restored task");
  expect(
    await (await follow(label, 1)).activePane.getAttribute("data-tid"),
  ).toBe("1");
  expect(CSS.escape("0:name")).toBe("\\30 \\:name");
});

it("rejects browser operations outside the render probe surface", () => {
  expect(CSS.supports("field-sizing", "content")).toBe(false);
  expect(() => CSS.supports("display", "grid")).toThrow("CSS.supports");
  expect(() => document.createElement("div")).toThrow("render probe element");
  expect(() => document.head.appendChild({} as Node)).toThrow("style");
  expect(() => document.getElementById("task")).toThrow("getElementById");
});

function taskAfterExitReload(
  task: TaskState,
  pending: boolean,
  refs: { base: null } | undefined,
): TaskState {
  const withPrompt = reduceTaskEvent(
    { ...task, driver: "claude" },
    {
      type: "item/started",
      item_type: "user_message",
      item_id: "recovered",
      uuid: "recovered",
      pending,
      content: [{ type: "text", text: "Recovered input" }],
    },
    undefined,
    undefined,
    refs,
  );
  const reloading = enqueueHistoryRequest(
    applyTaskControl(withPrompt, {
      type: "task_reload",
      tid: 1,
      reason: "exit",
    }),
    "replace",
  );
  const replaying = applyTaskControl(reloading, {
    type: "task_history_start",
    outline: [],
    tid: 1,
    total: 0,
    window_start: 0,
    history_length: 0,
    user_before_window: false,
    epoch: "test-epoch",
    generation: 1,
  });
  return applyTaskControl(replaying, {
    type: "task_history_end",
    tid: 1,
  });
}
it("does not recover a confirmed prompt when an exited task has empty history", () => {
  const { task } = fixture();
  expect(
    taskAfterExitReload(task, false, { base: null }).recoveredDrafts,
  ).toEqual([]);
});

it("rejects a composer while the InputBox draft recovery effect is pending", async () => {
  const { client, task } = fixture();
  const recovered = taskAfterExitReload(task, true, undefined);
  expect(recovered.recoveredDrafts.map(({ text }) => text)).toEqual([
    "Recovered input",
  ]);
  const withReply = reduceTaskEvent(
    recovered,
    {
      type: "item/started",
      item_type: "text",
      item_id: "reply",
      text: "Retained reply",
    },
    0,
    undefined,
    { rowBase: 0 },
  );

  client.tasks.set(1, withReply);
  await expect(
    (await taskView(client, 1)).locator(".input-textarea").count(),
  ).rejects.toThrow("pending InputBox draft recovery effect");
  const transcript = await messageListView(client, 1);
  expect(await transcript.locator(".input-textarea").count()).toBe(0);
  expect(
    await transcript.locator(".assistant-message").textContent(),
  ).toContain("Retained reply");
});

function viewFixture() {
  const workspace = "Workspace";
  const projectPath = "/workspace/project";
  const frames: HarnessClient["frames"] = [
    { type: "workspaces_list", workspaces: [] },
    {
      type: "workspaces_list",
      workspaces: [
        {
          name: workspace,
          default_agent: "",
          default_task_type: "",
          discovery: "ready",
          projects: [
            {
              name: "My Project",
              path: projectPath,
              virtual: false,
              exists: true,
            },
          ],
        },
      ],
    },
  ];
  const { client, task } = fixture({ frames, devMode: true });
  Object.assign(task, {
    title: "Project root",
    workspace,
    projectPath,
    historyLoaded: true,
  });
  client.tasks.set(2, {
    ...makeTaskState(2),
    title: "Child task",
    parentTid: 1,
    workspace,
    projectPath,
  });
  client.tasks.set(3, { ...makeTaskState(3), title: "Ungrouped root" });
  return client;
}

afterAll(closeSnapshots);

it("renders one active task pane alongside the real Sidebar", async () => {
  const view = await taskView(viewFixture(), 1);
  const app = view.locator(".app.has-sidebar");
  expect(await app.locator("a.sidebar-item[data-tid='1']").count()).toBe(1);
  expect(await app.locator("div[data-tid='2']").count()).toBe(0);
  expect(await view.activePane.getAttribute("data-tid")).toBe("1");
  expect(await view.activePane.locator(".btn-banner-archive").count()).toBe(1);
});

it("renders project and ungrouped roots from the latest workspace list in the welcome view", async () => {
  const view = welcomeView(viewFixture());
  const welcome = view.locator(".app.welcome-page-container");
  const labels = welcome.locator(".sidebar-item .sidebar-label");
  expect(await labels.count()).toBe(2);
  expect(await labels.first().textContent()).toBe("Project root");
  expect(await labels.last().textContent()).toBe("Ungrouped root");
  expect(await view.locator(".app.has-sidebar").count()).toBe(0);
});

it("follows a welcome link into its project task pane", async () => {
  const view = welcomeView(viewFixture());
  const link = view.locator("a.sidebar-item", { hasText: "Project root" });
  expect(await link.getAttribute("href")).toBe(
    "/Workspace/My%20Project/task/1",
  );
  const destination = await follow(link, 1);
  expect(await destination.activePane.getAttribute("data-tid")).toBe("1");
});

it("follows a Sidebar link into a different task pane", async () => {
  const view = await taskView(viewFixture(), 1);
  const link = view.locator("a.sidebar-item[data-tid='3']");
  const destination = await follow(link, 3);
  expect(await destination.activePane.getAttribute("data-tid")).toBe("3");
});

it("rejects a Sidebar link for the wrong task", async () => {
  const view = await taskView(viewFixture(), 1);
  const link = view.locator("a.sidebar-item[data-tid='1']");
  await expect(follow(link, 2)).rejects.toThrow(/Navigation identity/);
});

it("requires a single link before following it", async () => {
  const view = welcomeView(viewFixture());
  await expect(follow(view.locator("a.sidebar-item"), 1)).rejects.toThrow(
    /strict mode violation/,
  );
});

it("follows a nested welcome label through its enclosing anchor", async () => {
  const view = welcomeView(viewFixture());
  const label = view.locator("a.sidebar-item .sidebar-label", {
    hasText: "Project root",
  });
  const destination = await follow(label, 1);
  expect(await destination.activePane.getAttribute("data-tid")).toBe("1");
});

it("follows a nested Sidebar label through its enclosing task row", async () => {
  const view = await taskView(viewFixture(), 1);
  const label = view.locator("a.sidebar-item[data-tid='3'] .sidebar-label");
  const destination = await follow(label, 3);
  expect(await destination.activePane.getAttribute("data-tid")).toBe("3");
});

it("rejects a visible element with no enclosing navigation identity", async () => {
  const view = welcomeView(viewFixture());
  await expect(
    follow(view.locator(".app.welcome-page-container"), 1),
  ).rejects.toThrow(/Navigation identity/);
});

it("rejects the active pane as a navigation target even with a matching data-tid", async () => {
  const view = await taskView(viewFixture(), 1);
  expect(await view.activePane.getAttribute("data-tid")).toBe("1");
  await expect(follow(view.activePane, 1)).rejects.toThrow(
    /Navigation identity data-tid/,
  );
});

it("checks a visible selector's navigation identity before visibility", async () => {
  const view = await taskView(viewFixture(), 1);
  await expect(
    follow(view.locator('div[data-tid="1"]:visible'), 1),
  ).rejects.toThrow(/Navigation identity data-tid missing/);
});

it("checks a wrong destination before visibility", async () => {
  const view = await taskView(viewFixture(), 1);
  const link = view.locator("a.sidebar-item[data-tid='3']");
  const original = view.render;
  vi.spyOn(view, "render").mockImplementation(() =>
    original().replace(/<a(?=[^>]*data-tid="3")/, '<a style="DISPLAY:none"'),
  );
  await expect(follow(link, 1)).rejects.toThrow(
    /Navigation identity data-tid: expected 1, received 3/,
  );
});
