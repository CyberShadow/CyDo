import {
  replay as replayHistory,
  type HistoryOperation,
} from "./historyWindowTestHelpers";
import {
  fixtureEventStream,
  reduceFixtureMessage as reduceMessage,
  reduceFixtureTaskEvent as reduceTaskEvent,
} from "./testing/isolatedEventFixtures";
import { testTaskCapabilities } from "./testFixtures/taskCapabilities";
import { describe, expect, it } from "vitest";
import {
  replaceHistoryBoundary,
  reduceMessage as reduceStoredMessage,
} from "./sessionReducer";
import { type DisplayMessage, makeTaskState, TaskState } from "./types";
import { deriveBandStatus } from "./components/StatusBand";
import {
  applyTaskControl,
  enqueueHistoryRequest,
  insertOptimisticUserInput,
} from "./taskFrames";
import { toolInputView } from "./components/ToolCall";
import { applyPatchCompetingAliases } from "./test-support/toolInputFixtures";
import type {
  AgnosticEvent,
  AgentContextEvent,
  ItemStartedEvent,
} from "./protocol";
import bashEditDiff from "./testFixtures/claude-bash-edit-diff.json";

function asEvent(event: object): Parameters<typeof reduceMessage>[1] {
  return event as Parameters<typeof reduceMessage>[1];
}

function makeState() {
  return {
    ...makeTaskState(1),
    sessionInfo: {
      model: "claude-sonnet",
      version: "1.0.0",
      sessionId: "sid-1",
      cwd: "/tmp/project",
      tools: [],
      permission_mode: "default",
    },
  };
}

describe("session/status reducer", () => {
  it("stores configured agent name separately from runtime driver on session/init", () => {
    const next = reduceMessage(makeState(), {
      type: "session/init",
      model: "codex-mini-latest",
      agent_version: "1.0.0",
      session_id: "sid-1",
      cwd: "/tmp/project",
      tools: [],
      permission_mode: "default",
      agent: "codex",
      agent_name: "work-codex",
    });

    expect(next.agentName).toBe("work-codex");
    expect(next.driver).toBe("codex");
    expect(next.sessionInfo?.agent_name).toBe("work-codex");
    expect(next.sessionInfo?.agent).toBe("codex");
  });

  it("updates transient status and permission mode without transcript messages", () => {
    const s = makeState();
    const next = reduceMessage(s, {
      type: "session/status",
      status: "compacting",
      permission_mode: "acceptEdits",
    });

    expect(next.sessionStatus).toBe("compacting");
    expect(next.sessionInfo?.permission_mode).toBe("acceptEdits");
    expect(next.messages).toHaveLength(0);
  });

  it("updates the character count while status remains compacting", () => {
    const compacting = reduceMessage(makeState(), {
      type: "session/status",
      status: "compacting",
      compact_output_chars: 0,
    });
    expect(compacting.compactOutputChars).toBe(0);

    const next = reduceMessage(compacting, {
      type: "session/status",
      status: "compacting",
      compact_output_chars: 1234,
    });
    expect(next.compactOutputChars).toBe(1234);
  });

  it("clears transient status for null/empty status payloads", () => {
    const s = {
      ...makeState(),
      sessionStatus: "compacting",
      compactOutputChars: 1234,
    };
    const next = reduceMessage(s, {
      type: "session/status",
      status: "",
      permission_mode: "acceptEdits",
    });

    expect(next.sessionStatus).toBeNull();
    expect(next.compactOutputChars).toBeNull();
    expect(next.messages.some((m) => m.subtype === "status")).toBe(false);
    expect(next.sessionInfo?.permission_mode).toBe("acceptEdits");
  });

  it("preserves unknown status strings as transient UI text", () => {
    const s = makeState();
    const next = reduceMessage(s, {
      type: "session/status",
      status: "future_status_value",
    });

    expect(next.sessionStatus).toBe("future_status_value");
    expect(next.messages).toHaveLength(0);
  });

  it("clears transient status on turn/result and process/exit", () => {
    const s = {
      ...makeState(),
      sessionStatus: "compacting",
      compactOutputChars: 1234,
      turnWorking: true,
    };
    const afterResult = reduceMessage(s, {
      type: "turn/result",
      subtype: "success",
      is_error: false,
      num_turns: 1,
      duration_ms: 1,
      total_cost_usd: 0,
      usage: { input_tokens: 1, output_tokens: 1 },
    });

    expect(afterResult.sessionStatus).toBeNull();
    expect(afterResult.compactOutputChars).toBeNull();
    expect(afterResult.turnWorking).toBe(false);

    const afterExit = reduceMessage(
      { ...s, sessionStatus: "compacting" },
      {
        type: "process/exit",
        code: 0,
      },
    );
    expect(afterExit.sessionStatus).toBeNull();
    expect(afterExit.compactOutputChars).toBeNull();
    expect(afterExit.turnWorking).toBe(false);
  });
});

describe("turn activity band", () => {
  function band(state: TaskState) {
    return deriveBandStatus(
      state.sessionStatus,
      state.isProcessing,
      state.turnWorking,
      state.ending,
      state.alive,
    );
  }

  it("shows starting until the agent begins work and returns to idle on result", () => {
    const starting = { ...makeState(), alive: true, isProcessing: true };
    expect(band(starting)).toBe("starting");

    const working = reduceMessage(starting, { type: "turn/working" });
    expect(band(working)).toBe("working");
    expect(working.messages).toEqual(starting.messages);

    const finished = reduceTaskEvent(working, {
      type: "turn/result",
      subtype: "success",
      is_error: false,
      num_turns: 1,
      duration_ms: 1,
      usage: { input_tokens: 1, output_tokens: 1 },
    });
    expect(finished.turnWorking).toBe(false);
    expect(band(finished)).toBe("idle");
  });

  it("returns to working when compaction ends during an active turn", () => {
    const working = reduceMessage(
      { ...makeState(), alive: true, isProcessing: true },
      { type: "turn/working" },
    );
    const compacting = reduceMessage(working, {
      type: "session/status",
      status: "compacting",
    });
    expect(band(compacting)).toBe("compacting");
    const resumed = reduceMessage(compacting, {
      type: "session/status",
      status: "",
    });
    expect(resumed.turnWorking).toBe(true);
    expect(band(resumed)).toBe("working");
  });
});

it("keeps API error details and deferred tool input on the turn result row", () => {
  const deferredToolUse = {
    id: "toolu_deferred",
    name: "Bash",
    input: { command: "pwd" },
  };
  const next = reduceMessage(makeState(), {
    type: "turn/result",
    subtype: "error_during_execution",
    is_error: true,
    num_turns: 1,
    duration_ms: 1,
    usage: { input_tokens: 0, output_tokens: 0 },
    api_error: "claude_code_version_too_old",
    api_error_type: "invalid_request_error",
    api_error_code: "upgrade_required",
    deferred_tool_use: deferredToolUse,
  });

  expect(next.messages).toHaveLength(1);
  expect(next.messages[0]?.resultData).toMatchObject({
    apiError: "claude_code_version_too_old",
    apiErrorType: "invalid_request_error",
    apiErrorCode: "upgrade_required",
    deferredToolUse,
  });
});

it("keeps the startup refusal and config file details on a pre-init result", () => {
  const invalidConfigFile = {
    path: "/profile/.claude.json",
    is_global: true,
    backup_searched: true,
    backup_path: "/profile/.claude.json.bak",
  };
  const next = reduceMessage(makeState(), {
    type: "turn/result",
    subtype: "error_during_execution",
    is_error: true,
    num_turns: 0,
    duration_ms: 0,
    usage: { input_tokens: 0, output_tokens: 0 },
    startup_failure_reason: "config_file_invalid",
    invalid_config_file: invalidConfigFile,
  });

  expect(next.messages).toHaveLength(1);
  expect(next.messages[0]?.resultData).toMatchObject({
    startupFailureReason: "config_file_invalid",
    invalidConfigFile,
  });
});

describe("Codex turn result cost", () => {
  const resultWithoutCost = {
    type: "turn/result",
    subtype: "success",
    is_error: false,
    num_turns: 1,
    duration_ms: 1,
    usage: { input_tokens: 1, output_tokens: 1 },
  } as const;

  it("leaves session cost unknown when the first result omits cost", () => {
    const state = { ...makeTaskState(1), driver: "codex" } as const;

    const next = reduceMessage(state, resultWithoutCost);

    expect(next.totalCost).toBeUndefined();
  });

  it("preserves a known session cost when a later result omits cost", () => {
    const state = { ...makeTaskState(1), driver: "codex" } as const;
    const withCost = reduceMessage(state, {
      ...resultWithoutCost,
      total_cost_usd: 0.03,
    });

    const next = reduceMessage(withCost, resultWithoutCost);

    expect(next.totalCost).toBe(0.03);
  });

  it("replaces a known session cost with an explicitly reported zero", () => {
    const state = {
      ...makeTaskState(1),
      driver: "codex",
      totalCost: 0.03,
    } as const;

    const next = reduceMessage(state, {
      ...resultWithoutCost,
      total_cost_usd: 0,
    });

    expect(next.totalCost).toBe(0);
  });
});

describe("Claude session cost", () => {
  it("preserves a reported total through cost events that omit it", () => {
    const state = { ...makeTaskState(1), driver: "claude" } as const;
    const withCost = reduceMessage(state, {
      type: "session/cost",
      total_cost_usd: 0.03,
    });
    expect(withCost.totalCost).toBe(0.03);

    const afterCostState = reduceMessage(withCost, { type: "session/cost" });
    expect(afterCostState.totalCost).toBe(0.03);

    const afterError = reduceMessage(afterCostState, {
      type: "turn/result",
      subtype: "error_during_execution",
      is_error: true,
      num_turns: 1,
      duration_ms: 1,
      usage: { input_tokens: 0, output_tokens: 0 },
    });
    expect(afterError.totalCost).toBe(0.03);
  });
});

describe("task diagnostic reducer", () => {
  it("keeps an out-of-turn terminal diagnostic as a top-level message", () => {
    const state = insertOptimisticUserInput(
      { ...makeState(), msgIdCounter: 1 },
      {
        id: "pending-user",
        nonce: "nonce-1",
        content: [{ type: "text", text: "optimistic input" }],
      },
    );
    const diagnostic = {
      type: "cydo/task_diagnostic" as const,
      severity: "error" as const,
      subject: "Failed to resume session",
      body: "**The session is unavailable.**",
    };

    const next = reduceMessage(state, diagnostic, 17, 123456);

    expect(next.messages).toHaveLength(2);
    expect(next.messages[1]).toMatchObject({
      id: "task-diagnostic-2",
      type: "diagnostic",
      diagnostic: {
        severity: "error",
        subject: diagnostic.subject,
      },
      rawSource: diagnostic,
      seq: 17,
      ts: 123456,
    });
    expect(next.messages[1]).not.toHaveProperty("cydoMeta");
    expect(next.messages[1]).not.toHaveProperty("nonce");
    expect(next.messages[1]).not.toHaveProperty("ackState");
    expect(next.messages[1]).not.toHaveProperty("pending");
    expect(next.messages[0]).toEqual(state.messages[0]);
    expect(next.messages.some((message) => message.type === "assistant")).toBe(
      false,
    );
  });

  it("inserts retry diagnostics into the active assistant turn in block order", () => {
    const started = reduceMessage(
      makeState(),
      asEvent({
        type: "item/started",
        item_id: "text-1",
        item_type: "text",
        text: "Before the retry.",
      }),
    );
    const diagnostic = {
      type: "cydo/task_diagnostic" as const,
      severity: "warning" as const,
      subject: "Agent error (retrying)",
      body: "API error: overloaded (attempt 1/3)",
    };

    const next = reduceMessage(started, diagnostic, 18, 123457);
    const assistant = next.messages[0]!;
    const block = next.blocks.get("diagnostic-2");

    expect(assistant).toMatchObject({
      type: "assistant",
      streaming: true,
      blockIds: ["streaming-1:text-1", "diagnostic-2"],
      nextCreationOrder: 2,
      rawSource: [
        expect.objectContaining({ type: "item/started" }),
        diagnostic,
      ],
      seq: 18,
    });
    expect(block).toMatchObject({
      itemId: "diagnostic-2",
      type: "diagnostic",
      text: diagnostic.body,
      severity: diagnostic.severity,
      subject: diagnostic.subject,
      completed: false,
      creationOrder: 1,
    });
  });
});

describe("agent notices and command output", () => {
  const notice = {
    type: "agent/notice",
    severity: "error",
    subject: "SessionStart:startup failed (exit code 1)",
    body: "",
    stdout: "probe-hook-output",
    stderr: "probe-hook-error",
    output: "additional hook diagnostic",
    collapsible: true,
  } as const;

  const hookOutput = {
    stdout: "probe-hook-output",
    stderr: "probe-hook-error",
    output: "additional hook diagnostic",
  };

  it("keeps each hook stream on a standalone diagnostic", () => {
    const next = reduceMessage(makeState(), notice, 17, 123456);

    expect(next.messages).toHaveLength(1);
    expect(next.messages[0]).toMatchObject({
      type: "diagnostic",
      diagnostic: {
        severity: notice.severity,
        subject: notice.subject,
        hookOutput,
      },
      content: [{ type: "text", text: "" }],
      seq: 17,
      ts: 123456,
    });
  });

  it("adds each hook stream to the active assistant turn in transcript order", () => {
    const started = reduceMessage(
      makeState(),
      asEvent({
        type: "item/started",
        item_id: "text-1",
        item_type: "text",
        text: "Before the hook.",
      }),
    );
    const next = reduceMessage(started, notice);

    expect(next.messages).toHaveLength(1);
    const assistant = next.messages[0]!;
    expect(assistant).toMatchObject({ type: "assistant", streaming: true });
    const blocks = assistant.blockIds!.map((id) => next.blocks.get(id));
    expect(blocks).toMatchObject([
      { type: "text", text: "Before the hook." },
      {
        type: "diagnostic",
        severity: notice.severity,
        subject: notice.subject,
        text: "",
        hookOutput,
      },
    ]);
  });

  it("shows local command output as completed assistant text immediately", () => {
    const text = "Estimated cost:        $0.0000\nTotal duration (API):  0s";
    const next = reduceMessage(
      makeState(),
      { type: "agent/command_output", text },
      18,
      123457,
    );

    expect(next.messages).toHaveLength(1);
    const message = next.messages[0]!;
    expect(message).toMatchObject({ type: "assistant", seq: 18, ts: 123457 });
    expect(message.streaming).toBeFalsy();
    expect(message.blockIds).toHaveLength(1);
    expect(next.blocks.get(message.blockIds![0]!)).toMatchObject({
      type: "command_output",
      text,
      completed: true,
    });
  });
});

describe("session init and metadata reducers", () => {
  it("preserves the task capabilities when applying session init", () => {
    const task = reduceMessage(
      { ...makeTaskState(1), capabilities: testTaskCapabilities },
      {
        type: "session/init",
        session_id: "sid",
        model: "claude-sonnet",
        cwd: "/w",
        tools: [],
        agent_version: "1.0.0",
        permission_mode: "default",
        agent: "claude",
      },
    );

    expect(task.capabilities).toBe(testTaskCapabilities);
  });

  it("bootstraps session state from init, then applies metadata as a model update", () => {
    const init = {
      type: "session/init" as const,
      session_id: "sid-2",
      model: "codex-mini",
      cwd: "/tmp/replay-project",
      tools: ["Read", "Write"],
      agent_version: "2.0.0",
      permission_mode: "acceptEdits",
      agent: "codex",
      agent_name: "reviewer",
    };
    const initialized = reduceMessage(
      { ...makeTaskState(1), sessionStatus: "compacting", turnWorking: true },
      init,
      10,
    );

    expect(initialized.driver).toBe("codex");
    expect(initialized.agentName).toBe("reviewer");
    expect(initialized.sessionStatus).toBeNull();
    expect(initialized.turnWorking).toBe(false);
    expect(initialized.sessionInfo).toMatchObject({
      model: "codex-mini",
      version: "2.0.0",
      sessionId: "sid-2",
      cwd: "/tmp/replay-project",
      tools: ["Read", "Write"],
      permission_mode: "acceptEdits",
      agent: "codex",
      agent_name: "reviewer",
    });
    expect(initialized.messages).toEqual([
      expect.objectContaining({
        type: "system",
        subtype: "init",
        rawSource: init,
        seq: 10,
      }),
    ]);

    const metadata = { type: "session/metadata", model: "codex-max" };
    const updated = reduceMessage(initialized, asEvent(metadata), 11);

    expect(updated.sessionInfo).toMatchObject({
      ...initialized.sessionInfo,
      model: "codex-max",
    });
    expect(updated.messages).toHaveLength(2);
    expect(updated.messages[1]).toEqual(
      expect.objectContaining({
        type: "system",
        subtype: "metadata",
        rawSource: metadata,
        seq: 11,
      }),
    );

    const latest = reduceMessage(
      updated,
      asEvent({ type: "session/metadata", model: "codex-latest" }),
    );
    expect(latest.sessionInfo?.model).toBe("codex-latest");
    expect(latest.messages.filter((m) => m.subtype === "init")).toHaveLength(1);
    expect(
      latest.messages.filter((m) => m.subtype === "metadata"),
    ).toHaveLength(2);
  });

  it("rejects metadata received before session init", () => {
    expect(() =>
      reduceMessage(
        makeTaskState(1),
        asEvent({ type: "session/metadata", model: "codex-max" }),
      ),
    ).toThrow("session/metadata received before session/init");
  });
});

