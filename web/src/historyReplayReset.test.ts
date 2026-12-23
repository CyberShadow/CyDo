import { replay, type HistoryOperation } from "./historyWindowTestHelpers";
import { reduceMessage } from "./sessionReducer";
import { fixtureEventStream } from "./testing/isolatedEventFixtures";
import {
  reduceTaskEvent,
  applyTaskControl,
  reduceUnconfirmedUserMessage,
} from "./taskFrames";
import { recordStoredSubmission } from "./storedSubmissions";
import { describe, expect, it } from "vitest";
import type { ItemStartedEvent } from "./protocol";
import {
  beginTaskHistoryReplay,
  reconcileInputDraft,
  resetTaskForReload,
  resetTaskForHistoryReplay,
  snapshotUserDrafts,
} from "./historyReplayReset";
import { makeTaskState, type DisplayMessage, type TaskState } from "./types";

it("gives a replacement message a new ID when reload reuses its sequence", () => {
  function history(text: string): HistoryOperation[] {
    return [
      {
        kind: "event",
        seq: 1,
        ts: 1,
        refs: { rowBase: 1 },
        event: { type: "item/started", item_type: "text", item_id: text, text },
      },
    ];
  }

  const before = replay(makeTaskState(1), history("Original reply"), 0);
  const reloading = resetTaskForReload(before, undefined);
  const after = replay(reloading, history("Replacement reply"), 0);

  expect(reloading.messageIdEpoch).toBe(before.messageIdEpoch + 1);
  expect(after.messages).toHaveLength(1);
  expect(after.messages[0]!.seq).toEqual(before.messages[0]!.seq);
  expect(after.messages[0]!.id).not.toBe(before.messages[0]!.id);
});

function asEvent(event: object): Parameters<typeof reduceMessage>[1] {
  return event as Parameters<typeof reduceMessage>[1];
}

function makeRichState(): TaskState {
  const task: TaskState = {
    ...makeTaskState(
      7,
      true,
      true,
      "Replay task",
      true,
      "local",
      "/tmp/project",
      3,
      "subtask",
      "waiting",
      true,
      false,
      true,
      true,
      "implement",
      true,
      1000,
      2000,
      "work-codex",
      "agentic",
      true,
      true,
      "codex",
    ),
    uuid: "task-uuid-7",
    sessionStatus: "compacting",
    turnWorking: true,
    model: "codex-mini-latest",
    sessionInfo: {
      version: "1.0.0",
      sessionId: "sid-7",
      cwd: "/tmp/project",
      tools: [],
      permission_mode: "default",
    },
    totalCost: 1.25,
    msgIdCounter: 4,
    messages: [
      {
        id: "user-1",
        type: "user",
        content: [{ type: "text", text: "hello" }],
      },
      {
        id: "sys-1",
        type: "system",
        subtype: "task_lifecycle",
        content: [{ type: "text", text: "Task completed" }],
      },
      {
        id: "pending-2",
        type: "user",
        content: [{ type: "text", text: "backend acked pending" }],
        ackState: 3,
        nonce: "nonce-2",
        pending: true,
      },
    ],
    historyTotal: 9,
    historyReceived: 5,
    historyRequests: ["replace", "replace"],
    preReloadDrafts: [{ text: "draft A", identities: [] }],
    recoveredDrafts: [{ seq: 1, text: "draft B" }],
    recoveredDraftSeq: 1,
    error: "stderr line",
    undoPending: {
      anchor: "u-1",
      kind: "history_entries",
      scope: "preview-scope",
      messagesRemoved: 1,
      canRevertFiles: true,
      retainsPrompt: false,
      fileChanges: {
        files: ["/tmp/project/a.txt"],
        failedBackup: 0,
        insertions: 1,
        deletions: 0,
      },
    },
    undoResult: { output: "undo-ok" },
    serverDraft: "server draft",
    pendingAskUser: {
      toolUseId: "ask-1",
      questions: [],
      draft: { answers: [], comment: "" },
    },
    pendingPermission: {
      allowForSession: false,
      denyReason: true,
      draft: { reasonOpen: false, reason: "" },
      toolUseId: "perm-1",
      toolName: "Read",
      input: { file_path: "/tmp/project/a.txt" },
    },
  };
  return task;
}

