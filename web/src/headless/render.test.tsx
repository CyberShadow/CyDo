import { describe, expect, it } from "vitest";
import { createOrdinaryDraftStore } from "../ordinaryDraftStore";
import {
  applyTaskControl,
  reduceTaskEvent,
  requestHistoryReply,
} from "../taskFrames";
import { makeTaskState, type Block } from "../types";
import { all, one, renderSidebar, renderTaskPane } from "./render";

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
