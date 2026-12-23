import { resetTaskForHistoryReplay } from "./historyReplayReset";
import { recordStoredSubmission } from "./storedSubmissions";
import {
  taskStateFromFixture,
  taskUpdateFixture,
  type TaskSnapshotFixture,
} from "./test-support/taskSnapshots";
import {
  taskListEntry,
  taskCreatedMessage,
} from "./testFixtures/controlMessages";
import {
  detachTaskHistory,
  seedRetainedTask,
  stashHistory,
  stashOf,
} from "./historyReplayReset";
import { dispatchServerFrame } from "./frameDispatch";
import { taskStateFieldClasses } from "./taskStateFields";
import { TaskStore } from "./taskStore";
import type { McpStatusSnapshot } from "./generated/protocol";
import { submissionIdentityCases } from "./testing/submissionIdentityCases";
import { describe, expect, it } from "vitest";
import type {
  ControlMessage,
  ItemStartedEvent,
  SystemInitMessage,
} from "./protocol";
import {
  reduceTaskEvent,
  acknowledgeRecoveredDrafts,
  appendRecoveredDraft,
  applyTaskControl,
  applyTaskDetails,
  taskStateFromCatalogRow,
  assertHistorySync,
  reduceUnconfirmedUserMessage,
  reduceTaskEvent as reduceStoredEvent,
  enqueueHistoryRequest,
  taskStateFromCreated,
  settleHistoryRequestError,
} from "./taskFrames";
import { settlePromptDraft } from "./promptControls";
import {
  composer,
  draftBannerMetadata,
  sessionChrome,
} from "./taskProjections";
import { makeTaskState, type TaskState, type UndoPending } from "./types";
import { fieldsOfClass } from "./taskStateFields";
import { testTaskActionRefusals } from "./testFixtures/taskActionRefusals";

it.each([
  ["normal", {}, true, true, null],
  ["paused", { paused: true }, true, false, "paused"],
  ["archived", { archived: true }, true, false, "archived"],
  ["archiving", { archiving: true, archived: true }, true, false, "archiving"],
  [
    "unarchiving",
    { archiving: true, archived: false },
    true,
    false,
    "unarchiving",
  ],
  ["no draft capability", {}, false, false, "unavailable"],
] as const)(
  "%s composer uses separate edit and Send capabilities",
  (_state, flags, draft, send, sendBlock) => {
    const projection = composer({
      ...makeTaskState(),
      ...flags,
      composerSendBlock: null,
      actionRefusals: {
        ...testTaskActionRefusals,
        draft: draft ? null : "Drafts are unavailable",
        send: send ? null : "Sending is unavailable",
      },
    });
    expect(projection.canCompose).toBe(draft);
    expect(projection.composerSendBlock).toBe(sendBlock);
    expect(projection.suggestionSendAllowed).toBe(send);
  },
);

it.each([
  ["loading", {}, null, true],
  ["paused", { paused: true }, null, false],
  ["ending", { ending: true }, null, false],
  ["archived", { archived: true }, null, false],
  ["archiving", { archived: true, archiving: true }, null, false],
  ["unarchiving", { archived: false, archiving: true }, null, false],
  ["submitting", {}, "submitting", true],
  ["saving", {}, "saving", true],
  ["returning", {}, "returning", true],
] as const)(
  "projects %s while history is replayed",
  (label, flags, blocked, send) => {
    const projection = composer({
      ...makeTaskState(),
      ...flags,
      everLoaded: true,
      historyLoaded: false,
      historyRequests: ["replace"],
      composerSendBlock: blocked,
      actionRefusals: {
        ...testTaskActionRefusals,
        send: send ? null : "Sending is unavailable",
      },
    });
    expect(projection.composerSendBlock).toBe(label);
  },
);

it.each([
  [{ paused: true }, "Task is paused", "paused"],
  [{ archived: true }, "Task is archived", "archived"],
  [{ archiving: true, archived: true }, "Task is being archived", "archiving"],
  [{ archiving: true, archived: false }, "Task is archived", "unarchiving"],
  [
    { paused: true, archiving: true, archived: true },
    "Task is paused",
    "paused",
  ],
  [{}, "The owning task is paused", "unavailable"],
] as const)("projects Send with server refusal %s", (flags, reason, block) => {
  const task = { ...makeTaskState(), ...flags, composerSendBlock: null };
  const admitted = composer({
    ...task,
    actionRefusals: testTaskActionRefusals,
  });
  expect(admitted.composerSendBlock).toBeNull();
  expect(admitted.sendRefusal).toBeUndefined();
  const refused = composer({
    ...task,
    actionRefusals: { ...testTaskActionRefusals, send: reason },
  });
  expect(refused.composerSendBlock).toBe(block);
  expect(refused.sendRefusal).toBe(reason);
});

it("acknowledges recoveries through a sequence without reusing it", () => {
  const first = appendRecoveredDraft(makeTaskState(), "First");
  const second = appendRecoveredDraft(first, "Second");
  const third = appendRecoveredDraft(second, "Third");
  expect(third.recoveredDrafts).toEqual([
    { seq: 1, text: "First" },
    { seq: 2, text: "Second" },
    { seq: 3, text: "Third" },
  ]);
  const acknowledged = acknowledgeRecoveredDrafts(third, 2);
  expect(acknowledged.recoveredDrafts).toEqual([{ seq: 3, text: "Third" }]);
  const drained = acknowledgeRecoveredDrafts(acknowledged, 3);
  expect(drained.recoveredDrafts).toEqual([]);
  const fourth = appendRecoveredDraft(drained, "Fourth");
  expect(fourth.recoveredDrafts).toEqual([{ seq: 4, text: "Fourth" }]);
});

it("enqueues a whitespace-only recovered draft verbatim", () => {
  expect(appendRecoveredDraft(makeTaskState(), " ").recoveredDrafts).toEqual([
    { seq: 1, text: " " },
  ]);
});

it("rejects an empty recovered draft", () => {
  expect(() => appendRecoveredDraft(makeTaskState(), "")).toThrow(
    "Cannot enqueue an empty recovered draft",
  );
});

const tid = 1;
const entry: TaskSnapshotFixture = taskListEntry({
  tid,
  alive: true,
  input_state: "ready",
  resumable: true,
  agent_bound: true,
  isProcessing: false,
  child_count: 2,
  browse_only: false,
  title: "Investigate replay",
  action_refusals: testTaskActionRefusals,
  workspace: "/workspace",
  project_path: "/workspace/project",
  task_type: "review",
  agent_name: "reviewer",
  entry_point: "example",
  archiving: true,
  needsAttention: true,
  hasPendingQuestion: true,
  canKill: false,
  draft: "Server draft",
  draft_rev: 0,
  outbox: [],
});

it.each([
  [
    "a seal",
    (task: TaskState) =>
      applyTaskControl(task, {
        type: "draft_updated",
        tid,
        rev: 2,
        op: "seal",
        text: "",
      }),
  ],
  [
    "a new session",
    (task: TaskState) =>
      taskStateFromCatalogRow(
        taskUpdateFixture(taskListEntry({ tid, alive: true })).task,
        task,
        undefined,
        0,
      ),
  ],
  [
    "a startup error",
    (task: TaskState) =>
      taskStateFromCatalogRow(
        taskUpdateFixture(
          taskListEntry({ tid, error: "Agent could not start" }),
        ).task,
        task,
        undefined,
        0,
      ),
  ],
] as const)("clears the draft return notice on %s", (_event, update) => {
  const returned = applyTaskControl(makeTaskState(tid), {
    type: "draft_updated",
    tid,
    rev: 1,
    op: "return",
    text: "Returned prompt",
    reason: "The agent stopped",
  });
  expect(draftBannerMetadata(returned).draftReturn).toEqual({
    reason: "The agent stopped",
  });
  expect(draftBannerMetadata(update(returned)).draftReturn).toBeUndefined();
});

it.each(["error first", "return first"] as const)(
  "keeps the catalog launch failure as the only explanation with %s",
  (order) => {
    const task = makeTaskState(tid);
    const error = "The agent could not start";
    const snapshot = taskUpdateFixture(
      taskListEntry({
        tid,
        error,
        ...(order === "return first"
          ? { draft: "Returned prompt", draft_rev: 1 }
          : {}),
      }),
    );
    const applyError = (state: TaskState) =>
      taskStateFromCatalogRow(
        snapshot.task,
        state,
        undefined,
        snapshot.draft_images_seq,
      );
    const applyReturn = (state: TaskState) => {
      const restored = applyTaskControl(state, {
        type: "draft_updated",
        tid,
        rev: 1,
        op: "return",
        text: "Returned prompt",
      });
      expect(restored.serverDraft).toBe("Returned prompt");
      expect(restored.draftRev).toBe(1);
      return restored;
    };
    const final =
      order === "error first"
        ? applyReturn(applyError(task))
        : applyError(applyReturn(task));
    const { error: shownError, draftReturn } = draftBannerMetadata(final);
    expect(shownError).toBe(error);
    expect(draftReturn?.reason).toBeUndefined();
    expect(final.serverDraft).toBe("Returned prompt");
    expect(final.draftRev).toBe(1);
  },
);

const userEvent: ItemStartedEvent = {
  type: "item/started",
  item_type: "user_message",
  item_id: "user-1",
  content: [{ type: "text", text: "Check replay" }],
};

it("initializes task state from a snapshot entry", () => {
  expect(taskStateFromFixture(entry, undefined, undefined)).toMatchObject({
    tid,
    title: entry.title,
    agentBound: true,
    alive: true,
    resumable: true,
    childCount: 2,
    workspace: entry.workspace,
    projectPath: entry.project_path,
    taskType: entry.task_type,
    agentName: entry.agent_name,
    entryPoint: entry.entry_point,
    archiving: true,
    needsAttention: true,
    hasPendingQuestion: true,
    canKill: false,
    serverDraft: entry.draft,
  });
});

it("initializes the live model from a snapshot entry", () => {
  const liveModel = {
    model: "running-model",
    effort: "high",
    status: "synced",
  } as const;
  const task = taskStateFromCatalogRow(
    { ...taskUpdateFixture(entry).task, live_model: liveModel },
    undefined,
    undefined,
    0,
  );
  expect(task.liveModel).toEqual(liveModel);
});

