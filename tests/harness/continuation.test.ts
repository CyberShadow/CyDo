import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import {
  appendFileSync,
  existsSync,
  readFileSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import type { HarnessClient } from "../../web/src/headless/client";
import { canKillTask, computeStatusClass } from "../../web/src/taskStatus";
import type { AgentType } from "../lib/agent";
import { assistantText } from "../lib/rendered-fixtures";
import { harnessTest } from "../lib/harness";
import {
  assertPiContinuationHistory,
  historyPathForTask,
  lookupTaskSession,
  piHistoryEntries,
  readHistoryFile,
} from "../lib/history";

type JsonRecord = Record<string, unknown>;
type ResponsesItem = {
  type: string;
  role?: string;
  name?: string;
  namespace?: string;
  call_id?: string;
  output?: unknown;
  content?: Array<{
    type?: string;
    text?: string;
    encrypted_content?: string;
  }>;
};
type ResponsesRequest = {
  input: ResponsesItem[];
  threadId: string | null;
  userText: string | null;
};

function responsesCapture() {
  const path = process.env.MOCK_OPENAI_CAPTURE;
  if (!path) throw new Error("MOCK_OPENAI_CAPTURE is unset");
  const read = (): ResponsesRequest[] =>
    existsSync(path)
      ? readFileSync(path, "utf8")
          .split("\n")
          .filter(Boolean)
          .map((line) => JSON.parse(line))
      : [];
  const start = read().length;
  return () => read().slice(start);
}

type AnthropicBlock = {
  type: string;
  text?: string;
  name?: string;
  id?: string;
  tool_use_id?: string;
  is_error?: boolean;
};
type AnthropicRequest = {
  messages: { role: string; content: AnthropicBlock[] }[];
};

function anthropicCapture() {
  const path = process.env.MOCK_ANTHROPIC_CAPTURE;
  if (!path) throw new Error("MOCK_ANTHROPIC_CAPTURE is unset");
  return (): AnthropicRequest[] =>
    readFileSync(path, "utf8")
      .split("\n")
      .slice(0, -1)
      .map((line) => JSON.parse(line));
}

type ContinuationTool = "SwitchMode" | "Handoff";
const rejectedContinuationHistoryFragments = [
  "The user doesn't want to proceed with this tool use",
  "[Request interrupted by user",
  "aborted by user after",
  "<turn_aborted>",
];

function isJsonRecord(value: unknown): value is JsonRecord {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function* decodedTextFields(value: unknown): Generator<string> {
  if (typeof value === "string") yield value;
  else if (Array.isArray(value) || isJsonRecord(value)) {
    for (const field of Object.values(value)) yield* decodedTextFields(field);
  }
}

function hasToolDenial(value: unknown): boolean {
  if (Array.isArray(value)) return value.some(hasToolDenial);
  return (
    isJsonRecord(value) &&
    (Object.hasOwn(value, "toolDenialKind") ||
      Object.values(value).some(hasToolDenial))
  );
}

function requireJsonRecord(value: unknown, label: string): JsonRecord {
  if (!isJsonRecord(value)) throw new Error(`${label} must be a JSON object`);
  return value;
}

function requireJsonString(value: unknown, label: string): string {
  if (typeof value !== "string" || value.length === 0)
    throw new Error(`${label} must be a non-empty string`);
  return value;
}

function parseHistoryJsonl(rawHistory: string): JsonRecord[] {
  return rawHistory
    .split("\n")
    .filter((line) => line.length > 0)
    .map((line, index) =>
      requireJsonRecord(JSON.parse(line) as unknown, `JSONL line ${index + 1}`),
    );
}

function exactlyOne<T>(items: T[], label: string): T {
  // master continuation.spec.ts:86
  assert.equal(items.length, 1, label);
  return items[0]!;
}

function assertAcceptedContinuationText(text: string, prefix: string) {
  // master continuation.spec.ts:108
  assert.ok(text.startsWith(prefix), `Expected ${prefix} success text`);
  // master continuation.spec.ts:109
  assert.ok(text.includes("' accepted."));
}

function assertClaudeContinuationResult(
  rows: JsonRecord[],
  tool: ContinuationTool,
  successPrefix: string,
) {
  const toolUses: JsonRecord[] = [];
  for (const row of rows) {
    if (row.type !== "assistant" || !isJsonRecord(row.message)) continue;
    const content = row.message.content;
    if (!Array.isArray(content)) continue;
    for (const block of content) {
      if (
        isJsonRecord(block) &&
        block.type === "tool_use" &&
        block.name === `mcp__cydo__${tool}`
      ) {
        toolUses.push(block);
      }
    }
  }

  const toolUse = exactlyOne(toolUses, `Expected one Claude ${tool} tool_use`);
  const toolUseId = requireJsonString(toolUse.id, `Claude ${tool} tool_use id`);
  const toolResults: JsonRecord[] = [];
  for (const row of rows) {
    if (row.type !== "user" || !isJsonRecord(row.message)) continue;
    const content = row.message.content;
    if (!Array.isArray(content)) continue;
    for (const block of content) {
      if (
        isJsonRecord(block) &&
        block.type === "tool_result" &&
        block.tool_use_id === toolUseId
      ) {
        toolResults.push(block);
      }
    }
  }

  const toolResult = exactlyOne(
    toolResults,
    `Expected one Claude ${tool} tool_result for ${toolUseId}`,
  );
  assertAcceptedContinuationText(
    requireJsonString(toolResult.content, `Claude ${tool} tool result content`),
    successPrefix,
  );
}

function assertCopilotSwitchModeCorrection(
  rawHistory: string,
  wrapper: string,
  preface: string,
  promptTemplate: string,
) {
  const rows = parseHistoryJsonl(rawHistory);
  const start = exactlyOne(
    rows.filter(
      (row) =>
        row.type === "tool.execution_start" &&
        isJsonRecord(row.data) &&
        row.data.toolName === "cydo-SwitchMode",
    ),
    "Expected one Copilot cydo-SwitchMode tool.execution_start",
  );
  const startData = requireJsonRecord(start.data, "Copilot SwitchMode start data");
  const toolCallId = requireJsonString(
    startData.toolCallId,
    "Copilot SwitchMode tool call id",
  );
  const successfulCompletion = rows.some(
    (row) =>
      row.type === "tool.execution_complete" &&
      isJsonRecord(row.data) &&
      row.data.toolCallId === toolCallId &&
      row.data.success === true,
  );
  const correction = rows.findIndex(
    (row) =>
      row.type === "user.message" &&
      isJsonRecord(row.data) &&
      typeof row.data.content === "string" &&
      row.data.content.includes("Your `SwitchMode` call") &&
      row.data.content.includes("was accepted and took effect"),
  );
  const prompt = rows.findIndex(
    (row) =>
      row.type === "user.message" &&
      isJsonRecord(row.data) &&
      typeof row.data.content === "string" &&
      row.data.content.startsWith(wrapper) &&
      row.data.content.includes(preface) &&
      row.data.content.includes(promptTemplate),
  );
  assert.ok(
    !successfulCompletion,
    "Copilot leaves the interrupted call unsuccessful",
  );
  assert.ok(
    correction > rows.indexOf(start),
    "Correction follows the interrupted SwitchMode call",
  );
  assert.ok(prompt > correction, "Continuation prompt follows the correction");
}

function assertRepairedContinuationHistory(
  rawHistory: string,
  tool: ContinuationTool,
) {
  const rows = parseHistoryJsonl(rawHistory);
  const successPrefix =
    tool === "SwitchMode" ? "Mode switch to '" : "Handoff to '";

  assertClaudeContinuationResult(rows, tool, successPrefix);

  for (const row of rows) {
    assert.ok(!hasToolDenial(row), "Unexpected Claude tool denial");
    for (const value of decodedTextFields(row)) {
      for (const fragment of rejectedContinuationHistoryFragments) {
        // master continuation.spec.ts:231
        assert.ok(
          !value.includes(fragment),
          `Unexpected stale continuation history: ${fragment}`,
        );
      }
    }
  }
}

function waitForChild(client: HarnessClient, parent: number, relation: string) {
  return client.waitFor(
    `task ${parent} ${relation}`,
    () => client.childTids(parent, relation)[0],
  );
}

function waitForSettlement(client: HarnessClient, tid: number) {
  return client.waitFor(`task ${tid} settles`, () => {
    const task = client.tasks.get(tid);
    return (
      task !== undefined &&
      ["completed", "resumable"].includes(computeStatusClass(task))
    );
  });
}

function continuationReloads(client: HarnessClient) {
  return client.frames.flatMap((frame) =>
    "type" in frame &&
    frame.type === "task_reload" &&
    frame.reason === "continuation"
      ? [frame]
      : [],
  );
}

function interruptionMarkers(client: HarnessClient) {
  return client.frames.flatMap((frame) => {
    if (!("event" in frame)) return [];
    const event = frame.event;
    if (
      event.type !== "item/started" ||
      event.item_type !== "user_message" ||
      !event.uuid
    )
      return [];
    return event.content?.some(
      (block) =>
        block.type === "text" &&
        (block.text === "[Request interrupted by user for tool use]" ||
          block.text === "[Request interrupted by user]"),
    )
      ? [{ tid: frame.tid, uuid: event.uuid }]
      : [];
  });
}

async function assertRepairReload(
  client: HarnessClient,
  agentType: AgentType,
  reloads: () => ReturnType<typeof continuationReloads>,
  markers: () => ReturnType<typeof interruptionMarkers>,
) {
  const reload = await client.waitForOne("continuation reload", reloads);
  if (agentType === "claude") {
    exactlyOne(
      [...new Set(markers().map(({ uuid }) => uuid))],
      "Expected one live Claude interruption marker UUID",
    );
  }
  await client.waitForHistory();
  assert.deepEqual(client.tasks.get(reload.tid)?.recoveredDrafts, []);
}

// The AGY continuation replays the original prompt from native history.
harnessTest(
  "task creation completes after AGY continuation replays the first prompt",
  {
    only: ["agy"],
    because: "Exercises AGY's native history replay during SwitchMode.",
  },
  async ({ client, agentType }) => {
    const prompt = "call switchmode plan";
    const waitFor = client.waitFor.bind(client);
    const onTaskEvent = client.onTaskEvent;
    const promptRows = (tid: number) =>
      client.tasks
        .get(tid)!
        .messages.filter(
          (message) =>
            message.type === "user" &&
            canonicalUserTextFromDisplayMessage(message) === prompt,
        );
    client.waitFor = async (label, find) => {
      if (label !== "seal result") return waitFor(label, find);

      const seal = client.sentFrames.at(-1);
      assert.ok(seal?.type === "seal_draft");
      const { tid, item_id: nonce } = seal;
      assert.ok(typeof tid === "number" && typeof nonce === "string");

      let sawLiveNonce = false;
      client.onTaskEvent = (eventTid, event) => {
        onTaskEvent?.(eventTid, event);
        if (
          eventTid !== tid ||
          continuationReloads(client).some((reload) => reload.tid === tid)
        )
          return;
        if (promptRows(tid).some((message) => message.nonce === nonce))
          sawLiveNonce = true;
      };

      // Let the real continuation replace the transcript before createTask
      // can start checking whether the first submission completed.
      const result = await waitFor(
        "seal result after continuation replay",
        () => {
          const reload = client.frames.findIndex(
            (frame) =>
              "type" in frame &&
              frame.type === "task_reload" &&
              frame.reason === "continuation" &&
              frame.tid === tid,
          );
          if (
            reload >= 0 &&
            client.frames
              .slice(reload + 1)
              .some(
                (frame) =>
                  "type" in frame &&
                  frame.type === "task_history_end" &&
                  frame.tid === tid,
              )
          )
            return find();
        },
      );
      assert.ok(sawLiveNonce, "The live user row carried the seal nonce");
      const replayed = exactlyOne(
        promptRows(tid),
        "The original prompt survived replay",
      );
      assert.equal(replayed.nonce, undefined, "Replay has no browser nonce");
      return result;
    };
    try {
      await client.createTask(agentType, prompt);
    } finally {
      client.waitFor = waitFor;
      client.onTaskEvent = onTaskEvent;
    }
  },
);

harnessTest(
  "keep_context continuation injects prompt template",
  {},
  async ({ client, agentType, backend }) => {
    const wrapper = "[SYSTEM: Mode switch:";
    const preface = "`SwitchMode` to `plan` successful.";
    const promptTemplate = "Get the initial draft";
    const piCapture = agentType === "pi" ? anthropicCapture() : undefined;
    const captured = agentType === "codex" ? responsesCapture() : null;
    const gate = `${backend.wsDir}/pi-switchmode-exit`;
    if (agentType === "pi") writeFileSync(gate, "");
    const tid = await client.createTask(agentType, "call switchmode plan");
    let piBefore: { path: string; bytes: Buffer } | undefined;
    if (agentType === "pi") {
      // The test wrapper keeps CyDo from seeing process exit until the snapshot.
      try {
        await client.waitFor(
          "Pi exited after persisting the interruption",
          () => existsSync(`${gate}.ready`),
        );
        const path = historyPathForTask(tid);
        const entries = piHistoryEntries(path);
        const call = entries
          .filter(
            (entry) =>
              entry.type === "message" && entry.message.role === "assistant",
          )
          .flatMap((entry) => entry.message.content)
          .find(
            (block) =>
              block.type === "toolCall" &&
              block.name === "mcp__cydo__SwitchMode",
          );
        assert.ok(call?.id, "Pi persists the original SwitchMode tool call");
        assert.ok(
          entries.some(
            (entry) =>
              entry.type === "message" &&
              entry.message.role === "toolResult" &&
              entry.message.toolCallId === call.id &&
              entry.message.isError,
          ),
          "Pi persists the interrupted SwitchMode result before continuation",
        );
        piBefore = { path, bytes: readFileSync(path) };
      } finally {
        unlinkSync(gate);
      }
    }
    const view = taskView(client, tid);
    // Codex discards the tool block when the interrupted turn is reloaded.
    if (agentType !== "codex") {
      // master continuation.spec.ts:250
      await expect(
        view.locator(".tool-name", { hasText: "SwitchMode" }),
      ).toBeVisible();
    }
    // master continuation.spec.ts:254
    await expect(
      view.locator(".result-divider.system-user-message", {
        hasText: "Mode switch: plan",
      }),
    ).toBeVisible();
    // master continuation.spec.ts:260
    await expect(
      assistantText(view, "SwitchMode to plan successful."),
    ).toBeVisible();
    await client.waitForTurnIdle(tid);

    if (agentType === "codex") {
      const first = captured!().find((request) =>
        request.userText?.startsWith(wrapper),
      );
      // master continuation.spec.ts:271
      assert.ok(first, "Expected the first SwitchMode continuation request");
      const { input } = first;
      const call = exactlyOne(
        input.filter(
          (item) =>
            item.type === "function_call" &&
            item.namespace === "mcp__cydo" &&
            item.name === "SwitchMode",
        ),
        "Expected one SwitchMode function call",
      );
      // master continuation.spec.ts:282
      assert.ok(call.call_id);
      const abort = exactlyOne(
        input.filter(
          (item) =>
            item.type === "function_call_output" &&
            item.call_id === call.call_id,
        ),
        "Expected one native output for the SwitchMode call",
      );
      // master continuation.spec.ts:290
      assert.ok(
        [...decodedTextFields(abort.output)].some((text) =>
          /aborted by user/i.test(text),
        ),
      );
      const correction = input.findIndex(
        (item) =>
          item.type === "message" &&
          item.role === "developer" &&
          item.content?.some(
            (span) =>
              span.text?.includes("Your `SwitchMode` call") &&
              span.text.includes("was accepted and took effect"),
          ),
      );
      const prompt = input.findIndex(
        (item) =>
          item.type === "message" &&
          item.role === "user" &&
          item.content?.some(
            (span) =>
              span.text?.startsWith(wrapper) &&
              span.text.includes(preface) &&
              span.text.includes(promptTemplate),
          ),
      );
      // master continuation.spec.ts:312
      assert.ok(
        correction > input.indexOf(abort),
        "Expected the developer correction after the native abort",
      );
      // master continuation.spec.ts:314
      assert.ok(
        prompt > correction,
        "Expected the wrapped continuation prompt after the correction",
      );
      return;
    }

    if (agentType === "pi") {
      const request = piCapture!().find(({ messages }) =>
        messages
          .filter(({ role }) => role === "user")
          .at(-1)
          ?.content.some(
            (block) => block.type === "text" && block.text?.startsWith(wrapper),
          ),
      );
      assert.ok(
        request,
        "Expected the first Pi SwitchMode continuation request",
      );
      const blocks = request.messages.flatMap(({ role, content }) =>
        content.map((block) => ({ role, block })),
      );
      const call = exactlyOne(
        blocks.filter(
          ({ block }) =>
            block.type === "tool_use" && block.name === "mcp__cydo__SwitchMode",
        ),
        "Expected one SwitchMode tool call",
      );
      assert.ok(call.block.id);
      const abort = blocks.findIndex(
        ({ block }) =>
          block.type === "tool_result" &&
          block.tool_use_id === call.block.id &&
          block.is_error === true,
      );
      assert.ok(
        abort > blocks.indexOf(call),
        "Pi sends the interrupted result after SwitchMode",
      );
      const correction = blocks.findIndex(
        ({ role, block }) =>
          role === "user" &&
          block.type === "text" &&
          block.text?.includes("Your `SwitchMode` call") &&
          block.text.includes("was accepted and took effect"),
      );
      assert.ok(
        correction > abort,
        "Pi sends the correction after the interrupted result",
      );
      const lastUser = request.messages
        .filter(({ role }) => role === "user")
        .at(-1);
      const wrapped = lastUser?.content.find(
        (block) => block.type === "text" && block.text?.startsWith(wrapper),
      );
      assert.ok(wrapped, "Pi wraps the last user message");
      const prompt = blocks.findIndex(({ block }) => block === wrapped);
      assert.ok(
        prompt > correction,
        "Pi sends the continuation prompt after the correction",
      );
      assert.ok(
        wrapped.text?.includes(preface),
        "Pi sends the success preface",
      );
      assert.ok(
        wrapped.text?.includes(promptTemplate),
        "Pi sends Get the initial draft",
      );
      const path = historyPathForTask(tid);
      const after = readFileSync(path);
      assert.ok(piBefore);
      assert.equal(path, piBefore.path);
      assert.ok(after.length > piBefore.bytes.length);
      assert.deepEqual(
        after.subarray(0, piBefore.bytes.length),
        piBefore.bytes,
      );
      assertPiContinuationHistory(path, "SwitchMode");
      return;
    }

    // Antigravity and OpenCode serve history through their native servers.
    if (agentType === "agy" || agentType === "opencode") return;

    const history = readHistoryFile(historyPathForTask(tid));
    if (agentType === "copilot") {
      assertCopilotSwitchModeCorrection(history, wrapper, preface, promptTemplate);
    } else {
      assertRepairedContinuationHistory(history, "SwitchMode");
      const encodedNeedle = Buffer.from(
        "The user doesn't want to proceed",
      ).toString("base64");
      client.sendMessage(tid, `check context contains ${encodedNeedle}`);
      // master continuation.spec.ts:330
      await expect(assistantText(view, "context-check-failed")).toBeVisible();
      await client.waitForTurnIdle(tid);
    }
  },
);

harnessTest(
  "keep_context SwitchMode preface uses continuation key",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "call switchmode implement");
    const view = taskView(client, tid);
    // master continuation.spec.ts:344
    await expect(
      view.locator(".result-divider.system-user-message", {
        hasText: "Mode switch: implement",
      }),
    ).toBeVisible();
    // master continuation.spec.ts:350
    await expect(
      assistantText(view, "SwitchMode to implement successful."),
    ).toBeVisible();
    await client.waitForTurnIdle(tid);
  },
);

