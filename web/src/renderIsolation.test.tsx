/** @vitest-environment jsdom */

import { act } from "preact/test-utils";
import { expect, it, vi } from "vitest";
import { App } from "./app";
import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import {
  MockConnection,
  mountAppForRenderCounts,
} from "./test-support/renderCounts";

vi.hoisted(() => {
  vi.stubGlobal("CSS", {
    supports: () => false,
    escape: (value: string) => value,
  });
  vi.stubGlobal("matchMedia", () => ({
    matches: false,
    addEventListener() {},
    removeEventListener() {},
  }));
});

let connection: MockConnection;

vi.mock("./connection", () => ({
  Connection: function () {
    connection = new MockConnection();
    return connection;
  },
}));

const publicationBaseline = {
  App: 0,
  AppContent: 1,
  Sidebar: 0,
  SidebarItem: 0,
  TaskLink: 1,
  SessionViewInner: 1,
  MessageView: 0,
  rowBuilds: 20,
  AskUserForm: 1,
};

it.each([1, 2])(
  "matches the real App render baseline for AskUser draft edits and an unopened task delta (mount %i)",
  async () => {
    const tid = 42;
    const backgroundTid = 43;
    const projectPath = "/source/project";
    const { root, flushPublication, takeCounts, assertSetupCounts } =
      await mountAppForRenderCounts(`/source/project/task/${tid}`, <App />);
    expect(root.querySelector(".error-boundary")?.textContent).toBeUndefined();
    await flushPublication(() => {
      connection.onControlMessage({
        type: "workspaces_list",
        workspaces: [
          {
            name: "source",
            projects: [{ name: "project", path: projectPath }],
          },
        ],
      });
      connection.onControlMessage({
        type: "server_status",
        protocol_fingerprint: PROTOCOL_FINGERPRINT,
        dev_mode: false,
        build_id: "",
        ui: {
          history: { initial_events: 100 },
          usage: { coloring: "pace", remaining: false },
          sidebar: { order: "oldest_first", sort: "creation" },
        },
        heic_conversion: { available: true },
        auth_enabled: false,
      });
      connection.onControlMessage({
        type: "tasks_list",
        complete: true,
        tasks: [tid, backgroundTid, 44].map((id) => ({
          tid: id,
          title: `Task ${id}`,
          workspace: "source",
          project_path: projectPath,
          driver: "claude",
          child_count: 0,
          alive: true,
          resumable: false,
          isProcessing: id === backgroundTid,
          status: "active",
        })),
      });
    });

    const historyLength = 40;
    expect(connection.requestHistory.mock.calls.map(([id]) => id)).toEqual([
      tid,
    ]);
    await flushPublication(() => {
      connection.onControlMessage({
        type: "task_history_start",
        tid,
        total: historyLength,
        window_start: 0,
        history_length: historyLength,
        user_before_window: false,
      });
      for (let i = 0; i < 10; i++) {
        const user = `user-${i}`;
        const assistant = `assistant-${i}`;
        connection.onTaskMessage(
          tid,
          {
            type: "item/started",
            item_type: "user_message",
            item_id: user,
            uuid: user,
            content: [{ type: "text", text: `Question ${i}` }],
          },
          4 * i,
        );
        connection.onTaskMessage(
          tid,
          {
            type: "item/started",
            item_type: "text",
            item_id: assistant,
            text: i === 9 ? "See [follow-up](/task/43)." : `Answer ${i}`,
          },
          4 * i + 1,
        );
        connection.onTaskMessage(
          tid,
          {
            type: "item/completed",
            item_id: assistant,
          },
          4 * i + 2,
        );
        connection.onTaskMessage(tid, { type: "turn/stop" }, 4 * i + 3);
      }
      connection.onControlMessage({ type: "task_history_end", tid });
      connection.onTaskMessage(
        backgroundTid,
        {
          type: "item/started",
          item_type: "text",
          item_id: "background-answer",
          text: "Streaming",
        },
        0,
      );
      connection.onControlMessage({
        type: "ask_user_question",
        tid,
        tool_use_id: "ask",
        draft: [{ selectedOptions: [], other: false, customText: "" }],
        questions: [
          {
            header: "Scope",
            question: "Which files?",
            options: [{ label: "All", description: "Review every file" }],
          },
        ],
      });
    });

    expect(root.querySelectorAll(".sidebar-item[data-tid]")).toHaveLength(3);
    expect(root.querySelectorAll(".message-list .user-message")).toHaveLength(
      10,
    );
    expect(
      root.querySelector(
        '.message-list a.task-link[data-markdown-destination="/task/43"]',
      ),
    ).not.toBeNull();
    expect(assertSetupCounts().MessageView).toBe(20);

    const other = root.querySelector<HTMLButtonElement>(
      ".ask-user-form button.other",
    )!;
    expect(other.textContent.trim()).toBe("Other");
    await act(() => {
      other.click();
    });
    expect(connection.setAskUserDraft).toHaveBeenLastCalledWith(tid, "ask", [
      { selectedOptions: [], other: true, customText: "" },
    ]);
    takeCounts();

    for (const value of ["a", "ab", "abc"]) {
      const textarea =
        root.querySelector<HTMLTextAreaElement>(".ask-custom-input")!;
      await act(() => {
        textarea.value = value;
        textarea.dispatchEvent(new Event("input", { bubbles: true }));
      });
      expect(textarea.value).toBe(value);
      expect(takeCounts(), `typing "${value}"`).toEqual(publicationBaseline);
    }

    await flushPublication(() => {
      connection.onTaskMessage(
        backgroundTid,
        {
          type: "item/delta",
          delta_type: "text_delta",
          item_id: "background-answer",
          content: " quietly",
        },
        1,
      );
    });
    expect(takeCounts(), "unopened task delta").toEqual(publicationBaseline);
    expect(connection.requestHistory.mock.calls.map(([id]) => id)).toEqual([
      tid,
    ]);
  },
);