it("updates and clears the live model on an existing task", () => {
  const previous = taskStateFromCatalogRow(
    taskUpdateFixture(entry).task,
    undefined,
    undefined,
    0,
  );
  const liveModel = {
    model: "running-model",
    effort: "high",
    status: "refused",
    reason: "The agent cannot switch to the saved model",
    revert: { model_class: "large" },
  } as const;
  const updated = taskStateFromCatalogRow(
    { ...taskUpdateFixture(entry).task, live_model: liveModel },
    previous,
    previous.uuid,
    0,
  );
  expect(updated.liveModel).toEqual(liveModel);
  expect(sessionChrome(updated).liveModel).toEqual(liveModel);
  expect(
    taskStateFromCatalogRow(
      taskUpdateFixture(entry).task,
      updated,
      updated.uuid,
      0,
    ).liveModel,
  ).toBeUndefined();
});

it("updates and clears the composer image refusal from task_updated", () => {
  let task = taskStateFromFixture(entry, undefined, undefined);
  const reason = "The current model does not support image input";
  const update = (image_input_unavailable?: string) => {
    dispatchServerFrame(
      { ...taskUpdateFixture({ ...entry, image_input_unavailable }) },
      {
        onControlMessage: (frame) => {
          if (frame.type !== "task_updated") throw new Error(frame.type);
          task = applyTaskDetails(
            taskStateFromCatalogRow(
              frame.task,
              task,
              task.uuid,
              frame.draft_images_seq,
            ),
            frame.details,
          );
        },
        onTaskMessage: null,
        onUnconfirmedUserMessage: null,
        reportClientError: (message) => {
          throw new Error(message);
        },
      },
    );
  };

  update(reason);
  expect(composer(task).imageInputUnavailable).toBe(reason);
  update();
  expect(composer(task).imageInputUnavailable).toBeUndefined();
});

it("projects published Kill for an unpaused task without stop capability", () => {
  const snapshot = {
    ...entry,
    alive: false,
    paused: false,
    canKill: true,
    action_refusals: {
      ...testTaskActionRefusals,
      stop: "Ending is unavailable",
    },
  };
  const task = taskStateFromFixture(snapshot, undefined, undefined);
  expect(sessionChrome(task).canKill).toBe(true);
});

const codexInit = {
  type: "session/init",
  agent: "codex",
  agent_name: "reviewer",
  model: "codex-mini-latest",
  agent_version: "1.0.0",
  session_id: "sid-1",
  cwd: "/workspace/project",
  tools: [],
  permission_mode: "default",
} satisfies Parameters<typeof reduceTaskEvent>[1];

it("seeds configured identity from the first snapshot before the runtime is known", () => {
  const task = taskStateFromFixture(
    { ...entry, driver: "claude" },
    undefined,
    undefined,
  );

  expect(task.configuredDriver).toBe("claude");
  expect(task.driver).toBeUndefined();
});

it("displays the configured driver after replaying init from the previous runtime", () => {
  const task = taskStateFromFixture(
    { ...entry, driver: "claude" },
    undefined,
    undefined,
  );
  const replay = applyTaskControl(enqueueHistoryRequest(task, "replace"), {
    type: "task_history_start",
    epoch: "test-epoch",
    generation: 1,
    outline: [],
    tid,
    total: 1,
    window_start: 0,
    history_length: 1,
    user_before_window: false,
  });
  const replayed = reduceTaskEvent(replay, codexInit);

  expect(replayed.driver).toBe("codex");
  expect(sessionChrome(replayed).driver).toBe("claude");
  expect(draftBannerMetadata(replayed).driver).toBe("claude");
});

it("clears the configured driver when a later snapshot publishes null", () => {
  const task = reduceTaskEvent(
    taskStateFromFixture({ ...entry, driver: "codex" }, undefined, undefined),
    codexInit,
  );
  const snapshot = { ...entry, driver: null, runtime_driver: "codex" };
  const cleared = taskStateFromFixture(snapshot, task, task.uuid);

  expect(cleared.configuredDriver).toBeUndefined();
  expect(cleared.driver).toBe("codex");
  expect(sessionChrome(cleared).driver).toBeUndefined();
  expect(draftBannerMetadata(cleared).driver).toBeUndefined();
});

it("reconciles a Codex native user echo by correlation ID after reclassification to Claude", () => {
  const task = reduceTaskEvent(
    taskStateFromFixture({ ...entry, driver: "codex" }, undefined, undefined),
    codexInit,
  );
  const correlationId = "codex-correlation";
  const pending = reduceUnconfirmedUserMessage(
    task,
    userEvent,
    "browser-nonce",
    undefined,
    true,
    0,
    correlationId,
    null,
  );
  const reclassified = taskStateFromFixture(
    { ...entry, driver: "claude", runtime_driver: "codex" },
    pending,
    pending.uuid,
  );
  const nativeEcho = {
    ...userEvent,
    uuid: "native-codex-uuid",
    correlation_id: correlationId,
  };
  const echoed = reduceTaskEvent(reclassified, nativeEcho, 1, undefined, {
    base: 0,
  });
  const userRows = echoed.messages.filter((row) => row.type === "user");

  expect(userRows).toMatchObject([
    {
      id: pending.messages.find((row) => row.type === "user")!.id,
      uuid: nativeEcho.uuid,
      correlationId,
    },
  ]);
  expect(userRows[0]?.pending).toBeFalsy();
  expect(sessionChrome(echoed).driver).toBe("claude");
});

it.each(["stopped", "starting", "ready", "busy"] as const)(
  "maps input_state %s on initial and updated task snapshots",
  (input_state) => {
    const snapshot = {
      ...entry,
      input_state: input_state === "stopped" ? undefined : input_state,
      alive: input_state !== "stopped",
    };
    const previous = {
      ...makeTaskState(tid),
      inputState:
        input_state === "ready" ? ("busy" as const) : ("ready" as const),
    };
    expect(
      taskStateFromFixture(snapshot, undefined, undefined).inputState,
    ).toBe(input_state);
    expect(
      taskStateFromFixture(snapshot, previous, previous.uuid).inputState,
    ).toBe(input_state);
  },
);

it("maps browse-only status on the first snapshot and on later updates", () => {
  const initial = taskStateFromFixture(
    { ...entry, browse_only: true },
    undefined,
    undefined,
  );
  expect(initial.browseOnly).toBe(true);

  const launchable = taskStateFromFixture(entry, initial, initial.uuid);
  expect(launchable.browseOnly).toBe(false);

  const restricted = taskStateFromFixture(
    { ...entry, browse_only: true },
    launchable,
    launchable.uuid,
  );
  expect(restricted.browseOnly).toBe(true);
});

it("invalidates empty loaded history when a task becomes resumable", () => {
  const previous = {
    ...makeTaskState(tid),
    historyLoaded: true,
  };
  expect(
    taskStateFromFixture(
      { ...entry, isProcessing: true },
      previous,
      previous.uuid,
    ),
  ).toMatchObject({
    uuid: previous.uuid,
    title: entry.title,
    resumable: true,
    historyLoaded: false,
    isProcessing: true,
  });
});

it("keeps a completed empty replay loaded when the task is already resumable", () => {
  const previous = {
    ...makeTaskState(tid),
    resumable: true,
    historyLoaded: true,
    everLoaded: true,
  };
  expect(
    taskStateFromFixture(
      { ...entry, isProcessing: true },
      previous,
      previous.uuid,
    ).historyLoaded,
  ).toBe(true);
});

it("initializes a created task with its workspace and parent relation", () => {
  expect(
    taskStateFromCreated(
      taskCreatedMessage({
        tid,
        workspace: "/workspace",
        project_path: "/workspace/project",
        parent_tid: 2,
        relation_type: "subtask",
      }),
    ),
  ).toMatchObject({
    tid,
    workspace: "/workspace",
    projectPath: "/workspace/project",
    parentTid: 2,
    relationType: "subtask",
    status: "pending",
    alive: false,
    resumable: false,
    historyLoaded: false,
  });
});

type TaskFrame = Parameters<typeof applyTaskControl>[1];

it.each<{ frame: TaskFrame; expected: Partial<TaskState> }>([
  {
    frame: { type: "title_update", tid, title: "New title" },
    expected: { title: "New title" },
  },
  {
    frame: {
      type: "history_operations",
      tid,
      history_operations: {
        fork: { user: "jsonl" },
        undo: { agent_turn: "codex_native" },
      },
    },
    expected: {
      historyOperations: {
        fork: { user: "jsonl" },
        undo: { agent_turn: "codex_native" },
      },
    },
  },
  {
    frame: {
      type: "history_operations",
      tid,
      history_operations: {
        fork: { user: "copilot_native" },
        undo: { agent_turn: "copilot_native" },
      },
    },
    expected: {
      historyOperations: {
        fork: { user: "copilot_native" },
        undo: { agent_turn: "copilot_native" },
      },
    },
  },
  {
    frame: { type: "undo_result", tid, output: "Reverted one turn" },
    expected: { undoResult: { output: "Reverted one turn" } },
  },
])("applies $frame.type", ({ frame, expected }) => {
  expect(applyTaskControl(makeTaskState(tid), frame)).toMatchObject(expected);
});

it.each(["", "Files rewound"])(
  "records partial file undo with output %j even when no undo is applying",
  (output) => {
    const task = applyTaskControl(makeTaskState(tid), {
      type: "undo_result",
      tid,
      output,
      files_skipped: { total: 2, failed_backup: 1 },
    });
    expect(task.undoResult).toEqual({
      output,
      skipped: { total: 2, failedBackup: 1 },
    });
  },
);

it.each([undefined, 2])("maps a failed-backup preview count of %s", (count) => {
  const task = applyTaskControl(
    {
      ...makeTaskState(tid),
      undoPending: {
        anchor: "line:12",
        kind: "requesting",
        requestId: "undo-request",
        retainsPrompt: true,
      },
    },
    {
      type: "undo_preview",
      tid,
      correlation_id: "undo-request",
      can_revert_files: true,
      messages_removed: 3,
      scope: "scope-3",
      count_unit: "history_entries",
      file_changes: {
        files_changed: ["/work/A"],
        insertions: 1,
        deletions: 1,
        ...(count === undefined ? {} : { failed_backup_files: count }),
      },
    },
  );
  expect(task.undoPending).toMatchObject({
    fileChanges: {
      files: ["/work/A"],
      insertions: 1,
      deletions: 1,
      failedBackup: count ?? 0,
    },
  });
});

it("sets and clears the server draft", () => {
  const frame = {
    type: "draft_updated",
    tid,
    rev: 1,
    op: "set",
    text: "Review",
  } as const;
  const task = applyTaskControl(makeTaskState(tid), frame);
  expect(task.serverDraft).toBe("Review");
  expect(
    applyTaskControl(task, { ...frame, rev: 2, text: "" }).serverDraft,
  ).toBeUndefined();
});