describe("history boundary replacement", () => {
  it("materializes an empty text user message for history boundary replacement", () => {
    const userMessage = {
      type: "item/started" as const,
      item_type: "user_message" as const,
      item_id: "empty-user",
      content: [{ type: "text" as const, text: "" }],
    };
    const materialized = reduceMessage(makeState(), userMessage, 4);

    expect(materialized.messages).toHaveLength(1);
    expect(materialized.messages[0]).toMatchObject({
      type: "user",
      content: [{ type: "text", text: "" }],
      rawSource: userMessage,
      seq: 4,
    });
    expect(materialized.messages[0]).not.toHaveProperty("pending");

    const replacement = {
      ...userMessage,
      history_boundary: { anchor: "empty-user", kind: "user" as const },
    };
    expect(
      replaceHistoryBoundary(
        materialized,
        replacement,
        4,
      ).replacementEvents.get(4),
    ).toEqual(replacement);
  });

  it("materializes missing user content for history boundary replacement", () => {
    const userMessage = {
      type: "item/started" as const,
      item_type: "user_message" as const,
      item_id: "empty-user",
      content: [],
    };
    const materialized = reduceMessage(makeState(), userMessage, 4);

    expect(materialized.messages).toHaveLength(1);
    expect(materialized.messages[0]).toMatchObject({
      type: "user",
      content: [{ type: "text", text: "" }],
      rawSource: userMessage,
      seq: 4,
    });

    const replacement = {
      ...userMessage,
      history_boundary: { anchor: "empty-user", kind: "user" as const },
    };
    expect(
      replaceHistoryBoundary(
        materialized,
        replacement,
        4,
      ).replacementEvents.get(4),
    ).toEqual(replacement);
  });

  it("replaces only the matching raw contribution", () => {
    const at4 = {
      type: "item/started",
      item_type: "user_message",
      item_id: "u",
    };
    const at5 = {
      type: "item/started",
      item_type: "user_message",
      item_id: "u2",
    };
    const state = {
      ...makeState(),
      messages: [
        {
          id: "u",
          type: "user" as const,
          content: [],
          seq: [4, 5],
          rawSource: [at4, at5],
        },
      ],
    };
    const replacement = {
      type: "item/started" as const,
      item_type: "user_message",
      item_id: "u",
      history_boundary: { anchor: "anchor", kind: "user" as const },
    };
    const next = replaceHistoryBoundary(state, replacement, 4);
    expect(next.messages).toBe(state.messages);
    expect(next.messages[0]?.rawSource).toBe(state.messages[0]?.rawSource);
    expect(next.replacementEvents.get(4)).toEqual(replacement);
  });

  it("withdraws a prompt boundary without changing the displayed message", () => {
    const event = {
      type: "item/started" as const,
      item_type: "user_message",
      item_id: "prompt",
    };
    const state = {
      ...makeState(),
      messages: [
        {
          id: "prompt",
          type: "user" as const,
          content: [],
          seq: 4,
          rawSource: event,
        },
      ],
    };
    const published = replaceHistoryBoundary(
      state,
      { ...event, history_boundary: { anchor: "prompt", kind: "user" } },
      4,
    );
    const withdrawn = replaceHistoryBoundary(published, event, 4);
    expect(withdrawn.messages).toBe(state.messages);
    expect(withdrawn.replacementEvents.get(4)).toEqual(event);
  });

  it("rejects invalid replacement targets", () => {
    const state = makeState();
    expect(() =>
      replaceHistoryBoundary(
        state,
        {
          type: "turn/stop",
          history_boundary: { anchor: "a", kind: "agent_turn" },
        },
        4,
      ),
    ).toThrow("matched 0");
  });

  it("rejects mismatched canonical identity", () => {
    const state = {
      ...makeState(),
      messages: [
        {
          id: "u",
          type: "user" as const,
          content: [],
          seq: 4,
          rawSource: {
            type: "item/started",
            item_type: "user_message",
            item_id: "original",
          },
        },
      ],
    };
    expect(() =>
      replaceHistoryBoundary(
        state,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "different",
          history_boundary: { anchor: "a", kind: "user" },
        },
        4,
      ),
    ).toThrow("item identity");
  });

  it("rejects differing user item IDs for line boundaries", () => {
    const state = {
      ...makeState(),
      messages: [
        {
          id: "u",
          type: "user" as const,
          content: [],
          seq: 4,
          rawSource: {
            type: "item/started",
            item_type: "user_message",
            item_id: "original",
          },
        },
      ],
    };
    const replacement = {
      type: "item/started" as const,
      item_type: "user_message",
      item_id: "different",
      history_boundary: { anchor: "line:12", kind: "user" as const },
    };
    expect(() => replaceHistoryBoundary(state, replacement, 4)).toThrow(
      "item identity",
    );
  });

  it("replaces an assistant turn without changing display state", () => {
    const raw = { type: "turn/stop", uuid: "turn" };
    const state: TaskState = {
      ...makeState(),
      historyRequests: ["replace", "replace"],
      messages: [
        {
          id: "a",
          type: "assistant" as const,
          content: [{ type: "text", text: "answer" }],
          blockIds: ["b"],
          streaming: false,
          seq: 7,
          rawSource: raw,
        },
      ],
    };
    const replacement = {
      type: "turn/stop" as const,
      uuid: "turn",
      history_boundary: { anchor: "a", kind: "agent_turn" as const },
    };
    const next = replaceHistoryBoundary(state, replacement, 7);
    expect(next.messages).toHaveLength(1);
    expect(next.messages[0]?.content).toEqual(state.messages[0]?.content);
    expect(next.messages[0]?.blockIds).toEqual(["b"]);
    expect(next.historyRequests).toEqual(["replace", "replace"]);
  });
});

describe("live user echo reconciliation", () => {
  const prompt = "reconcile this replayed user message";
  const correlationId = "replay-correlation";
  const nativeUuid = "native-user-uuid";
  const replaySeq = 47;

  const replayUserEvent = {
    type: "item/started" as const,
    item_type: "user_message",
    item_id: "cc-user-msg",
    content: [{ type: "text" as const, text: prompt }],
    is_replay: true,
    uuid: nativeUuid,
  };
  const consumedEvent = {
    type: "user_message/consumed" as const,
    uuid: nativeUuid,
    native_uuid: nativeUuid,
    correlation_id: correlationId,
    consumed_as: "turn_start",
  };
  const firstAssistantItem = {
    type: "item/started" as const,
    item_type: "tool_use",
    item_id: "assistant-tool",
    name: "Bash",
  };

  function makeUnconfirmedState() {
    return {
      ...makeState(),
      messages: [
        {
          id: "opt-user",
          seq: 40,
          originSeq: 40,
          userOrigin: "receipt" as const,
          userEntity: 40,
          type: "user" as const,
          content: [{ type: "text" as const, text: prompt }],
          ackState: 3 as const,
          pending: true,
          nonce: correlationId,
          isProvisional: true,
        },
      ],
      msgIdCounter: 1,
    };
  }

  function userMessages(state: TaskState) {
    return state.messages.filter((message) => message.type === "user");
  }

  function expectPendingUser(state: TaskState) {
    expect(userMessages(state)).toEqual([
      expect.objectContaining({
        content: [{ type: "text", text: prompt }],
        ackState: 3,
        pending: true,
      }),
    ]);
  }

  function expectConfirmedUser(state: TaskState) {
    expect(userMessages(state)).toHaveLength(1);
    expect(userMessages(state)[0]?.ackState).toBeUndefined();
    expect(userMessages(state)[0]?.pending).toBeUndefined();
    expect(userMessages(state)[0]?.echoPending).toBeUndefined();
  }

  function expectCanonicalReplayUser(
    state: TaskState,
    event: ItemStartedEvent = replayUserEvent,
  ) {
    expect(userMessages(state)).toEqual([
      expect.objectContaining({
        id: "opt-user",
        content: [{ type: "text", text: prompt }],
        uuid: nativeUuid,
        seq: replaySeq,
        rawSource: event,
      }),
    ]);
  }

  it.each([false, true])(
    "leaves legacy replay separate from a remapped prompt (receipt: %s)",
    (hasReceipt) => {
      const initial = makeUnconfirmedState();
      const placeholder = {
        ...initial.messages[0]!,
        nativeSubmissionUuid: hasReceipt ? nativeUuid : undefined,
      };
      const state: TaskState = {
        ...initial,
        driver: "claude",
        messages: [placeholder],
      };
      const legacy = reduceMessage(
        state,
        {
          ...replayUserEvent,
          uuid: correlationId,
          native_uuid_ambiguous: !hasReceipt,
        },
        replaySeq,
      );
      expect(legacy.messages).toContain(placeholder);
      const echoed = reduceMessage(
        legacy,
        { ...replayUserEvent, browser_nonce: correlationId },
        replaySeq + 1,
        undefined,
        { base: 40 },
      );
      expect(echoed.messages).toHaveLength(2);
      expect(echoed.messages).toContainEqual(
        expect.objectContaining({ id: placeholder.id, uuid: nativeUuid }),
      );
    },
  );

  it("keeps the replay-backed user message pending until a later confirmation", () => {
    let state: TaskState = makeUnconfirmedState();
    expectPendingUser(state);

    state = reduceMessage(
      state,
      { ...replayUserEvent, browser_nonce: correlationId },
      replaySeq,
      undefined,
      { base: 40 },
    );
    expectPendingUser(state);
    expect(userMessages(state)[0]).toMatchObject({ echoPending: true });
    expectCanonicalReplayUser(state, {
      ...replayUserEvent,
      browser_nonce: correlationId,
    });

    state = reduceMessage(state, consumedEvent, replaySeq + 1, undefined, {
      base: replaySeq,
    });
    expectConfirmedUser(state);
    expectCanonicalReplayUser(state, {
      ...replayUserEvent,
      browser_nonce: correlationId,
    });

    state = reduceMessage(state, firstAssistantItem, replaySeq + 2);
    expectConfirmedUser(state);
    expectCanonicalReplayUser(state, {
      ...replayUserEvent,
      browser_nonce: correlationId,
    });
  });

  it("keeps an early confirmation when its replayed user message arrives later", () => {
    let state: TaskState = makeUnconfirmedState();
    expectPendingUser(state);

    state = reduceMessage(state, consumedEvent, 41, undefined, { base: 40 });
    expectConfirmedUser(state);
    expect(userMessages(state)[0]).toMatchObject({
      isProvisional: true,
      expectedNativeUuid: nativeUuid,
    });

    state = reduceMessage(state, replayUserEvent, replaySeq, undefined, {
      base: 40,
    });
    expectConfirmedUser(state);
    expectCanonicalReplayUser(state);
    expect(userMessages(state)[0]).not.toHaveProperty("isProvisional");

    state = reduceMessage(state, firstAssistantItem, replaySeq + 1);
    expectConfirmedUser(state);
    expectCanonicalReplayUser(state);
  });

  it("renders a pending replay with no base as its own row", () => {
    const state = makeUnconfirmedState();
    const echoed = reduceMessage(
      state,
      { ...replayUserEvent, pending: true, browser_nonce: correlationId },
      replaySeq,
    );
    expect(echoed.messages).toHaveLength(2);
    expect(echoed.messages[0]).toBe(state.messages[0]);
    expect(echoed.messages[1]).toMatchObject({
      id: "user-echo-2",
      pending: true,
      uuid: nativeUuid,
      seq: replaySeq,
    });
  });

  it("allocates a fresh id when no placeholder matches the echo", () => {
    const state = makeUnconfirmedState();
    const placeholder = state.messages[0];
    const echoed = reduceMessage(
      state,
      asEvent({
        ...replayUserEvent,
        is_replay: false,
        browser_nonce: "another-client",
      }),
      replaySeq,
    );
    expect(echoed.messages).toHaveLength(2);
    expect(echoed.messages[0]).toBe(placeholder);
    expect(echoed.messages[1]?.id).toBe("user-echo-2");
  });

  it.each([true, false])(
    "replaces the second ordinary Claude harness send by base (replay=%s)",
    (isReplay) => {
      const content = [{ type: "text" as const, text: "same harness prompt" }];
      const first = {
        id: "first-harness",
        seq: 1,
        originSeq: 1,
        userOrigin: "receipt" as const,
        userEntity: 1,
        type: "user" as const,
        content,
        nativeSubmissionUuid: "first-uuid",
        pending: true,
        isProvisional: true,
        ackState: 3 as const,
      };
      const second = {
        ...first,
        id: "second-harness",
        seq: 2,
        originSeq: 2,
        userEntity: 2,
        nativeSubmissionUuid: "second-uuid",
      };
      const state: TaskState = {
        ...makeState(),
        driver: "claude",
        messages: [first, second],
      };
      const echoed = reduceMessage(
        state,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "cc-user-msg",
          uuid: second.nativeSubmissionUuid,
          is_replay: isReplay,
          content,
        },
        3,
        undefined,
        { base: 2 },
      );

      expect(echoed.messages).toEqual([
        first,
        expect.objectContaining({
          id: second.id,
          uuid: second.nativeSubmissionUuid,
          nativeSubmissionUuid: second.nativeSubmissionUuid,
        }),
      ]);
    },
  );

  it("keeps a browser placeholder when a harness echo uses the same key", () => {
    const state = makeUnconfirmedState();
    const echoed = reduceMessage(state, {
      ...replayUserEvent,
      is_replay: false,
      correlation_id: correlationId,
    });

    expect(echoed.messages).toHaveLength(2);
    expect(echoed.messages[0]).toBe(state.messages[0]);
  });

  it("keeps an unrelated nonce-less provisional row", () => {
    const state = makeUnconfirmedState();
    const held = { ...state.messages[0]!, nonce: undefined };
    const echoed = reduceMessage(
      { ...state, messages: [held] },
      replayUserEvent,
      replaySeq,
    );
    expect(echoed.messages).toEqual([
      held,
      expect.objectContaining({ uuid: nativeUuid }),
    ]);
  });

  it("ends provisional identity after a steering confirmation without a replay", () => {
    let state: TaskState = makeUnconfirmedState();

    state = reduceMessage(
      state,
      {
        type: "user_message/consumed",
        uuid: "steering-user-uuid",
        correlation_id: correlationId,
        consumed_as: "steering",
      },
      41,
      undefined,
      { base: 40 },
    );

    expect(userMessages(state)[0]).toMatchObject({ isSteering: true });
    expect(userMessages(state)[0]?.isProvisional).toBeUndefined();
  });

  it("drops a cancelled message's bubble", () => {
    let state: TaskState = makeUnconfirmedState();
    expect(userMessages(state)).toHaveLength(1);

    state = reduceMessage(
      state,
      {
        type: "user_message/consumed",
        uuid: "enqueue-12",
        correlation_id: correlationId,
        consumed_as: "cancelled",
      },
      41,
      undefined,
      { base: 40 },
    );

    expect(userMessages(state)).toEqual([]);
  });

  it("does not replace a terminal removed message with a later identical replay", () => {
    const firstNonce = "removed-first";
    const secondNonce = "replayed-second";
    const secondUuid = "native-second-uuid";
    const secondSeq = 48;
    const secondReplay = {
      type: "item/started" as const,
      item_type: "user_message",
      item_id: "cc-user-msg",
      content: [{ type: "text" as const, text: prompt }],
      is_replay: true,
      uuid: secondUuid,
      browser_nonce: secondNonce,
    };

    let state: TaskState = {
      ...makeState(),
      messages: [
        {
          id: "opt-first",
          seq: 40,
          originSeq: 40,
          userOrigin: "receipt" as const,
          userEntity: 40,
          type: "user",
          content: [{ type: "text", text: prompt }],
          ackState: 3,
          pending: true,
          nonce: firstNonce,
          isProvisional: true,
        },
      ],
      msgIdCounter: 1,
    };

    state = reduceMessage(
      state,
      {
        type: "user_message/consumed",
        uuid: "removed-first-uuid",
        correlation_id: firstNonce,
        consumed_as: "removed",
      },
      41,
      undefined,
      { base: 40 },
    );
    expect(userMessages(state)[0]).toMatchObject({
      id: "opt-first",
      removed: true,
    });
    expect(userMessages(state)[0]?.isProvisional).toBeUndefined();

    state = {
      ...state,
      messages: [
        ...state.messages,
        {
          id: "opt-second",
          seq: 42,
          originSeq: 42,
          userOrigin: "receipt" as const,
          userEntity: 42,
          type: "user",
          content: [{ type: "text", text: prompt }],
          ackState: 3,
          pending: true,
          nonce: secondNonce,
          isProvisional: true,
        },
      ],
      msgIdCounter: 2,
    };

    state = reduceMessage(state, secondReplay, secondSeq, undefined, {
      base: 42,
    });
    state = reduceMessage(
      state,
      {
        type: "user_message/consumed",
        uuid: secondUuid,
        native_uuid: secondUuid,
        correlation_id: secondNonce,
        consumed_as: "turn_start",
      },
      secondSeq + 1,
      undefined,
      { base: secondSeq },
    );

    expect(userMessages(state)).toEqual([
      expect.objectContaining({
        id: "opt-first",
        removed: true,
      }),
      expect.objectContaining({
        uuid: secondUuid,
        seq: secondSeq,
        rawSource: secondReplay,
      }),
    ]);
    expect(userMessages(state)[0]?.isProvisional).toBeUndefined();
    expect(userMessages(state)[1]?.removed).toBeUndefined();
    expect(userMessages(state).some((message) => message.isProvisional)).toBe(
      false,
    );
  });

  it("clears the pending presentation when the native echo arrives", () => {
    const nonce = "steering-nonce";
    const placeholder = {
      ...makeState(),
      messages: [
        {
          id: "pending",
          seq: 10,
          originSeq: 10,
          userOrigin: "receipt" as const,
          userEntity: 10,
          type: "user" as const,
          content: [{ type: "text" as const, text: "steered-reply" }],
          ackState: 3 as const,
          pending: true,
          nonce,
        },
      ],
    };
    const echoed = reduceMessage(
      placeholder,
      asEvent({
        type: "item/started",
        item_type: "user_message",
        item_id: "native-user",
        content: [{ type: "text", text: "steered-reply" }],
        browser_nonce: nonce,
      }),
      12,
      undefined,
      { base: 10 },
    );
    expect(echoed.messages[0]?.id).toBe("pending");
    expect(echoed.messages[0]).not.toHaveProperty("ackState");
  });

  it("replaces an identified pending placeholder before boundary reconciliation", () => {
    const state = {
      ...makeState(),
      messages: [
        {
          id: "pending",
          seq: 10,
          originSeq: 10,
          userOrigin: "receipt" as const,
          userEntity: 10,
          type: "user" as const,
          content: [{ type: "text" as const, text: "live-three" }],
          ackState: 3 as const,
          pending: true,
          nonce: "local-nonce",
        },
      ],
    };
    const echo = {
      type: "item/started" as const,
      item_type: "user_message",
      item_id: "user-item",
      browser_nonce: "local-nonce",
      content: [{ type: "text" as const, text: "live-three" }],
    };
    const echoed = reduceMessage(state, echo, 12, undefined, { base: 10 });
    expect(echoed.messages).toHaveLength(1);
    expect(echoed.messages[0]?.seq).toBe(12);
    expect(echoed.messages[0]?.nonce).toBe("local-nonce");
    expect(
      replaceHistoryBoundary(
        echoed,
        {
          ...echo,
          history_boundary: { anchor: "anchor", kind: "user" as const },
        },
        12,
      ).replacementEvents.get(12),
    ).toMatchObject({ history_boundary: { anchor: "anchor" } });
  });

  it("keeps multipart canonical echo blocks when replacing a pending placeholder", () => {
    const state = {
      ...makeState(),
      messages: [
        {
          id: "pending",
          seq: 10,
          originSeq: 10,
          userOrigin: "receipt" as const,
          userEntity: 10,
          type: "user" as const,
          content: [{ type: "text" as const, text: "firstsecond" }],
          ackState: 3 as const,
          pending: true,
          nonce: "multipart-nonce",
        },
      ],
    };
    const content = [
      { type: "text" as const, text: "first" },
      { type: "text" as const, text: "second" },
    ];

    const next = reduceMessage(
      state,
      {
        type: "item/started",
        item_type: "user_message",
        item_id: "native-user",
        browser_nonce: "multipart-nonce",
        content,
      },
      12,
      undefined,
      { base: 10 },
    );

    expect(next.messages).toHaveLength(1);
    expect(next.messages[0]?.content).toEqual(content);
  });
});