harnessTest(
  "mode switch replay rebuilds known system message metadata",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "call switchmode plan");
    const view = taskView(client, tid);
    // master continuation.spec.ts:363
    await expect(
      assistantText(view, "SwitchMode to plan successful."),
    ).toBeVisible();
    await client.waitForTurnIdle(tid);
    client.disconnect();
    await client.reconnect();
    await client.reloadHistory(tid);
    // master continuation.spec.ts:369
    await expect(
      view.locator(".result-divider.system-user-message", {
        hasText: "Mode switch: plan",
      }),
    ).toBeVisible();
  },
);

harnessTest(
  // Pi corrects interrupted calls in conversation without rewriting source history.
  "handoff repairs source history and starts a separate continuation",
  {
    except: ["pi"],
    because: "The test has no Pi Handoff journal assertion.",
  },
  async ({ client, agentType }) => {
    assert.ok(agentType !== "pi");
    const captured = agentType === "codex" ? responsesCapture() : null;
    const tid = await client.createTask(
      agentType,
      "call task test_handoff call handoff done test-prompt",
    );
    const sourceTid = await waitForChild(client, tid, "subtask");
    assert.equal(client.childTids(tid, "subtask").length, 1);
    const successorTid = await waitForChild(client, sourceTid, "continuation");
    await waitForSettlement(client, successorTid);
    if (agentType === "codex") {
      const requests = captured!();
      const source = requests.find(
        (request) =>
          request.userText?.startsWith(
            "[SYSTEM: Task prompt: conversation -> test_handoff]",
          ) && request.userText.includes("\n[TASK PROMPT]\ncall handoff done test-prompt\n"),
      );
      const successor = requests.find(
        (request) =>
          request.userText?.startsWith(
            "[SYSTEM: Handoff: test_handoff -> done]",
          ) && request.userText.includes("\n[TASK PROMPT]\ntest-prompt\n"),
      );
      assert.ok(source?.threadId);
      assert.ok(successor?.threadId);
      assert.notEqual(successor.threadId, source.threadId);
    // OpenCode serves history through its native server.
    } else if (agentType === "agy" || agentType === "opencode" || agentType === "copilot") {
      const source = lookupTaskSession(sourceTid);
      const successor = lookupTaskSession(successorTid);
      assert.ok(source.sessionId);
      assert.ok(successor.sessionId);
      assert.notEqual(successor.sessionId, source.sessionId);
    } else {
      assertRepairedContinuationHistory(
        readHistoryFile(historyPathForTask(sourceTid)),
        "Handoff",
      );
    }
    await assertRepairReload(
      client,
      agentType,
      () => continuationReloads(client).filter(({ tid }) => tid === sourceTid),
      () => interruptionMarkers(client).filter(({ tid }) => tid === sourceTid),
    );
  },
);