it("updates undo counts while retaining the selected target and file options", () => {
  const undoPending = {
    anchor: "line:12",
    kind: "requesting",
    requestId: "undo-request",
    retainsPrompt: true,
  } as const;
  const task = applyTaskControl(
    { ...makeTaskState(tid), undoPending },
    {
      type: "undo_preview",
      tid,
      correlation_id: "undo-request",
      can_revert_files: true,
      messages_removed: 3,
      scope: "scope-3",
      count_unit: "codex_turns",
    },
  );
  expect(task.undoPending).toEqual({
    anchor: undoPending.anchor,
    retainsPrompt: true,
    canRevertFiles: true,
    fileChanges: undefined,
    kind: "codex_turns",
    messagesRemoved: 3,
    scope: "scope-3",
  });
});

const undoBoundaryEvent = {
  ...userEvent,
  history_boundary: { anchor: "line:13", kind: "user" },
} satisfies ItemStartedEvent;
function applyEventPatch(
  task: TaskState,
  boundary: NonNullable<ItemStartedEvent["history_boundary"]> | null,
  { seq = 2, base = 1, ambiguous = false } = {},
) {
  return reduceTaskEvent(
    task,
    { type: "cydo/event_patch", boundary, native_uuid_ambiguous: ambiguous },
    seq,
    undefined,
    { base },
  );
}

it.each<ItemStartedEvent>([
  userEvent,
  {
    ...userEvent,
    uuid: "legacy-command",
    content: [
      {
        type: "text",
        text: "<command-name>/compact</command-name><command-message>compact</command-message><command-args></command-args>",
      },
    ],
    local_command_recovery: { role: "invocation", command: "/compact" },
  },
])(
  "preserves the full wire prompt when applying a boundary patch (%j)",
  (event) => {
    const task = makeTaskState(tid);
    const expected = {
      ...event,
      history_boundary: undoBoundaryEvent.history_boundary,
    };
    const inline = reduceTaskEvent(task, expected, 1, undefined, {
      base: null,
    });
    const original = reduceTaskEvent(task, event, 1, undefined, { base: null });
    const patched = applyEventPatch(original, expected.history_boundary);
    expect(inline.replacementEvents.get(1)).toEqual(expected);
    expect(patched.replacementEvents.get(1)).toEqual(
      inline.replacementEvents.get(1),
    );
    expect(patched.messages).toEqual(original.messages);
    expect(patched.messages[0]?.localCommandRecovery).toEqual(
      event.local_command_recovery,
    );
  },
);

it("preserves the full wire turn stop when applying a boundary patch", () => {
  const started = reduceTaskEvent(
    makeTaskState(tid),
    {
      type: "item/started",
      item_id: "reply",
      item_type: "text",
      text: "Reply",
    },
    0,
    undefined,
    { rowBase: 0 },
  );
  const stop = {
    type: "turn/stop",
    uuid: "reply",
    model: "test-model",
    usage: { input_tokens: 7, output_tokens: 1 },
    extras: { field: "value" },
  } as const;
  const boundary = { kind: "agent_turn", anchor: "reply" } as const;
  const inline = reduceTaskEvent(
    started,
    { ...stop, history_boundary: boundary },
    1,
    undefined,
    { rowBase: 0 },
  );
  const original = reduceTaskEvent(started, stop, 1, undefined, { rowBase: 0 });
  const patched = applyEventPatch(original, boundary);
  expect(inline.replacementEvents.get(1)).toEqual({
    ...stop,
    history_boundary: boundary,
  });
  expect(patched.replacementEvents.get(1)).toEqual(
    inline.replacementEvents.get(1),
  );
});

it("skips a patch targeting a row before the history window", () => {
  const task = { ...makeTaskState(tid), historyWindowStart: 2 };
  const patched = applyEventPatch(task, undoBoundaryEvent.history_boundary, {
    seq: 3,
  });
  expect(patched.replacementEvents.size).toBe(0);
});

it("backfills a boundary after an ambiguous prompt boundary was withheld", () => {
  const original = reduceTaskEvent(
    makeTaskState(tid),
    undoBoundaryEvent,
    1,
    undefined,
    { base: null },
  );
  const withheld = applyEventPatch(original, null, { ambiguous: true });
  expect(withheld.replacementEvents.get(1)).toMatchObject({
    native_uuid_ambiguous: true,
  });
  expect(withheld.replacementEvents.get(1)).not.toHaveProperty(
    "history_boundary",
  );

  const boundary = { kind: "user", anchor: "line:14" } as const;
  const backfilled = applyEventPatch(withheld, boundary, { seq: 3 });
  expect(backfilled.replacementEvents.get(1)).toEqual({
    ...userEvent,
    history_boundary: boundary,
  });
  expect(backfilled.replacementEvents.get(1)).not.toHaveProperty(
    "native_uuid_ambiguous",
  );
});

it("throws when the in-window target of a patch is missing", () => {
  expect(() =>
    applyEventPatch(makeTaskState(tid), undoBoundaryEvent.history_boundary),
  ).toThrow(/seq 1|target 1/);
});

const shownUndoPreview = {
  anchor: "line:12",
  retainsPrompt: false,
  kind: "history_entries",
  canRevertFiles: false,
  messagesRemoved: 2,
  scope: "scope-before",
} satisfies UndoPending;

it.each(["published", "replaced"] as const)(
  "invalidates a ready undo preview when a boundary is %s",
  (action) => {
    const task = { ...makeTaskState(tid), undoPending: shownUndoPreview };
    const next =
      action === "published"
        ? reduceTaskEvent(task, undoBoundaryEvent, 1, undefined, { base: null })
        : applyEventPatch(
            reduceTaskEvent(task, userEvent, 1, undefined, { base: null }),
            undoBoundaryEvent.history_boundary,
          );

    expect(next.undoPending).toEqual({
      kind: "stale",
      anchor: shownUndoPreview.anchor,
      retainsPrompt: false,
      shown: shownUndoPreview,
    });
  },
);

const rootTurnResult = {
  type: "turn/result",
  subtype: "success",
  is_error: false,
  num_turns: 1,
  duration_ms: 1,
  usage: { input_tokens: 1, output_tokens: 1 },
} as const;

it.each([
  { event: { type: "turn/working" } as const, refs: undefined },
  { event: rootTurnResult, refs: { rowBase: null } },
])(
  "invalidates an undo preview on $event.type without a history boundary",
  ({ event, refs }) => {
    const task = { ...makeTaskState(tid), undoPending: shownUndoPreview };
    expect(
      reduceTaskEvent(task, event, undefined, undefined, refs).undoPending,
    ).toMatchObject({
      kind: "stale",
      shown: shownUndoPreview,
    });
    expect(
      reduceTaskEvent(makeTaskState(tid), event, undefined, undefined, refs)
        .undoPending,
    ).toBeUndefined();
  },
);

it("keeps an undo preview ready on a sidechain result", () => {
  const task = { ...makeTaskState(tid), undoPending: shownUndoPreview };
  for (const fields of [
    { parent_tool_use_id: "parent" },
    { is_sidechain: true },
  ]) {
    const event = { ...rootTurnResult, ...fields };
    expect(
      reduceTaskEvent(task, event, undefined, undefined, { rowBase: null })
        .undoPending,
    ).toBe(shownUndoPreview);
  }
});

it("refreshes a non-confirmable preview when Codex history operations name the turn", () => {
  const transitional = { ...shownUndoPreview, scope: "" };
  const task = {
    ...makeTaskState(tid),
    undoPending: transitional,
    historyOperations: { fork: {}, undo: {}, codex_undo_state: "unbound" },
  };
  const same = applyTaskControl(task, {
    type: "history_operations",
    tid,
    history_operations: task.historyOperations,
  });
  expect(same.undoPending).toBe(transitional);
  const updated = applyTaskControl(same, {
    type: "history_operations",
    tid,
    history_operations: { fork: {}, undo: {}, codex_undo_state: "turn:new" },
  });
  expect(updated.undoPending).toMatchObject({
    kind: "stale",
    shown: transitional,
  });
});

it("invalidates an undo preview on a counted append with unchanged history capabilities", () => {
  const task = {
    ...makeTaskState(tid),
    undoPending: shownUndoPreview,
    historyOperations: { fork: { user: "jsonl" }, undo: { user: "jsonl" } },
  } satisfies TaskState;
  const update = {
    type: "history_operations",
    tid,
    history_operations: { ...task.historyOperations },
  } as const;

  const unchanged = applyTaskControl(task, update);
  expect(unchanged.undoPending).toBe(shownUndoPreview);
  expect(
    applyTaskControl(unchanged, { ...update, undo_history_appended: true })
      .undoPending,
  ).toMatchObject({ kind: "stale", shown: shownUndoPreview });
});

it("does not create an undo preview when a boundary arrives", () => {
  const task = makeTaskState(tid);
  expect(
    reduceTaskEvent(task, undoBoundaryEvent, 1, undefined, { base: null })
      .undoPending,
  ).toBe(task.undoPending);
});

it("ignores an invalidated preview response and accepts the refresh", () => {
  const task = {
    ...makeTaskState(tid),
    undoPending: {
      kind: "requesting",
      requestId: "old",
      anchor: shownUndoPreview.anchor,
      retainsPrompt: false,
      shown: shownUndoPreview,
    } as const,
  };
  const stale = reduceTaskEvent(task, undoBoundaryEvent, 1, undefined, {
    base: null,
  });
  expect(stale.undoPending).toEqual({
    kind: "stale",
    anchor: shownUndoPreview.anchor,
    retainsPrompt: false,
    shown: shownUndoPreview,
  });

  const reply = {
    type: "undo_preview",
    tid,
    correlation_id: "old",
    can_revert_files: false,
    messages_removed: 3,
    count_unit: "history_entries",
    scope: "scope-after",
  } satisfies ControlMessage;
  expect(applyTaskControl(stale, reply)).toBe(stale);

  const refreshing = {
    ...stale,
    undoPending: { ...task.undoPending, requestId: "refresh" },
  };
  expect(applyTaskControl(refreshing, reply)).toBe(refreshing);
  const refreshed = applyTaskControl(refreshing, {
    ...reply,
    correlation_id: "refresh",
  });
  expect(refreshed.undoPending).toMatchObject({
    ...shownUndoPreview,
    messagesRemoved: 3,
    scope: "scope-after",
  });
});