describe("user echo meta kinds", () => {
  const echo = {
    type: "item/started" as const,
    item_type: "user_message",
    item_id: "native-user",
    content: [{ type: "text" as const, text: "harness context" }],
    is_meta: true,
  };

  it.each([false, true])("preserves meta kinds with pending=%s", (pending) => {
    const event = {
      ...echo,
      pending,
      meta_kinds: ["plugins.recommendations", "agents_md.instructions"],
    };

    const next = reduceMessage(makeState(), event);

    expect(next.messages).toEqual([
      expect.objectContaining({
        type: "user",
        isMeta: true,
        metaKinds: event.meta_kinds,
      }),
    ]);
  });

  it("leaves meta kinds undefined when the event omits them", () => {
    const next = reduceMessage(makeState(), echo);

    expect(next.messages).toHaveLength(1);
    expect(next.messages[0]?.metaKinds).toBeUndefined();
  });
});

describe("submission rejection", () => {
  const rejection = {
    type: "cydo/submission_rejected",
    correlation_id: "rejected-nonce",
    kind: "validation",
    reason: "Invalid submission",
  } as const;

  it("removes only the optimistic user message with the rejected nonce", () => {
    const confirmed: DisplayMessage = {
      id: "confirmed",
      type: "user",
      content: [{ type: "text", text: "same text" }],
      nonce: "confirmed-nonce",
    };
    const task = insertOptimisticUserInput(
      insertOptimisticUserInput(
        { ...makeState(), messages: [confirmed] },
        {
          id: "rejected",
          nonce: "rejected-nonce",
          content: confirmed.content,
        },
      ),
      { id: "other-pending", nonce: "other-nonce", content: confirmed.content },
    );
    const otherPending = task.messages.at(-1);

    const next = applyTaskControl(task, rejection);

    expect(next.messages).toEqual([confirmed, otherPending]);
  });

  it("throws if the rejected nonce belongs to a stored user row", () => {
    const task = reduceTaskEvent(makeState(), {
      type: "item/started",
      item_type: "user_message",
      item_id: "confirmed",
      browser_nonce: rejection.correlation_id,
      text: "Stored prompt",
    });
    expect(() => applyTaskControl(task, rejection)).toThrow(
      "Submission rejection matches stored user row",
    );
  });
});

describe("queue history reducer", () => {
  const merge = {
    type: "user_message/merged" as const,
    uuid: "send-2",
    merged_uuids: ["send-1"],
  };

  it.each([null, 4])(
    "preserves the visible enqueue row when consumption has base %s",
    (base) => {
      const state = reduceStoredMessage(
        { ...makeState(), historyWindowStart: 5 },
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "queued",
          uuid: "enqueue-42",
          pending: true,
        },
        5,
      );
      const consumed = reduceStoredMessage(
        state,
        {
          type: "user_message/consumed",
          uuid: "enqueue-42",
          consumed_as: "removed",
        },
        6,
        undefined,
        { base },
      );
      expect(consumed.messages).toEqual(state.messages);
      expect(consumed.messages[0]).toMatchObject({ pending: true });
    },
  );

  it("replays two merged queued sends as one user message with both identities", () => {
    let state: TaskState = makeState();
    for (const [base, [uuid, text]] of (
      [
        ["enqueue-1", "reply with text 1"],
        ["enqueue-2", "reply with text 2"],
      ] as const
    ).entries()) {
      state = reduceMessage(
        state,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: uuid,
          uuid,
          pending: true,
          content: [{ type: "text", text }],
        },
        base,
      );
    }
    for (const [base, uuid] of ["enqueue-1", "enqueue-2"].entries()) {
      state = reduceMessage(
        state,
        {
          type: "user_message/consumed",
          uuid,
          native_uuid: merge.uuid,
          consumed_as: "turn_start",
        },
        base + 2,
        undefined,
        { base },
      );
    }
    const content = [
      { type: "text" as const, text: "reply with text 1\nreply with text 2" },
    ];
    state = reduceMessage(
      state,
      {
        type: "item/started",
        item_type: "user_message",
        item_id: merge.uuid,
        uuid: merge.uuid,
        content,
      },
      4,
    );

    const next = reduceMessage(state, merge, 5, undefined, { base: 4 });

    expect(next.messages).toEqual([
      expect.objectContaining({
        type: "user",
        uuid: "send-2",
        content,
        mergedUuids: ["send-1"],
      }),
    ]);
  });

  it("rejects a merge when its canonical user message is missing", () => {
    expect(() =>
      reduceMessage(makeState(), merge, 1, undefined, { base: 0 }),
    ).toThrow(/canonical/i);
  });

  it("keeps the provisional enqueue bubble when steering carries a native UUID", () => {
    const queuedUser = {
      id: "queued-user",
      seq: 1,
      originSeq: 1,
      userOrigin: "start" as const,
      userEntity: 1,
      type: "user" as const,
      content: [{ type: "text" as const, text: "steer the turn" }],
      uuid: "enqueue-42",
      pending: true,
      isProvisional: true,
    };
    const state = { ...makeState(), messages: [queuedUser], msgIdCounter: 1 };

    const next = reduceMessage(
      state,
      {
        type: "user_message/consumed",
        uuid: queuedUser.uuid,
        native_uuid: "steering-command",
        consumed_as: "steering",
      },
      2,
      undefined,
      { base: 1 },
    );

    expect(next.messages).toEqual([
      expect.objectContaining({
        id: queuedUser.id,
        uuid: queuedUser.uuid,
        content: queuedUser.content,
        isSteering: true,
        nativeSubmissionUuid: "steering-command",
      }),
    ]);
  });

  it("replaces a provisional enqueue bubble with its canonical text and image echo", () => {
    const image = {
      type: "image" as const,
      data: "base64-image-data",
      media_type: "image/png",
    };
    const provisional = {
      ...makeState(),
      messages: [
        {
          id: "queued-user",
          seq: 1,
          originSeq: 1,
          userOrigin: "start" as const,
          userEntity: 1,
          type: "user" as const,
          content: [
            { type: "text" as const, text: "describe this image" },
            image,
          ],
          uuid: "enqueue-42",
          ackState: 3 as const,
          pending: true,
          isProvisional: true,
        },
      ],
      msgIdCounter: 1,
    };
    const canonicalEcho = {
      type: "item/started" as const,
      item_type: "user_message",
      item_id: "native-item",
      uuid: "native-user",
      content: [{ type: "text" as const, text: "describe this image" }, image],
    };

    const confirmed = reduceMessage(
      provisional,
      {
        type: "user_message/consumed",
        uuid: "enqueue-42",
        native_uuid: "native-user",
        consumed_as: "turn_start",
      },
      2,
      undefined,
      { base: 1 },
    );
    const next = reduceMessage(confirmed, canonicalEcho, 43);

    expect(next.messages).toEqual([
      expect.objectContaining({
        uuid: "native-user",
        content: canonicalEcho.content,
        seq: 43,
      }),
    ]);
    expect(next.messages[0]).not.toHaveProperty("isProvisional");
    expect(next.messages[0]).not.toHaveProperty("pending");
  });
});