harnessTest(
  "handoff replay rebuilds known system message metadata",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call task test_handoff call handoff done test-prompt",
    );
    const sourceTid = await waitForChild(client, tid, "subtask");
    const successor = await waitForChild(client, sourceTid, "continuation");
    await waitForSettlement(client, successor);
    await client.waitFor("return focus hint", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "focus_hint" &&
          frame.from_tid === successor &&
          frame.to_tid === tid,
      ),
    );
    await client.waitFor(
      "Handoff: done",
      () => client.systemMessages(successor, "Handoff: done").length > 0,
    );
    const replay = await client.reloadHistory(successor);
    assert.ok(client.systemMessages(replay, "Handoff: done").length > 0);
  },
);

harnessTest(
  "SwitchMode from sub-task sends is_continuation flag",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call task blank call switchmode plan",
    );
    const child = await waitForChild(client, tid, "subtask");
    await client.waitFor("child continuation reload", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "task_reload" &&
          frame.reason === "continuation" &&
          frame.tid === child,
      ),
    );
  },
);

harnessTest(
  "on_yield continuation auto-fires on clean exit",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call task test_on_yield hello",
    );
    const child = await waitForChild(client, tid, "subtask");
    await waitForChild(client, child, "continuation");
  },
);

// Codex excluded: Codex exited successfully after the mock stream error,
// triggering on_yield before Kill (777f6f1b).
harnessTest(
  "on_yield does not fire on non-zero exit",
  {
    except: ["codex"],
    because:
      "Codex exited successfully after the mock stream error, triggering on_yield before Kill",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call task test_on_yield stall session",
    );
    const child = await waitForChild(client, tid, "subtask");
    await client.waitFor("child can be killed", () => {
      const task = client.tasks.get(child);
      return task !== undefined && canKillTask(task);
    });
    client.killTask(child, "task");
    await client.waitFor(
      "child is dead",
      () => client.tasks.get(child)?.alive === false,
    );
    assert.ok(
      !client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "task_created" &&
          frame.relation_type === "continuation",
      ),
      "No continuation may be created after killing the subtask",
    );
    assert.ok(
      ![...client.tasks.values()].some(
        (task) => task.relationType === "continuation",
      ),
    );
  },
);