it("keeps a confirmed undo pending across a task reload", () => {
  const undoPending = {
    kind: "applying",
    anchor: "line:12",
    requestId: "apply-request",
    retainsPrompt: true,
  } as const;

  const reloaded = applyTaskControl(
    { ...makeTaskState(tid), undoPending },
    { type: "task_reload", tid, reason: "undo" },
  );

  expect(reloaded.undoPending).toEqual(undoPending);
});

it.each([undefined, "preview-request"])(
  "keeps a confirmed undo pending after a result with correlation ID %s",
  (correlation_id) => {
    const undoPending = {
      kind: "applying",
      anchor: "line:12",
      requestId: "apply-request",
      retainsPrompt: true,
    } as const;

    const task = applyTaskControl(
      { ...makeTaskState(tid), undoPending },
      { type: "undo_result", tid, output: "Reverted one turn", correlation_id },
    );

    expect(task.undoPending).toEqual(undoPending);
  },
);

it.each<{
  frame: Extract<
    ControlMessage,
    { type: "ask_user_question" | "permission_prompt" }
  >;
  field: "pendingAskUser" | "pendingPermission";
  expected: object;
}>([
  {
    frame: {
      type: "ask_user_question",
      tid,
      tool_use_id: "ask",
      draft: {
        answers: [{ selectedOptions: [], other: false, customText: "" }],
        comment: "",
      },
      questions: [
        {
          header: "Scope",
          question: "Which files?",
          multiSelect: false,
          options: [{ label: "All", description: "Review every file" }],
        },
      ],
    },
    field: "pendingAskUser",
    expected: {
      toolUseId: "ask",
      draft: {
        answers: [{ selectedOptions: [], other: false, customText: "" }],
        comment: "",
      },
      questions: [
        {
          multiSelect: false,
          header: "Scope",
          question: "Which files?",
          options: [{ label: "All", description: "Review every file" }],
        },
      ],
    },
  },
  {
    frame: {
      type: "permission_prompt",
      draft: { reasonOpen: false, reason: "" },
      tid,
      tool_use_id: "permission",
      allow_for_session: true,
      deny_reason: false,
      tool_name: "commandExecution",
      name: "commandExecution",
      input: { command: "pwd" },
      reason: "Requires approval",
    },
    field: "pendingPermission",
    expected: {
      toolUseId: "permission",
      allowForSession: true,
      denyReason: false,
      draft: { reasonOpen: false, reason: "" },
      toolName: "commandExecution",
      input: { command: "pwd" },
      reason: "Requires approval",
    },
  },
])("sets and clears $frame.type", ({ frame, field, expected }) => {
  const task = applyTaskControl(makeTaskState(tid), frame);
  expect(task[field]).toMatchObject(expected);
  expect(
    applyTaskControl(task, { type: frame.type, tid, tool_use_id: null })[field],
  ).toBeNull();
});

it("starts replay with an empty transcript and counts events carrying history boundaries", () => {
  const task = reduceTaskEvent(makeTaskState(tid), userEvent, 1, undefined, {
    base: null,
  });
  const replay = applyTaskControl(enqueueHistoryRequest(task, "replace"), {
    type: "task_history_start",
    outline: [],
    tid,
    total: 2,
    window_start: 0,
    history_length: 2,
    user_before_window: false,
    epoch: "test-epoch",
    generation: 1,
  });
  expect(replay).toMatchObject({
    historyLoaded: false,
    historyTotal: 2,
    historyReceived: 0,
    messages: [],
  });
  const event = {
    ...userEvent,
    history_boundary: { anchor: "line:12", kind: "user" },
  } as const;
  const received = reduceTaskEvent(replay, event, 1, 1234, { base: null });
  expect(received.historyReceived).toBe(1);
  expect(received.messages).toMatchObject([{ type: "user", seq: 1, ts: 1234 }]);
  expect(received.replacementEvents.get(1)).toEqual(event);
});

it("clears a pending Pi dialog when replacement history fails after reload", () => {
  const loaded = applyTaskControl(
    {
      ...makeTaskState(tid),
      driver: "pi",
      alive: true,
      historyLoaded: true,
      actionRefusals: testTaskActionRefusals,
    },
    {
      type: "agent_dialog",
      tid,
      dialog_id: "input",
      kind: "input",
      title: "Name",
    },
  );
  expect(composer(loaded).agentDialog?.dialog_id).toBe("input");

  const reloading = applyTaskControl(loaded, {
    type: "task_reload",
    tid,
    reason: "exit",
  });
  expect(composer(reloading).agentDialog).toBeUndefined();

  const failed = settleHistoryRequestError(
    enqueueHistoryRequest(reloading, "replace"),
  );
  expect(failed.historyLoaded).toBe(false);
  expect(composer(failed).agentDialog).toBeUndefined();
});

it("resets the transcript on reload and restores omitted prompts when the last FIFO bundle settles", () => {
  const previous = reduceTaskEvent(
    {
      ...makeTaskState(tid),
      driver: "claude",
      alive: true,
      isProcessing: true,
      historyLoaded: true,
    },
    { ...userEvent, pending: true, uuid: "pending-identity" },
  );
  const reload = applyTaskControl(previous, {
    type: "task_reload",
    tid,
    reason: "exit",
  });
  expect(reload).toMatchObject({
    alive: true,
    isProcessing: true,
    historyLoaded: false,
    messages: [],
    preReloadDrafts: [{ text: "Check replay" }],
  });

  const pending = enqueueHistoryRequest(
    enqueueHistoryRequest(reload, "replace"),
    "replace",
  );
  const start = {
    type: "task_history_start",
    outline: [],
    tid,
    total: 0,
    window_start: 0,
    history_length: 0,
    user_before_window: false,
    epoch: "test-epoch",
    generation: 1,
  } satisfies Parameters<typeof applyTaskControl>[1];
  const end = { type: "task_history_end", tid } as const;
  const first = applyTaskControl(applyTaskControl(pending, start), end);
  expect(first).toMatchObject({
    historyRequests: ["replace"],
    preReloadDrafts: reload.preReloadDrafts,
  });
  expect(first.recoveredDrafts).toEqual([]);
  const settled = applyTaskControl(applyTaskControl(first, start), end);
  expect(settled).toMatchObject({
    historyRequests: [],
    historyLoaded: true,
    preReloadDrafts: undefined,
    recoveredDrafts: [{ seq: 1, text: "Check replay" }],
    recoveredDraftSeq: 1,
  });
});

const emptyTaskSnapshot = {
  type: "task_state",
  mcp_status: null,
  tid,
  session_status: null,
  session_status_ts: null,
  permission_mode: null,
  turn_working_ts: null,
  ask_user_question: null,
  permission_prompt: null,
  agent_dialog: null,
  history_operations: null,
  status_file: null,
} satisfies Extract<ControlMessage, { type: "task_state" }>;

const initialMcpSnapshot = {
  live: true,
  observed_at: 123,
  servers: [
    { name: "fixture", state: "connected", native_status: "connected" },
  ],
  toggle_persistence: "profile/.claude.json",
  source: { mcpServers: [{ name: "fixture", status: "connected" }] },
} satisfies McpStatusSnapshot;

function mcpSnapshotStore() {
  const store = new TaskStore();
  const task = makeTaskState(tid);
  store.publish([[task.uuid, task]], "always");
  return {
    store,
    dispatch: (frame: ControlMessage) => {
      dispatchServerFrame(
        { ...frame },
        {
          onControlMessage: (message) => {
            if (
              message.type !== "task_state" &&
              message.type !== "task_mcp_status"
            )
              throw new Error(message.type);
            const current = store.getTask(task.uuid)!;
            store.publish(
              [[task.uuid, applyTaskControl(current, message)]],
              "if-present",
            );
          },
          onTaskMessage: null,
          onUnconfirmedUserMessage: null,
          reportClientError: (message) => {
            throw new Error(message);
          },
        },
      );
    },
  };
}

it("bootstraps the MCP snapshot from task state", () => {
  const { store, dispatch } = mcpSnapshotStore();
  dispatch({ ...emptyTaskSnapshot, mcp_status: initialMcpSnapshot });
  expect(store.getByTid(tid)?.mcpStatus).toEqual(initialMcpSnapshot);
  dispatch(emptyTaskSnapshot);
  expect(store.getByTid(tid)?.mcpStatus).toBeNull();
});

it("replaces the full MCP snapshot on task_mcp_status", () => {
  const { store, dispatch } = mcpSnapshotStore();
  dispatch({ ...emptyTaskSnapshot, mcp_status: initialMcpSnapshot });
  const replacement = {
    live: false,
    observed_at: 456,
    servers: [],
    source: { mcpServers: [] },
  } satisfies McpStatusSnapshot;
  dispatch({ type: "task_mcp_status", tid, snapshot: replacement });
  expect(store.getByTid(tid)?.mcpStatus).toEqual(replacement);
});

it("classifies MCP status as snapshot state", () => {
  expect(taskStateFieldClasses.mcpStatus).toBe("snapshot");
});

const statusFile = {
  path: "/task/STATUS.md",
  text: "# In progress",
  problem: null,
};

it("sets the status file from a task state snapshot", () => {
  const task = applyTaskControl(makeTaskState(tid), {
    ...emptyTaskSnapshot,
    status_file: statusFile,
  });
  expect(task.statusFile).toEqual(statusFile);
});

it("replaces the status file on update and clears it on deletion", () => {
  const previous = { ...makeTaskState(tid), statusFile };
  const replacement = { ...statusFile, text: "# Complete" };
  const updated = applyTaskControl(previous, {
    type: "task_status_file",
    tid,
    status_file: replacement,
  });
  expect(updated.statusFile).toEqual(replacement);

  const deleted = applyTaskControl(updated, {
    type: "task_status_file",
    tid,
    status_file: null,
  });
  expect(deleted.statusFile).toBeNull();
});

it("clears the status file on reload and restores it from the next task state", () => {
  const reloading = applyTaskControl(
    { ...makeTaskState(tid), statusFile },
    {
      type: "task_reload",
      tid,
      reason: "exit",
    },
  );
  expect(reloading.statusFile).toBeNull();
  expect(
    applyTaskControl(reloading, {
      ...emptyTaskSnapshot,
      status_file: statusFile,
    }).statusFile,
  ).toEqual(statusFile);
});