describe("history replay reset", () => {
  it("reconstructs in-turn diagnostic placement exactly during replay", () => {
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
    const initial = makeTaskState(1, true, true);
    const stamp = fixtureEventStream("claude");
    const frames = events.map((event) => stamp(asEvent(event)));
    const apply = (state: TaskState, frame: (typeof frames)[number]) =>
      reduceMessage(state, ...frame);
    const live = frames.reduce(apply, initial);
    const replayed = frames.reduce(
      apply,
      resetTaskForHistoryReplay(live, frames.length),
    );

    const shape = (state: typeof live) => ({
      messages: state.messages.map((message) => ({
        type: message.type,
        streaming: message.streaming,
        nextCreationOrder: message.nextCreationOrder,
        blocks: (message.blockIds ?? []).map((id) => {
          const block = state.blocks.get(id)!;
          return {
            type: block.type,
            text: block.text,
            ...(block.type === "diagnostic"
              ? { severity: block.severity, subject: block.subject }
              : {}),
            completed: block.completed,
            creationOrder: block.creationOrder,
          };
        }),
      })),
    });

    expect(shape(replayed)).toEqual(shape(live));
    expect(replayed.messages[0]).toMatchObject({
      type: "assistant",
      streaming: false,
      nextCreationOrder: 3,
    });
    expect(replayed.messages[0]?.blockIds).toHaveLength(3);
  });

  it("replays a diagnostic once and recovers acknowledged input", () => {
    const before = reduceMessage(
      {
        ...makeTaskState(1, true, true),
        driver: "claude",
      },
      asEvent({
        type: "cydo/task_diagnostic",
        severity: "error",
        subject: "Failed to load session history",
        body: "The session is unavailable.",
      }),
      undefined,
      undefined,
      { rowBase: null },
    );
    const pending: DisplayMessage = {
      id: "agent-acked",
      type: "user",
      content: [{ type: "text", text: "agent-accepted input" }],
      ackState: 2,
      nonce: "accepted-nonce",
      pending: true,
    };
    const reloading = applyTaskControl(
      { ...before, messages: [...before.messages, pending] },
      { type: "task_reload", tid: 1, reason: "history_unavailable" },
    );
    expect(reloading.messages).toEqual([]);
    const request = {
      ...reloading,
      historyRequests: ["replace" as const],
    };
    const start = {
      type: "task_history_start" as const,
      outline: [],
      tid: 1,
      total: 1,
      window_start: 0,
      history_length: 1,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    };
    const reset = applyTaskControl(request, start);
    expect(reset.messages).toEqual([]);
    const replayed = applyTaskControl(
      reduceTaskEvent(
        reset,
        {
          type: "cydo/task_diagnostic",
          severity: "error",
          subject: "Failed to load session history",
          body: "The session is unavailable.",
        },
        undefined,
        undefined,
        { rowBase: null },
      ),
      { type: "task_history_end", tid: 1 },
    );

    expect(
      replayed.messages.filter((message) => message.type === "diagnostic"),
    ).toHaveLength(1);
    expect(
      replayed.messages.find((message) => message.type === "diagnostic"),
    ).not.toHaveProperty("nonce");
    expect(
      replayed.messages.find((message) => message.type === "diagnostic"),
    ).toMatchObject({
      diagnostic: {
        severity: "error",
        subject: "Failed to load session history",
      },
    });
    expect(replayed.recoveredDrafts.map(({ text }) => text)).toEqual([
      "agent-accepted input",
    ]);
  });

  describe("Pi draft recovery", () => {
    const delivered: ItemStartedEvent = {
      type: "item/started",
      item_type: "user_message",
      item_id: "delivered",
      content: [{ type: "text", text: "delivered prompt" }],
    };
    const undeliveredText = "undelivered steer";

    function liveTask(): TaskState {
      const task: TaskState = {
        ...makeTaskState(1, true, true),
        driver: "pi",
        historyLoaded: true,
        messages: [
          {
            id: "local-1",
            originSeq: 0,
            storedUser: true,
            type: "user",
            content: [{ type: "text", text: "delivered prompt" }],
            nonce: "c1",
            correlationId: "c1",
            ackState: 2,
            pending: true,
            isProvisional: true,
          },
          {
            id: "local-2",
            originSeq: 1,
            storedUser: true,
            type: "user",
            content: [{ type: "text", text: undeliveredText }],
            nonce: "c2",
            correlationId: "c2",
            ackState: 2,
            pending: true,
            isProvisional: true,
          },
        ],
      };
      const echoed = reduceTaskEvent(
        task,
        {
          ...delivered,
          browser_nonce: "c1",
          correlation_id: "c1",
        },
        2,
        undefined,
        { base: 0 },
      );
      expect(echoed.messages).toHaveLength(2);
      const settled = echoed.messages.find(
        (message) => message.id === "local-1",
      );
      expect(settled?.correlationId).toBe("c1");
      expect(settled?.ackState).toBeUndefined();
      return echoed;
    }

    function reload(task: TaskState): TaskState {
      const reloading = applyTaskControl(task, {
        type: "task_reload",
        tid: 1,
        reason: "exit",
      });
      const start = applyTaskControl(
        { ...reloading, historyRequests: ["replace"] },
        {
          type: "task_history_start",
          outline: [],
          tid: 1,
          total: 1,
          window_start: 0,
          history_length: 1,
          user_before_window: false,
          epoch: "test-epoch",
          generation: 1,
        },
      );
      return applyTaskControl(
        reduceTaskEvent(
          start,
          {
            ...delivered,
            is_replay: true,
          },
          0,
          undefined,
          { base: null },
        ),
        { type: "task_history_end", tid: 1 },
      );
    }

    it("restores only the acknowledged steer missing from the journal", () => {
      const loaded = reload(liveTask());
      expect(loaded.historyLoaded).toBe(true);
      expect(loaded.messages).toMatchObject([{ content: delivered.content }]);
      expect(loaded.recoveredDrafts.map(({ text }) => text)).toEqual([
        undeliveredText,
      ]);
    });

    it("excludes a cancelled steer from the reload draft", () => {
      const cancelled = reduceTaskEvent(
        liveTask(),
        {
          type: "user_message/consumed",
          consumed_as: "cancelled",
          uuid: "c2",
          correlation_id: "c2",
        },
        3,
        undefined,
        { base: 1 },
      );
      expect(reload(cancelled).recoveredDrafts).toEqual([]);
    });
  });

  describe("Claude draft recovery", () => {
    const user = (id: string, text: string): DisplayMessage => ({
      id,
      type: "user",
      content: [{ type: "text", text }],
    });

    function replayDrafts(
      live: DisplayMessage[],
      replayed: DisplayMessage[],
    ): string | undefined {
      const before: TaskState = {
        ...makeTaskState(1, true, true),
        driver: "claude",
        messages: live.map((message) => ({ ...message, pending: true })),
      };
      return reconcileInputDraft({
        ...before,
        messages: replayed,
        preReloadDrafts: snapshotUserDrafts(before),
      });
    }

    it("matches a harness draft by its native submission UUID", () => {
      const pending = {
        ...user("provisional", "harness input"),
        nativeSubmissionUuid: "harness-send",
      };
      const replayed = {
        ...user("harness-send", "edited harness input"),
        uuid: "harness-send",
      };
      expect(replayDrafts([pending], [replayed])).toBeUndefined();
    });

    it("matches a replayed steering bubble by its native submission UUID", () => {
      const live = {
        ...user("steer-send", "steering input"),
        uuid: "steer-send",
      };
      const replayed = {
        ...user("enqueue-1", "edited steering input"),
        isSteering: true,
        nativeSubmissionUuid: "steer-send",
      };
      expect(replayDrafts([live], [replayed])).toBeUndefined();
    });

    it("restores an undelivered draft when replay contains the same text", () => {
      const text = "repeated input";
      const live = { ...user("pending", text), nonce: "undelivered-send" };
      const replayed = { ...user("prior-send", text), uuid: "prior-send" };
      expect(replayDrafts([live], [replayed])).toBe(text);
    });

    it("carries a UUID-less Claude echo through another reload", () => {
      const before = { ...makeTaskState(1), driver: "claude" };
      const events = [
        {
          type: "item/started",
          item_id: "queue",
          item_type: "user_message",
          uuid: "enqueue-1",
          pending: true,
          content: user("queue", "legacy prompt").content,
        },
        {
          type: "user_message/consumed",
          uuid: "enqueue-1",
          consumed_as: "turn_start",
          native_uuid: "enqueue-1",
        },
        {
          type: "item/started",
          item_id: "echo",
          item_type: "user_message",
          native_submission_uuid: "enqueue-1",
          content: user("echo", "legacy prompt").content,
        },
      ].map(asEvent);
      const replay = (state: TaskState) =>
        events.reduce(
          (current, event, seq) =>
            reduceMessage(
              current,
              event,
              seq,
              undefined,
              seq === 0 ? undefined : { base: 0 },
            ),
          state,
        );
      const first = replay(before);
      expect(first.messages).toHaveLength(1);
      expect(first.messages[0]).toMatchObject({
        nativeSubmissionUuid: "enqueue-1",
      });
      expect(first.messages[0]?.uuid).toBeUndefined();
      const reloaded = replay(
        resetTaskForReload(first, snapshotUserDrafts(first)),
      );
      expect(reconcileInputDraft(reloaded)).toBeUndefined();
    });

    it.each([
      {
        shape: "string",
        content: [{ type: "text", text: "legacy canonical prompt" }],
      },
      {
        shape: "blocks",
        content: [
          { type: "text", text: "legacy canonical prompt" },
          { type: "text", text: " with another block" },
        ],
      },
    ])(
      "skips a confirmed UUID-less $shape row without queue records",
      ({ content }) => {
        const before = { ...makeTaskState(1), driver: "claude" };
        const event = asEvent({
          type: "item/started",
          item_id: "cc-user-msg",
          item_type: "user_message",
          content,
        });
        const replay = (state: TaskState) =>
          reduceMessage(state, event, undefined, undefined, { base: null });
        const first = replay(before);
        const live = {
          ...first,
          messages: [
            ...first.messages,
            {
              ...user("pending", "undelivered draft"),
              nonce: "send-1",
              ackState: 3 as const,
            },
          ],
        };
        const reloaded = replay(
          resetTaskForReload(live, snapshotUserDrafts(live)),
        );
        expect(reloaded.messages).toHaveLength(1);
        expect(reloaded.messages[0]?.content).toEqual(content);
        expect(reconcileInputDraft(reloaded)).toBe("undelivered draft");
      },
    );

    it.each([
      { pending: true },
      { isProvisional: true },
      { ackState: 3 as const },
    ])("completes reload with an identity-less send (%o)", (status) => {
      const send = {
        ...user("pending", "draft"),
        rawSource: { type: "item/started", item_type: "user_message" },
        ...status,
      };
      const before = {
        ...makeTaskState(1, true, true),
        driver: "claude",
        messages: [send],
      };
      const reloading = applyTaskControl(before, {
        type: "task_reload",
        tid: 1,
        reason: "exit",
      });
      const start = {
        type: "task_history_start" as const,
        outline: [],
        tid: 1,
        total: 1,
        window_start: 0,
        history_length: 1,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      };
      const replay = applyTaskControl(
        {
          ...reloading,
          historyRequests: ["replace" as const],
        },
        start,
      );
      const content = [{ type: "text" as const, text: "Replayed prompt" }];
      const loaded = applyTaskControl(
        reduceTaskEvent(
          replay,
          {
            type: "item/started",
            item_id: "replayed",
            item_type: "user_message",
            uuid: "replayed",
            content,
            is_replay: true,
          },
          undefined,
          undefined,
          { base: null },
        ),
        { type: "task_history_end", tid: 1 },
      );
      expect(loaded.historyLoaded).toBe(true);
      expect(loaded.messages).toMatchObject([{ content }]);
      expect(loaded.recoveredDrafts).toEqual([]);
    });
  });

  it("never snapshots a confirmed continuation marker", () => {
    const text = "[Request interrupted by user for tool use]";
    const task = {
      ...makeTaskState(1, true, true),
      messages: [
        {
          id: "marker",
          type: "user" as const,
          uuid: "marker",
          content: [{ type: "text" as const, text }],
        },
        {
          id: "pending",
          type: "user" as const,
          pending: true,
          uuid: "pending",
          content: [{ type: "text" as const, text }],
        },
      ],
    };
    expect(
      snapshotUserDrafts(
        { ...task, driver: "claude" },
        { reason: "continuation" },
      ),
    ).toEqual([{ text, identities: ["pending"] }]);
  });

  it("does not recover a child user message as a draft after its matching root replays", () => {
    const root = {
      id: "root-user",
      uuid: "root-identity",
      pending: true,
      type: "user" as const,
      content: [{ type: "text" as const, text: "same user text" }],
    };
    const before = {
      ...makeTaskState(1, true, true),
      driver: "claude",
      messages: [
        root,
        { ...root, id: "child-user", parentToolUseId: "agent-1" },
      ],
    };
    const replayed = {
      ...before,
      messages: [root],
      preReloadDrafts: snapshotUserDrafts(before),
    };

    expect(reconcileInputDraft(replayed)).toBeUndefined();
  });

  it("preserves a root user draft when only a child with the same identity replays", () => {
    const text = "same user text";
    const root = {
      id: "root-user",
      uuid: "root-identity",
      pending: true,
      type: "user" as const,
      content: [{ type: "text" as const, text }],
    };
    const before = {
      ...makeTaskState(1, true, true),
      driver: "claude",
      messages: [root],
    };
    const replayed = {
      ...before,
      messages: [{ ...root, id: "child-user", parentToolUseId: "agent-1" }],
      preReloadDrafts: snapshotUserDrafts(before),
    };

    expect(reconcileInputDraft(replayed)).toBe(text);
  });

  it("rebuilds every bundle while retaining the client-owned draft", () => {
    const task = resetTaskForReload(makeRichState(), [
      { text: "unpersisted", identities: ["unpersisted"] },
    ]);
    const header = {
      type: "task_history_start",
      outline: [],
      tid: 1,
      total: 1,
      window_start: 0,
      history_length: 1,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    } satisfies Parameters<typeof beginTaskHistoryReplay>[1];
    const first = beginTaskHistoryReplay(task, header);
    const next = beginTaskHistoryReplay(
      { ...first, messages: makeRichState().messages },
      header,
    );
    expect(next.messages).toEqual([]);
    expect(next).toMatchObject({
      historyReloadCycle: "awaiting",
      historyLoaded: false,
      historyReceived: 0,
      recoveredDrafts: [{ seq: 1, text: "draft B" }],
      recoveredDraftSeq: 1,
      preReloadDrafts: [{ text: "unpersisted", identities: ["unpersisted"] }],
    });
  });

  it("preserves task metadata but clears replay-derived timeline state", () => {
    const before = makeRichState();
    const reset = resetTaskForHistoryReplay(before, 12);

    expect(reset.uuid).toBe(before.uuid);
    expect(reset.tid).toBe(before.tid);
    expect(reset.title).toBe(before.title);
    expect(reset.workspace).toBe(before.workspace);
    expect(reset.projectPath).toBe(before.projectPath);
    expect(reset.parentTid).toBe(before.parentTid);
    expect(reset.relationType).toBe(before.relationType);
    expect(reset.status).toBe(before.status);
    expect(reset.error).toBe(before.error);
    expect(reset.taskType).toBe(before.taskType);
    expect(reset.entryPoint).toBe(before.entryPoint);
    expect(reset.agentName).toBe(before.agentName);
    expect(reset.driver).toBe(before.driver);
    expect(reset.archived).toBe(before.archived);
    expect(reset.archiving).toBe(before.archiving);
    expect(reset.createdAt).toBe(before.createdAt);
    expect(reset.lastActive).toBe(before.lastActive);
    expect(reset.isProcessing).toBe(before.isProcessing);
    expect(reset.hasPendingQuestion).toBe(before.hasPendingQuestion);
    expect(reset.undoPending).toEqual(before.undoPending);
    expect(reset.undoResult).toBe(before.undoResult);
    expect(reset.pendingAskUser).toEqual(before.pendingAskUser);
    expect(reset.pendingPermission).toEqual(before.pendingPermission);

    expect(reset.messages).toEqual([]);
    expect(reset.replacementEvents.size).toBe(0);
    expect(reset.sessionInfo).toBeNull();
    expect(reset.model).toBeNull();
    expect(reset.totalCost).toBeUndefined();
    expect(reset.msgIdCounter).toBe(before.msgIdCounter);
    expect(reset.historyOperations).toBeNull();
    expect(reset.trackedFiles.size).toBe(0);
    expect(reset.blocks.size).toBe(0);
    expect(reset.itemIdMap.size).toBe(0);
    expect(reset.historyTotal).toBe(12);
    expect(reset.historyReceived).toBe(0);
    expect(reset.historyLoaded).toBe(false);
  });

  it("clears live tool-call enrichments before replay", () => {
    let before = reduceMessage(
      makeTaskState(1),
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: "answer",
        name: "Answer",
        tool_server: "cydo",
      },
      0,
      undefined,
      { rowBase: 0 },
    );
    before = reduceMessage(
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
    expect(
      before.itemEnrichments.get(before.itemIdMap.get("answer")!)?.targetTid,
    ).toBe(7);
    expect(resetTaskForHistoryReplay(before, 2).itemEnrichments.size).toBe(0);
  });

  it("preserves stable server metadata when task reload clears task state", () => {
    const before = makeRichState();
    const preReloadDrafts = [
      { text: "draft captured before reload", identities: [] },
    ];
    const reset = resetTaskForReload(before, preReloadDrafts);

    expect(reset).toMatchObject({
      uuid: before.uuid,
      tid: before.tid,
      title: before.title,
      workspace: before.workspace,
      projectPath: before.projectPath,
      parentTid: before.parentTid,
      relationType: before.relationType,
      status: before.status,
      error: before.error,
      resumable: before.resumable,
      taskType: before.taskType,
      entryPoint: before.entryPoint,
      agentName: before.agentName,
      driver: before.driver,
      archived: before.archived,
      archiving: before.archiving,
      createdAt: before.createdAt,
      lastActive: before.lastActive,
      everLoaded: before.everLoaded,
      preReloadDrafts,
      historyRequests: before.historyRequests,
      undoResult: before.undoResult,
      alive: before.alive,
      isProcessing: before.isProcessing,
      ending: before.ending,
      needsAttention: before.needsAttention,
      hasPendingQuestion: before.hasPendingQuestion,
      canKill: before.canKill,
      historyLoaded: false,
      sessionInfo: null,
      model: null,
      sessionStatus: null,
      turnWorking: false,
      totalCost: undefined,
    });
    expect(reset.messages).toEqual([]);
    expect(reset.replacementEvents.size).toBe(0);
    expect(reset.blocks.size).toBe(0);
    expect(reset.itemIdMap.size).toBe(0);
    expect(reset.trackedFiles.size).toBe(0);
  });

  it("rebuilds init and metadata session state during history replay", () => {
    const reset = resetTaskForHistoryReplay(makeRichState(), 2);
    const initialized = reduceMessage(
      reset,
      asEvent({
        type: "session/init",
        session_id: "replayed-sid",
        model: "codex-mini",
        cwd: "/tmp/replayed-project",
        tools: ["Read"],
        agent_version: "2.0.0",
        permission_mode: "default",
        agent: "codex",
      }),
    );
    const replayed = reduceMessage(
      initialized,
      asEvent({ type: "session/metadata", model: "codex-max" }),
    );

    expect(replayed.driver).toBe("codex");
    expect(replayed.model).toBe("codex-max");
    expect(replayed.sessionInfo).toMatchObject({
      sessionId: "replayed-sid",
      cwd: "/tmp/replayed-project",
      tools: ["Read"],
      version: "2.0.0",
    });
    expect(replayed.messages.map((message) => message.subtype)).toEqual([
      "init",
      "metadata",
    ]);
  });

  it("does not duplicate replayed user/system messages across full bundles", () => {
    const userEvent = asEvent({
      type: "item/started",
      item_id: "u-1",
      item_type: "user_message",
      content: [{ type: "text", text: "hello replay" }],
    });
    const systemEvent = asEvent({
      type: "task/notification",
      task_id: "t-1",
      status: "completed",
      summary: "done",
    });

    const initial = makeTaskState(1, true, true);
    const firstBundle = reduceMessage(
      reduceMessage(initial, userEvent, undefined, undefined, { base: null }),
      systemEvent,
      1,
      undefined,
      { base: null, launcherBase: null },
    );
    expect(firstBundle.messages.filter((m) => m.type === "user")).toHaveLength(
      1,
    );
    expect(
      firstBundle.messages.filter((m) => m.type === "system"),
    ).toHaveLength(1);

    const duplicateWithoutReset = reduceMessage(
      reduceMessage(firstBundle, userEvent, undefined, undefined, {
        base: null,
      }),
      systemEvent,
      1,
      undefined,
      { base: null, launcherBase: null },
    );
    expect(
      duplicateWithoutReset.messages.filter((m) => m.type === "user"),
    ).toHaveLength(2);
    expect(
      duplicateWithoutReset.messages.filter((m) => m.type === "system"),
    ).toMatchObject([{ rawSource: systemEvent }, { rawSource: systemEvent }]);

    const reset = resetTaskForHistoryReplay(firstBundle, 2);
    const secondBundle = reduceMessage(
      reduceMessage(reset, userEvent, undefined, undefined, { base: null }),
      systemEvent,
      1,
      undefined,
      { base: null, launcherBase: null },
    );
    expect(secondBundle.messages.filter((m) => m.type === "user")).toHaveLength(
      1,
    );
    expect(
      secondBundle.messages.filter((m) => m.type === "system"),
    ).toHaveLength(1);
  });

  it("reconciles a stored receipt with its replayed echo", () => {
    const initial = makeTaskState(1, true, true);
    const unrelatedReplay = reduceMessage(
      resetTaskForHistoryReplay(initial, 1),
      asEvent({
        type: "item/started",
        item_id: "u-1",
        item_type: "user_message",
        content: [{ type: "text", text: "older replay" }],
        is_replay: true,
      }),
      undefined,
      undefined,
      { base: null },
    );

    const settled = reduceUnconfirmedUserMessage(
      unrelatedReplay,
      {
        type: "item/started",
        item_type: "user_message",
        item_id: "receipt",
        content: [{ type: "text", text: "local pending" }],
      },
      "nonce-1",
      undefined,
      false,
      1,
      undefined,
      null,
    );
    expect(
      settled.messages.filter((message) => message.nonce === "nonce-1"),
    ).toMatchObject([{ ackState: 3, originSeq: 1 }]);
    expect(
      recordStoredSubmission(settled.storedSubmissions, "nonce-1", "echo"),
    ).toBe(settled.storedSubmissions);
    const matchingReplay = reduceMessage(
      settled,
      asEvent({
        type: "item/started",
        item_id: "u-2",
        item_type: "user_message",
        content: [{ type: "text", text: "local pending" }],
        is_replay: true,
        browser_nonce: "nonce-1",
      }),
      2,
      undefined,
      { base: 1 },
    );

    const matchingRows = matchingReplay.messages.filter(
      (message) => message.nonce === "nonce-1",
    );
    expect(matchingRows).toHaveLength(1);
    expect(matchingRows[0]?.rawSource).toMatchObject({ item_id: "u-2" });
    expect(
      matchingReplay.messages.filter((message) =>
        message.content.some(
          (block) => block.type === "text" && block.text === "local pending",
        ),
      ),
    ).toHaveLength(1);
  });
});

