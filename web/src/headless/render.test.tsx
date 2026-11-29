import { afterAll, describe, expect, it } from "vitest";
import { createOrdinaryDraftStore } from "../ordinaryDraftStore";
import {
  applyTaskControl,
  reduceTaskEvent,
  requestHistoryReply,
} from "../taskFrames";
import { makeTaskState, type Block } from "../types";
import type { HarnessClient } from "./client";
import { closeSnapshots } from "./snapshot";
import {
  all,
  follow,
  one,
  renderSidebar,
  renderTaskPane,
  taskView,
  welcomeView,
} from "./render";

function fixture() {
  const task = makeTaskState(1);
  const client = {
    connected: true,
    devMode: true,
    draftStore: createOrdinaryDraftStore(),
    tasks: new Map([[1, task]]),
  };
  return { client, task };
}

describe("renderTaskPane", () => {
  it("queries the real stopped-task Archive button", () => {
    const { client } = fixture();
    expect(one(renderTaskPane(client, 1), ".btn-banner-archive")).toBeDefined();
  });

  it("uses the ordinary draft store when rendering suggestions", () => {
    const { client, task } = fixture();
    task.suggestions = { items: ["Continue"] };
    expect(one(renderTaskPane(client, 1), ".suggestions")).toBeDefined();
    client.draftStore.ensure(task.uuid, "");
    client.draftStore.write(task.uuid, "Draft");
    const pane = renderTaskPane(client, 1);
    expect(one(pane, ".suggestions")).toBeUndefined();
    expect(one(pane, ".input-textarea")?.textContent).toBe("Draft");
  });

  it("queries Task results and nested user rows only under completed tools", () => {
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
    task.blocks.set(block.itemId, block);
    task.messages = [
      { type: "assistant", id: "outer", content: [], blockIds: [block.itemId] },
      {
        type: "user",
        id: "inner",
        parentToolUseId: block.itemId,
        content: [{ type: "text", text: "Nested user" }],
      },
    ];
    const result = ".tool-result-container .text-content";
    const user = ".message.user-message";
    expect(all(renderTaskPane(client, 1), result, "Done.")).toHaveLength(0);
    expect(all(renderTaskPane(client, 1), user)).toHaveLength(0);
    block.completed = true;
    const completed = renderTaskPane(client, 1);
    expect(all(completed, result, "Done.")).toHaveLength(1);
    expect(all(completed, user, "Nested user")).toHaveLength(1);
  });

  it("fails fast when server status has not arrived", () => {
    const { client } = fixture();
    expect(() => renderTaskPane({ ...client, devMode: undefined }, 1)).toThrow(
      "server_status",
    );
  });
});

it("renders the ordinary task label in the real Sidebar", () => {
  const { client, task } = fixture();
  task.title = "Restored task";
  const label = one(
    renderSidebar(client),
    ".sidebar-item .sidebar-label",
    "Restored task",
  );
  expect(label?.closest(".sidebar-item")?.getAttribute("data-tid")).toBe("1");
  expect(CSS.escape("0:name")).toBe("\\30 \\:name");
});

it("rejects browser operations outside the render probe surface", () => {
  expect(CSS.supports("field-sizing", "content")).toBe(false);
  expect(() => CSS.supports("display", "grid")).toThrow("CSS.supports");
  expect(() => document.createElement("div")).toThrow("render probe element");
  expect(() => document.head.appendChild({} as Node)).toThrow("style");
  expect(() => document.getElementById("task")).toThrow("getElementById");
});

it("rejects a composer while the InputBox draft recovery effect is pending", () => {
  const { client, task } = fixture();
  const withPrompt = reduceTaskEvent(task, {
    type: "item/started",
    item_type: "user_message",
    item_id: "recovered",
    content: [{ type: "text", text: "Recovered input" }],
  });
  const reloading = requestHistoryReply(
    applyTaskControl(withPrompt, { type: "task_reload", tid: 1 }),
  );
  const replaying = applyTaskControl(reloading, {
    type: "task_history_start",
    tid: 1,
    total: 0,
  });
  const recovered = applyTaskControl(replaying, {
    type: "task_history_end",
    tid: 1,
  });
  expect(recovered.inputDraft).toBe("Recovered input");

  client.tasks.set(1, recovered);
  expect(() => renderTaskPane(client, 1)).toThrow(
    "pending InputBox draft recovery effect",
  );
});

function viewFixture() {
  const { client, task } = fixture();
  const workspace = "Workspace";
  const projectPath = "/workspace/project";
  Object.assign(task, { title: "Project root", workspace, projectPath });
  client.tasks.set(2, {
    ...makeTaskState(2),
    title: "Child task",
    parentTid: 1,
    workspace,
    projectPath,
  });
  client.tasks.set(3, { ...makeTaskState(3), title: "Ungrouped root" });
  const frames: HarnessClient["frames"] = [
    { type: "workspaces_list", workspaces: [] },
    {
      type: "workspaces_list",
      workspaces: [
        {
          name: workspace,
          projects: [{ name: "My Project", path: projectPath }],
        },
      ],
    },
  ];
  const waitFor: HarnessClient["waitFor"] = async (label, find) => {
    const result = await find();
    if (result === false || result === undefined)
      throw new Error(
        `Unsatisfied view assertion: ${typeof label === "string" ? label : label()}`,
      );
    return result;
  };
  // Views read only these client fields. This fixture has no live connection.
  return { ...client, frames, waitFor } as HarnessClient;
}

afterAll(closeSnapshots);

it("renders one active task pane alongside the real Sidebar", async () => {
  const view = taskView(viewFixture(), 1);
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
  expect(await link.getAttribute("href")).toBe("/Workspace/My Project/task/1");
  const destination = await follow(link, 1);
  expect(await destination.activePane.getAttribute("data-tid")).toBe("1");
});

it("follows a Sidebar link into a different task pane", async () => {
  const view = taskView(viewFixture(), 1);
  const link = view.locator("a.sidebar-item[data-tid='3']");
  const destination = await follow(link, 3);
  expect(await destination.activePane.getAttribute("data-tid")).toBe("3");
});

it("rejects a Sidebar link for the wrong task", async () => {
  const view = taskView(viewFixture(), 1);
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
  const view = taskView(viewFixture(), 1);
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
  const view = taskView(viewFixture(), 1);
  expect(await view.activePane.getAttribute("data-tid")).toBe("1");
  await expect(follow(view.activePane, 1)).rejects.toThrow(
    /Navigation identity data-tid/,
  );
});