function startEmptyHistory(task: TaskState): TaskState {
  return applyTaskControl(enqueueHistoryRequest(task, "replace"), {
    type: "task_history_start",
    outline: [],
    tid,
    total: 0,
    window_start: 0,
    history_length: 0,
    user_before_window: false,
    epoch: "test-epoch",
    generation: 1,
  });
}

it("preserves the native work signal when history finishes during a prompt", () => {
  let task = startEmptyHistory(makeTaskState(tid));
  dispatchServerFrame(
    { ...emptyTaskSnapshot, turn_working_ts: 1234 },
    {
      onControlMessage: (frame) => {
        if (frame.type !== "task_state") throw new Error(frame.type);
        task = applyTaskControl(task, frame);
      },
      onTaskMessage: null,
      onUnconfirmedUserMessage: null,
      reportClientError: (message) => {
        throw new Error(message);
      },
    },
  );
  expect(
    applyTaskControl(task, { type: "task_history_end", tid }),
  ).toMatchObject({
    isProcessing: false,
    turnWorking: true,
  });
});

it.each(["idle", "turn:changed"] as const)(
  "reconciles an open undo preview against the pre-replay Codex state (%s)",
  (state) => {
    const task = {
      ...makeTaskState(tid),
      historyOperations: { fork: {}, undo: {}, codex_undo_state: "idle" },
      undoPending: shownUndoPreview,
    } satisfies TaskState;
    const boundary = { kind: "user", anchor: "line:12" } as const;
    const replaying = startCheckpointReplay(2, 0, task);
    const original = reduceStoredEvent(
      replaying,
      { ...userEvent, history_boundary: boundary },
      0,
      undefined,
      { base: null },
    );
    expect(original.undoPending).toBe(shownUndoPreview);
    const patched = reduceStoredEvent(
      original,
      { type: "cydo/event_patch", boundary, native_uuid_ambiguous: false },
      1,
      undefined,
      { base: 0 },
    );
    expect(patched.undoPending).toBe(shownUndoPreview);
    expect(patched.replacementEvents.get(0)).toMatchObject({
      history_boundary: boundary,
    });
    const snapshot = applyTaskControl(patched, {
      ...emptyTaskSnapshot,
      history_operations: { fork: {}, undo: {}, codex_undo_state: state },
      turn_working_ts: 1234,
    });
    const finished = applyTaskControl(snapshot, {
      type: "task_history_end",
      tid,
    });
    expect(finished.undoPending).toMatchObject(
      state === "idle"
        ? shownUndoPreview
        : { kind: "stale", shown: shownUndoPreview },
    );
  },
);

const snapshotPermission = {
  tool_use_id: "permission",
  allow_for_session: false,
  deny_reason: true,
  tool_name: "Bash",
  name: "Bash",
  input: { command: "pwd" },
  draft: { reasonOpen: true, reason: "Saved reason" },
};

const snapshotQuestion = {
  tool_use_id: "ask",
  questions: [
    {
      header: "Scope",
      question: "Which files?",
      multiSelect: false,
      options: [{ label: "All", description: "Review every file" }],
    },
  ],
  draft: {
    answers: [{ selectedOptions: ["All"], other: false, customText: "" }],
    comment: "",
  },
};

it("clears every snapshot field when detaching and keeps the history by identity", () => {
  const empty = makeTaskState(tid);
  const loaded = endCheckpointReplay(
    reduceTaskEvent(startCheckpointReplay(1), userEvent, 0, undefined, {
      base: null,
    }),
  );
  const subscribed = applyTaskControl(loaded, {
    ...emptyTaskSnapshot,
    mcp_status: initialMcpSnapshot,
    status_file: statusFile,
    session_status: {
      type: "session/status",
      status: "compacting",
      compact_output_chars: 37,
    },
    session_status_ts: 1234,
    turn_working_ts: 1235,
    permission_mode: "default",
    ask_user_question: snapshotQuestion,
    permission_prompt: snapshotPermission,
    agent_dialog: {
      dialog_id: "pick",
      kind: "select",
      title: "Pick",
      options: ["a"],
    },
    history_operations: {
      fork: {},
      undo: {},
      compact: { mechanism: "claude_command", ready: true },
    },
  });
  const detached = detachTaskHistory(subscribed);
  expect(detached.historyLoaded).toBe(false);
  for (const field of fieldsOfClass("snapshot")) {
    expect(subscribed[field], field).not.toEqual(empty[field]);
    expect(detached[field], field).toEqual(empty[field]);
  }
  for (const field of fieldsOfClass("history", "window"))
    expect(detached[field], field).toBe(subscribed[field]);
});

it("clears stale status, work, prompts and history operations from a null snapshot", () => {
  const previous = applyTaskControl(makeTaskState(tid), {
    ...emptyTaskSnapshot,
    session_status: {
      type: "session/status",
      status: "compacting",
      compact_output_chars: 37,
    },
    session_status_ts: 1234,
    turn_working_ts: 1235,
    ask_user_question: snapshotQuestion,
    permission_prompt: snapshotPermission,
    agent_dialog: {
      dialog_id: "pick",
      kind: "select",
      title: "Pick",
      options: ["a"],
    },
    history_operations: { fork: { user: "jsonl" }, undo: {} },
  });
  expect(previous).toMatchObject({
    sessionStatus: "compacting",
    compactOutputChars: 37,
    turnWorking: true,
    pendingAgentDialog: { dialog_id: "pick", type: "agent_dialog", tid },
    pendingAskUser: { toolUseId: "ask" },
    pendingPermission: { toolUseId: "permission" },
    historyOperations: { fork: { user: "jsonl" } },
  });
  expect(applyTaskControl(previous, emptyTaskSnapshot)).toMatchObject({
    sessionStatus: null,
    compactOutputChars: null,
    turnWorking: false,
    pendingAgentDialog: null,
    pendingAskUser: null,
    pendingPermission: null,
    historyOperations: null,
  });
});

it.each([
  { name: "saved drafts", pendingDraftEdit: undefined, prompts: "same" },
  { name: "unsaved drafts", pendingDraftEdit: "current-edit", prompts: "same" },
  {
    name: "unsaved drafts after task reload",
    pendingDraftEdit: "current-edit",
    prompts: "same",
    reload: true,
  },
  {
    name: "replaced prompts",
    pendingDraftEdit: "current-edit",
    prompts: "new",
  },
  {
    name: "closed prompts",
    pendingDraftEdit: "current-edit",
    prompts: "absent",
  },
] as const)("reconciles $name against the replay snapshot", (scenario) => {
  const { pendingDraftEdit, prompts } = scenario;
  const askDraft = {
    answers: [
      { selectedOptions: [], other: true, customText: "  Unsaved answer  " },
    ],
    comment: "Unsaved comment",
  };
  const permissionDraft = { reasonOpen: true, reason: "  Unsaved reason  " };
  const previous: TaskState = {
    ...makeTaskState(tid),
    pendingAskUser: {
      toolUseId: snapshotQuestion.tool_use_id,
      questions: snapshotQuestion.questions,
      draft: askDraft,
      pendingDraftEdit,
    },
    pendingPermission: {
      allowForSession: false,
      denyReason: true,
      toolUseId: snapshotPermission.tool_use_id,
      toolName: snapshotPermission.name,
      input: snapshotPermission.input,
      draft: permissionDraft,
      pendingDraftEdit,
    },
  };
  const started = startEmptyHistory(
    "reload" in scenario
      ? applyTaskControl(previous, { type: "task_reload", tid, reason: "exit" })
      : previous,
  );
  const snapshot = applyTaskControl(started, {
    ...emptyTaskSnapshot,
    ask_user_question:
      prompts === "absent"
        ? null
        : prompts === "new"
          ? { ...snapshotQuestion, tool_use_id: "new-ask" }
          : snapshotQuestion,
    permission_prompt:
      prompts === "absent"
        ? null
        : prompts === "new"
          ? { ...snapshotPermission, tool_use_id: "new-permission" }
          : snapshotPermission,
  });
  const finished = applyTaskControl(snapshot, {
    type: "task_history_end",
    tid,
  });

  if (prompts === "absent") {
    expect(finished.pendingAskUser).toBeNull();
    expect(finished.pendingPermission).toBeNull();
    return;
  }
  const retainsEdit = prompts === "same" && pendingDraftEdit !== undefined;
  expect(finished.pendingAskUser).toMatchObject({
    toolUseId: prompts === "new" ? "new-ask" : snapshotQuestion.tool_use_id,
    draft: retainsEdit ? askDraft : snapshotQuestion.draft,
  });
  expect(finished.pendingPermission).toMatchObject({
    allowForSession: snapshotPermission.allow_for_session,
    denyReason: snapshotPermission.deny_reason,
    toolUseId:
      prompts === "new" ? "new-permission" : snapshotPermission.tool_use_id,
    draft: retainsEdit ? permissionDraft : snapshotPermission.draft,
  });
  const expectedMarker = retainsEdit ? "current-edit" : undefined;
  expect(finished.pendingAskUser?.pendingDraftEdit).toBe(expectedMarker);
  expect(finished.pendingPermission?.pendingDraftEdit).toBe(expectedMarker);
  if (retainsEdit) {
    expect(finished.pendingAskUser?.draft).toBe(askDraft);
    expect(finished.pendingPermission?.draft).toBe(permissionDraft);
  }
});

it("acknowledges only the prompt draft edit with the matching correlation ID", () => {
  const task: TaskState = {
    ...makeTaskState(tid),
    pendingAskUser: {
      toolUseId: snapshotQuestion.tool_use_id,
      questions: snapshotQuestion.questions,
      draft: snapshotQuestion.draft,
      pendingDraftEdit: "ask-edit",
    },
    pendingPermission: {
      allowForSession: false,
      denyReason: true,
      toolUseId: snapshotPermission.tool_use_id,
      toolName: snapshotPermission.name,
      input: snapshotPermission.input,
      draft: snapshotPermission.draft,
      pendingDraftEdit: "permission-edit",
    },
  };
  const stale = settlePromptDraft(task, "older-edit");
  expect(stale.pendingAskUser?.pendingDraftEdit).toBe("ask-edit");
  expect(stale.pendingPermission?.pendingDraftEdit).toBe("permission-edit");
  const askSaved = settlePromptDraft(stale, "ask-edit");
  expect(askSaved.pendingAskUser?.pendingDraftEdit).toBeUndefined();
  expect(askSaved.pendingAskUser?.draft).toEqual(snapshotQuestion.draft);
  expect(askSaved.pendingPermission?.pendingDraftEdit).toBe("permission-edit");
  const bothSaved = settlePromptDraft(askSaved, "permission-edit");
  expect(bothSaved.pendingPermission?.pendingDraftEdit).toBeUndefined();
  expect(bothSaved.pendingPermission?.draft).toEqual(snapshotPermission.draft);
});