it("restores context when a suffix replay expands to include its owner", () => {
  const echo = {
    type: "item/started",
    item_type: "user_message",
    item_id: "user",
    uuid: "user",
    content: [],
  } satisfies Parameters<typeof reduceMessage>[1];
  const next = { ...echo, item_id: "next", uuid: "next" };
  const record = {
    type: "agent/context",
    uuid: "record",
    category: "hook_additional_context",
    kind: "model_context",
    model_text: ["Hook output"],
    owner: { kind: "message", id: echo.uuid },
    setup_anchor: next.uuid,
  } satisfies Parameters<typeof reduceMessage>[1];
  const header = {
    type: "task_history_start",
    outline: [],
    tid: 1,
    total: 2,
    window_start: 1,
    history_length: 3,
    user_before_window: true,
    epoch: "test-epoch",
    generation: 1,
  } satisfies Parameters<typeof beginTaskHistoryReplay>[1];

  const suffix = [next, record].reduce(
    (state, event, index) =>
      reduceMessage(
        state,
        event,
        index + 1,
        undefined,
        event === record ? { base: 0, anchorBase: 1 } : { base: null },
      ),
    beginTaskHistoryReplay(makeTaskState(1), header),
  );
  expect(suffix.messages).toEqual([
    expect.objectContaining({
      rawSource: next,
      seq: 1,
      setupContext: [record],
    }),
  ]);

  const expanded = beginTaskHistoryReplay(suffix, {
    ...header,
    window_start: 0,
    total: 3,
    user_before_window: false,
    epoch: "test-epoch",
    generation: 1,
  });
  const replayed = [echo, next, record].reduce(
    (state, event, seq) =>
      reduceMessage(
        state,
        event,
        seq,
        undefined,
        event === record ? { base: 0, anchorBase: 1 } : { base: null },
      ),
    expanded,
  );
  expect(replayed.messages).toEqual([
    expect.objectContaining({ rawSource: [echo, record], seq: [0, 2] }),
    expect.objectContaining({
      rawSource: next,
      seq: 1,
      setupContext: [record],
    }),
  ]);
});