describe("tracked file edits", () => {
  it("tracks relative and absolute spellings of a file under one normalized path", () => {
    const initial = makeState();
    let state: TaskState = {
      ...initial,
      driver: "claude",
      sessionInfo: { ...initial.sessionInfo, cwd: "/w" },
    };
    for (const [id, path] of [
      ["relative", "./docs/x.md"],
      ["absolute", "/w//docs/../docs/x.md"],
    ] as const) {
      state = reduceMessage(
        state,
        {
          type: "item/started",
          item_type: "tool_use",
          item_id: id,
          name: "Write",
          input: { file_path: path, content: id },
        },
        0,
      );
      state = reduceMessage(
        state,
        {
          type: "item/result",
          item_id: id,
          content: [],
        },
        1,
        undefined,
        { base: 0 },
      );
    }

    const path = "/w/docs/x.md";
    expect([...state.trackedFiles.keys()]).toEqual([path]);
    expect(
      state.trackedFiles.get(path)?.edits.map((edit) => edit.filePath),
    ).toEqual([path, path]);
  });

  it("tracks every included Claude Bash edit-diff hunk at result time", () => {
    const started = reduceMessage(
      { ...makeState(), driver: "claude" },
      asEvent({
        type: "item/started",
        item_type: "tool_use",
        item_id: "bash-edit-diff-1",
        name: "Bash",
        input: { command: "git diff" },
      }),
      0,
    );

    const next = reduceMessage(
      started,
      asEvent({
        type: "item/result",
        item_id: "bash-edit-diff-1",
        content: [{ type: "text", text: "done" }],
        is_error: false,
        tool_result: { bashEditDiff },
      }),
      1,
      undefined,
      { base: 0 },
    );

    const impexp = next.trackedFiles.get("/workspace/source/btdu/impexp.d");
    const paths = next.trackedFiles.get("/workspace/source/btdu/paths.d");

    expect(impexp?.edits).toEqual([
      {
        toolUseId: "bash-edit-diff-1",
        messageId: "streaming-1",
        filePath: "/workspace/source/btdu/impexp.d",
        type: "edit",
        op: "update",
        status: "applied",
        source: "claude-bashEditDiff",
        changeIndex: 0,
        turnId: undefined,
        payload: { mode: "hunks", hunks: bashEditDiff.files[0]!.hunks },
      },
    ]);
    expect(paths?.edits).toEqual([
      {
        toolUseId: "bash-edit-diff-1",
        messageId: "streaming-1",
        filePath: "/workspace/source/btdu/paths.d",
        type: "edit",
        op: "update",
        status: "applied",
        source: "claude-bashEditDiff",
        changeIndex: 1,
        turnId: undefined,
        payload: { mode: "hunks", hunks: bashEditDiff.files[1]!.hunks },
      },
    ]);

    const duplicate = reduceMessage(
      next,
      asEvent({
        type: "item/result",
        item_id: "bash-edit-diff-1",
        content: [{ type: "text", text: "done" }],
        is_error: false,
        tool_result: { bashEditDiff },
      }),
      2,
      undefined,
      { base: 0 },
    );
    expect(
      duplicate.trackedFiles.get("/workspace/source/btdu/impexp.d")?.edits,
    ).toHaveLength(1);
    expect(
      duplicate.trackedFiles.get("/workspace/source/btdu/paths.d")?.edits,
    ).toHaveLength(1);
  });

  it("tracks only included non-skipped Bash sidecar files", () => {
    const start = (state: TaskState, id: string) =>
      reduceMessage(
        state,
        asEvent({
          type: "item/started",
          item_type: "tool_use",
          item_id: id,
          name: "Bash",
          input: { command: "true" },
        }),
        0,
      );
    const result = (
      state: TaskState,
      id: string,
      sidecar: unknown,
      error = false,
    ) =>
      reduceMessage(
        state,
        asEvent({
          type: "item/result",
          item_id: id,
          content: [],
          is_error: error,
          tool_result: sidecar === undefined ? {} : { bashEditDiff: sidecar },
        }),
        1,
        undefined,
        { base: 0 },
      );
    const hunk = {
      oldStart: 1,
      oldLines: 1,
      newStart: 1,
      newLines: 1,
      lines: ["-a", "+b"],
    };
    let state: TaskState = { ...makeState(), driver: "claude" };
    state = result(start(state, "created"), "created", {
      files: [{ filePath: "/created", hunks: [hunk], created: true }],
      moreFiles: 0,
    });
    state = result(start(state, "deleted"), "deleted", {
      files: [{ filePath: "/deleted", hunks: [hunk], deleted: true }],
      moreFiles: 0,
    });
    state = result(start(state, "shared"), "shared", {
      files: [{ filePath: "/shared", hunks: [] }],
      moreFiles: 0,
      shared: true,
    });
    state = result(start(state, "available"), "available", {
      files: [{ filePath: "/available", hunks: [hunk] }],
      moreFiles: 0,
      unavailable: true,
    });
    state = result(start(state, "changed-only"), "changed-only", {
      files: [],
      moreFiles: 1,
      changedFiles: ["/changed-only"],
    });
    state = result(start(state, "skipped"), "skipped", {
      files: [{ filePath: "/skipped", hunks: [hunk] }],
      moreFiles: 0,
      skipped: true,
    });
    state = result(start(state, "empty"), "empty", {
      files: [],
      moreFiles: 0,
      unavailable: true,
    });
    state = result(
      start(state, "error"),
      "error",
      { files: [{ filePath: "/error", hunks: [hunk] }], moreFiles: 0 },
      true,
    );

    expect(state.trackedFiles.get("/created")?.edits[0]?.op).toBe("add");
    expect(state.trackedFiles.get("/deleted")?.edits[0]?.op).toBe("delete");
    expect(state.trackedFiles.get("/shared")?.edits[0]?.payload).toEqual({
      mode: "hunks",
      hunks: [],
    });
    expect(state.trackedFiles.get("/available")?.edits).toHaveLength(1);
    for (const path of ["/changed-only", "/skipped", "/empty", "/error"]) {
      expect(state.trackedFiles.has(path)).toBe(false);
    }
  });

  it("leaves tracked files unchanged when a Bash result has no sidecar", () => {
    const started = reduceMessage(
      { ...makeState(), driver: "claude" },
      asEvent({
        type: "item/started",
        item_type: "tool_use",
        item_id: "bash-without-sidecar",
        name: "Bash",
        input: { command: "true" },
      }),
      0,
    );
    const next = reduceMessage(
      started,
      asEvent({
        type: "item/result",
        item_id: "bash-without-sidecar",
        content: [],
        is_error: false,
        tool_result: {},
      }),
      1,
      undefined,
      { base: 0 },
    );

    expect(next.trackedFiles).toEqual(started.trackedFiles);
    expect(next.trackedFiles.has("/empty")).toBe(false);
  });

  it("appends Bash edits after existing Claude Write and Edit records", () => {
    const target = "/tmp/project/ordered.txt";
    const start = (state: TaskState, id: string, name: string, input: object) =>
      reduceMessage(
        state,
        asEvent({
          type: "item/started",
          item_type: "tool_use",
          item_id: id,
          name,
          input,
        }),
        0,
      );
    const result = (state: TaskState, id: string, tool_result?: object) =>
      reduceMessage(
        state,
        asEvent({
          type: "item/result",
          item_id: id,
          content: [],
          is_error: false,
          tool_result,
        }),
        1,
        undefined,
        { base: 0 },
      );
    let state: TaskState = { ...makeState(), driver: "claude" };
    state = result(
      start(state, "write", "Write", { file_path: target, content: "a\n" }),
      "write",
    );
    state = result(
      start(state, "edit", "Edit", {
        file_path: target,
        old_string: "a",
        new_string: "b",
      }),
      "edit",
    );
    state = result(start(state, "bash", "Bash", { command: "true" }), "bash", {
      bashEditDiff: {
        files: [
          {
            filePath: target,
            hunks: [
              {
                oldStart: 1,
                oldLines: 1,
                newStart: 1,
                newLines: 1,
                lines: ["-b", "+c"],
              },
            ],
          },
        ],
        moreFiles: 0,
      },
    });

    expect(state.trackedFiles.get(target)?.edits).toEqual([
      expect.objectContaining({
        source: "claude-tool",
        status: "applied",
        payload: { mode: "full_content", content: "a\n" },
      }),
      expect.objectContaining({
        source: "claude-tool",
        status: "applied",
        payload: { mode: "none" },
      }),
      expect.objectContaining({
        source: "claude-bashEditDiff",
        status: "applied",
        changeIndex: 0,
        payload: {
          mode: "hunks",
          hunks: [
            {
              oldStart: 1,
              oldLines: 1,
              newStart: 1,
              newLines: 1,
              lines: ["-b", "+c"],
            },
          ],
        },
      }),
    ]);
  });

  it("does not silently accept malformed Bash sidecars", () => {
    const started = reduceMessage(
      { ...makeState(), driver: "claude" },
      asEvent({
        type: "item/started",
        item_type: "tool_use",
        item_id: "bad",
        name: "Bash",
        input: {},
      }),
      0,
    );
    const deliver = (bashEditDiff: unknown) =>
      reduceMessage(
        started,
        asEvent({
          type: "item/result",
          item_id: "bad",
          content: [],
          is_error: false,
          tool_result: { bashEditDiff },
        }),
        1,
        undefined,
        { base: 0 },
      );
    expect(() => deliver({ files: "bad", moreFiles: 0 })).toThrow();
  });

  it("tracks codex fileChange markdown add events as full-content edits", () => {
    const state = {
      ...makeState(),
      agentName: "work-codex",
      driver: "codex",
    };
    const next = reduceMessage(
      state,
      asEvent({
        type: "item/started",
        item_type: "tool_use",
        item_id: "fc-1",
        name: "fileChange",
        input: {
          changes: [
            {
              path: "docs/new.md",
              kind: { type: "add" },
              diff: "# New markdown\n",
            },
          ],
        },
      }),
      0,
    );

    const tracked = next.trackedFiles.get("/tmp/project/docs/new.md");
    const blockKey = next.itemIdMap.get("fc-1");
    expect(tracked).toBeTruthy();
    expect(tracked?.edits).toHaveLength(1);
    expect(tracked?.edits[0]?.source).toBe("codex-fileChange");
    expect(tracked?.edits[0]?.status).toBe("pending");
    expect(next.blocks.get(blockKey!)?.driver).toBe("codex");
    expect(tracked?.edits[0]?.payload).toEqual({
      mode: "full_content",
      content: "# New markdown\n",
    });
  });

  it("tracks codex apply_patch markdown update events as patch-text edits", () => {
    const state = {
      ...makeState(),
      agentName: "work-codex",
      driver: "codex",
    };
    const next = reduceMessage(
      state,
      asEvent({
        type: "item/started",
        item_type: "tool_use",
        item_id: "ap-1",
        name: "apply_patch",
        input: {
          input: [
            "*** Begin Patch",
            "*** Update File: docs/readme.md",
            "@@ -1 +1 @@",
            "-old",
            "+new",
            "*** End Patch",
            "",
          ].join("\n"),
        },
      }),
      0,
    );

    const tracked = next.trackedFiles.get("/tmp/project/docs/readme.md");
    expect(tracked).toBeTruthy();
    expect(tracked?.edits).toHaveLength(1);
    expect(tracked?.edits[0]?.source).toBe("codex-apply_patch-history");
    expect(tracked?.edits[0]?.payload).toEqual({
      mode: "patch_text",
      patchText: "*** Update File: docs/readme.md\n@@ -1 +1 @@\n-old\n+new",
    });
  });

  it("tracks the path offered by View File for competing apply_patch aliases", () => {
    const input = applyPatchCompetingAliases;
    const next = reduceMessage(
      { ...makeState(), agentName: "work-codex", driver: "codex" },
      asEvent({
        type: "item/started",
        item_type: "tool_use",
        item_id: "ap-competing-aliases",
        name: "apply_patch",
        input,
      }),
      0,
    );
    const [viewPath] =
      toolInputView("apply_patch", undefined, "codex", input, {
        streaming: false,
      }).filePaths ?? [];
    expect(viewPath).toBe("/first.txt");
    expect([...next.trackedFiles.keys()]).toEqual([viewPath]);
  });

  it("keeps claude Write tracking behavior", () => {
    const started = reduceMessage(
      { ...makeState(), agentName: "work-claude", driver: "claude" },
      asEvent({
        type: "item/started",
        item_type: "tool_use",
        item_id: "write-1",
        name: "Write",
        input: {
          file_path: "/tmp/project/notes.md",
          content: "# Hello",
        },
      }),
      0,
    );

    const next = reduceMessage(
      started,
      asEvent({
        type: "item/result",
        item_id: "write-1",
        content: [{ type: "text", text: "ok" }],
        is_error: false,
      }),
      1,
      undefined,
      { base: 0 },
    );

    const tracked = next.trackedFiles.get("/tmp/project/notes.md");
    expect(tracked).toBeTruthy();
    expect(tracked?.edits).toHaveLength(1);
    expect(tracked?.edits[0]?.source).toBe("claude-tool");
    expect(tracked?.edits[0]?.status).toBe("applied");
    expect(tracked?.edits[0]?.payload).toEqual({
      mode: "full_content",
      content: "# Hello",
    });
  });
});

describe("thinking block rendering state", () => {
  // These tests verify that an item/started event with item_type:"thinking"
  // and no text produces a block with text:"". The component renders
  // .thinking-dots (not an empty Markdown box) when block.text.trim() === "".

  it("item/started with thinking type and no text creates block with empty text", () => {
    const s = makeState();
    const afterStarted = reduceMessage(
      s,
      asEvent({
        type: "item/started",
        item_id: "think-1",
        item_type: "thinking",
      }),
    );

    const blockKey = afterStarted.itemIdMap.get("think-1");
    expect(blockKey).toBeTruthy();
    const block = afterStarted.blocks.get(blockKey!);
    expect(block).toBeTruthy();
    expect(block?.type).toBe("thinking");
    expect(block?.text).toBe("");
    expect(block?.completed).toBe(false);
  });

  it("turn/stop marks empty thinking block as completed with text still empty", () => {
    const s = makeState();
    const afterStarted = reduceMessage(
      s,
      asEvent({
        type: "item/started",
        item_id: "think-1",
        item_type: "thinking",
      }),
    );
    const afterStop = reduceMessage(
      afterStarted,
      asEvent({ type: "turn/stop" }),
    );

    const blockKey = afterStop.itemIdMap.get("think-1");
    const block = afterStop.blocks.get(blockKey!);
    expect(block?.completed).toBe(true);
    expect(block?.text).toBe("");
  });
});

describe("task diagnostic streaming sequence", () => {
  it("continues the same assistant message after a diagnostic and completes every block", () => {
    const events = [
      {
        type: "item/started",
        item_id: "text-1",
        item_type: "text",
        text: "First",
      },
      {
        type: "item/delta",
        item_id: "text-1",
        delta_type: "text_delta",
        content: " output",
      },
      {
        type: "cydo/task_diagnostic",
        severity: "warning",
        subject: "Agent error (retrying)",
        body: "API error: overloaded (attempt 1/3)",
      },
      {
        type: "item/started",
        item_id: "text-2",
        item_type: "text",
        text: "Second",
      },
      {
        type: "item/delta",
        item_id: "text-2",
        delta_type: "text_delta",
        content: " output",
      },
      { type: "turn/stop" },
    ];

    const next = events.reduce<TaskState>(
      (state, event, seq) =>
        reduceMessage(
          state,
          asEvent(event),
          seq,
          undefined,
          event.type === "item/delta" ? { base: seq - 1 } : undefined,
        ),
      makeState(),
    );
    const assistant = next.messages[0]!;

    expect(next.messages).toHaveLength(1);
    expect(assistant).toMatchObject({
      type: "assistant",
      streaming: false,
      blockIds: ["streaming-1:text-1", "diagnostic-2", "streaming-1:text-2"],
      nextCreationOrder: 3,
    });
    expect(next.blocks.get("streaming-1:text-1")).toMatchObject({
      text: "First output",
      completed: true,
      creationOrder: 0,
    });
    expect(next.blocks.get("diagnostic-2")).toMatchObject({
      type: "diagnostic",
      completed: true,
      creationOrder: 1,
    });
    expect(next.blocks.get("streaming-1:text-2")).toMatchObject({
      text: "Second output",
      completed: true,
      creationOrder: 2,
    });
  });
});

describe("item/started idempotency", () => {
  it("does not duplicate or overwrite an existing block on duplicate item/started", () => {
    let s: TaskState = makeState();
    s = reduceMessage(
      s,
      asEvent({
        type: "item/started",
        item_id: "cp-text-0",
        item_type: "text",
      }),
      1,
    );
    s = reduceMessage(
      s,
      asEvent({
        type: "item/delta",
        item_id: "cp-text-0",
        delta_type: "text_delta",
        content: "pre-tool-visible-text",
      }),
      2,
      undefined,
      { base: 1 },
    );

    const next = reduceMessage(
      s,
      asEvent({
        type: "item/started",
        item_id: "cp-text-0",
        item_type: "text",
      }),
      3,
    );

    const msg = next.messages[0]!;
    const blockKey = next.itemIdMap.get("cp-text-0");

    expect(blockKey).toBeTruthy();
    expect(msg.blockIds).toEqual([blockKey]);
    expect(next.blocks.get(blockKey!)?.text).toBe("pre-tool-visible-text");
    expect(Array.isArray(msg.rawSource)).toBe(true);
    expect(msg.rawSource).toHaveLength(2);
  });
});

describe("cydo/item_enriched reducer", () => {
  function startAnswer(s: TaskState, itemId: string, seq = 0) {
    return reduceMessage(
      s,
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: itemId,
        name: "Answer",
        tool_server: "cydo",
      },
      seq,
    );
  }

  it("records the target of a pending tool call", () => {
    const before = startAnswer(makeState(), "answer");
    const after = reduceMessage(
      before,
      {
        type: "cydo/item_enriched",
        item_id: "answer",
        target_tid: 7,
      },
      1,
      undefined,
      { base: 0 },
    );

    expect(after.itemEnrichments.get(after.itemIdMap.get("answer")!)).toEqual({
      targetTid: 7,
    });
    expect(before.itemEnrichments.has(before.itemIdMap.get("answer")!)).toBe(
      false,
    );
  });

  it("attaches targets to two pending Answers in reverse start order", () => {
    let s = startAnswer(startAnswer(makeState(), "first"), "second", 1);
    s = reduceMessage(
      s,
      {
        type: "cydo/item_enriched",
        item_id: "second",
        target_tid: 8,
      },
      2,
      undefined,
      { base: 1 },
    );
    expect(s.itemEnrichments.has(s.itemIdMap.get("first")!)).toBe(false);
    s = reduceMessage(
      s,
      {
        type: "cydo/item_enriched",
        item_id: "first",
        target_tid: 7,
      },
      3,
      undefined,
      { base: 0 },
    );
    expect(s.itemEnrichments.get(s.itemIdMap.get("first")!)?.targetTid).toBe(7);
    expect(s.itemEnrichments.get(s.itemIdMap.get("second")!)?.targetTid).toBe(
      8,
    );
  });

  it("adds the target enrichment to the owning assistant's raw source", () => {
    const before = startAnswer(makeState(), "answer");
    const target = {
      type: "cydo/item_enriched",
      item_id: "answer",
      target_tid: 7,
    } as const;
    const after = reduceMessage(before, target, 1, undefined, { base: 0 });
    expect(after.messages.at(-1)?.rawSource).toEqual([
      before.messages.at(-1)?.rawSource,
      target,
    ]);
  });

  it("retains separate enrichments when two turns reuse an item id", () => {
    const itemId = "answer";
    const first = startAnswer(makeState(), itemId);
    const firstKey = first.itemIdMap.get(itemId)!;
    const enriched = reduceMessage(
      first,
      {
        type: "cydo/item_enriched",
        item_id: itemId,
        target_tid: 7,
      },
      1,
      undefined,
      { base: 0 },
    );

    const second = startAnswer(
      reduceMessage(enriched, asEvent({ type: "turn/stop" })),
      itemId,
      1,
    );
    const secondKey = second.itemIdMap.get(itemId)!;
    expect(secondKey).not.toBe(firstKey);
    expect(second.itemEnrichments.has(secondKey)).toBe(false);

    const result = reduceMessage(
      second,
      {
        type: "cydo/item_enriched",
        item_id: itemId,
        target_tid: 8,
      },
      2,
      undefined,
      { base: 1 },
    );
    expect(result.itemEnrichments.get(firstKey)?.targetTid).toBe(7);
    expect(result.itemEnrichments.get(secondKey)?.targetTid).toBe(8);
  });

  it("rejects enrichment for an unknown item", () => {
    expect(() =>
      reduceMessage(
        makeState(),
        {
          type: "cydo/item_enriched",
          item_id: "unknown",
          target_tid: 7,
        },
        1,
        undefined,
        { base: 0 },
      ),
    ).toThrow(/Missing item unknown for history base/);
  });

  it("rejects enrichment for a non-tool item", () => {
    const s = reduceMessage(
      makeState(),
      {
        type: "item/started",
        item_type: "thinking",
        item_id: "thought",
      },
      0,
    );
    expect(() =>
      reduceMessage(
        s,
        {
          type: "cydo/item_enriched",
          item_id: "thought",
          target_tid: 7,
        },
        1,
        undefined,
        { base: 0 },
      ),
    ).toThrow(/Missing item thought for history base/);
  });

  it("rejects an empty enrichment for a known tool", () => {
    const s = startAnswer(makeState(), "answer");
    expect(() =>
      reduceMessage(
        s,
        { type: "cydo/item_enriched", item_id: "answer" },
        1,
        undefined,
        { base: 0 },
      ),
    ).toThrow(/Empty enrichment for item answer/);
  });

  it("rejects a second target for the same tool call", () => {
    const s = reduceMessage(
      startAnswer(makeState(), "answer"),
      {
        type: "cydo/item_enriched",
        item_id: "answer",
        target_tid: 7,
      },
      1,
      undefined,
      { base: 0 },
    );
    expect(() =>
      reduceMessage(
        s,
        {
          type: "cydo/item_enriched",
          item_id: "answer",
          target_tid: 8,
        },
        2,
        undefined,
        { base: 0 },
      ),
    ).toThrow(/Duplicate target task enrichment for item answer/);
  });
});