it("does not end the live turn when replaying a historical result", () => {
  const task = applyTaskControl(
    enqueueHistoryRequest(
      { ...makeTaskState(tid), isProcessing: true },
      "replace",
    ),
    {
      type: "task_history_start",
      outline: [],
      tid,
      total: 1,
      window_start: 0,
      history_length: 1,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    },
  );
  expect(
    reduceTaskEvent(
      task,
      {
        type: "turn/result",
        subtype: "success",
        is_error: false,
        num_turns: 1,
        duration_ms: 1,
        usage: { input_tokens: 1, output_tokens: 1 },
      },
      0,
      undefined,
      { rowBase: null },
    ),
  ).toMatchObject({ isProcessing: true, historyReceived: 1 });
});

it("keeps the processing status when history finishes during a turn", () => {
  const task = {
    ...makeTaskState(tid),
    isProcessing: true,
    sessionStatus: "compacting",
    turnWorking: true,
  };
  const snapshot = applyTaskControl(startEmptyHistory(task), {
    ...emptyTaskSnapshot,
    session_status: { type: "session/status", status: "compacting" },
    session_status_ts: 1234,
    turn_working_ts: 1235,
  });
  expect(
    applyTaskControl(snapshot, { type: "task_history_end", tid }),
  ).toMatchObject({
    sessionStatus: "compacting",
    turnWorking: true,
  });
});

it("displays only the echo after an identity-less receipt", () => {
  const task = makeTaskState(tid);
  const acknowledged = reduceUnconfirmedUserMessage(task, userEvent);
  expect(acknowledged).toBe(task);
  const echoed = reduceTaskEvent(
    acknowledged,
    userEvent,
    undefined,
    undefined,
    { base: null },
  );
  expect(echoed.messages).toHaveLength(1);
  expect(echoed.messages[0]?.rawSource).toEqual(userEvent);
});

describe("Claude queue acknowledgement", () => {
  const acknowledgement: ItemStartedEvent = {
    type: "item/started",
    item_id: "",
    item_type: "user_message",
    pending: true,
  };
  const makeReceipt = (agentAcked = false) =>
    reduceUnconfirmedUserMessage(
      makeTaskState(tid),
      userEvent,
      "nonce",
      "native",
      agentAcked,
      10,
      "nonce",
      null,
    );
  const acknowledge = (task: ReturnType<typeof makeTaskState>, base = 10) =>
    reduceUnconfirmedUserMessage(
      task,
      acknowledgement,
      undefined,
      "native",
      true,
      12,
      "nonce",
      base,
    );

  it("moves the stdin receipt to stage 2 and points View source at the acknowledgement", () => {
    const pending = makeReceipt();
    expect(pending.messages[0]?.ackState).toBe(3);
    const acknowledged = acknowledge(pending);
    expect(acknowledged.messages).toMatchObject([
      {
        originSeq: 10,
        seq: 12,
        nonce: "nonce",
        content: userEvent.content,
        pending: true,
        isProvisional: true,
        ackState: 2,
        rawSource: {
          seq: 12,
          base: 10,
          agent_acked: true,
          unconfirmedUserEvent: acknowledgement,
        },
      },
    ]);
  });

  it("leaves a settled row unchanged", () => {
    const settled = reduceTaskEvent(
      makeReceipt(),
      { ...userEvent, uuid: "native", is_replay: true },
      11,
      undefined,
      { base: 10 },
    );
    expect(settled.messages[0]?.pending).toBeUndefined();
    expect(acknowledge(settled, 11).messages).toBe(settled.messages);
  });

  it("leaves an already acknowledged row unchanged", () => {
    const acknowledged = makeReceipt(true);
    expect(acknowledged.messages[0]?.ackState).toBe(2);
    expect(acknowledge(acknowledged).messages).toBe(acknowledged.messages);
  });

  it("does not create a row for a base before the window", () => {
    const windowed = {
      ...makeTaskState(tid),
      historyLoaded: true,
      historyWindowStart: 11,
    };
    expect(acknowledge(windowed).messages).toBe(windowed.messages);
  });
});

it("leaves a receipt row unchanged when a later receipt carries no acknowledgement", () => {
  const task = makeTaskState(tid);
  const pending = reduceUnconfirmedUserMessage(
    task,
    userEvent,
    "nonce-1",
    "shared-native",
    false,
    10,
    undefined,
    null,
  );
  expect(pending.messages).toMatchObject([
    { nonce: "nonce-1", ackState: 3, originSeq: 10 },
  ]);
  expect(
    reduceUnconfirmedUserMessage(
      pending,
      userEvent,
      "nonce-2",
      "shared-native",
      false,
      11,
      undefined,
      10,
    ).messages,
  ).toBe(pending.messages);

  expect(() =>
    reduceUnconfirmedUserMessage(
      pending,
      userEvent,
      "nonce-1",
      undefined,
      true,
      11,
      undefined,
      10,
    ),
  ).toThrow("Duplicate user receipt for browser nonce nonce-1");

  const windowed = { ...task, historyLoaded: true, historyWindowStart: 10 };
  expect(
    reduceUnconfirmedUserMessage(
      windowed,
      userEvent,
      "nonce-1",
      undefined,
      true,
      11,
      undefined,
      9,
    ),
  ).toMatchObject({ messages: windowed.messages });
  expect(() =>
    reduceUnconfirmedUserMessage(
      windowed,
      userEvent,
      "nonce-1",
      undefined,
      true,
      11,
      undefined,
      10,
    ),
  ).toThrow("History base 10 does not match receipt user row origin undefined");
});

it("maps and clears a held End in task snapshots", () => {
  const snapshot = { ...entry, end_requested: true };
  const initiallyHeld = taskStateFromFixture(snapshot, undefined, undefined);
  expect(initiallyHeld.endRequested).toBe(true);
  expect(taskStateFromFixture(entry, undefined, undefined).endRequested).toBe(
    false,
  );

  const existing = makeTaskState(tid);
  const updated = taskStateFromFixture(snapshot, existing, existing.uuid);
  expect(updated.endRequested).toBe(true);
  expect(taskStateFromFixture(entry, updated, updated.uuid).endRequested).toBe(
    false,
  );
});

it("ignores live stored rows before the loaded window", () => {
  const task = {
    ...makeTaskState(7),
    historyWindowStart: 10,
    historyLoaded: true,
  };
  const event = {
    type: "item/started",
    item_type: "user_message",
    item_id: "older-prompt",
    content: [{ type: "text", text: "older prompt" }],
  } satisfies ItemStartedEvent;
  expect(reduceTaskEvent(task, event, 9, undefined, { base: null })).toBe(task);
  expect(
    reduceUnconfirmedUserMessage(
      task,
      event,
      "nonce",
      undefined,
      true,
      9,
      undefined,
      null,
    ),
  ).toMatchObject({ messages: task.messages });
});

it("maps ordered draft image metadata from a task snapshot", () => {
  const images = [
    { id: "z", name: "photo.png", media_type: "image/png" },
    { id: "a", name: "scan.heic", media_type: "image/jpeg" },
  ];
  const task = taskStateFromFixture(
    { ...entry, draft_images: { images, seq: 1 } },
    undefined,
    undefined,
  );
  expect(task.serverDraftImages).toEqual({ images, seq: 1 });
});

it("replaces the full draft image list when the server broadcasts an update", () => {
  const oldImage = { id: "old", name: "old.png", media_type: "image/png" };
  const image = { id: "new", name: "new.gif", media_type: "image/gif" };
  const task = {
    ...makeTaskState(tid),
    serverDraftImages: { images: [oldImage], seq: 1 },
  };
  const updated = applyTaskControl(task, {
    type: "draft_images_updated",
    tid,
    draft_images: { images: [image], seq: 2 },
  });
  expect(updated.serverDraftImages).toEqual({ images: [image], seq: 2 });
  expect(
    applyTaskControl(updated, {
      type: "draft_images_updated",
      tid,
      draft_images: { images: [], seq: 2 },
    }).serverDraftImages,
  ).toEqual({ images: [], seq: 2 });
  expect(() =>
    applyTaskControl(updated, {
      type: "draft_images_updated",
      tid,
      draft_images: { images: [], seq: 1 },
    }),
  ).toThrow("Draft image sequence went backwards");
});

const browserNonce = "browser-nonce";
it.each(submissionIdentityCases(browserNonce))(
  "uses only the browser nonce to recognize a stored submission after $name",
  ({ name, settles, frames }) => {
    let task = makeTaskState(tid);
    for (const frame of frames) {
      dispatchServerFrame(
        { tid, ...frame },
        {
          onControlMessage: null,
          reportClientError: (message) => {
            throw new Error(message);
          },
          onTaskMessage: (_tid, event, seq, ts, refs) => {
            task = reduceTaskEvent(task, event, seq, ts, refs);
          },
          onUnconfirmedUserMessage: (_tid, ...args) => {
            task = reduceUnconfirmedUserMessage(task, ...args);
          },
        },
      );
    }
    if (name === "steering consumption native_uuid") {
      expect(task.messages.find((row) => row.originSeq === 1)).toMatchObject({
        nativeSubmissionUuid: browserNonce,
        expectedNativeUuid: browserNonce,
      });
    }
    const root = task.storedSubmissions;
    expect(recordStoredSubmission(root, browserNonce, "echo") === root).toBe(
      settles,
    );
  },
);

it.each([
  { windowStart: 0, expectedFrames: 2 },
  { windowStart: 2, expectedFrames: 1 },
])(
  "counts a replayed boundary patch at window start $windowStart",
  ({ windowStart, expectedFrames }) => {
    const replay = applyTaskControl(
      enqueueHistoryRequest(makeTaskState(tid), "replace"),
      {
        type: "task_history_start",
        outline: [],
        tid,
        total: expectedFrames,
        window_start: windowStart,
        history_length: 3,
        user_before_window: windowStart > 0,
        epoch: "test-epoch",
        generation: 1,
      },
    );
    const beforePatch =
      windowStart === 0
        ? reduceTaskEvent(replay, userEvent, 1, undefined, { base: null })
        : replay;
    const afterPatch = applyEventPatch(
      beforePatch,
      undoBoundaryEvent.history_boundary,
    );
    expect(afterPatch.replacementEvents.has(1)).toBe(windowStart === 0);
    expect(afterPatch.historyReceived).toBe(expectedFrames);
  },
);