it("snapshots only unconfirmed input when history is unavailable", () => {
  const user = (
    id: string,
    flags: Partial<DisplayMessage> = {},
  ): DisplayMessage => ({
    id,
    type: "user",
    uuid: id,
    content: [{ type: "text", text: id }],
    ...flags,
  });
  const task: TaskState = {
    ...makeTaskState(1),
    driver: "claude",
    messages: [
      user("u1"),
      user("u2"),
      user("p2", { pending: true }),
      user("blank", {
        pending: true,
        content: [{ type: "text", text: " \t\r\n" }],
      }),
    ],
  };
  for (const reason of [
    "exit",
    "history_unavailable",
    "history_lineage",
  ] as const) {
    const preReloadDrafts = snapshotUserDrafts(task, { reason });
    for (const historyWindowStart of [0, 10]) {
      expect(
        reconcileInputDraft({
          ...task,
          messages: [],
          preReloadDrafts,
          historyWindowStart,
          historyUserBeforeWindow: historyWindowStart > 0,
        }),
      ).toBe("p2\n\n \t\r\n");
    }
  }
  expect(snapshotUserDrafts(task, { reason: "edit" })).toBeUndefined();
});

const whitespaceDraft = "  \n ";
const whitespaceSubmission: DisplayMessage = {
  id: "local",
  type: "user",
  correlationId: "submission",
  pending: true,
  content: [{ type: "text", text: whitespaceDraft }],
};