describe("spawned child enrichment", () => {
  function startTask(s: TaskState, itemId: string, seq = 0) {
    return reduceMessage(
      s,
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: itemId,
        name: "Task",
        tool_server: "cydo",
      },
      seq,
    );
  }

  function recordChild(
    s: TaskState,
    itemId: string,
    specIndex: number,
    childTid: number,
    base = 0,
  ) {
    return reduceMessage(
      s,
      {
        type: "cydo/item_enriched",
        item_id: itemId,
        spawned_child: { spec_index: specIndex, child_tid: childTid },
      },
      base + 1,
      undefined,
      { base },
    );
  }

  it("replaces a Task's waiting snapshot while preserving its spawned child links", () => {
    const started = recordChild(startTask(makeState(), "task"), "task", 0, 3);
    const first = {
      type: "cydo/item_enriched" as const,
      item_id: "task",
      waiting: {
        batches: [{ batch_id: 3, running: [3, 4], finished: 0 }],
        questions: [],
        queued_events: 0,
      },
    };
    const update = {
      ...first,
      waiting: {
        ...first.waiting,
        batches: [{ batch_id: 3, running: [4], finished: 1 }],
      },
    };
    const itemKey = started.itemIdMap.get("task")!;
    const waiting = reduceMessage(started, first, 2, undefined, { base: 0 });
    expect(waiting.itemEnrichments.get(itemKey)?.waiting).toEqual(
      first.waiting,
    );
    const updated = reduceMessage(waiting, update, 3, undefined, { base: 0 });
    expect(updated.itemEnrichments.get(itemKey)).toEqual({
      spawnedTids: new Map([[0, 3]]),
      waiting: update.waiting,
    });
    expect(updated.messages.at(-1)?.rawSource).toEqual([
      expect.objectContaining({ type: "item/started", item_id: "task" }),
      {
        type: "cydo/item_enriched",
        item_id: "task",
        spawned_child: { spec_index: 0, child_tid: 3 },
      },
      first,
      update,
    ]);
  });

  it("attributes interleaved children to parallel Task calls by item id", () => {
    const started = startTask(startTask(makeState(), "first"), "second", 1);
    const secondChild = recordChild(started, "second", 0, 20, 1);
    expect(
      secondChild.itemEnrichments.get(secondChild.itemIdMap.get("first")!),
    ).toBeUndefined();
    expect(
      secondChild.itemEnrichments.get(secondChild.itemIdMap.get("second")!)
        ?.spawnedTids,
    ).toEqual(new Map([[0, 20]]));

    const firstChild = recordChild(secondChild, "first", 0, 10);
    const bothChildren = recordChild(firstChild, "second", 1, 21, 1);

    expect(
      bothChildren.itemEnrichments.get(bothChildren.itemIdMap.get("first")!)
        ?.spawnedTids,
    ).toEqual(new Map([[0, 10]]));
    expect(
      bothChildren.itemEnrichments.get(bothChildren.itemIdMap.get("second")!)
        ?.spawnedTids,
    ).toEqual(
      new Map([
        [0, 20],
        [1, 21],
      ]),
    );
    expect(
      firstChild.itemEnrichments.get(firstChild.itemIdMap.get("second")!)
        ?.spawnedTids,
    ).toEqual(new Map([[0, 20]]));
  });

  it("rejects a second child for the same spec in one Task call", () => {
    const s = recordChild(startTask(makeState(), "task"), "task", 0, 42);
    expect(() => recordChild(s, "task", 0, 43)).toThrow(
      /Duplicate spawned child enrichment for item task at spec index 0/,
    );
  });

  it("retains child links when replay reaches the Task result", () => {
    const completed = reduceMessage(
      startTask(makeState(), "task"),
      {
        type: "item/completed",
        item_id: "task",
        is_error: false,
      },
      1,
      undefined,
      { base: 0 },
    );
    const enriched = recordChild(completed, "task", 0, 77);
    const withResult = reduceMessage(
      enriched,
      {
        type: "item/result",
        item_id: "task",
        content: [],
        is_error: false,
      },
      2,
      undefined,
      { base: 0 },
    );

    expect(
      withResult.itemEnrichments.get(withResult.itemIdMap.get("task")!)
        ?.spawnedTids,
    ).toEqual(new Map([[0, 77]]));
  });
});

it("keeps interleaved root output in the root assistant message", () => {
  let s = reduceMessage(makeState(), {
    type: "item/started",
    item_type: "tool_use",
    item_id: "agent-call",
    name: "Agent",
  });
  s = reduceMessage(s, {
    type: "item/started",
    item_type: "text",
    item_id: "child-text",
    parent_tool_use_id: "agent-call",
    text: "Child output",
  });
  s = reduceMessage(s, {
    type: "item/started",
    item_type: "text",
    item_id: "root-text",
    text: "Root output",
  });

  expect(
    s.messages.map((message) => ({
      parentToolUseId: message.parentToolUseId,
      items: message.blockIds?.map((id) => s.blocks.get(id)!.itemId),
    })),
  ).toEqual([
    { parentToolUseId: undefined, items: ["agent-call", "root-text"] },
    { parentToolUseId: "agent-call", items: ["child-text"] },
  ]);
});

it("closes only the assistant row in the stop's parent scope", () => {
  let s = reduceMessage(makeState(), {
    type: "item/started",
    item_type: "tool_use",
    item_id: "launcher",
  });
  for (const parent of ["launcher", "another-launcher"]) {
    s = reduceMessage(s, {
      type: "item/started",
      item_type: "text",
      item_id: parent + "-text",
      parent_tool_use_id: parent,
    });
  }
  s = reduceMessage(s, { type: "turn/stop", parent_tool_use_id: "" });
  expect(s.messages.map((message) => message.streaming)).toEqual([
    false,
    true,
    true,
  ]);
  s = reduceMessage(s, { type: "turn/stop", parent_tool_use_id: "launcher" });
  expect(s.messages.map((message) => message.streaming)).toEqual([
    false,
    false,
    true,
  ]);
  expect(s.streamingMessageCount).toBe(1);
});

it("leaves a child-only stream open at a result until its scoped stop", () => {
  const started = reduceMessage(makeState(), {
    type: "item/started",
    item_type: "text",
    item_id: "child-text",
    parent_tool_use_id: "agent-call",
    text: "Partial output",
  });
  const child = started.messages[0]!;
  const interrupted = reduceMessage(started, {
    type: "turn/result",
    subtype: "error_during_execution",
    is_error: true,
    num_turns: 1,
    duration_ms: 1,
    total_cost_usd: 0,
    usage: { input_tokens: 1, output_tokens: 1 },
  });

  expect(interrupted.streamingMessageCount).toBe(1);
  expect(interrupted.messages[0]?.streaming).toBe(true);
  expect(interrupted.blocks.get(child.blockIds![0]!)?.completed).toBe(false);

  const stopped = reduceMessage(interrupted, {
    type: "turn/stop",
    parent_tool_use_id: "agent-call",
  });
  expect(stopped.streamingMessageCount).toBe(0);
  expect(stopped.messages[0]?.streaming).toBe(false);
  expect(stopped.blocks.get(child.blockIds![0]!)?.completed).toBe(true);
});

describe("parent-scoped streaming rows", () => {
  const child = {
    type: "item/started",
    item_type: "text",
    item_id: "child",
    parent_tool_use_id: "launcher",
  } as const;
  const root = {
    type: "item/started",
    item_type: "tool_use",
    item_id: "launcher",
  } as const;
  const rootResult = {
    type: "turn/result",
    subtype: "success",
    is_error: false,
    num_turns: 1,
    duration_ms: 1,
    total_cost_usd: 0,
    usage: { input_tokens: 1, output_tokens: 1 },
  } as const;

  function bothOpen() {
    return reduceMessage(reduceMessage(makeState(), root), child);
  }

  it("completes the root row and its blocks at a root result only", () => {
    const state = reduceMessage(bothOpen(), rootResult);
    expect(state.streamingMessageCount).toBe(1);
    expect(state.messages[0]?.streaming).toBe(false);
    expect(state.messages[1]?.streaming).toBe(true);
    expect(state.blocks.get(state.itemIdMap.get("launcher")!)?.completed).toBe(
      true,
    );
    expect(state.blocks.get(state.itemIdMap.get("child")!)?.completed).toBe(
      false,
    );
    const stopped = reduceMessage(state, {
      type: "turn/stop",
      parent_tool_use_id: child.parent_tool_use_id,
    });
    expect(stopped.streamingMessageCount).toBe(0);
  });

  const diagnostic = {
    type: "cydo/task_diagnostic",
    severity: "warning",
    subject: "Notice",
    body: "Notice text",
  } as const;
  it.each([
    diagnostic,
    { ...diagnostic, type: "agent/notice" },
    { type: "agent/unrecognized", reason: "Unknown event" },
    { type: "turn/retracted", uuids: ["unrelated"], notice: diagnostic },
  ] satisfies Parameters<typeof reduceMessage>[1][])(
    "puts $type in the root scope, with a standalone row when root is closed",
    (event) => {
      const open = bothOpen();
      const onlyChild = reduceMessage(open, { type: "turn/stop" });
      const attached = reduceMessage(open, event, 42);
      expect(attached.messages).toHaveLength(2);
      expect(attached.messages[0]?.blockIds).toHaveLength(2);
      expect(attached.messages[1]).toEqual(open.messages[1]);
      const standalone = reduceMessage(onlyChild, event, 42);
      expect(standalone.messages).toHaveLength(3);
      expect(standalone.messages[1]).toEqual(onlyChild.messages[1]);
      expect(standalone.messages[2]?.parentToolUseId).toBeUndefined();
      expect(standalone.messages[2]?.seq).toBe(42);
    },
  );

  it("sets metadata on the root row without touching the newer nested row", () => {
    const before = bothOpen();
    const after = reduceMessage(before, {
      type: "turn/delta",
      model: "root-model",
      uuid: "root-uuid",
    });
    expect(after.messages[0]).toMatchObject({
      model: "root-model",
      uuid: "root-uuid",
    });
    expect(after.messages[1]).toEqual(before.messages[1]);
  });

  it("puts user echoes before the streaming row in their own scope", () => {
    const showUser = (
      state: TaskState,
      uuid: string,
      parent_tool_use_id?: string,
    ) =>
      reduceMessage(state, {
        type: "item/started",
        item_type: "user_message",
        item_id: uuid,
        uuid,
        parent_tool_use_id,
        content: [{ type: "text", text: uuid }],
      });

    let state = showUser(bothOpen(), "root-user");
    state = showUser(state, "child-user", child.parent_tool_use_id);
    state = showUser(state, "other-user", "another-launcher");
    expect(state.messages.map((row) => row.uuid ?? row.type)).toEqual([
      "root-user",
      "assistant",
      "child-user",
      "assistant",
      "other-user",
    ]);
  });

  it("merges stderr across a nested row with no intervening root row", () => {
    let state = reduceMessage(makeState(), root);
    state = reduceMessage(state, { type: "process/stderr", text: "first" });
    state = reduceMessage(state, child);
    state = reduceMessage(state, { type: "process/stderr", text: "second" });
    expect(state.messages).toHaveLength(3);
    expect(state.messages[1]?.content).toEqual([
      { type: "text", text: "first\nsecond" },
    ]);
  });
  it("separates stderr across a stored nested frame", () => {
    let state = reduceMessage(makeState(), root, 0);
    state = reduceMessage(state, { type: "process/stderr", text: "first" }, 1);
    state = reduceMessage(state, child, 2);
    state = reduceMessage(state, { type: "process/stderr", text: "second" }, 3);
    expect(
      state.messages
        .filter((row) => row.subtype === "stderr")
        .map((row) => row.seq),
    ).toEqual([1, 3]);
  });
});

