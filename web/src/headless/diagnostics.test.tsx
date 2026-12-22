import { taskCreatedMessage } from "../testFixtures/controlMessages";
import { taskUpdateFixture } from "../test-support/taskSnapshots";
import type { HistoryReferences } from "../frameDispatch";
import { createRef } from "preact";
// @vitest-environment jsdom
import { describe, expect, it } from "vitest";
import renderToString from "preact-render-to-string";
import { AssistantMessage } from "../components/AssistantMessage";
import { MessageList } from "../components/MessageList";
import { UserMessage } from "../components/UserMessage";
import { DevModeContext } from "../devMode";
import { configureTreeSitterAssets } from "../lib/treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { withTaskLinks } from "../test-support/taskLinks";
import type { AgnosticEvent } from "../protocol";
import type { TaskState } from "../types";
import { agentMessageHandlingFailedSubject } from "./diagnostics";
import { TaskModel } from "./taskModel";
import { testTaskActionRefusals } from "../testFixtures/taskActionRefusals";

function renderAssistant(task: TaskState): HTMLElement {
  const message = task.messages.find((entry) => entry.type === "assistant")!;
  const resolvedBlocks = message.blockIds!.map((id) => task.blocks.get(id)!);
  const container = document.createElement("div");
  container.innerHTML = renderToString(
    withTaskLinks(
      <DevModeContext.Provider value={true}>
        <AssistantMessage message={message} resolvedBlocks={resolvedBlocks} />
      </DevModeContext.Provider>,
    ),
  );
  return container;
}

function expectExtraFields(model: TaskModel, extras: Record<string, unknown>) {
  expect(model.unknownAgentData()).toEqual([
    `Task 2: Unknown extra fields: ${JSON.stringify(extras)}`,
  ]);

  const container = renderMessages(model.tasks.get(2)!, true);
  const fields = container.querySelectorAll(".unknown-extra-fields");
  expect(fields).toHaveLength(1);
  expect(
    Array.from(fields[0]!.children, (row) => row.textContent.trim()),
  ).toEqual(
    Object.entries(extras).map(
      ([key, value]) =>
        `${key}: ${typeof value === "string" ? value : JSON.stringify(value)}`,
    ),
  );
}

function renderMessages(task: TaskState, devMode: boolean): HTMLElement {
  const container = document.createElement("div");
  container.innerHTML = renderToString(
    withTaskLinks(
      <DevModeContext.Provider value={devMode}>
        <MessageList
          containerRef={createRef()}
          taskTid={2}
          messages={task.messages}
          replacementEvents={task.replacementEvents}
          taskUuid={task.uuid}
          isProcessing={false}
          bandStatus=""
        />
      </DevModeContext.Provider>,
      { tasks: new Map([[task.uuid, task]]) },
    ),
  );
  return container;
}

function diagnosticTaskModel() {
  const model = new TaskModel();
  model.applyControl(taskCreatedMessage({ tid: 2 }));
  model.applyControl({ type: "task_details", tid: 2, details: {} });
  return model;
}

function startText(model: TaskModel) {
  model.applyEvent(
    2,
    {
      type: "item/started",
      item_id: "text-1",
      item_type: "text",
      text: "Assistant response",
    },
    0,
    undefined,
    { rowBase: 0 },
  );
  model.applyEvent(
    2,
    {
      type: "item/completed",
      item_id: "text-1",
    },
    1,
    undefined,
    { base: 0 },
  );
}