const lineage = { epoch: "0123456789abcdef0123456789abcdef", generation: 1 };

function startCheckpointReplay(
  length: number,
  windowStart = 0,
  task = makeTaskState(tid),
) {
  return applyTaskControl(enqueueHistoryRequest(task, "replace"), {
    type: "task_history_start",
    outline: [],
    tid,
    ...lineage,
    total: length - windowStart,
    history_length: length,
    window_start: windowStart,
    user_before_window: windowStart > 0,
  });
}

it("ignores a compact summary patch targeting a row before the history window", () => {
  const state = { ...makeTaskState(tid), historyWindowStart: 2 };
  const patched = reduceTaskEvent(
    state,
    {
      type: "cydo/event_patch",
      boundary: null,
      native_uuid_ambiguous: false,
      isCompactSummary: true,
    },
    2,
    undefined,
    { base: 1 },
  );
  expect(patched).toBe(state);
});

it("replays a folded compact summary followed by its patch idempotently", () => {
  const summary = { ...userEvent, is_synthetic: true, isCompactSummary: true };
  const folded = reduceTaskEvent(
    startCheckpointReplay(2),
    summary,
    0,
    undefined,
    {
      base: null,
    },
  );
  const patched = reduceTaskEvent(
    folded,
    {
      type: "cydo/event_patch",
      boundary: null,
      native_uuid_ambiguous: false,
      isCompactSummary: true,
    },
    1,
    undefined,
    { base: 0 },
  );

  expect(folded.messages).toMatchObject([{ seq: 0, isCompactSummary: true }]);
  expect(patched.messages).toEqual(folded.messages);
  expect(patched.replacementEvents.get(0)).toEqual(summary);
});

it.each([
  ["boundary first", false],
  ["enrichment first", false],
  ["boundary first", undefined],
  ["enrichment first", undefined],
] as const)(
  "replays a folded compact summary with %s and historical flag %s",
  (order, previousFlag) => {
    const boundary = undoBoundaryEvent.history_boundary;
    const summary = {
      ...userEvent,
      history_boundary: boundary,
      isCompactSummary: true,
    };
    const boundaryEventPatch = {
      type: "cydo/event_patch",
      boundary,
      native_uuid_ambiguous: false,
      ...(previousFlag === undefined ? {} : { isCompactSummary: previousFlag }),
    } as const;
    const enrichmentPatch = { ...boundaryEventPatch, isCompactSummary: true };
    const patches =
      order === "boundary first"
        ? [boundaryEventPatch, enrichmentPatch]
        : [enrichmentPatch, boundaryEventPatch];
    let replay = reduceTaskEvent(
      startCheckpointReplay(3),
      summary,
      0,
      undefined,
      { base: null },
    );
    for (const [index, patch] of patches.entries()) {
      replay = reduceTaskEvent(replay, patch, index + 1, undefined, {
        base: 0,
      });
      expect(replay.messages).toMatchObject([
        { seq: 0, isCompactSummary: true },
      ]);
      expect(replay.replacementEvents.get(0)).toEqual(summary);
    }
    expect(endCheckpointReplay(replay).historyCheckpoint?.length).toBe(3);
  },
);

function endCheckpointReplay(task: TaskState) {
  return applyTaskControl(task, { type: "task_history_end", tid });
}

it("publishes a checkpoint only when a full replay ends and invalidates it on start and reload", () => {
  const started = startCheckpointReplay(0);
  expect(started.historyCheckpoint).toBeUndefined();
  const loaded = endCheckpointReplay(started);
  expect(loaded.historyCheckpoint).toEqual({
    ...lineage,
    length: 0,
    window_start: 0,
  });
  const replacing = startCheckpointReplay(0, 0, loaded);
  expect(replacing.historyCheckpoint).toBeUndefined();
  for (const task of [loaded, replacing]) {
    const reloaded = applyTaskControl(task, {
      type: "task_reload",
      tid,
      reason: "exit",
    });
    expect(reloaded.historyCheckpoint).toBeUndefined();
    expect(reloaded.pendingCheckpoint).toBeUndefined();
  }
});

it.each(["reconnect", "same socket"] as const)(
  "preserves the prefix and advances only through applied resume frames on %s",
  (mode) => {
    const textStart = {
      type: "item/started",
      item_type: "text",
      item_id: "stream",
      content: [],
    } as const;
    const delta = {
      type: "item/delta",
      item_id: "stream",
      delta_type: "text_delta",
      content: "é",
    } as const;
    const started = reduceStoredEvent(
      startCheckpointReplay(2),
      { ...textStart, content: [] },
      0,
      0,
      { rowBase: 0 },
    );
    const loaded = endCheckpointReplay(
      reduceStoredEvent(started, delta, 1, 0, { base: 0 }, 2),
    );
    expect(loaded.historyCheckpoint).toEqual({
      ...lineage,
      length: 2,
      window_start: 0,
      cursor: 2,
    });

    const resumed = applyTaskControl(
      enqueueHistoryRequest(
        mode === "reconnect"
          ? seedRetainedTask(makeTaskState(tid), stashHistory(loaded))
          : loaded,
        "resume",
      ),
      {
        type: "task_history_resume",
        outline: [],
        tid,
        ...lineage,
        from_length: 2,
        history_length: 3,
      },
    );
    expect(resumed.resume?.phase).toBe("applying");
    expect(resumed.messages).toBe(loaded.messages);
    const partial = reduceStoredEvent(
      resumed,
      { ...delta, content: "😀" },
      1,
      1,
      { base: 0 },
      6,
    );
    expect(partial.historyCheckpoint).toEqual({
      ...lineage,
      length: 2,
      window_start: 0,
      cursor: 6,
    });
    expect(() =>
      reduceStoredEvent(partial, delta, 1, 1, { base: 0 }, 6),
    ).toThrow(/sequence/);
    const next = reduceStoredEvent(partial, userEvent, 2, 2, { base: null });
    expect(next.historyCheckpoint).toEqual({
      ...lineage,
      length: 3,
      window_start: 0,
    });
    expect(endCheckpointReplay(next)).toMatchObject({
      historyLoaded: true,
      historyRequests: [],
      resume: undefined,
    });
  },
);

it("rejects a resume header that disagrees with the loaded checkpoint", () => {
  const loaded = endCheckpointReplay(startCheckpointReplay(0));
  const pending = enqueueHistoryRequest(loaded, "resume");
  expect(() =>
    applyTaskControl(pending, {
      type: "task_history_resume",
      outline: [],
      tid,
      ...lineage,
      from_length: 1,
      history_length: 1,
    }),
  ).toThrow("Resume header does not match the history checkpoint");
});

it("replaces a loaded prefix when a resume falls back to full replay", () => {
  const loaded = endCheckpointReplay(
    reduceStoredEvent(startCheckpointReplay(1), userEvent, 0, 0, {
      base: null,
    }),
  );
  expect(loaded.messages).toHaveLength(1);
  const event = { ...userEvent, uuid: "replacement" };
  const generation = lineage.generation + 1;
  const replay = applyTaskControl(enqueueHistoryRequest(loaded, "resume"), {
    type: "task_history_start",
    outline: [],
    tid,
    ...lineage,
    generation,
    total: 1,
    history_length: 1,
    window_start: 0,
    user_before_window: false,
  });
  const rebuilt = endCheckpointReplay(
    reduceStoredEvent(replay, event, 0, 0, { base: null }),
  );
  expect(rebuilt.messages).toMatchObject([{ uuid: "replacement" }]);
  expect(rebuilt.historyCheckpoint).toMatchObject({
    generation,
    length: 1,
  });
});

it.each(["before", "after"] as const)(
  "does not retain an import preview promoted %s the bundle ends",
  (when) => {
    const preview = reduceTaskEvent(
      applyTaskControl(
        enqueueHistoryRequest(
          { ...makeTaskState(tid), status: "importable" },
          "replace",
        ),
        {
          type: "task_history_start",
          outline: [],
          tid,
          ...lineage,
          total: 1,
          window_start: 0,
          history_length: 1,
          user_before_window: false,
        },
      ),
      userEvent,
      0,
      undefined,
      { base: null },
    );
    const promote = (task: TaskState) =>
      taskStateFromFixture(
        { ...entry, status: "completed", workspace: "local" },
        task,
        task.uuid,
      );
    const promoted =
      when === "before"
        ? endCheckpointReplay(promote(preview))
        : promote(endCheckpointReplay(preview));
    expect(promoted.historyLoaded).toBe(true);
    expect(promoted.historyCheckpoint).toBeUndefined();
    expect(stashOf(promoted)).toBeUndefined();
  },
);

it("ignores pre-window rows and throws on a live sequence gap", () => {
  const stderr = { type: "process/stderr", text: "first" } as const;
  const loaded = endCheckpointReplay(
    reduceTaskEvent(startCheckpointReplay(2, 1), stderr, 1),
  );
  const omitted = reduceTaskEvent(
    loaded,
    { ...userEvent, item_id: "omitted" },
    0,
    undefined,
    { base: null },
  );
  expect(omitted.messages).toBe(loaded.messages);
  expect(omitted.historyCheckpoint).toBe(loaded.historyCheckpoint);
  const next = reduceTaskEvent(omitted, { ...stderr, text: "second" }, 2);
  expect(next.messages).toMatchObject([
    { seq: [1, 2], content: [{ type: "text", text: "first\nsecond" }] },
  ]);
  expect(() =>
    reduceTaskEvent(loaded, { ...userEvent, item_id: "gap" }, 3),
  ).toThrow(/sequence/);
});

it.each(["receipt", "echo"] as const)(
  "handles a pre-window %s without changing the stored projection",
  (kind) => {
    const stderr = { type: "process/stderr", text: "first" } as const;
    const loaded = endCheckpointReplay(
      reduceTaskEvent(startCheckpointReplay(2, 1), stderr, 1),
    );
    const nonce = "pre-window-submission";
    const settled =
      kind === "receipt"
        ? reduceUnconfirmedUserMessage(
            loaded,
            userEvent,
            nonce,
            undefined,
            true,
            0,
            undefined,
            null,
          )
        : reduceTaskEvent(
            loaded,
            { ...userEvent, browser_nonce: nonce },
            0,
            undefined,
            { base: null },
          );
    expect(settled.messages).toEqual(loaded.messages);
    expect(settled.historyCheckpoint).toBe(loaded.historyCheckpoint);
    const next = reduceTaskEvent(settled, { ...stderr, text: "second" }, 2);
    expect(next.messages).toMatchObject([
      { seq: [1, 2], content: [{ type: "text", text: "first\nsecond" }] },
    ]);
  },
);