it.each([
  {
    replay: "without the submission identity",
    confirmed: false,
    recovered: whitespaceDraft,
  },
  {
    replay: "with different text under the same identity",
    confirmed: true,
    recovered: undefined,
  },
])(
  "reconciles an unconfirmed whitespace-only Codex send $replay",
  ({ confirmed, recovered }) => {
    const task: TaskState = {
      ...makeTaskState(1),
      driver: "codex",
      messages: [whitespaceSubmission],
    };
    const preReloadDrafts = snapshotUserDrafts(task);
    expect(preReloadDrafts?.map((draft) => draft.text)).toEqual([
      whitespaceDraft,
    ]);
    const replayed = {
      ...whitespaceSubmission,
      id: "native",
      pending: false,
      content: [{ type: "text" as const, text: "Replayed text" }],
    };
    expect(
      reconcileInputDraft({
        ...task,
        messages: confirmed ? [replayed] : [],
        preReloadDrafts,
      }),
    ).toBe(recovered);
  },
);

it("recovers a whitespace-only prompt removed by anchored undo", () => {
  const task: TaskState = {
    ...makeTaskState(1, true, true),
    driver: "codex",
    messages: [{ ...whitespaceSubmission, pending: false, seq: 1 }],
    replacementEvents: new Map([
      [
        1,
        asEvent({
          type: "item/started",
          history_boundary: { kind: "user", anchor: "undo-here" },
        }),
      ],
    ]),
  };
  const preReloadDrafts = snapshotUserDrafts(task, {
    reason: "undo",
    undo_anchor: "undo-here",
  });
  expect(reconcileInputDraft({ ...task, messages: [], preReloadDrafts })).toBe(
    whitespaceDraft,
  );
});