describe("task state reducer", () => {
  function startedRow(state: TaskState) {
    return state.messages.find(
      (m) => m.subtype === "task_lifecycle" && m.taskState !== undefined,
    );
  }

  const start = {
    type: "task/started",
    task_id: "task-1",
    run_id: "run-1",
    tool_use_id: "toolu_1",
    is_backgrounded: true,
  } as const;
  const completed = {
    type: "task/notification",
    task_id: start.task_id,
    run_id: start.run_id,
    tool_use_id: start.tool_use_id,
    status: "completed",
    summary: "Agent finished",
  } as const;
  const backgrounded = {
    type: "task/updated",
    task_id: start.task_id,
    run_id: start.run_id,
    is_backgrounded: true,
  } as const;

  function issueTool() {
    return reduceMessage(
      makeState(),
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: start.tool_use_id,
        name: "Agent",
      },
      0,
    );
  }

  function toolBlock(s: TaskState) {
    return [...s.blocks.values()].find((b) => b.itemId === start.tool_use_id);
  }

  it.each([true, false])(
    "keeps terminal state and source with a matched tool: %s",
    (matched) => {
      const began = { ...start, is_backgrounded: false };
      const runningUpdate = { ...backgrounded, status: "running" };
      const runningNotification = { ...completed, status: "running" };
      const events = [
        began,
        completed,
        began,
        runningUpdate,
        runningNotification,
      ];
      const s = events.reduce(
        (state, event, i) => {
          if (!matched && i === 2) return state;
          const refs =
            event.type === "task/notification"
              ? { base: matched ? null : 10, launcherBase: matched ? 0 : null }
              : { base: matched ? 0 : i === 0 ? null : 10 };
          return reduceMessage(state, event, i + 10, undefined, refs);
        },
        matched ? issueTool() : makeState(),
      );
      if (matched) {
        expect(toolBlock(s)?.nativeTask).toMatchObject({
          status: "completed",
          foreground: true,
        });
        expect(s.messages).toHaveLength(1);
        expect(s.messages[0]?.rawSource).toEqual(
          expect.arrayContaining(events),
        );
        expect(s.messages[0]?.seq).toEqual(
          expect.arrayContaining([10, 11, 12, 13, 14]),
        );
      } else {
        expect(s.messages).toHaveLength(2);
        expect(startedRow(s)).toMatchObject({
          taskState: { status: "completed" },
          rawSource: [began, runningUpdate, runningNotification],
          seq: [10, 13, 14],
        });
        expect(s.messages[1]?.rawSource).toEqual(completed);
      }
    },
  );

  it("retains a delayed earlier run on its launcher when the wire stamps it", () => {
    const restarted = { ...start, run_id: "run-2" };
    const late = { ...backgrounded, status: "running" };
    const terminal = { ...completed, run_id: "run-2" };
    const launcherEvents = [start, completed, restarted, start, late];
    const stamp = fixtureEventStream("claude");
    stamp(
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: start.tool_use_id,
        name: "Agent",
      },
      0,
    );
    const s = launcherEvents.reduce(
      (state, event, i) => reduceMessage(state, ...stamp(event, i + 10)),
      issueTool(),
    );
    expect(toolBlock(s)?.nativeTask).toMatchObject({
      status: "running",
      runId: "run-2",
    });
    expect(s.messages).toHaveLength(1);
    expect(s.messages[0]?.rawSource).toEqual(
      expect.arrayContaining(launcherEvents),
    );
    expect(s.messages[0]?.seq).toEqual(
      expect.arrayContaining([10, 11, 12, 13, 14]),
    );

    // ReferenceIndex follows the delayed start's owner stamp, so the
    // current run's terminal arrives without a launcher base.
    const notification = stamp(terminal, 15);
    expect(notification[3]).toMatchObject({ base: null, launcherBase: null });
    const final = reduceMessage(s, ...notification);
    expect(toolBlock(final)?.nativeTask).toEqual(toolBlock(s)?.nativeTask);
    expect(final.messages).toHaveLength(2);
    expect(final.messages[1]?.rawSource).toEqual(terminal);
  });

  const resumed = { ...start, run_id: "run-2" };
  const standaloneResume = { ...resumed, tool_use_id: "unmatched-tool" };
  const resumedUpdate = {
    type: "task/updated",
    task_id: resumed.task_id,
    run_id: resumed.run_id,
    status: "completed",
  } as const;

  function delayedLauncherStart(earlierStarts: (typeof standaloneResume)[]) {
    const stamp = fixtureEventStream("claude");
    const state = [
      ...earlierStarts,
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: start.tool_use_id,
        name: "Agent",
      } as const,
      start,
      completed,
      resumed,
      start,
    ].reduce<TaskState>(
      (state, event) => reduceMessage(state, ...stamp(event)),
      makeState(),
    );
    expect(toolBlock(state)?.nativeTask).toMatchObject({
      runId: resumed.run_id,
      status: "running",
    });
    return { state, update: stamp(resumedUpdate) };
  }

  it("ignores an update stamped with a null base after a delayed launcher start", () => {
    const { state, update } = delayedLauncherStart([]);
    expect(update[3]).toMatchObject({ base: null });

    const final = reduceMessage(state, ...update);
    expect(final.messages).toEqual(state.messages);
    expect(toolBlock(final)?.nativeTask).toEqual(toolBlock(state)?.nativeTask);
  });

  it("routes an update to its earlier standalone start after a delayed launcher start", () => {
    const { state, update } = delayedLauncherStart([standaloneResume]);
    expect(update[3]).toMatchObject({ base: 0 });

    const final = reduceMessage(state, ...update);
    expect(final.messages).toHaveLength(2);
    expect(startedRow(final)).toMatchObject({
      taskState: { status: "completed" },
      rawSource: [standaloneResume, resumedUpdate],
      seq: [0, update[1]],
    });
    expect(final.messages[1]).toEqual(state.messages[1]);
    expect(toolBlock(final)?.nativeTask).toEqual(toolBlock(state)?.nativeTask);
  });

  it("keeps a terminal notification and later start without a shared base", () => {
    let s = reduceMessage(makeState(), completed, 1, undefined, {
      base: null,
      launcherBase: null,
    });
    s = reduceMessage(s, start, 2, undefined, { base: null });
    expect(s.messages).toHaveLength(2);
    expect(s.messages[0]).toMatchObject({ rawSource: completed, seq: 1 });
    expect(s.messages[1]).toMatchObject({ rawSource: start, seq: 2 });
  });

  it("tracks a background launch and completion on its tool call", () => {
    let s = reduceMessage(
      issueTool(),
      {
        type: "item/completed",
        item_id: start.tool_use_id,
      },
      1,
      undefined,
      { base: 0 },
    );
    expect(toolBlock(s)).toBeDefined();
    expect(toolBlock(s)?.nativeTask).toBeUndefined();
    s = reduceMessage(s, start, 2, undefined, { base: 0 });
    s = reduceMessage(
      s,
      {
        type: "item/result",
        item_id: start.tool_use_id,
        content: "Agent launched",
      },
      3,
      undefined,
      { base: 0 },
    );
    expect(toolBlock(s)?.result?.content).toBe("Agent launched");
    expect(toolBlock(s)?.nativeTask?.status).toBe("running");

    s = reduceMessage(s, completed, 4, undefined, {
      base: null,
      launcherBase: 0,
    });
    expect(toolBlock(s)?.nativeTask).toMatchObject({
      status: "completed",
      summary: "Agent finished",
    });
    expect(s.messages.map((m) => m.type)).toEqual(["assistant"]);
    expect(s.messages[0]?.rawSource).toEqual(
      expect.arrayContaining([start, completed]),
    );
    expect(s.messages[0]?.seq).toEqual(expect.arrayContaining([2, 4]));
  });

  it("tracks a foreground tool call through backgrounding and completion", () => {
    let s = reduceMessage(
      issueTool(),
      { ...start, is_backgrounded: false },
      1,
      undefined,
      { base: 0 },
    );
    expect(toolBlock(s)?.nativeTask?.foreground).toBe(true);

    s = reduceMessage(s, backgrounded, 2, undefined, { base: 0 });
    expect(toolBlock(s)?.nativeTask).toMatchObject({
      foreground: false,
      status: "running",
    });

    s = reduceMessage(s, completed, 3, undefined, {
      base: null,
      launcherBase: 0,
    });
    expect(toolBlock(s)?.nativeTask).toMatchObject({
      foreground: false,
      status: "completed",
    });
  });

  it("keeps the same state when a backgrounding update has no matching tool block", () => {
    const s = reduceMessage(makeState(), start, 1, undefined, { base: null });
    expect(startedRow(s)?.taskState).toEqual({ status: "running" });

    expect(reduceMessage(s, backgrounded, 2, undefined, { base: 1 })).toBe(s);
  });

  it("returns a completed agent to running when it resumes under a new run ID", () => {
    let s = reduceMessage(
      issueTool(),
      {
        type: "item/completed",
        item_id: start.tool_use_id,
      },
      1,
      undefined,
      { base: 0 },
    );
    s = reduceMessage(s, start, 2, undefined, { base: 0 });
    s = reduceMessage(
      s,
      {
        type: "item/result",
        item_id: start.tool_use_id,
        content: "Agent launched",
      },
      3,
      undefined,
      { base: 0 },
    );
    s = reduceMessage(s, completed, 4, undefined, {
      base: null,
      launcherBase: 0,
    });
    s = reduceMessage(s, { ...start, run_id: "run-2" }, 5, undefined, {
      base: 0,
    });
    expect(toolBlock(s)?.nativeTask).toEqual({
      taskId: start.task_id,
      runId: "run-2",
      status: "running",
      foreground: false,
    });

    s = reduceMessage(
      s,
      {
        type: "task/updated",
        task_id: start.task_id,
        run_id: "run-2",
        status: "completed",
      },
      6,
      undefined,
      { base: 0 },
    );
    expect(toolBlock(s)?.nativeTask?.status).toBe("completed");
    s = reduceMessage(
      s,
      {
        ...completed,
        run_id: "run-2",
        summary: "Resumed agent finished",
      },
      7,
      undefined,
      { base: null, launcherBase: 0 },
    );
    expect(toolBlock(s)?.nativeTask?.summary).toBe("Resumed agent finished");
    expect(s.messages.map((m) => m.type)).toEqual(["assistant"]);
  });

  it("retains successive standalone task updates and their source", () => {
    const began = { ...start, task_type: "local_bash" };
    const killed = {
      type: "task/updated",
      task_id: start.task_id,
      run_id: start.run_id,
      status: "killed",
    } as const;
    const errored = {
      type: "task/updated",
      task_id: start.task_id,
      run_id: start.run_id,
      error: "exit 137",
    } as const;

    let s = reduceMessage(makeState(), began, 1, undefined, { base: null });
    expect(startedRow(s)?.taskState).toEqual({ status: "running" });
    s = reduceMessage(s, killed, 2, undefined, { base: 1 });
    expect(startedRow(s)?.taskState).toEqual({ status: "killed" });
    expect(
      reduceMessage(s, { ...errored, run_id: "another-run" }, 3, undefined, {
        base: null,
      }),
    ).toBe(s);
    s = reduceMessage(s, errored, 4, undefined, { base: 1 });
    expect(s.messages).toHaveLength(1);
    expect(startedRow(s)).toMatchObject({
      taskState: { status: "killed", error: "exit 137" },
      rawSource: [began, killed, errored],
      seq: [1, 2, 4],
    });

    s = reduceMessage(s, completed, 5, undefined, {
      base: 1,
      launcherBase: null,
    });
    expect(s.messages).toHaveLength(2);
    expect(startedRow(s)).toMatchObject({
      taskState: { status: "completed", error: "exit 137" },
      rawSource: [began, killed, errored],
      seq: [1, 2, 4],
    });
    expect(s.messages[1]).toMatchObject({ rawSource: completed, seq: 5 });
  });

  it.each([0, 1])(
    "checks a notification's standalone base before prioritizing the launcher at cut %i",
    (historyWindowStart) => {
      const state =
        historyWindowStart === 0
          ? reduceMessage(issueTool(), start, 1, undefined, { base: 0 })
          : { ...makeState(), historyWindowStart };
      expect(() => {
        reduceMessage(state, completed, 3, undefined, {
          base: 2,
          launcherBase: 0,
        });
      }).toThrow(`Missing standalone start for run ${start.task_id}`);
    },
  );

  it("keeps lifecycle rows when the launching tool call is absent", () => {
    let s: TaskState = reduceMessage(makeState(), start, 1, undefined, {
      base: null,
    });
    const updatedExtras = { updatedDetail: "update-only" };
    const notificationExtras = { notificationDetail: "notification-only" };
    s = reduceMessage(
      s,
      {
        type: "task/updated",
        task_id: start.task_id,
        run_id: start.run_id,
        extras: updatedExtras,
      },
      2,
      undefined,
      { base: 1 },
    );
    s = reduceMessage(
      s,
      { ...completed, status: "failed", extras: notificationExtras },
      3,
      undefined,
      { base: 1, launcherBase: null },
    );
    expect(startedRow(s)?.taskState).toMatchObject({ status: "failed" });
    expect(s.messages).toMatchObject([
      {
        subtype: "task_lifecycle",
        rawSource: [start, { type: "task/updated", extras: updatedExtras }],
        extraFields: updatedExtras,
      },
      {
        subtype: "task_lifecycle",
        content: [{ type: "text", text: "Task failed: Agent finished" }],
        extraFields: notificationExtras,
      },
    ]);
    expect(s.messages.map((row) => row.extraFields)).toEqual([
      updatedExtras,
      notificationExtras,
    ]);
  });
});

describe("item denial reducer", () => {
  function toolBlock(s: TaskState) {
    return [...s.blocks.values()].find((b) => b.itemId === "toolu_1");
  }

  it("records who refused a tool call, and why", () => {
    const started = reduceMessage(
      makeState(),
      asEvent({
        type: "item/started",
        item_id: "toolu_1",
        item_type: "tool_use",
        name: "Bash",
        input: { command: "rm -rf build" },
      }),
      1,
    );
    const denied = reduceMessage(
      started,
      asEvent({ type: "item/denied", item_id: "toolu_1", by: "settingsRule" }),
      2,
      undefined,
      { base: 1 },
    );
    expect(toolBlock(denied)?.denial).toEqual({
      by: "settingsRule",
      reason: undefined,
    });

    const classified = reduceMessage(
      started,
      asEvent({
        type: "item/denied",
        item_id: "toolu_1",
        by: "classifier",
        reason: "risky",
      }),
      2,
      undefined,
      { base: 1 },
    );
    expect(toolBlock(classified)?.denial).toEqual({
      by: "classifier",
      reason: "risky",
    });
  });
});

describe("narration reducer", () => {
  function thinkingBlock(s: TaskState, itemId: string) {
    return [...s.blocks.values()].find((b) => b.itemId === itemId);
  }

  it("marks only thinking items completed as narration", () => {
    let s: TaskState = makeState();
    for (const [seq, itemId] of [
      [1, "narration-1"],
      [2, "reasoning-1"],
    ] as const) {
      s = reduceMessage(
        s,
        asEvent({
          type: "item/started",
          item_id: itemId,
          item_type: "thinking",
        }),
        seq,
      );
    }
    s = reduceMessage(
      s,
      asEvent({
        type: "item/completed",
        item_id: "narration-1",
        is_narration: true,
      }),
      3,
      undefined,
      { base: 1 },
    );
    s = reduceMessage(
      s,
      asEvent({ type: "item/completed", item_id: "reasoning-1" }),
      4,
      undefined,
      { base: 2 },
    );

    expect(thinkingBlock(s, "narration-1")?.narration).toBe(true);
    expect(thinkingBlock(s, "reasoning-1")?.narration).toBeUndefined();
  });
});

describe("turn retraction reducer", () => {
  it("marks the withdrawn response and shows the agent's notice", () => {
    let s: TaskState = reduceMessage(
      makeState(),
      asEvent({
        type: "item/started",
        item_id: "text-1",
        item_type: "text",
        text: "A partial answer",
      }),
      1,
    );
    s = reduceMessage(s, asEvent({ type: "turn/delta", uuid: "u-text" }), 2);
    s = reduceMessage(s, asEvent({ type: "turn/stop" }), 3);
    const notice = {
      type: "cydo/task_diagnostic" as const,
      severity: "warning" as const,
      subject: "Model refused; switched",
      body: "Using the fallback model",
    };

    s = reduceMessage(
      s,
      asEvent({ type: "turn/retracted", uuids: ["u-text"], notice }),
      4,
    );

    expect(s.messages[0]).toMatchObject({ type: "assistant", retracted: true });
    expect(s.messages[1]).toMatchObject({
      type: "diagnostic",
      diagnostic: { severity: "warning", subject: "Model refused; switched" },
    });
    const owners = s.messages.filter(({ seq }) =>
      Array.isArray(seq) ? seq.includes(4) : seq === 4,
    );
    expect(owners).toEqual([s.messages[1]]);
  });

  it("leaves responses it does not name alone", () => {
    let s: TaskState = reduceMessage(
      makeState(),
      asEvent({
        type: "item/started",
        item_id: "text-1",
        item_type: "text",
        text: "Kept",
      }),
      1,
    );
    s = reduceMessage(s, asEvent({ type: "turn/delta", uuid: "u-kept" }), 2);
    s = reduceMessage(s, asEvent({ type: "turn/stop" }), 3);
    s = reduceMessage(
      s,
      asEvent({
        type: "turn/retracted",
        uuids: ["u-other"],
        notice: {
          type: "cydo/task_diagnostic",
          severity: "warning",
          subject: "Model refused; switched",
          body: "",
        },
      }),
      4,
    );
    expect(s.messages[0]!.retracted).toBeUndefined();
  });
});

describe("Claude image companion replay", () => {
  const readA = asEvent({
    type: "item/started",
    item_type: "tool_use",
    item_id: "read-a",
    name: "Read",
  });
  const readB = { ...readA, item_id: "read-b" };
  const resultA = asEvent({
    type: "item/result",
    item_id: "read-a",
    content: [{ type: "text", text: "image result" }],
  });
  const companion = asEvent({
    type: "item/started",
    item_type: "user_message",
    item_id: "cc-user-msg",
    uuid: "image-companion",
    is_meta: true,
    content: [{ type: "text", text: "[Image: original 2400x2400]" }],
  });
  const stop = asEvent({
    type: "turn/stop",
    uuid: "X",
    history_boundary: { kind: "agent_turn", anchor: "X" },
  });

  it("keeps two reads in one reply above their interleaved companion", () => {
    const events = [
      readA,
      asEvent({ type: "item/completed", item_id: "read-a" }),
      resultA,
      companion,
      readB,
      asEvent({ type: "item/completed", item_id: "read-b" }),
      stop,
    ];
    const landed = events.reduce<TaskState>(
      (state, event, index) =>
        reduceMessage(
          state,
          event,
          index + 1,
          undefined,
          index === 1 || index === 2
            ? { base: 1 }
            : index === 5
              ? { base: 5 }
              : undefined,
        ),
      makeState(),
    );
    expect(landed.messages.map((message) => message.type)).toEqual([
      "assistant",
      "user",
    ]);
    expect(landed.messages[0]).toMatchObject({
      streaming: false,
      uuid: "X",
      blockIds: ["read-a", "read-b"].map((id) => landed.itemIdMap.get(id)),
    });
    expect(landed.messages[1]).toMatchObject({
      isMeta: true,
      uuid: "image-companion",
    });
    const raw = landed.messages[0]?.rawSource as Array<{ type: string }>;
    expect(raw.filter((event) => event.type === "turn/stop")).toEqual([stop]);
  });

  it("keeps a trailing companion before the next prompt or refusal notice", () => {
    const prompt = asEvent({
      type: "item/started",
      item_type: "user_message",
      item_id: "cc-user-msg",
      uuid: "next-prompt",
    });
    const refusal = asEvent({
      type: "turn/retracted",
      uuids: ["other-message"],
      notice: {
        type: "cydo/task_diagnostic",
        severity: "warning",
        subject: "Model refused; switched",
        body: "Using fallback",
      },
    });
    for (const ending of [prompt, refusal]) {
      const events = [readA, companion, stop, ending];
      const landed = events.reduce<TaskState>(
        (state, event, index) => reduceMessage(state, event, index + 1),
        makeState(),
      );
      expect(landed.messages.map((message) => message.type)).toEqual([
        "assistant",
        "user",
        ending === prompt ? "user" : "diagnostic",
      ]);
      expect(landed.messages[0]).toMatchObject({ streaming: false });
      expect(landed.messages[1]).toMatchObject({ uuid: "image-companion" });
    }
  });
});