harnessTest(
  // Pi corrects interrupted calls in conversation without rewriting source history.
  "mode switch reload identifies the repaired interruption",
  {
    except: ["pi"],
    because:
      "Requires in-place interrupted-call history repair, which Pi lacks.",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "call switchmode plan");
    await client.waitForOne("Mode switch: plan", () =>
      client.systemMessages(tid, "Mode switch: plan"),
    );
    await assertRepairReload(
      client,
      agentType,
      () => continuationReloads(client),
      () => interruptionMarkers(client),
    );
  },
);

const nativeSubagentConfig = `
default_agent: codex
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  codex:
    model_aliases:
      large: codex-mini-latest
`;

// Only Codex has the V1 and V2 collaboration namespaces.
harnessTest(
  "Codex V1 native subagent sends a model request on its own thread",
  {
    only: ["codex"],
    because: "only Codex has the V1 and V2 collaboration namespaces",
    cydoConfig: () => nativeSubagentConfig,
  },
  async ({ client }) => {
    await expectNativeSubagentRequest(client, "v1");
  },
);

// Only Codex has the V1 and V2 collaboration namespaces.
harnessTest(
  "Codex V2 native subagent sends a model request on its own thread",
  {
    only: ["codex"],
    because: "only Codex has the V1 and V2 collaboration namespaces",
    cydoConfig: () => nativeSubagentConfig,
  },
  async ({ client }) => {
    const codexHome = process.env.CODEX_HOME;
    if (!codexHome) throw new Error("CODEX_HOME is unset");
    appendFileSync(
      `${codexHome}/config.toml`,
      "\n[features]\nmulti_agent_v2 = true\n",
    );
    const child = await expectNativeSubagentRequest(client, "v2");
    const approvalInput = [
      ...child.input,
      {
        type: "message",
        role: "user",
        content: [{ type: "input_text", text: "SPIKE_APPROVE" }],
      },
    ];
    const response = await fetch("http://127.0.0.1:9000/v1/responses", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "thread-id": child.threadId!,
      },
      body: JSON.stringify({
        model: "codex-mini-latest",
        input: approvalInput,
      }),
    });
    assert.ok(response.ok);
    const events = (await response.text())
      .split("\n")
      .filter((line) => line.startsWith("data: "))
      .map((line) => JSON.parse(line.slice("data: ".length)) as JsonRecord);
    assert.ok(
      events.some(
        (event) =>
          event.type === "response.output_item.done" &&
          isJsonRecord(event.item) &&
          event.item.type === "function_call" &&
          event.item.name === "exec_command",
      ),
      "Expected an approval-requesting exec_command call",
    );
    const imageOnlyResponse = await fetch(
      "http://127.0.0.1:9000/v1/responses",
      {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "thread-id": child.threadId!,
        },
        body: JSON.stringify({
          model: "codex-mini-latest",
          input: [
            ...approvalInput,
            {
              type: "message",
              role: "user",
              content: [
                {
                  type: "input_image",
                  image_url: "data:image/png;base64,AA==",
                },
              ],
            },
          ],
        }),
      },
    );
    assert.ok(imageOnlyResponse.ok);
    const done = (await imageOnlyResponse.text())
      .split("\n")
      .filter((line) => line.startsWith("data: "))
      .map((line) => JSON.parse(line.slice("data: ".length)) as JsonRecord)
      .filter((event) => event.type === "response.output_item.done");
    const item = requireJsonRecord(
      exactlyOne(done, "Expected one output item for the image-only turn").item,
      "image-only output item",
    );
    assert.equal(item.type, "message");
    assert.deepEqual(item.content, [{ type: "output_text", text: "" }]);
  },
);