it("snapshots the suffix from the undo boundary", () => {
  const messages: DisplayMessage[] = [
    { id: "u1", type: "user", content: [{ type: "text", text: "u1" }] },
    { id: "u2", type: "user", seq: 2, content: [{ type: "text", text: "u2" }] },
    { id: "a2", type: "assistant", seq: 3, content: [] },
    { id: "u3", type: "user", content: [{ type: "text", text: "u3" }] },
    {
      id: "p1",
      uuid: "pending-identity",
      type: "user",
      pending: true,
      content: [{ type: "text", text: "p1" }],
    },
  ];
  const task = {
    ...makeTaskState(1),
    historyLoaded: true,
    driver: "claude",
    messages,
    replacementEvents: new Map(),
  };
  task.replacementEvents.set(
    2,
    asEvent({
      type: "item/started",
      history_boundary: { anchor: "before", kind: "user" },
    }),
  );
  task.replacementEvents.set(
    3,
    asEvent({
      type: "turn/stop",
      history_boundary: { anchor: "after", kind: "agent_turn" },
    }),
  );
  const snapshot = (undo_anchor?: string) =>
    snapshotUserDrafts(task, { reason: "undo", undo_anchor })?.map(
      (draft) => draft.text,
    );
  expect(snapshot("before")).toEqual(["u2", "u3", "p1"]);
  expect(snapshot("after")).toEqual(["u3", "p1"]);
  expect(snapshot()).toEqual(["p1"]);
  expect(() => snapshot("missing")).toThrow("Missing undo anchor");
  expect(
    snapshotUserDrafts(
      { ...task, historyWindowStart: 10 },
      { reason: "undo", undo_anchor: "before-window" },
    )?.map((draft) => draft.text),
  ).toEqual(["u1", "u2", "u3", "p1"]);
});

it("reconciles an omitted Claude submission independently of a pending recovery", () => {
  expect(
    reconcileInputDraft({
      ...makeTaskState(1, true, true),
      driver: "claude",
      recoveredDrafts: [{ seq: 1, text: "Withdrawn prompt" }],
      recoveredDraftSeq: 1,
      preReloadDrafts: [{ text: "Omitted prompt", identities: ["omitted"] }],
    }),
  ).toBe("Omitted prompt");
});

it.each([
  { driver: "claude", replayIdentity: "uuid" },
  { driver: "codex", replayIdentity: "correlation_id" },
  { driver: "codex", replayIdentity: undefined },
  { driver: "copilot", replayIdentity: "correlation_id" },
  { driver: "copilot", replayIdentity: undefined },
] as const)(
  "recovers only the removed and lost prompts after anchored undo for $driver ($replayIdentity)",
  ({ driver, replayIdentity }) => {
    const prompt = (id: string, text: string) => ({
      type: "item/started" as const,
      item_type: "user_message" as const,
      item_id: id,
      ...(replayIdentity ? { [replayIdentity]: id } : {}),
      content: [{ type: "text" as const, text }],
    });
    const pending = (id: string, text: string): DisplayMessage => ({
      id,
      type: "user",
      content: [{ type: "text", text }],
      pending: true,
      ackState: 3,
      nonce: id,
      ...(replayIdentity === "correlation_id" ? { correlationId: id } : {}),
    });
    const retained = prompt("retained", "Retained prompt");
    const saved = prompt("local-1", "Saved pending send");
    const removed = {
      ...prompt("removed", "Removed prompt"),
      history_boundary: { kind: "user" as const, anchor: "undo-here" },
    };
    const initial: TaskState = {
      ...makeTaskState(1, true, true),
      driver,
      recoveredDrafts: [{ seq: 1, text: "Existing draft" }],
      recoveredDraftSeq: 1,
    };
    const confirmed = reduceMessage(
      reduceMessage(initial, retained, 0, undefined, { base: null }),
      removed,
      1,
      undefined,
      { base: null },
    );
    const expanded = reduceMessage(
      reduceMessage(
        resetTaskForHistoryReplay(confirmed, 2),
        { ...retained, is_replay: true },
        0,
        undefined,
        { base: null },
      ),
      { ...removed, is_replay: true },
      1,
      undefined,
      { base: null },
    );
    const live = {
      ...expanded,
      historyLoaded: true,
      replacementEvents: new Map([[1, removed]]),
      messages: [...expanded.messages, pending("local-2", "Retained prompt")],
    };
    const reloading = resetTaskForReload(
      live,
      snapshotUserDrafts(live, { reason: "undo", undo_anchor: "undo-here" }),
    );
    const replayed = reduceMessage(
      reduceMessage(
        resetTaskForHistoryReplay(reloading, 2),
        { ...retained, is_replay: true },
        0,
        undefined,
        { base: null },
      ),
      { ...saved, is_replay: true },
      1,
      undefined,
      { base: null },
    );
    expect(reconcileInputDraft(replayed)).toBe(
      "Removed prompt\n\nRetained prompt",
    );
  },
);