describe("item/abandoned reducer", () => {
  function startText(state: TaskState, item_id: string, seq = 0) {
    return reduceMessage(
      state,
      asEvent({ type: "item/started", item_type: "text", item_id }),
      seq,
    );
  }

  function abandon(state: TaskState, item_id: string, base = 0) {
    return reduceMessage(
      state,
      asEvent({ type: "item/abandoned", item_id }),
      base + 1,
      undefined,
      { base },
    );
  }

  it("removes the discarded text block and keeps the thinking block", () => {
    const thinking = reduceMessage(
      makeState(),
      asEvent({
        type: "item/started",
        item_type: "thinking",
        item_id: "thinking",
      }),
      0,
    );
    const streamed = startText(thinking, "text", 1);
    const thinkingKey = streamed.itemIdMap.get("thinking")!;
    const textKey = streamed.itemIdMap.get("text")!;

    const next = abandon(streamed, "text", 1);

    expect(next.messages).toHaveLength(1);
    expect(next.messages[0]?.blockIds).toEqual([thinkingKey]);
    expect(next.blocks.get(thinkingKey)?.type).toBe("thinking");
    expect(next.blocks.has(textKey)).toBe(false);
    expect(next.itemIdMap.has("text")).toBe(false);
  });

  it("removes an emptied message and preserves the previous turn through the stop", () => {
    const completed = reduceMessage(
      startText(makeState(), "earlier"),
      asEvent({ type: "turn/stop", uuid: "earlier-turn", api_block_count: 1 }),
    );
    const streamed = startText(completed, "discarded", 2);
    expect(streamed.messages).toHaveLength(2);

    const next = abandon(streamed, "discarded", 2);
    expect(next.messages).toEqual(completed.messages);

    const stopped = reduceMessage(
      next,
      asEvent({
        type: "turn/stop",
        uuid: "discarded-turn",
        api_block_count: 0,
      }),
    );
    expect(stopped.messages).toEqual(completed.messages);
    expect(stopped.blocks).toEqual(completed.blocks);
  });

  const nestedStart = (item_id: string): AgnosticEvent => ({
    type: "item/started",
    item_type: "text",
    item_id,
    parent_tool_use_id: "T",
  });
  const prefix: AgnosticEvent[] = [
    { type: "item/started", item_type: "tool_use", item_id: "T" },
    { type: "turn/stop", uuid: "root" },
    nestedStart("first"),
    {
      type: "item/started",
      item_type: "user_message",
      item_id: "u",
      uuid: "u",
      content: [{ type: "text", text: "Prompt" }],
    },
  ];

  it.each([
    { variant: "V2: a second nested block", item: "second", base: 4 },
    { variant: "R2: a repeated nested start", item: "first", base: 2 },
  ])(
    "rejects nested abandonment in full replay ($variant)",
    ({ item, base }) => {
      const events: AgnosticEvent[] = [...prefix, nestedStart(item)];
      const operations = events.map(
        (event, seq): HistoryOperation => ({
          kind: "event",
          event,
          seq,
          ts: seq,
          refs: seq === 3 ? { base: null } : undefined,
        }),
      );
      expect(() => replayHistory(makeState(), operations, 0)).not.toThrow();
      const abandonment: HistoryOperation = {
        kind: "event",
        event: { type: "item/abandoned", item_id: item },
        seq: operations.length,
        ts: operations.length,
        refs: { base },
      };
      expect(() =>
        replayHistory(makeState(), [...operations, abandonment], 0),
      ).toThrow(`Nested item abandonment for ${item}`);
    },
  );

  it("throws for an unknown item ID", () => {
    expect(() => abandon(makeState(), "unknown")).toThrow(
      /Missing item unknown for history base/,
    );
  });
});

describe("live Claude merged sends", () => {
  // Translated stdout user frames and the merge notification from the session
  // row in 330-interrupt-2-False-human.
  const member = "00000000-0000-4000-8000-000000000001";
  const canonical = "00000000-0000-4000-8000-000000000002";
  const echo = (uuid: string, text: string) => ({
    type: "item/started" as const,
    item_type: "user_message",
    item_id: "cc-user-msg",
    is_replay: true,
    uuid,
    browser_nonce: uuid,
    content: [{ type: "text" as const, text }],
  });
  const memberEcho = echo(member, "reply with text 1");
  const replayEcho = echo(canonical, "reply with text 1\nreply with text 2");
  const canonicalEcho = { ...replayEcho, is_steering: true };
  const merge = {
    type: "user_message/merged" as const,
    uuid: canonical,
    merged_uuids: [member],
  };

  it("rejects a merge with no canonical row in full history", () => {
    expect(() =>
      reduceMessage(makeState(), merge, 1, undefined, { base: null }),
    ).toThrow("Null history base on user_message/merged");
  });

  it("removes a stored member and keeps a local draft when the canonical row is before the cut", () => {
    const start = 10;
    const window = applyTaskControl(
      enqueueHistoryRequest({ ...makeState(), driver: "claude" }, "replace"),
      {
        type: "task_history_start",
        tid: 1,
        total: 2,
        window_start: start,
        history_length: start + 2,
        user_before_window: true,
      },
    );
    const withUnrelated = reduceMessage(
      window,
      echo("unrelated", "keep me"),
      start,
    );
    const withEcho = reduceMessage(withUnrelated, memberEcho, start + 1);
    const loaded = applyTaskControl(withEcho, {
      type: "task_history_end",
      tid: 1,
    });
    expect(loaded.messages.map((row) => row.nativeId)).toEqual([
      "unrelated",
      member,
    ]);
    const optimisticNonce = "optimistic-member";
    const withPending = insertOptimisticUserInput(loaded, {
      id: optimisticNonce,
      nonce: optimisticNonce,
      content: [{ type: "text", text: "pending member" }],
    });
    const optimistic = withPending.messages.at(-1);
    const merged = reduceMessage(
      withPending,
      { ...merge, merged_uuids: [member, optimisticNonce] },
      start + 2,
      undefined,
      { base: start - 1 },
    );
    expect(merged.messages).toEqual([...withUnrelated.messages, optimistic]);
  });

  it("keeps an echo whose inherited merge alias is named by a later merge", () => {
    let state = reduceMessage(makeState(), memberEcho, 1);
    state = reduceMessage(state, canonicalEcho, 2);
    state = reduceMessage(state, merge, 3, undefined, { base: 2 });
    state = reduceMessage(state, replayEcho, 4, undefined, { base: 2 });
    const later = "later-canonical";
    state = reduceMessage(state, echo(later, "later batch"), 5);
    state = reduceMessage(state, { ...merge, uuid: later }, 6, undefined, {
      base: 5,
    });

    expect(state.messages).toMatchObject([
      { nativeId: canonical, originSeq: 4, mergedUuids: [member] },
      { nativeId: later, originSeq: 5, mergedUuids: [member] },
    ]);
  });

  const context = {
    type: "agent/context",
    uuid: "00000000-0000-4000-8000-000000000003",
    category: "total_tokens_reminder",
    kind: "model_context",
    model_text: ["<system-reminder>15000000 tokens left</system-reminder>"],
    owner: { kind: "message", id: canonical },
  } satisfies AgentContextEvent;

  it.each([
    { order: "after", historyWindowStart: 0 },
    { order: "before", historyWindowStart: 0 },
    { order: "before", historyWindowStart: 4 },
  ])(
    "shows canonical context $order the merge at cut $historyWindowStart",
    ({ order, historyWindowStart }) => {
      let state: TaskState = {
        ...makeState(),
        driver: "claude",
        historyWindowStart,
      };
      state = reduceMessage(state, memberEcho, 4);
      state = reduceMessage(state, canonicalEcho, 5);
      const events = order === "before" ? [context, merge] : [merge, context];
      for (const [index, event] of events.entries())
        state = reduceMessage(state, event, 6 + index, undefined, { base: 5 });

      expect(state.messages).toEqual([
        expect.objectContaining({
          type: "user",
          nativeId: canonical,
          originSeq: 5,
          content: canonicalEcho.content,
          mergedUuids: [member],
          rawSource: [canonicalEcho, context],
          seq: [5, order === "before" ? 6 : 7],
          contextRecords: [context],
        }),
      ]);
    },
  );

  it("suppresses a marked late merge member in full and bounded replay", () => {
    const full = reduceStoredMessage(
      reduceStoredMessage(makeState(), canonicalEcho, 1, undefined, {
        base: null,
      }),
      merge,
      2,
      undefined,
      { base: 1 },
    );
    const window = { ...makeState(), historyWindowStart: 3 };
    for (const state of [full, window]) {
      expect(
        reduceStoredMessage(state, memberEcho, 3, undefined, {
          base: 1,
          mergeBase: 2,
        }),
      ).toBe(state);
    }
  });

  it.each([0, 3])(
    "separates stderr across a suppressed member at cut %i",
    (cut) => {
      let state: TaskState = { ...makeState(), historyWindowStart: cut };
      if (cut === 0) {
        state = reduceStoredMessage(state, canonicalEcho, 1, undefined, {
          base: null,
        });
        state = reduceStoredMessage(state, merge, 2, undefined, { base: 1 });
      }
      state = reduceStoredMessage(
        state,
        { type: "process/stderr", text: "before" },
        3,
      );
      state = reduceStoredMessage(state, memberEcho, 4, undefined, {
        base: 1,
        mergeBase: 2,
      });
      state = reduceStoredMessage(
        state,
        { type: "process/stderr", text: "after" },
        5,
      );
      expect(
        state.messages
          .filter((row) => row.subtype === "stderr")
          .map((row) => row.content),
      ).toEqual([
        [{ type: "text", text: "before" }],
        [{ type: "text", text: "after" }],
      ]);
      expect(
        state.messages
          .filter((row) => row.type === "user")
          .map((row) => row.uuid),
      ).toEqual(cut === 0 ? [canonical] : []);
    },
  );

  it.each([{ parent_tool_use_id: "delegate" }, { is_sidechain: true }])(
    "rejects a mark on a non-root member echo %j",
    (scope) => {
      let state = reduceStoredMessage(
        makeState(),
        canonicalEcho,
        0,
        undefined,
        { base: null },
      );
      state = reduceStoredMessage(state, merge, 1, undefined, { base: 0 });
      const incoming = { ...memberEcho, ...scope };
      expect(
        reduceStoredMessage(state, incoming, 2, undefined, { base: null })
          .messages,
      ).toHaveLength(2);
      expect(() =>
        reduceStoredMessage(state, incoming, 2, undefined, {
          base: 0,
          mergeBase: 1,
        }),
      ).toThrow(/Marked member echo must be a root user/);
    },
  );

  it("rejects a sidechain echo claiming an existing root canonical", () => {
    let state = reduceStoredMessage(makeState(), canonicalEcho, 0, undefined, {
      base: null,
    });
    state = reduceStoredMessage(state, merge, 1, undefined, { base: 0 });
    const incoming = {
      ...memberEcho,
      is_sidechain: true,
      native_submission_uuid: canonical,
    };
    for (const base of [null, 0])
      expect(() =>
        reduceStoredMessage(state, incoming, 2, undefined, { base }),
      ).toThrow(/Sidechain echo claims a root submission/);
  });

  it.each(["wrong type", "missing origin"])(
    "rejects a marked late merge member with an in-window base of %s",
    (target) => {
      const initial = makeState();
      const state =
        target === "wrong type"
          ? reduceStoredMessage(
              initial,
              { type: "item/started", item_type: "text", item_id: "answer" },
              0,
            )
          : initial;
      expect(() => {
        reduceStoredMessage(state, memberEcho, 2, undefined, {
          base: 0,
          mergeBase: 1,
        });
      }).toThrow(/base 0.*canonical user message for member echo/i);
    },
  );

  it("rejects a user echo when its inside base has no row", () => {
    const state = reduceStoredMessage(makeState(), memberEcho, 1, undefined, {
      base: null,
    });
    expect(() =>
      reduceStoredMessage(state, memberEcho, 3, undefined, { base: 2 }),
    ).toThrow(/base 2.*user message for echo/i);
  });
});

describe("Claude merge ordering with other pending sends", () => {
  const a = "00000000-0000-4000-8000-000000000001";
  const b = "00000000-0000-4000-8000-000000000002";
  const c = "00000000-0000-4000-8000-000000000003";
  const cancelled = "00000000-0000-4000-8000-000000000004";
  const steering = "00000000-0000-4000-8000-000000000005";
  const text = (value: string) => [{ type: "text" as const, text: value }];
  const echo = (
    uuid: string,
    value: string,
    correlated = true,
    isSteering = false,
  ) =>
    ({
      type: "item/started",
      item_type: "user_message",
      item_id: "cc-user-msg",
      is_replay: true,
      is_steering: isSteering,
      uuid,
      browser_nonce: correlated ? uuid : undefined,
      content: text(value),
    }) satisfies ItemStartedEvent;
  const pending = (uuid: string, harness = false) => ({
    id: uuid,
    type: "user" as const,
    content: text(uuid),
    nonce: harness ? undefined : uuid,
    nativeSubmissionUuid: harness ? uuid : undefined,
    pending: true,
    isProvisional: true,
    ackState: 3 as const,
    seq: [a, b, c, cancelled, steering].indexOf(uuid),
    originSeq: [a, b, c, cancelled, steering].indexOf(uuid),
    userOrigin: "receipt" as const,
    userEntity: [a, b, c, cancelled, steering].indexOf(uuid),
  });
  const merge = {
    type: "user_message/merged",
    uuid: c,
    merged_uuids: [a, b],
  } satisfies AgnosticEvent;
  it("retains one canonical browser bubble for either member order with cancellation and steering", () => {
    for (const members of [
      [a, b],
      [b, a],
    ]) {
      const events = [
        ...members.map((uuid) =>
          echo(uuid, uuid === a ? "a" : "b", true, true),
        ),
        echo(c, "a\nb\nc", true, true),
        merge,
      ];
      let state: TaskState = {
        ...makeState(),
        driver: "claude",
        messages: [a, b, c, cancelled, steering].map((uuid) => pending(uuid)),
      };
      state = reduceMessage(
        state,
        asEvent({
          type: "user_message/consumed",
          consumed_as: "cancelled",
          uuid: cancelled,
          correlation_id: cancelled,
        }),
        5,
        undefined,
        { base: 3 },
      );
      state = reduceMessage(
        state,
        echo(steering, "steering", true, true),
        6,
        undefined,
        { base: 4 },
      );
      for (const [seq, event] of events.entries()) {
        state = reduceMessage(state, event, seq + 7, undefined, {
          base: event === merge ? 9 : [a, b, c].indexOf(event.uuid),
        });
      }
      expect(state.messages.map((m) => m.uuid).sort()).toEqual([c, steering]);
      const replay = reduceMessage(
        reduceMessage(makeState(), echo(c, "a\nb\nc"), 0),
        merge,
        1,
        undefined,
        { base: 0 },
      );
      expect(replay.messages[0]?.isSteering).toBeUndefined();
      expect(state.messages.find((m) => m.uuid === steering)?.isSteering).toBe(
        true,
      );
      expect(state.messages.find((m) => m.uuid === c)).toMatchObject({
        content: text("a\nb\nc"),
        mergedUuids: [a, b],
        isSteering: replay.messages[0]?.isSteering,
      });
    }
  });

  it("keeps an unrelated harness bubble ahead of the stored merge batch", () => {
    const init: TaskState = {
      ...makeState(),
      driver: "claude",
      messages: [
        pending(steering, true),
        pending(a, true),
        pending(b, true),
        pending(c, true),
      ],
    };
    const state = [
      echo(a, "a", false),
      echo(b, "b", false),
      echo(c, "a\nb\nc", false),
      merge,
    ].reduce<TaskState>(
      (current, event, seq) =>
        reduceMessage(current, event, seq + 5, undefined, {
          base: event === merge ? 7 : seq,
        }),
      init,
    );
    expect(state.messages).toEqual([
      expect.objectContaining({
        nativeSubmissionUuid: steering,
        pending: true,
      }),
      expect.objectContaining({
        uuid: c,
        content: text("a\nb\nc"),
        mergedUuids: [a, b],
      }),
    ]);
  });

  it("does not consume an earlier undelivered browser draft with the same text as a harness merge", () => {
    const mergedText = "a\nb\nc";
    const init = insertOptimisticUserInput(
      {
        ...makeState(),
        driver: "claude",
        messages: [pending(a, true), pending(b, true), pending(c, true)],
      },
      { id: steering, nonce: steering, content: text(mergedText) },
      0,
    );
    const browserDraft = init.messages[0];
    const state = [
      echo(a, "a", false),
      echo(b, "b", false),
      echo(c, mergedText, false),
      merge,
    ].reduce<TaskState>(
      (current, event, seq) =>
        reduceMessage(current, event, seq + 5, undefined, {
          base: event === merge ? 7 : seq,
        }),
      init,
    );
    expect(state.messages).toEqual([
      browserDraft,
      expect.objectContaining({
        uuid: c,
        content: text(mergedText),
        mergedUuids: [a, b],
      }),
    ]);
  });
});