it("matches continuous idle permission mode and the open prompt across history bundles", () => {
  const init: SystemInitMessage = {
    type: "session/init",
    model: "claude-sonnet",
    agent_version: "1.0.0",
    session_id: "sid-1",
    cwd: "/tmp/project",
    tools: [],
    permission_mode: "default",
    agent: "claude",
  };
  const replayRows = (task: TaskState) =>
    reduceTaskEvent(reduceStoredEvent(task, init, 0), userEvent, 1, undefined, {
      base: null,
    });
  const idle = endCheckpointReplay(
    applyTaskControl(replayRows(startCheckpointReplay(2)), emptyTaskSnapshot),
  );
  const status = {
    type: "session/status",
    permission_mode: "acceptEdits",
  } as const;
  const live = applyTaskControl(reduceStoredEvent(idle, status), {
    ...snapshotQuestion,
    type: "ask_user_question",
    tid,
  });
  const finish = (task: TaskState) =>
    endCheckpointReplay(
      applyTaskControl(task, {
        ...emptyTaskSnapshot,
        permission_mode: "acceptEdits",
        ask_user_question: snapshotQuestion,
      }),
    );
  const resumed = applyTaskControl(
    enqueueHistoryRequest(
      seedRetainedTask(makeTaskState(tid), stashHistory(idle)),
      "resume",
    ),
    {
      type: "task_history_resume",
      outline: [],
      tid,
      ...lineage,
      from_length: 2,
      history_length: 2,
    },
  );
  const window = finish(
    reduceTaskEvent(startCheckpointReplay(2, 1), userEvent, 1, undefined, {
      base: null,
    }),
  );
  const expanded = applyTaskControl(enqueueHistoryRequest(window, "expand"), {
    type: "task_history_start",
    outline: [],
    tid,
    ...lineage,
    total: 2,
    history_length: 2,
    window_start: 0,
    user_before_window: false,
  });
  const comparable = ({
    sessionInfo,
    model,
    sessionStatus,
    livePermissionMode,
    pendingAskUser,
  }: TaskState) => ({
    sessionInfo,
    model,
    sessionStatus,
    livePermissionMode,
    pendingAskUser,
  });
  expect(live).toMatchObject({
    sessionStatus: null,
    livePermissionMode: "acceptEdits",
    pendingAskUser: { toolUseId: snapshotQuestion.tool_use_id },
  });
  expect(comparable(finish(replayRows(startCheckpointReplay(2))))).toEqual(
    comparable(live),
  );
  expect(
    comparable(finish(replayRows(startCheckpointReplay(2, 0, live)))),
  ).toEqual(comparable(live));
  expect(comparable(finish(resumed))).toEqual(comparable(live));
  expect(comparable(finish(replayRows(expanded)))).toEqual(comparable(live));
  expect(
    applyTaskControl(live, emptyTaskSnapshot).livePermissionMode,
  ).toBeUndefined();
});

it.each([
  {
    type: "turn/result",
    subtype: "success",
    is_error: false,
    num_turns: 1,
    duration_ms: 1,
    usage: { input_tokens: 1, output_tokens: 1 },
  },
  { type: "process/exit", code: 0 },
] as const)(
  "preserves catalog processing through historical $type inside a resume bundle",
  (event) => {
    const loaded = endCheckpointReplay(
      startCheckpointReplay(0, 0, {
        ...makeTaskState(tid),
        isProcessing: true,
      }),
    );
    const started = applyTaskControl(
      enqueueHistoryRequest(
        seedRetainedTask(
          {
            ...makeTaskState(tid),
            isProcessing: true,
            undoPending: shownUndoPreview,
          },
          stashHistory(loaded),
        ),
        "resume",
      ),
      {
        type: "task_history_resume",
        outline: [],
        tid,
        ...lineage,
        from_length: 0,
        history_length: 1,
      },
    );
    const refs = event.type === "turn/result" ? { rowBase: null } : undefined;
    const suffix = reduceTaskEvent(started, event, 0, undefined, refs);
    const completed = endCheckpointReplay(
      applyTaskControl(suffix, { ...emptyTaskSnapshot, turn_working_ts: 1235 }),
    );
    expect(completed).toMatchObject({
      historyCheckpoint: { ...lineage, length: 1, window_start: 0 },
      isProcessing: true,
      turnWorking: true,
      undoPending: shownUndoPreview,
    });
    expect(
      reduceTaskEvent(completed, event, 1, undefined, refs).isProcessing,
    ).toBe(true);
  },
);

it.each([
  [
    "loaded projection",
    { historyCheckpoint: { ...lineage, length: 0, window_start: 0 } },
  ],
  [
    "full replay",
    { pendingCheckpoint: { ...lineage, length: 0, window_start: 0 } },
  ],
  [
    "unloaded projection",
    {
      resume: {
        phase: "awaiting",
        candidate: stashHistory(endCheckpointReplay(startCheckpointReplay(0))),
      },
      historyLoaded: true,
    },
  ],
  ["active reply", { resume: { phase: "applying", historyLength: 0 } }],
  ["at the head", { historyRequests: ["replace", "resume"] }],
] as const)(
  "rejects an invalid history sync state requiring %s",
  (error, fields) => {
    expect(() => {
      assertHistorySync({ ...makeTaskState(tid), ...fields });
    }).toThrow(error);
  },
);

it("keeps an awaiting candidate across catalog updates and a second disconnect", () => {
  const loaded = endCheckpointReplay(startCheckpointReplay(0));
  const candidate = stashOf(loaded)!;
  const entry = taskListEntry({
    tid,
    alive: true,
    resumable: true,
    agent_bound: true,
    isProcessing: false,
    browse_only: false,
    child_count: 0,
  });
  const update = (task: TaskState) => {
    const next = taskStateFromFixture(entry, task, task.uuid);
    assertHistorySync(next);
    return next;
  };
  expect(update(loaded).historyLoaded).toBe(true);
  const awaiting = update(
    enqueueHistoryRequest(
      seedRetainedTask(
        taskStateFromFixture(entry, undefined, loaded.uuid),
        candidate,
      ),
      "resume",
    ),
  );
  expect(stashOf(awaiting)?.history).toBe(candidate.history);
  const applying = update(
    applyTaskControl(awaiting, {
      type: "task_history_resume",
      outline: [],
      tid,
      ...lineage,
      from_length: 0,
      history_length: 0,
    }),
  );
  expect(update(endCheckpointReplay(applying)).historyLoaded).toBe(true);

  const fallback = applyTaskControl(awaiting, {
    type: "task_history_start",
    outline: [],
    tid,
    ...lineage,
    total: 0,
    history_length: 0,
    window_start: 0,
    user_before_window: false,
  });
  assertHistorySync(fallback);
  expect(fallback.resume).toBeUndefined();
  const rejected = settleHistoryRequestError(awaiting);
  assertHistorySync(rejected);
  expect(rejected).toMatchObject({
    resume: undefined,
    historyLoaded: false,
    historyRequests: [],
  });
});

it("restashes validated history without carrying over recovered drafts", () => {
  const loaded = endCheckpointReplay(
    reduceTaskEvent(startCheckpointReplay(1), userEvent, 0, undefined, {
      base: null,
    }),
  );
  const before = appendRecoveredDraft(loaded, "Already acknowledged");
  const candidate = stashOf(before)!;
  const awaiting = enqueueHistoryRequest(
    seedRetainedTask(makeTaskState(tid), candidate),
    "resume",
  );
  const restashed = stashOf(awaiting)!;
  expect(restashed.history).toBe(candidate.history);
  expect(restashed.history.messages).toEqual(loaded.messages);
  expect(awaiting.messages).toEqual([]);
  expect(awaiting.recoveredDrafts).toEqual([]);
  expect(awaiting.recoveredDraftSeq).toBe(0);
});

describe("a full replay with an unsaved answer being sent", () => {
  const dialog = { dialog_id: "a", kind: "form" as const, title: "" };
  const draft = { name: "typed" };
  const replayed = () =>
    resetTaskForHistoryReplay(
      {
        ...makeTaskState(tid),
        pendingAgentDialog: {
          type: "agent_dialog" as const,
          tid,
          ...dialog,
          draft,
          pendingDraftEdit: "c1",
          sending: "submitted" as const,
        },
      },
      0,
    );

  it("keeps the edit and its queued save when the dialog is still open", () => {
    const next = applyTaskControl(replayed(), {
      ...emptyTaskSnapshot,
      agent_dialog: dialog,
    });
    // The queued save is cancelled if the draft object changes.
    expect(next.pendingAgentDialog?.draft).toBe(draft);
    expect(next.pendingAgentDialog?.pendingDraftEdit).toBe("c1");
    expect(next.pendingAgentDialog?.sending).toBeUndefined();
  });

  it("drops the dialog when it has been settled", () => {
    expect(
      applyTaskControl(replayed(), emptyTaskSnapshot).pendingAgentDialog,
    ).toBeNull();
  });
});

it("shows a snapshot's dialog as not being sent", () => {
  const dialog = {
    dialog_id: "a",
    kind: "form" as const,
    title: "",
    deadline_ms: 5,
  };
  const next = applyTaskControl(
    {
      ...makeTaskState(tid),
      pendingAgentDialog: {
        type: "agent_dialog",
        tid,
        sending: "submitted",
        draft: {},
        ...dialog,
      },
    },
    { ...emptyTaskSnapshot, agent_dialog: dialog },
  );
  expect(next.pendingAgentDialog).toEqual({
    type: "agent_dialog",
    tid,
    draft: {},
    ...dialog,
  });
});

it("keeps a dialog's unsaved draft over a snapshot of the same dialog", () => {
  const dialog = { dialog_id: "a", kind: "form" as const, title: "" };
  const task = {
    ...makeTaskState(tid),
    pendingAgentDialog: {
      type: "agent_dialog" as const,
      tid,
      ...dialog,
      draft: { name: "mine" },
      pendingDraftEdit: "c1",
    },
  };
  const next = applyTaskControl(task, {
    ...emptyTaskSnapshot,
    agent_dialog: { ...dialog, draft: { name: "theirs" } },
  });
  expect(next.pendingAgentDialog).toEqual(task.pendingAgentDialog);
});