it("restores only the submitted Claude prompt from an anchored undo suffix", () => {
  const prompt = "Review the changes";
  const user = (id: string, text: string) => ({
    type: "item/started" as const,
    item_type: "user_message" as const,
    item_id: id,
    uuid: id,
    content: [{ type: "text" as const, text }],
    is_replay: true,
  });
  const submitted = {
    ...user("submitted", prompt),
    history_boundary: { kind: "user" as const, anchor: "undo-here" },
  };
  const suffix = [
    submitted,
    {
      ...user(
        "retry",
        "The previous response failed to produce a valid tool call. Please retry the tool call now.",
      ),
      is_synthetic: true,
    },
    { ...user("meta", "Claude metadata"), is_meta: true },
    { ...user("summary", "Summary"), isCompactSummary: true },
    {
      ...user(
        "notification",
        "<task-notification><status>completed</status><summary>Background task completed</summary></task-notification>",
      ),
      native_origin: "task-notification",
    },
  ];
  const task: TaskState = {
    ...makeTaskState(1, true, true),
    driver: "claude",
    historyLoaded: true,
  };
  const live = suffix.reduce(
    (state, event, seq) =>
      reduceMessage(state, event, seq, undefined, { base: null }),
    task,
  );
  live.replacementEvents = new Map(live.replacementEvents).set(0, submitted);

  const reloading = resetTaskForReload(
    live,
    snapshotUserDrafts(live, { reason: "undo", undo_anchor: "undo-here" }),
  );
  expect(reconcileInputDraft(resetTaskForHistoryReplay(reloading, 0))).toBe(
    prompt,
  );
});

it.each(["claude", "codex", "copilot"] as const)(
  "recovers a lost repeat and matches a saved repeat for %s",
  (driver) => {
    const text = "repeat";
    const echo = (identity: string) =>
      asEvent({
        type: "item/started",
        item_type: "user_message",
        item_id: identity,
        ...(driver === "claude" ? { uuid: identity } : {}),
        ...(driver !== "claude" ? { correlation_id: identity } : {}),
        content: [{ type: "text", text }],
        is_replay: true,
      });
    const initial = { ...makeTaskState(1, true, true), driver };
    const confirmed = reduceMessage(
      initial,
      echo("earlier"),
      undefined,
      undefined,
      { base: null },
    );
    const preReloadDrafts = snapshotUserDrafts({
      ...confirmed,
      messages: [
        ...confirmed.messages,
        {
          id: "local",
          type: "user",
          content: [{ type: "text", text }],
          nonce: "later",
          ...(driver !== "claude" ? { correlationId: "later" } : {}),
          ackState: 3,
          pending: true,
        },
      ],
    });
    expect(reconcileInputDraft({ ...confirmed, preReloadDrafts })).toBe(text);
    expect(
      reconcileInputDraft({
        ...reduceMessage(confirmed, echo("later"), undefined, undefined, {
          base: null,
        }),
        preReloadDrafts,
      }),
    ).toBeUndefined();
  },
);

it("restores a legacy Claude undo suffix without matching replay identities", () => {
  const prior: DisplayMessage = {
    id: "prior",
    type: "user",
    seq: 1,
    content: [{ type: "text", text: "repeat" }],
  };
  const removed: DisplayMessage = { ...prior, id: "removed", seq: 2 };
  const task: TaskState = {
    ...makeTaskState(1, true, true),
    driver: "claude",
    historyLoaded: true,
    messages: [
      prior,
      removed,
      { ...removed, id: "pending", nonce: "pending", pending: true },
    ],
    recoveredDrafts: [{ seq: 1, text: "existing" }],
    recoveredDraftSeq: 1,
    replacementEvents: new Map(),
  };
  task.replacementEvents.set(
    2,
    asEvent({
      type: "item/started",
      history_boundary: { kind: "user", anchor: "line:2" },
    }),
  );
  expect(
    reconcileInputDraft({
      ...task,
      messages: [prior],
      preReloadDrafts: snapshotUserDrafts(task, {
        reason: "undo",
        undo_anchor: "line:2",
      }),
    }),
  ).toBe("repeat\n\nrepeat");
});