describe("agent context ownership", () => {
  const user = {
    type: "item/started",
    item_type: "user_message",
    item_id: "user",
    uuid: "user",
    content: [{ type: "text", text: "Hello" }],
  } satisfies AgnosticEvent;
  const reply = {
    type: "item/started",
    item_type: "text",
    item_id: "reply",
    text: "Hi",
  } satisfies AgnosticEvent;

  // Selected rows from the 49885 compact-manual capture (Claude 2.1.330).
  const boundary = {
    type: "session/compacted",
    uuid: "6bba4846-a14c-4df9-bc55-ccabfb88fabf",
    compact_metadata: { trigger: "manual", pre_tokens: 15 },
  } satisfies AgnosticEvent;
  const stdout = {
    type: "agent/command_output",
    uuid: "795af0ed-6de6-4a64-a46d-b1c785197c2c",
    text: "Compacted ",
  } satisfies AgnosticEvent;
  const setup = {
    type: "agent/context",
    uuid: "7373e85f-d12e-4f91-9559-f87ccd511cb6",
    category: "hook_additional_context",
    kind: "model_context",
    model_text: [
      "<system-reminder>\nSessionStart hook additional context: PROBE_START\n</system-reminder>",
    ],
    owner: { kind: "message", id: stdout.uuid },
    setup_anchor: boundary.uuid,
  } satisfies AgentContextEvent;
  const prompt = {
    ...user,
    uuid: "00000000-0000-0000-0000-000000000003",
    content: [{ type: "text", text: 'reply with "AFTER_COMPACT"' }],
  } satisfies AgnosticEvent;
  const reminder = {
    type: "agent/context",
    uuid: "5fab2848-13a9-4b43-a40a-0b044d3d3dca",
    category: "total_tokens_reminder",
    kind: "model_context",
    model_text: [
      "<system-reminder>\n<total_tokens>15000000 tokens left</total_tokens>\n</system-reminder>",
    ],
    owner: { kind: "message", id: prompt.uuid },
  } satisfies AgentContextEvent;

  function replay(
    events: readonly AgnosticEvent[],
    start = 0,
    assistantOrigin?: number,
  ) {
    return events.slice(start).reduce(
      (state, event, index) => {
        const seq = start + index;
        if (event.type !== "agent/context")
          return reduceMessage(state, event, seq);
        const origin = (id: string, kind: "tool" | "message") => {
          for (let base = seq - 1; base >= 0; base--) {
            const prior = events[base]!;
            const matches =
              kind === "tool"
                ? prior.type === "item/started" && prior.item_id === id
                : prior.type !== "agent/context" &&
                  "uuid" in prior &&
                  prior.uuid === id;
            if (matches)
              return prior.type === "turn/stop"
                ? (assistantOrigin ?? null)
                : base;
          }
          return null;
        };
        return reduceMessage(state, event, seq, undefined, {
          base: origin(event.owner.id, event.owner.kind),
          anchorBase: event.setup_anchor
            ? origin(event.setup_anchor, "message")
            : undefined,
        });
      },
      { ...makeTaskState(1), historyWindowStart: start },
    );
  }

  const stop = {
    type: "turn/stop",
    uuid: "assistant",
  } satisfies AgnosticEvent;
  const notice = {
    type: "agent/notice",
    uuid: "notice",
    severity: "info",
    subject: "Claude",
    body: "Informational notice",
  } satisfies AgnosticEvent;

  const tool = {
    type: "item/started",
    item_type: "tool_use",
    item_id: "read",
    name: "Read",
  } satisfies AgnosticEvent;
  const toolRecord = {
    ...reminder,
    uuid: "tool-context",
    owner: { kind: "tool", id: tool.item_id },
  } satisfies AgentContextEvent;

  it.each([
    { target: "user echo", events: [prompt], id: prompt.uuid },
    {
      target: "assistant row",
      events: [reply, stop],
      id: stop.uuid,
      assistantOrigin: 0,
    },
    { target: "standalone notice", events: [notice], id: notice.uuid },
    { target: "folded notice", events: [reply, notice, stop], id: notice.uuid },
    { target: "compact boundary", events: [boundary], id: boundary.uuid },
    { target: "command output", events: [stdout], id: stdout.uuid },
    { target: "tool call", events: [tool, stop], id: tool.item_id },
  ])(
    "routes $target context in full replay and drops it past its owner",
    ({ events, id, assistantOrigin }) => {
      const record = {
        ...reminder,
        owner: { kind: id === tool.item_id ? "tool" : "message", id },
      } satisfies AgentContextEvent;
      const history = [...events, user, record];
      const full = replay(history, 0, assistantOrigin);
      expect(full.messages[0]).toMatchObject({
        rawSource: [...events, record],
        seq: [...events.map((_, index) => index), events.length + 1],
      });
      if (record.owner.kind === "tool") {
        expect(full.blocks.get(full.itemIdMap.get(id)!)).toMatchObject({
          type: "tool_use",
          contextRecords: [record],
        });
        expect(full.messages[0]?.contextRecords).toBeUndefined();
      } else {
        expect(full.messages[0]?.contextRecords).toEqual([record]);
      }
      expect(replay(history, events.length, assistantOrigin).messages).toEqual(
        replay([...events, user], events.length).messages,
      );
      expect(() => replay([user, record])).toThrow(
        "Null history base on agent/context",
      );
    },
  );

  it("attaches context to the native echo that replaces a provisional user message", () => {
    const placeholder = {
      id: "queued-user",
      type: "user" as const,
      content: prompt.content,
      expectedNativeUuid: prompt.uuid,
      isProvisional: true,
      pending: true,
    };
    const initial = {
      ...makeTaskState(1),
      messages: [
        {
          ...placeholder,
          userOrigin: "start" as const,
          userEntity: 0,
          originSeq: 0,
          seq: 0,
        },
      ],
    };
    expect(() =>
      reduceMessage(initial, reminder, 1, undefined, { base: 0 }),
    ).toThrow(`Missing context target message:${prompt.uuid}`);

    const echo = { ...prompt, is_replay: true };
    const nextReminder = { ...reminder, uuid: "next-reminder" };
    const withContext = reduceMessage(
      reduceMessage(initial, echo, 1, undefined, { base: 0 }),
      reminder,
      2,
      undefined,
      { base: 1 },
    );
    const state = reduceMessage(withContext, nextReminder, 3, undefined, {
      base: 1,
    });
    expect(state.messages).toEqual([
      expect.objectContaining({
        nativeId: prompt.uuid,
        rawSource: [echo, reminder, nextReminder],
        originSeq: 1,
        seq: [1, 2, 3],
        contextRecords: [reminder, nextReminder],
      }),
    ]);
    expect(state.messages[0]?.isProvisional).toBeUndefined();
  });

  it("keeps context for a folded notice and its assistant in stream order", () => {
    const noticeRecord = {
      ...reminder,
      owner: { kind: "message", id: notice.uuid },
    } satisfies AgentContextEvent;
    const assistantRecord = {
      ...reminder,
      uuid: "assistant-record",
      owner: { kind: "message", id: stop.uuid },
    } satisfies AgentContextEvent;
    const state = replay(
      [user, reply, notice, stop, assistantRecord, noticeRecord],
      0,
      1,
    );
    expect(state.messages[1]).toMatchObject({
      nativeId: stop.uuid,
      rawSource: [reply, notice, stop, assistantRecord, noticeRecord],
      seq: [1, 2, 3, 4, 5],
      contextRecords: [assistantRecord, noticeRecord],
    });
  });

  it("puts tool context on the tool block and in its assistant message's source", () => {
    const record = toolRecord;
    const before = replay([user, tool]);
    const after = reduceMessage(before, record, 2, undefined, { base: 1 });
    expect(after.messages[0]).toBe(before.messages[0]);
    expect(after.messages[1]?.rawSource).toEqual([tool, record]);
    expect(after.messages[1]?.contextRecords).toBeUndefined();
    expect(after.blocks.get(after.messages[1]!.blockIds![0]!)).toMatchObject({
      type: "tool_use",
      contextRecords: [record],
    });
  });

  it("rejects a text block as a tool owner even with a matching setup anchor", () => {
    const anchor = { ...boundary, uuid: reply.item_id };
    const record = {
      ...toolRecord,
      owner: { kind: "tool", id: reply.item_id },
      setup_anchor: anchor.uuid,
    } satisfies AgentContextEvent;
    expect(() => replay([anchor, reply, record])).toThrow(
      `Missing item ${reply.item_id} for history base 1`,
    );
  });

  it.each([
    {
      ...reminder,
      kind: "bookkeeping",
      model_text: undefined,
      setup_anchor: prompt.uuid,
    },
    { ...reminder, category: "queued_command" },
  ] satisfies AgentContextEvent[])(
    "keeps $kind $category in source without displaying it",
    (record) => {
      const [message] = replay([prompt, record]).messages;
      expect(message?.rawSource).toEqual([prompt, record]);
      expect(message?.contextRecords).toBeUndefined();
      expect(message?.setupContext).toBeUndefined();

      const toolOwned = { ...record, owner: toolRecord.owner };
      const state = replay([prompt, tool, toolOwned]);
      expect(state.messages[1]?.rawSource).toEqual([tool, toolOwned]);
      expect(state.messages[1]?.contextRecords).toBeUndefined();
      expect(state.messages[0]?.setupContext).toBeUndefined();
      expect(
        state.blocks.get(state.itemIdMap.get(tool.item_id)!),
      ).not.toHaveProperty("contextRecords");
    },
  );

  it("attaches raw source and setup to a shared owner and anchor", () => {
    const record = {
      ...setup,
      owner: { kind: "message", id: boundary.uuid },
    } satisfies AgentContextEvent;
    expect(replay([boundary, record]).messages).toEqual([
      expect.objectContaining({
        type: "compact_boundary",
        nativeId: boundary.uuid,
        rawSource: [boundary, record],
        seq: [0, 1],
        setupContext: [record],
      }),
    ]);
  });

  it.each(["codex", "copilot"] as const)(
    "preserves the %s compact banner without a UUID",
    (driver) => {
      const event = {
        type: "session/compacted",
        compact_metadata: boundary.compact_metadata,
      } satisfies AgnosticEvent;
      const after = reduceMessage({ ...makeTaskState(1), driver }, event, 0);
      expect(after.messages).toEqual([
        expect.objectContaining({
          type: "compact_boundary",
          content: [],
          compactMetadata: { trigger: "manual", preTokens: 15 },
          rawSource: event,
          seq: 0,
        }),
      ]);
      expect(after.messages[0]?.nativeId).toBeUndefined();
      expect(after.messages[0]?.setupContext).toBeUndefined();
    },
  );

  const summary = {
    ...user,
    uuid: "8741fd6c-a8cb-4126-b067-6d8231274d7c",
    isCompactSummary: true,
    content: [{ type: "text", text: "Summary of the previous conversation" }],
  } satisfies AgnosticEvent;
  const capturedLog = [
    boundary,
    summary,
    stdout,
    setup,
    prompt,
    reminder,
    tool,
    toolRecord,
  ];

  it("retains compact command source when the window starts at the compact summary", () => {
    const state = replay(capturedLog, 1);
    expect(state.messages).toMatchObject([
      { isCompactSummary: true, rawSource: summary, seq: 1 },
      { rawSource: [stdout, setup], seq: [2, 3] },
      { rawSource: [prompt, reminder], seq: [4, 5] },
      { rawSource: [tool, toolRecord], seq: [6, 7] },
    ]);
    expect(
      state.messages.every((message) => message.setupContext === undefined),
    ).toBe(true);
  });

  it("retains compact setup and command source when a window starts before the compaction", () => {
    const state = replay([tool, stop, user, ...capturedLog], 2);
    const anchor = state.messages.find(
      (message) => message.nativeId === boundary.uuid,
    );
    const owner = state.messages.find(
      (message) => message.nativeId === stdout.uuid,
    );
    expect(anchor).toMatchObject({
      rawSource: boundary,
      seq: 3,
      setupContext: [setup],
    });
    expect(owner).toMatchObject({ rawSource: [stdout, setup], seq: [5, 6] });
    expect(owner?.contextRecords).toBeUndefined();
  });

  it("resolves a setup anchor after its source has accumulated context", () => {
    const boundaryRecord = {
      ...reminder,
      uuid: "boundary-context",
      owner: { kind: "message", id: boundary.uuid },
    } satisfies AgentContextEvent;
    const state = replay([boundary, boundaryRecord, stdout, setup]);
    expect(state.messages[0]).toMatchObject({
      originSeq: 0,
      seq: [0, 1],
      contextRecords: [boundaryRecord],
      setupContext: [setup],
    });
  });

  it("omits compact setup when the window starts at the next prompt", () => {
    const state = replay(capturedLog, 4);
    expect(state.messages).toMatchObject([
      { rawSource: [prompt, reminder], seq: [4, 5] },
      { rawSource: [tool, toolRecord], seq: [6, 7] },
    ]);
    expect(state.messages[0]?.setupContext).toBeUndefined();
  });

  it("keeps setup display when a replay window retains the anchor but omits the owner", () => {
    const record = { ...reminder, setup_anchor: boundary.uuid };
    const history = [prompt, user, boundary, record];
    expect(replay(history, 1).messages).toEqual([
      expect.objectContaining({ rawSource: user, seq: 1 }),
      expect.objectContaining({
        rawSource: boundary,
        seq: 2,
        setupContext: [record],
      }),
    ]);
    expect(() => replay([user, boundary, record])).toThrow(
      "Null history base on agent/context",
    );
  });

  it.each([
    {
      target: "command output",
      events: [boundary, summary, setup],
      field: "base",
    },
    {
      target: "setup anchor",
      events: [summary, stdout, setup],
      field: "anchor_base",
    },
  ])(
    "rejects a missing compact $target in full replay",
    ({ events, field }) => {
      expect(() => replay(events)).toThrow(
        `Null history ${field} on agent/context`,
      );
    },
  );

  it("preserves messages and blocks outside the source and context fields", () => {
    const shape = (state: ReturnType<typeof replay>) => ({
      messages: state.messages.map(
        ({
          rawSource,
          seq,
          originSeq,
          userEntity,
          contextRecords,
          setupContext,
          ...message
        }) => message,
      ),
      blocks: [...state.blocks].map(([key, block]) => {
        if (block.type !== "tool_use") return [key, block];
        const { contextRecords, originSeq, ...rest } = block;
        return [key, rest];
      }),
    });
    const withContext = replay(capturedLog);
    expect(withContext.messages[0]?.setupContext).toEqual([setup]);
    expect(
      withContext.blocks.get(withContext.itemIdMap.get(tool.item_id)!),
    ).toMatchObject({
      type: "tool_use",
      contextRecords: [toolRecord],
    });
    expect(shape(withContext)).toEqual(
      shape(
        replay(capturedLog.filter((event) => event.type !== "agent/context")),
      ),
    );
  });

  it("reconstructs compact and post-compact context in full replay", () => {
    const state = replay(capturedLog);
    expect(state.blocks.get(state.itemIdMap.get(tool.item_id)!)).toMatchObject({
      type: "tool_use",
      contextRecords: [toolRecord],
    });
    expect(state.messages).toMatchObject([
      { rawSource: boundary, seq: 0, setupContext: [setup] },
      { isCompactSummary: true, rawSource: summary, seq: 1 },
      { rawSource: [stdout, setup], seq: [2, 3] },
      {
        rawSource: [prompt, reminder],
        seq: [4, 5],
        contextRecords: [reminder],
      },
      { rawSource: [tool, toolRecord], seq: [6, 7] },
    ]);
  });
});