describe("unknownAgentData", () => {
  const dispatchFailure = {
    type: "cydo/task_diagnostic",
    severity: "error",
    subject: agentMessageHandlingFailedSubject,
    body: "Codex notification item/completed could not be handled.",
  } as const;

  it("reports an agent message handling failure", () => {
    const model = new TaskModel();
    model.applyEvent(2, dispatchFailure, undefined, undefined, {
      rowBase: null,
    });

    expect(model.unknownAgentData()).toEqual([
      expect.stringMatching(/^Task 2: Agent message handling failed(?:$|:)/),
    ]);
  });

  it("does not report an unrelated error diagnostic", () => {
    const model = new TaskModel();
    model.applyEvent(
      2,
      { ...dispatchFailure, subject: "Agent error" },
      undefined,
      undefined,
      { rowBase: null },
    );

    expect(model.unknownAgentData()).toEqual([]);
  });

  it("renders the handling failure label outside dev mode", () => {
    const model = new TaskModel();
    model.applyEvent(2, dispatchFailure, undefined, undefined, {
      rowBase: null,
    });

    const html = renderMessages(model.tasks.get(2)!, false);
    const labels = html.querySelectorAll(
      ".diagnostic-error .error-block-label",
    );
    expect(labels).toHaveLength(1);
    expect(labels[0]?.textContent).toBe("Agent message handling failed");
  });

  const unrecognized = {
    type: "agent/unrecognized",
    reason: "Unsupported event: vendor/new-event",
  } as const;

  it("reports an unrecognized event outside a turn", () => {
    const model = new TaskModel();
    model.applyControl(
      taskCreatedMessage({
        tid: 1,
      }),
    );
    model.applyControl(
      taskCreatedMessage({
        tid: 2,
        parent_tid: 1,
      }),
    );
    model.applyEvent(2, unrecognized, undefined, undefined, { rowBase: null });

    expect(model.unknownAgentData()).toEqual([
      'Task 2: Unrecognized agent data: "Unsupported event: vendor/new-event"',
    ]);
  });

  it("reports the same unrecognized block that the assistant renders", () => {
    const model = diagnosticTaskModel();
    startText(model);
    model.applyEvent(2, unrecognized, 2, undefined, { rowBase: 0 });

    expect(model.unknownAgentData()).toEqual([
      'Task 2: Unrecognized agent data: "Unsupported event: vendor/new-event"',
    ]);
    const html = renderAssistant(model.tasks.get(2)!);
    expect(html.querySelector(".unknown-block-label")?.textContent).toBe(
      "Unrecognized agent data",
    );
    expect(html.querySelector(".unknown-block pre")?.textContent).toBe(
      unrecognized.reason,
    );
  });

  it("reports the unknown tool-result field shown for a completed Claude Bash tool", () => {
    configureTreeSitterAssets(installedTreeSitterBytes);
    const model = completedBash();
    model.applyEvent(
      2,
      {
        ...toolResult,
        tool_result: {
          stdout: "command output",
          vendorResult: "unexpected result",
        },
      },
      2,
      undefined,
      { base: 0 },
    );

    expect(model.unknownAgentData()).toEqual([
      'Task 2: Unknown tool result fields: {"vendorResult":"unexpected result"}',
    ]);
    const fields = renderAssistant(model.tasks.get(2)!).querySelectorAll(
      ".unknown-result-fields",
    );
    expect(fields).toHaveLength(1);
    expect(fields[0]!.textContent).toContain("vendorResult");
    expect(fields[0]!.textContent).toContain("unexpected result");
    expect(fields[0]!.textContent).not.toContain("stdout");
  });

  it("accounts for Pi MCP tool result metadata and still reports extra keys", () => {
    const model = new TaskModel();
    model.applyControl(
      taskCreatedMessage({
        tid: 2,
        agent_name: "pi",
      }),
    );
    model.applyEvent(
      2,
      {
        type: "session/init",
        session_id: "pi-session",
        model: "anthropic/claude-sonnet-4-6",
        cwd: "/work",
        tools: [],
        agent_version: "1.8.0",
        permission_mode: "",
        agent: "pi",
      },
      0,
    );
    model.applyEvent(
      2,
      {
        type: "item/started",
        item_id: "toolu_mcp_1",
        item_type: "tool_use",
        name: "ping",
        tool_server: "direct",
        tool_source: "mcp",
        input: {},
      },
      1,
      undefined,
      { rowBase: 1 },
    );
    model.applyEvent(
      2,
      {
        type: "item/result",
        item_id: "toolu_mcp_1",
        content: [{ type: "text", text: "pong" }],
        tool_result: {
          server: "direct",
          tool: "ping",
          fullOutputPath: "/tmp/out.txt",
        },
      },
      2,
      undefined,
      { base: 1 },
    );
    expect(model.unknownAgentData()).toEqual([]);

    model.applyEvent(
      2,
      {
        type: "item/result",
        item_id: "toolu_mcp_1",
        content: [{ type: "text", text: "pong" }],
        tool_result: {
          server: "direct",
          tool: "ping",
          unexpectedKey: 42,
        },
      },
      3,
      undefined,
      { base: 1 },
    );
    expect(model.unknownAgentData()).toEqual([
      'Task 2: Unknown tool result fields: {"unexpectedKey":42}',
    ]);
  });

  it("reports message extras shown by the assistant", () => {
    const model = diagnosticTaskModel();
    startText(model);
    model.applyEvent(
      2,
      {
        type: "turn/stop",
        extras: { vendorTurn: "unexpected turn metadata" },
      },
      2,
      undefined,
      { rowBase: 0 },
    );

    expect(model.unknownAgentData()).toEqual([
      'Task 2: Unknown extra fields: {"vendorTurn":"unexpected turn metadata"}',
    ]);
    const html = renderAssistant(model.tasks.get(2)!);
    const fields = html.querySelector(".unknown-extra-fields")?.textContent;
    expect(fields).toContain("vendorTurn");
    expect(fields).toContain("unexpected turn metadata");
  });

  function completeTextWithCaller(
    model: TaskModel,
    caller: Record<string, unknown>,
  ) {
    model.applyEvent(
      2,
      {
        type: "item/started",
        item_id: "text-1",
        item_type: "text",
        text: "Assistant response",
      },
      0,
      undefined,
      { rowBase: 0 },
    );
    model.applyEvent(
      2,
      {
        type: "item/completed",
        item_id: "text-1",
        extras: { caller },
      },
      1,
      undefined,
      { base: 0 },
    );
  }

  it("exempts an exact direct caller from diagnostics and rendering", () => {
    const model = diagnosticTaskModel();
    completeTextWithCaller(model, { type: "direct" });

    expect(model.unknownAgentData()).toEqual([]);
    const html = renderAssistant(model.tasks.get(2)!);
    expect(html.querySelector(".unknown-extra-fields")).toBeNull();
  });

  it.each([
    { type: "stage3-unknown-caller" },
    { type: "direct", vendorCaller: true },
  ])("reports and renders caller metadata %j", (caller) => {
    const model = diagnosticTaskModel();
    completeTextWithCaller(model, caller);

    expectExtraFields(model, { caller });
  });

  const toolStart = {
    type: "item/started",
    item_id: "tool-1",
    item_type: "tool_use",
    name: "Bash",
    input: { command: "pwd" },
  } as const;
  const toolComplete = { type: "item/completed", item_id: "tool-1" } as const;
  const toolResult = {
    type: "item/result",
    item_id: "tool-1",
    content: [{ type: "text", text: "command output" }],
  } as const;

  function completedBash() {
    const model = new TaskModel();
    model.applyControl(
      taskUpdateFixture({
        tid: 2,
        child_count: 0,
        browse_only: false,
        alive: true,
        resumable: true,
        input_state: "ready" as const,
        agent_bound: true,
        isProcessing: true,
        action_refusals: testTaskActionRefusals,
        driver: "claude",
        runtime_driver: "claude",
      }),
    );
    model.applyEvent(2, toolStart, 0, undefined, { rowBase: 0 });
    model.applyEvent(2, toolComplete, 1, undefined, { base: 0 });
    return model;
  }

  it("keeps extras sent only at item start after completion and result", () => {
    const model = diagnosticTaskModel();
    const extras = { vendorStart: "start metadata" };
    model.applyEvent(2, { ...toolStart, extras }, 0, undefined, {
      rowBase: 0,
    });
    model.applyEvent(2, toolComplete, 1, undefined, { base: 0 });
    model.applyEvent(2, toolResult, 2, undefined, { base: 0 });

    expectExtraFields(model, extras);
  });

  it("reports extras sent only at item result", () => {
    const model = diagnosticTaskModel();
    const extras = { vendorResult: "result metadata" };
    model.applyEvent(2, toolStart, 0, undefined, { rowBase: 0 });
    model.applyEvent(2, toolComplete, 1, undefined, { base: 0 });
    model.applyEvent(2, { ...toolResult, extras }, 2, undefined, {
      base: 0,
    });

    expectExtraFields(model, extras);
  });

  it("retains an unknown caller after the displayed caller changes", () => {
    const model = diagnosticTaskModel();
    model.applyEvent(
      2,
      {
        ...toolStart,
        extras: { caller: { type: "vendor" } },
      },
      0,
      undefined,
      { rowBase: 0 },
    );
    model.applyEvent(
      2,
      {
        ...toolComplete,
        extras: { caller: { type: "direct" } },
      },
      1,
      undefined,
      { base: 0 },
    );

    expect(model.unknownAgentData()).toEqual([
      'Task 2: Unknown extra fields: {"caller":{"type":"vendor"}}',
    ]);
    expect([...model.tasks.get(2)!.blocks.values()]).toMatchObject([
      { extras: { caller: { type: "direct" } } },
    ]);
  });

  it("retains an unknown result field after a subsequent result replaces it", () => {
    const model = completedBash();
    model.applyEvent(
      2,
      { ...toolResult, tool_result: { vendorResult: 1 } },
      2,
      undefined,
      { base: 0 },
    );
    model.applyEvent(
      2,
      {
        ...toolResult,
        tool_result: { stdout: "command output" },
      },
      3,
      undefined,
      { base: 0 },
    );

    expect(model.unknownAgentData()).toEqual([
      'Task 2: Unknown tool result fields: {"vendorResult":1}',
    ]);
  });

  it.each([
    { frameCaller: "vendor", contentCaller: "direct" },
    { frameCaller: "direct", contentCaller: "vendor" },
  ])(
    "reports a vendor caller with frame caller $frameCaller and content caller $contentCaller",
    ({ frameCaller, contentCaller }) => {
      const model = completedBash();
      model.applyEvent(
        2,
        {
          ...toolResult,
          extras: { caller: { type: frameCaller } },
          content: [
            {
              ...toolResult.content[0],
              extras: { caller: { type: contentCaller } },
            },
          ],
        },
        2,
        undefined,
        { base: 0 },
      );

      expect(model.unknownAgentData()).toEqual([
        'Task 2: Unknown extra fields: {"caller":{"type":"vendor"}}',
      ]);
    },
  );

  it("reports overwritten turn extras from both frames", () => {
    const model = diagnosticTaskModel();
    startText(model);
    model.applyEvent(
      2,
      { type: "turn/delta", extras: { x: "first" } },
      2,
      undefined,
      { rowBase: 0 },
    );
    model.applyEvent(
      2,
      { type: "turn/stop", extras: { x: "second" } },
      3,
      undefined,
      { rowBase: 0 },
    );

    expect(model.unknownAgentData()).toEqual([
      'Task 2: Unknown extra fields: {"x":"first"}',
      'Task 2: Unknown extra fields: {"x":"second"}',
    ]);
  });

  it("reports nested extras from a user message content block", () => {
    const model = new TaskModel();
    const extras = { vendorContent: { source: "user" } };
    model.applyEvent(
      2,
      {
        type: "item/started",
        item_id: "user-1",
        item_type: "user_message",
        content: [{ type: "text", text: "User request", extras }],
      },
      undefined,
      undefined,
      { base: null },
    );

    expectExtraFields(model, extras);
  });

  it("reports nested extras from a tool result content block", () => {
    const model = diagnosticTaskModel();
    const extras = { vendorContent: { source: "tool" } };
    model.applyEvent(2, toolStart, 0, undefined, { rowBase: 0 });
    model.applyEvent(2, toolComplete, 1, undefined, { base: 0 });
    model.applyEvent(
      2,
      {
        ...toolResult,
        content: [{ ...toolResult.content[0], extras }],
      },
      2,
      undefined,
      { base: 0 },
    );

    expectExtraFields(model, extras);
  });

  it.each([
    { event: { type: "session/status", status: "compacting" } },
    {
      event: { type: "task/updated", task_id: "missing-task" },
      refs: { base: null },
    },
    { event: { type: "turn/stop" }, refs: { rowBase: null } },
  ] satisfies { event: AgnosticEvent; refs?: HistoryReferences }[])(
    "reports $event.type extras without adding a row",
    ({ event, refs }) => {
      const model = new TaskModel();
      const extras = { vendorMetadata: event.type };
      model.applyEvent(2, { ...event, extras }, 1, undefined, refs);

      expect(model.unknownAgentData()).toEqual([
        `Task 2: Unknown extra fields: ${JSON.stringify(extras)}`,
      ]);
      expect(model.tasks.get(2)!.messages).toEqual([]);
    },
  );

  it("rejects a tool result with no recorded start without changing the transcript", () => {
    const model = new TaskModel();
    model.applyEvent(
      2,
      {
        type: "item/started",
        item_id: "user-1",
        item_type: "user_message",
        content: [{ type: "text", text: "User request" }],
      },
      undefined,
      undefined,
      { base: null },
    );
    const before = model.tasks.get(2)!;
    const messages = [...before.messages];
    const blocks = new Map(before.blocks);
    const event = {
      ...toolResult,
      tool_result: { vendorResult: "unmatched payload" },
    };
    expect(() => {
      model.applyEvent(2, event, 1, undefined, { base: null });
    }).toThrow("Null history base on item/result");
    expect(model.unknownAgentData()).toEqual([
      `Task 2: Unmatched tool result: ${JSON.stringify(event)}`,
    ]);
    const task = model.tasks.get(2)!;
    expect(task.messages).toEqual(messages);
    expect(task.blocks).toEqual(blocks);
    const html = renderMessages(task, false);
    expect(html.querySelector(".user-message")?.textContent).toContain(
      "User request",
    );
    expect(html.querySelector(".assistant-message")).toBeNull();
  });

  it("reports the unknown user block shown only in dev mode", () => {
    const model = new TaskModel();
    const vendorBlock = { type: "vendor_block", data: "vendor payload" };
    model.applyEvent(
      2,
      {
        type: "item/started",
        item_id: "user-1",
        item_type: "user_message",
        content: [{ type: "text", text: "User request" }, vendorBlock],
      },
      undefined,
      undefined,
      { base: null },
    );

    expect(model.unknownAgentData()).toEqual([
      `Task 2: Unknown block: ${JSON.stringify(vendorBlock)}`,
    ]);
    const [message] = model.tasks.get(2)!.messages;
    const container = document.createElement("div");
    container.innerHTML = renderToString(
      <DevModeContext.Provider value={true}>
        <UserMessage message={message!} />
      </DevModeContext.Provider>,
    );
    const blocks = container.querySelectorAll(".unknown-block");
    expect(blocks).toHaveLength(1);
    expect(blocks[0]!.querySelector(".unknown-block-label")?.textContent).toBe(
      "Unknown block type: vendor_block",
    );
    expect(JSON.parse(blocks[0]!.querySelector("pre")!.textContent)).toEqual(
      vendorBlock,
    );

    container.innerHTML = renderToString(
      <DevModeContext.Provider value={false}>
        <UserMessage message={message!} />
      </DevModeContext.Provider>,
    );
    expect(container.querySelector(".unknown-block")).toBeNull();
  });

  it("reports the unsupported item type shown by the assistant", () => {
    const model = diagnosticTaskModel();
    const event = {
      type: "item/started",
      item_id: "vendor-1",
      item_type: "vendor/custom-block",
    } as const;
    model.applyEvent(2, event, 0, undefined, { rowBase: 0 });

    expect(model.unknownAgentData()).toEqual([
      `Task 2: Unknown block: ${JSON.stringify(event)}`,
    ]);
    const html = renderAssistant(model.tasks.get(2)!);
    expect(html.querySelector(".unknown-block-label")?.textContent).toBe(
      "Unknown block type: vendor/custom-block",
    );
  });
});