async function expectNativeSubagentRequest(
  client: HarnessClient,
  version: "v1" | "v2",
) {
  const captured = responsesCapture();
  const tid = await client.createTask(
    "codex",
    "spawn child",
    "blank",
  );
  await expect(
    assistantText(taskView(client, tid), /^spawn child done$/),
  ).toBeVisible();

  const parent = captured().find((request) =>
    request.input.some(
      (item) =>
        item.type === "message" &&
        item.role === "user" &&
        item.content?.some(
          (span) =>
            span.type === "input_text" &&
            span.text?.split("\n").includes("spawn child"),
        ),
    ),
  );
  const parentThreadId = parent?.threadId;
  assert.ok(
    parentThreadId && /\S/.test(parentThreadId),
    "parent request thread ID",
  );
  const child = await client.waitFor(
    "SPIKE_CHILD as input on a separate thread",
    () =>
      captured().find(
        (request) =>
          request.threadId &&
          request.threadId !== parentThreadId &&
          request.input.some((item) =>
            version === "v1"
              ? item.type === "message" &&
                item.role === "user" &&
                item.content?.some(
                  (span) =>
                    span.type === "input_text" && span.text === "SPIKE_CHILD",
                )
              : item.type === "agent_message" &&
                item.content?.some(
                  (span) =>
                    span.type === "encrypted_content" &&
                    span.encrypted_content === "SPIKE_CHILD",
                ),
          ),
      ),
  );
  return child;
}