describe("recovering user text from CyDo-framed history", () => {
  function userEvent(
    id: string,
    text: string,
    meta?: ItemStartedEvent["meta"],
  ): ItemStartedEvent {
    return {
      type: "item/started",
      item_type: "user_message",
      item_id: id,
      content: [{ type: "text", text }],
      meta,
    };
  }

  function receipt(task: TaskState, event: ItemStartedEvent, seq: number) {
    return reduceUnconfirmedUserMessage(
      task,
      event,
      undefined,
      event.item_id,
      false,
      seq,
      event.item_id,
      null,
    );
  }

  function undoBoundary(event: ItemStartedEvent): ItemStartedEvent {
    return {
      ...event,
      history_boundary: { kind: "user", anchor: "undo-here" },
    };
  }

  function reloadAfterUndo(
    task: TaskState,
    anchor: ItemStartedEvent,
    seq: number,
  ) {
    const before = {
      ...task,
      replacementEvents: new Map([[seq, anchor]]),
    };
    return resetTaskForHistoryReplay(
      resetTaskForReload(
        before,
        snapshotUserDrafts(before, {
          reason: "undo",
          undo_anchor: "undo-here",
        }),
      ),
      0,
    );
  }

  const reminder = userEvent("reminder", "[SYSTEM: Wait ended]", [
    { label: "Wait ended" },
  ]);
  const questionMeta = {
    label: "Question from task",
    vars: { message: "What should I inspect?" },
    bodyVar: "message",
    bodyMarkdown: true,
  };
  const question = userEvent(
    "question",
    "[SYSTEM: Question from task]\n\nWhat should I inspect?\n\n[/SYSTEM]",
    [questionMeta],
  );
  const bundle = userEvent(
    "bundle",
    "[SYSTEM: Question from task]\n\nWhat should I inspect?\n\n[/SYSTEM]\n\n[SYSTEM: Follow-up from parent]\n\nInspect the tests.\n\n[/SYSTEM]",
    [
      questionMeta,
      {
        label: "Follow-up from parent",
        vars: { message: "Inspect the tests." },
        bodyVar: "message",
        bodyMarkdown: true,
      },
    ],
  );

  describe.each(["claude", "codex", "copilot"] as const)("%s", (driver) => {
    it.each(["live", "replayed"] as const)(
      "recovers only the typed prompt from a %s undo suffix with injected notices",
      (delivery) => {
        const text = "Review the changes";
        const prompt = undoBoundary(userEvent("prompt", text));
        const before = [prompt, reminder, question, bundle].reduce<TaskState>(
          (task, event, seq) =>
            delivery === "live"
              ? reduceMessage(
                  receipt(task, event, seq * 2),
                  { ...event, meta: undefined },
                  seq * 2 + 1,
                  undefined,
                  { base: seq * 2 },
                )
              : reduceMessage(
                  task,
                  { ...event, is_replay: true },
                  seq,
                  undefined,
                  { base: null },
                ),
          { ...makeTaskState(1, true, true), driver, historyLoaded: true },
        );
        expect(
          reconcileInputDraft(
            reloadAfterUndo(before, prompt, delivery === "live" ? 1 : 0),
          ),
        ).toBe(text);
      },
    );

    it("does not recover a pending mailbox bundle on exit reload", () => {
      const initial = { ...makeTaskState(1, true, true), driver };
      const prompt = userEvent("prompt", "Review the changes");
      const before = receipt(receipt(initial, prompt, 0), bundle, 1);
      const after = resetTaskForHistoryReplay(
        resetTaskForReload(before, snapshotUserDrafts(before)),
        0,
      );
      expect(reconcileInputDraft(after)).toBe("Review the changes");
    });
  });

  const text = "Review the changes\n\nStart with the tests.";
  const starterMeta = {
    label: "Session start: work",
    vars: { task_description: text },
    bodyVar: "task_description",
  };

  function framedPrompt(meta: ItemStartedEvent["meta"]) {
    return undoBoundary(
      userEvent(
        "first-prompt",
        `[SYSTEM: ${meta?.[0]?.label}]\n\nInstructions\n\n${text}\n\n[/SYSTEM]`,
        meta,
      ),
    );
  }

  it("recovers the typed body from a live framed first prompt", () => {
    const event = framedPrompt([starterMeta]);
    const before = reduceMessage(
      receipt(
        makeTaskState(1, true, true),
        userEvent(event.item_id, text, [starterMeta]),
        0,
      ),
      { ...event, meta: undefined },
      1,
      undefined,
      { base: 0 },
    );
    expect(reconcileInputDraft(reloadAfterUndo(before, event, 1))).toBe(text);
  });

  it.each([
    { scenario: "a session-start prompt", meta: [starterMeta], expected: text },
    {
      scenario: "a Markdown task prompt",
      meta: [
        { ...starterMeta, label: "Task prompt: worker", bodyMarkdown: true },
      ],
      expected: undefined,
    },
    {
      scenario: "a static template with no captured body",
      meta: [{ ...starterMeta, vars: {} }],
      expected: undefined,
    },
    {
      scenario: "a label-only fallback",
      meta: [{ label: starterMeta.label }],
      expected: undefined,
    },
  ])(
    "recovers the available typed body when replay supplies $scenario",
    ({ meta, expected }) => {
      const event = framedPrompt(meta);
      const before = reduceMessage(
        makeTaskState(1, true, true),
        { ...event, is_replay: true },
        0,
        undefined,
        { base: null },
      );
      expect(reconcileInputDraft(reloadAfterUndo(before, event, 0))).toBe(
        expected,
      );
    },
  );

  it.each([false, true])(
    "recovers a lost framed first prompt on exit reload only if it is absent from replay (replayed: %s)",
    (replayed) => {
      const initial = {
        ...makeTaskState(1, true, true),
        driver: "claude" as const,
      };
      const first = framedPrompt([starterMeta]);
      const before = receipt(receipt(initial, reminder, 0), first, 1);
      const reloading = resetTaskForHistoryReplay(
        resetTaskForReload(
          before,
          snapshotUserDrafts(before, { reason: "exit" }),
        ),
        replayed ? 1 : 0,
      );
      const after = replayed
        ? reduceMessage(
            reloading,
            { ...first, uuid: first.item_id, is_replay: true },
            0,
            undefined,
            { base: null },
          )
        : reloading;
      expect(reconcileInputDraft(after)).toBe(replayed ? undefined : text);
    },
  );
});

describe("a form's draft across a history reset", () => {
  const dialog: NonNullable<TaskState["pendingAgentDialog"]> = {
    type: "agent_dialog",
    tid: 1,
    dialog_id: "form",
    kind: "form",
    title: "",
    draft: { name: "typed" },
  };
  const unsaved = { ...dialog, pendingDraftEdit: "c1" };
  const holding = (pendingAgentDialog: TaskState["pendingAgentDialog"]) => ({
    ...makeTaskState(1),
    pendingAgentDialog,
  });

  it("carries a form over a full replay", () => {
    for (const shown of [dialog, unsaved])
      expect(
        resetTaskForHistoryReplay(holding(shown), 0).pendingAgentDialog,
      ).toBe(shown);
  });

  it("keeps only an unsaved edit over a reload", () => {
    expect(
      resetTaskForReload(holding(unsaved), undefined).pendingAgentDialog,
    ).toBe(unsaved);
    expect(
      resetTaskForReload(holding(dialog), undefined).pendingAgentDialog,
    ).toBeUndefined();
  });

  it.each(["select", "confirm", "input", "url"] as const)(
    "leaves a %s dialog to the snapshot",
    (kind) => {
      const task = holding({ ...dialog, kind, draft: {} });
      expect(
        resetTaskForHistoryReplay(task, 0).pendingAgentDialog,
      ).toBeUndefined();
      expect(
        resetTaskForReload(task, undefined).pendingAgentDialog,
      ).toBeUndefined();
    },
  );
});
