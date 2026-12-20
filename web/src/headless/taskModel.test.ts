import {
  taskListEntry,
  taskCreatedMessage,
} from "../testFixtures/controlMessages";
import {
  measureBatchCopies,
  receiptAndCancellation,
} from "../test-support/receiptCopyWorkload";
import { describe, expect, it } from "vitest";
import {
  PROTOCOL_FINGERPRINT,
  type ItemStartedEvent,
} from "../generated/protocol";
import type { TaskListEntry } from "../protocol";
import type { TaskState } from "../types";
import { TaskModel } from "./taskModel";
import { testTaskCapabilities } from "../testFixtures/taskCapabilities";

function userMessage(text: string): ItemStartedEvent {
  return {
    type: "item/started",
    item_type: "user_message",
    item_id: "user-1",
    content: [{ type: "text", text }],
  };
}

describe("TaskModel", () => {
  it.each(["drain", "sent"] as const)(
    "keeps the authoritative composer through an outbox %s update",
    (op) => {
      const model = new TaskModel();
      const tid = 1;
      const draft = "Previously saved composer";
      const item = { id: "sealed-item", text: "Sealed prompt", images: [] };
      const before = [
        { ...item, state: op === "drain" ? "queued" : "sending" } as const,
      ];
      const after =
        op === "drain" ? [{ ...item, state: "sending" } as const] : [];
      model.applyControl({
        type: "task_updated",
        task: taskListEntry({ tid, draft, draft_rev: 1, outbox: before }),
      });
      const { uuid } = model.tasks.get(tid)!;

      model.applyControl({
        type: "draft_updated",
        tid,
        rev: 1,
        op,
        text: draft,
        outbox: after,
      });

      expect(model.tasks.get(tid)?.outbox).toEqual(after);
      expect(model.draftStore.read(uuid)).toBe(draft);
    },
  );

  it("finds child IDs by both parent and relation", () => {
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
        relation_type: "subtask",
      }),
    );
    model.applyControl(
      taskCreatedMessage({
        tid: 3,
        parent_tid: 1,
        relation_type: "continuation",
      }),
    );
    model.applyControl(
      taskCreatedMessage({
        tid: 4,
        parent_tid: 2,
        relation_type: "subtask",
      }),
    );

    expect(model.childTids(1, "subtask")).toEqual([2]);
    expect(model.childTids(1, "continuation")).toEqual([3]);
    expect(model.childTids(2, "subtask")).toEqual([4]);
    expect(model.childTids(3, "subtask")).toEqual([]);
  });

  it("reduces events into separate task transcripts even when sequence numbers coincide", () => {
    const model = new TaskModel();
    model.applyEvent(1, userMessage("Parent prompt"), 1, 1000, { base: null });
    model.applyEvent(2, userMessage("Child prompt"), 1, 2000, { base: null });

    expect(model.tasks.get(1)?.messages).toMatchObject([
      { type: "user", content: [{ text: "Parent prompt" }], seq: 1, ts: 1000 },
    ]);
    expect(model.tasks.get(2)?.messages).toMatchObject([
      { type: "user", content: [{ text: "Child prompt" }], seq: 1, ts: 2000 },
    ]);
  });

  it("rejects a stored echo with an invalid predecessor before updating the task", () => {
    const model = new TaskModel();
    model.applyEvent(1, userMessage("Existing prompt"), 1, undefined, {
      base: null,
    });
    const previous = model.tasks.get(1);
    expect(() => {
      model.applyEvent(1, userMessage("Invalid echo"), 2, undefined, {
        base: 2,
      });
    }).toThrow("Invalid history base reference (base)");
    expect(model.tasks.get(1)).toBe(previous);
  });

  it("rebuilds the transcript on replay while preserving task metadata", () => {
    const model = new TaskModel();
    model.applyControl({
      type: "task_updated",
      task: taskListEntry({
        tid: 2,
        parent_tid: 1,
        child_count: 0,
        browse_only: false,
        alive: false,
        resumable: true,
        input_state: "stopped" as const,
        agent_bound: true,
        isProcessing: false,
        capabilities: testTaskCapabilities,
        driver: "claude",
        title: "Child task",
      }),
    });
    model.applyEvent(
      2,
      {
        type: "item/started",
        item_type: "text",
        item_id: "removed-block",
        text: "Removed output",
      },
      0,
      undefined,
      { rowBase: 0 },
    );

    model.requestHistory(2, "replace");
    model.applyControl({
      type: "task_history_start",
      outline: [],
      tid: 2,
      total: 1,
      window_start: 0,
      history_length: 1,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
    expect(model.tasks.get(2)).toMatchObject({
      historyLoaded: false,
      historyTotal: 1,
      historyReceived: 0,
    });
    model.applyEvent(2, userMessage("Stored prompt"), 1, undefined, {
      base: null,
    });
    model.applyControl({ type: "task_history_end", tid: 2 });

    const task = model.tasks.get(2)!;
    expect(task).toMatchObject({
      parentTid: 1,
      configuredDriver: "claude",
      title: "Child task",
      historyLoaded: true,
      everLoaded: true,
      historyTotal: undefined,
      historyReceived: undefined,
      messages: [{ type: "user", content: [{ text: "Stored prompt" }] }],
    });
    expect(task.blocks.size).toBe(0);
  });

  it("applies a boundary patch without changing the displayed message", () => {
    const model = new TaskModel();
    const message = userMessage("Original prompt");
    model.applyEvent(1, message, 4, undefined, { base: null });

    const displayed = [...model.tasks.get(1)!.messages];
    const boundary = { anchor: "line:12", kind: "user" } as const;

    model.applyEvent(
      1,
      {
        type: "cydo/event_patch",
        boundary,
        native_uuid_ambiguous: false,
      },
      5,
      undefined,
      { base: 4 },
    );

    const task = model.tasks.get(1)!;
    expect(task.messages).toEqual(displayed);
    expect(task.replacementEvents.get(4)).toEqual({
      ...message,
      history_boundary: boundary,
    });
  });

  it("retains a live unrecognized event omitted from replay", () => {
    const model = new TaskModel();
    model.applyEvent(
      1,
      {
        type: "agent/unrecognized",
        reason: "Unsupported event: vendor/live-only",
      },
      undefined,
      undefined,
      { rowBase: null },
    );

    model.requestHistory(1, "replace");
    model.applyControl({
      type: "task_history_start",
      outline: [],
      tid: 1,
      total: 1,
      window_start: 0,
      history_length: 1,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
    model.applyEvent(1, userMessage("Stored prompt"), 1, undefined, {
      base: null,
    });
    model.applyControl({ type: "task_history_end", tid: 1 });

    expect(model.unknownAgentData()).toEqual([
      'Task 1: Unrecognized agent data: "Unsupported event: vendor/live-only"',
    ]);
  });

  it("reports identical live and replayed extras once", () => {
    const model = new TaskModel();
    const message: ItemStartedEvent = {
      ...userMessage("Stored prompt"),
      extras: { vendorReplay: "same metadata" },
    };
    model.applyEvent(1, message, 1, undefined, { base: null });
    model.requestHistory(1, "replace");
    model.applyControl({
      type: "task_history_start",
      outline: [],
      tid: 1,
      total: 1,
      window_start: 0,
      history_length: 1,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
    model.applyEvent(1, message, 1, undefined, { base: null });
    model.applyControl({ type: "task_history_end", tid: 1 });

    expect(model.unknownAgentData()).toEqual([
      'Task 1: Unknown extra fields: {"vendorReplay":"same metadata"}',
    ]);
  });

  it("records the boundary carried by a replayed message", () => {
    const model = new TaskModel();
    const message: ItemStartedEvent = {
      ...userMessage("Stored prompt"),
      history_boundary: { anchor: "line:12", kind: "user" },
    };
    model.applyControl(
      taskCreatedMessage({
        tid: 1,
      }),
    );
    model.requestHistory(1, "replace");
    model.applyControl({
      type: "task_history_start",
      outline: [],
      tid: 1,
      total: 1,
      window_start: 0,
      history_length: 1,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
    model.applyEvent(1, message, 4, undefined, { base: null });
    model.applyControl({ type: "task_history_end", tid: 1 });

    expect(model.tasks.get(1)?.replacementEvents.get(4)).toEqual(message);
  });
});

it("tracks permission and Ask User forms until their control frames clear them", () => {
  const model = new TaskModel();
  model.applyControl(
    taskCreatedMessage({
      tid: 1,
    }),
  );
  const ask = {
    type: "ask_user_question",
    tid: 1,
    tool_use_id: "ask",
    questions: [],
  } as const;
  const permission = {
    type: "permission_prompt",
    draft: { reasonOpen: false, reason: "" },
    tid: 1,
    tool_use_id: "permission",
    allow_for_session: false,
    deny_reason: true,
    tool_name: "Bash",
    name: "Bash",
    input: { command: "pwd" },
    reason: "Requires approval",
  } as const;
  model.applyControl({
    ...ask,
    questions: [],
    draft: { answers: [], comment: "" },
  });
  model.applyControl(permission);
  expect(model.tasks.get(1)?.pendingAskUser?.toolUseId).toBe("ask");
  expect(model.tasks.get(1)?.pendingPermission?.reason).toBe(
    "Requires approval",
  );
  model.applyControl({
    type: permission.type,
    tid: permission.tid,
    tool_use_id: null,
  });
  expect(model.tasks.get(1)?.pendingPermission).toBeNull();
  expect(model.tasks.get(1)?.pendingAskUser?.toolUseId).toBe("ask");
  model.applyControl({ type: ask.type, tid: ask.tid, tool_use_id: null });
  expect(model.tasks.get(1)?.pendingAskUser).toBeNull();
});

it("loads a task list and merges a later snapshot into the same task", () => {
  const model = new TaskModel();
  const entry: TaskListEntry = taskListEntry({
    tid: 1,
    title: "Initial title",
    child_count: 0,
    browse_only: false,
    alive: false,
    resumable: true,
    input_state: "stopped" as const,
    agent_bound: true,
    isProcessing: false,
    capabilities: testTaskCapabilities,
  });
  model.applyControl({ type: "tasks_list", complete: true, tasks: [entry] });
  expect(model.tasks.get(1)).toMatchObject({
    title: "Initial title",
    resumable: true,
  });
  const uuid = model.tasks.get(1)!.uuid;
  model.applyControl({
    type: "task_updated",
    task: { ...entry, title: "Updated title", isProcessing: true },
  });
  expect(model.tasks.get(1)).toMatchObject({
    uuid,
    title: "Updated title",
    isProcessing: true,
  });
});

it.each<{
  frame: Parameters<TaskModel["applyControl"]>[0];
  expected: Partial<TaskState>;
}>([
  {
    frame: { type: "title_update", tid: 1, title: "Renamed" },
    expected: { title: "Renamed" },
  },
  {
    frame: {
      type: "history_operations",
      tid: 1,
      history_operations: { fork: { user: "jsonl" }, undo: {} },
    },
    expected: { historyOperations: { fork: { user: "jsonl" }, undo: {} } },
  },
  {
    frame: {
      type: "undo_preview",
      tid: 1,
      correlation_id: "undo-request",
      can_revert_files: false,
      messages_removed: 2,
      scope: "scope-2",
      count_unit: "history_entries",
    },
    expected: {
      undoPending: {
        anchor: "",
        kind: "history_entries",
        messagesRemoved: 2,
        scope: "scope-2",
        canRevertFiles: false,
        retainsPrompt: false,
      },
    },
  },
  {
    frame: { type: "undo_result", tid: 1, output: "Undo complete" },
    expected: { undoResult: { output: "Undo complete" } },
  },
])("routes $frame.type to the addressed task", ({ frame, expected }) => {
  const model = new TaskModel();
  model.applyControl(
    taskCreatedMessage({
      tid: 1,
    }),
  );
  model.applyControl(
    taskCreatedMessage({
      tid: 2,
    }),
  );
  const otherTask = model.tasks.get(2);
  if (frame.type === "undo_preview") {
    const task = model.tasks.get(1)!;
    model.tasks.set(1, {
      ...task,
      undoPending: {
        kind: "requesting",
        anchor: "",
        retainsPrompt: false,
        requestId: frame.correlation_id,
      },
    });
  }
  model.applyControl(frame);
  expect(model.tasks.get(1)).toMatchObject(expected);
  expect(model.tasks.get(2)).toEqual(otherTask);
});

it.each([
  { pending: true, refs: undefined },
  { pending: false, refs: { base: null } },
])(
  "restores only unconfirmed input across repeated reloads (pending: $pending)",
  ({ pending, refs }) => {
    const model = new TaskModel();
    model.applyControl(
      taskCreatedMessage({
        tid: 1,
      }),
    );
    model.tasks.set(1, { ...model.tasks.get(1)!, driver: "claude" });
    model.applyEvent(
      1,
      { ...userMessage("Omitted prompt"), uuid: "submitted", pending },
      1,
      undefined,
      refs,
    );
    model.applyControl({ type: "task_reload", tid: 1, reason: "exit" });
    expect(model.tasks.get(1)?.messages).toEqual([]);

    model.requestHistory(1, "replace");
    model.applyControl({ type: "task_reload", tid: 1, reason: "exit" });
    model.applyControl({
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
    expect(model.tasks.get(1)).toMatchObject({
      historyRequests: ["replace"],
      historyTotal: 0,
    });
    expect(model.tasks.get(1)?.recoveredDrafts).toEqual([]);
    model.applyControl({ type: "task_history_end", tid: 1 });
    expect(model.tasks.get(1)).toMatchObject({
      historyRequests: [],
      historyLoaded: true,
      recoveredDrafts: pending ? [{ seq: 1, text: "Omitted prompt" }] : [],
    });
  },
);

it.each([false, true])(
  "applies peer draft updates to a pristine composer after reload=%s",
  (reload) => {
    const model = new TaskModel();
    model.applyControl(
      taskCreatedMessage({
        tid: 1,
      }),
    );
    const uuid = model.tasks.get(1)!.uuid;
    model.applyControl({
      type: "task_updated",
      task: taskListEntry({ tid: 1, draft: "Before" }),
    });
    if (reload) {
      model.applyControl({ type: "task_reload", tid: 1, reason: "exit" });
      expect(model.tasks.get(1)?.serverDraft).toBe("Before");
    }
    model.applyControl({
      type: "draft_updated",
      tid: 1,
      rev: 1,
      op: "set",
      text: "After",
    });
    expect(model.tasks.get(1)?.serverDraft).toBe("After");
    expect(model.draftStore.read(uuid)).toBe("After");
  },
);

it("removes the deleted task and retires its draft", () => {
  const model = new TaskModel();
  model.applyControl(
    taskCreatedMessage({
      tid: 1,
    }),
  );
  model.applyControl(
    taskCreatedMessage({
      tid: 2,
    }),
  );
  const uuid = model.tasks.get(1)!.uuid;
  model.applyControl({
    type: "task_updated",
    task: taskListEntry({ tid: 1, draft: "Draft" }),
  });
  expect(model.draftStore.read(uuid)).toBe("Draft");
  model.applyControl({ type: "task_deleted", tid: 1 });
  expect([...model.tasks.keys()]).toEqual([2]);
  expect(model.draftStore.read(uuid)).toBeUndefined();
});

it("learns dev mode from server status", () => {
  const model = new TaskModel();
  expect(model.devMode).toBeUndefined();
  model.applyControl({
    type: "server_status",
    build_id: "test",
    protocol_fingerprint: PROTOCOL_FINGERPRINT,
    ui: {
      agentic_config: {
        enabled: false,
        config_path: "/config/config.yaml",
        workspace: "",
        project_path: "",
        files: [],
      },
      performance: {
        rendered_tasks: {
          target: 4,
          unrender_after_ms: 300_000,
          idle_delay_ms: 2_000,
        },
      },
      history: { initial_events: 1000 },
      usage: { coloring: "pace", remaining: false },
      sidebar: { order: "oldest_first", sort: "creation" },
    },
    heic_conversion: { available: false },
    auth_enabled: false,
    dev_mode: true,
  });
  expect(model.devMode).toBe(true);
  model.applyControl({
    type: "server_status",
    build_id: "test",
    protocol_fingerprint: PROTOCOL_FINGERPRINT,
    ui: {
      agentic_config: {
        enabled: false,
        config_path: "/config/config.yaml",
        workspace: "",
        project_path: "",
        files: [],
      },
      performance: {
        rendered_tasks: {
          target: 4,
          unrender_after_ms: 300_000,
          idle_delay_ms: 2_000,
        },
      },
      history: { initial_events: 1000 },
      usage: { coloring: "pace", remaining: false },
      sidebar: { order: "oldest_first", sort: "creation" },
    },
    heic_conversion: { available: false },
    auth_enabled: false,
    dev_mode: false,
  });
  expect(model.devMode).toBe(false);
});

it("throws on a server error with its task and message", () => {
  const model = new TaskModel();
  const frame = { type: "error", tid: 1, message: "Undo failed" } as const;
  expect(() => {
    model.applyControl(frame);
  }).toThrow(JSON.stringify(frame));
});

it("routes a creating receipt and updates its row on acknowledgement", () => {
  const model = new TaskModel();
  model.applyControl(
    taskCreatedMessage({
      tid: 1,
    }),
  );
  model.applyUnconfirmed(
    1,
    userMessage("Pending prompt"),
    "nonce-1",
    "native-1",
    false,
    0,
    undefined,
    null,
  );
  expect(model.tasks.get(1)?.messages).toMatchObject([
    {
      type: "user",
      nonce: "nonce-1",
      ackState: 3,
      content: [{ text: "Pending prompt" }],
    },
  ]);
  model.applyUnconfirmed(
    1,
    userMessage("Pending prompt"),
    undefined,
    "native-1",
    true,
    1,
    undefined,
    0,
  );
  expect(model.tasks.get(1)?.messages).toMatchObject([
    { ackState: 2, originSeq: 0 },
  ]);
});

it("rejects history bookkeeping for an unknown task without creating it", () => {
  const model = new TaskModel();
  expect(() => {
    model.requestHistory(5, "replace");
  }).toThrow("Cannot request history for unknown task 5");
  expect(model.tasks.has(5)).toBe(false);
});

it("loads draft image metadata from the headless task list", () => {
  const model = new TaskModel();
  const images = [
    { id: "existing", name: "photo.webp", media_type: "image/webp" },
  ];
  model.applyControl({
    type: "tasks_list",
    complete: true,
    tasks: [
      taskListEntry({
        tid: 1,
        alive: false,
        resumable: false,
        browse_only: false,
        input_state: "stopped" as const,
        agent_bound: false,
        isProcessing: false,
        child_count: 0,
        draft_images: { images, seq: 1 },
        capabilities: testTaskCapabilities,
      }),
    ],
  });
  expect(model.tasks.get(1)?.serverDraftImages).toEqual({ images, seq: 1 });
});

it("applies a draft image broadcast to the addressed headless task", () => {
  const model = new TaskModel();
  model.applyControl(
    taskCreatedMessage({
      tid: 1,
    }),
  );
  model.applyControl(
    taskCreatedMessage({
      tid: 2,
    }),
  );
  const images = [{ id: "added", name: "photo.png", media_type: "image/png" }];
  model.applyControl({
    type: "draft_images_updated",
    tid: 2,
    draft_images: { images, seq: 1 },
  });

  expect(model.tasks.get(2)?.serverDraftImages).toEqual({ images, seq: 1 });
  expect(model.tasks.get(1)?.serverDraftImages).toEqual({ images: [], seq: 0 });
  expect(() => {
    model.applyControl({
      type: "draft_images_updated",
      tid: 2,
      draft_images: { images: [], seq: 0 },
    });
  }).toThrow("Draft image sequence went backwards");
});

it("bounds receipt copies in headless live delivery and history replay", () => {
  const tid = 1;
  const count = 1_000;
  const model = new TaskModel();
  model.applyControl(
    taskCreatedMessage({
      tid,
    }),
  );
  const deliver = (index: number) => {
    const [receipt, cancellation] = receiptAndCancellation(tid, index);
    model.applyUnconfirmed(
      tid,
      receipt.unconfirmedUserEvent,
      receipt.browser_nonce,
      undefined,
      false,
      receipt.seq,
      receipt.correlation_id,
      receipt.base,
    );
    model.applyEvent(
      tid,
      cancellation.event,
      cancellation.seq,
      cancellation.ts,
      { base: cancellation.base },
    );
  };

  for (const phase of ["live", "replay"] as const) {
    if (phase === "replay") {
      model.requestHistory(tid, "replace");
      model.applyControl({
        type: "task_history_start",
        outline: [],
        tid,
        total: 2 * count,
        window_start: 0,
        history_length: 2 * count,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
    }
    const copies = measureBatchCopies(() => {
      for (let index = 0; index < count; index++) deliver(index);
    });
    if (phase === "replay")
      model.applyControl({ type: "task_history_end", tid });
    expect(copies, phase).toBeGreaterThan(0);
    expect(copies, phase).toBeLessThan(
      (2 * Object.keys(model.tasks.get(tid)!).length + 30) * count,
    );
    expect(model.tasks.get(tid)?.messages).toEqual([]);

    const [first] = receiptAndCancellation(tid, 0);
    expect(() => {
      model.applyUnconfirmed(
        tid,
        first.unconfirmedUserEvent,
        first.browser_nonce,
        undefined,
        false,
        2 * count,
        first.correlation_id,
        null,
      );
    }).toThrow(/duplicate user receipt/i);
  }
});
// TaskModel applies frames synchronously with no rAF buffer, so the browser's
// before-rAF and after-rAF disconnect orderings collapse into one.
describe("TaskModel stashed history for an adopted task", () => {
  function adoptStashedTask(tid: number) {
    const initial = new TaskModel();
    initial.applyControl({
      type: "tasks_list",
      complete: true,
      tasks: [taskListEntry({ tid, title: "Before reconnect" })],
    });
    initial.requestHistory(tid, "replace");
    initial.applyControl({
      type: "task_history_start",
      outline: [],
      tid,
      total: 1,
      window_start: 0,
      history_length: 1,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
    initial.applyEvent(tid, userMessage("Saved prompt"), 0, undefined, {
      base: null,
    });
    initial.applyControl({ type: "task_history_end", tid });
    const stashed = initial.stashHistory();
    const original = stashed.get(tid)!;
    const model = new TaskModel(stashed);
    model.applyControl({
      type: "tasks_list",
      complete: true,
      tasks: [taskListEntry({ tid, title: "Adopted row" })],
    });
    return { model, original };
  }

  it("drops the stash on task_reload", () => {
    const { model } = adoptStashedTask(2);
    model.applyControl({ type: "task_reload", tid: 2, reason: "exit" });
    expect(model.stashHistory().has(2)).toBe(false);
  });

  it("drops the stash on task_deleted", () => {
    const { model } = adoptStashedTask(2);
    model.applyControl({ type: "task_deleted", tid: 2 });
    expect(model.stashHistory().has(2)).toBe(false);
  });

  it("preserves uuid and checkpoint across stashHistory without invalidation", () => {
    const { model, original } = adoptStashedTask(2);
    const restashed = model.stashHistory().get(2);
    expect(restashed?.carried.uuid).toBe(original.carried.uuid);
    expect(restashed?.history.historyCheckpoint).toEqual(
      original.history.historyCheckpoint,
    );
  });
});

describe("TaskModel stashed history during deferred task-list bootstrap", () => {
  function stashTask(tid: number) {
    const model = new TaskModel();
    model.applyControl({
      type: "tasks_list",
      complete: true,
      tasks: [taskListEntry({ tid, title: "Before reconnect" })],
    });
    model.requestHistory(tid, "replace");
    model.applyControl({
      type: "task_history_start",
      outline: [],
      tid,
      total: 1,
      window_start: 0,
      history_length: 1,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
    model.applyEvent(tid, userMessage("Saved prompt"), 0, undefined, {
      base: null,
    });
    model.applyControl({ type: "task_history_end", tid });
    const uuid = model.tasks.get(tid)!.uuid;
    return { uuid, stashed: model.stashHistory() };
  }

  it("consumes the stash once when task_updated precedes the task's list row", () => {
    const { uuid, stashed } = stashTask(2);
    const reconnected = new TaskModel(stashed);
    reconnected.applyControl({
      type: "tasks_list",
      complete: false,
      tasks: [taskListEntry({ tid: 1, title: "Root" })],
    });

    reconnected.applyControl({
      type: "task_updated",
      task: taskListEntry({ tid: 2, title: "Live update" }),
    });
    expect(reconnected.tasks.get(2)?.uuid).toBe(uuid);
    expect(reconnected.tasks.get(2)?.resume?.phase).toBe("awaiting");
    expect(reconnected.tasks.get(2)?.title).toBe("Live update");

    reconnected.requestHistory(2, "resume");
    expect(reconnected.tasks.get(2)?.historyRequests).toEqual(["resume"]);

    reconnected.applyControl({
      type: "tasks_list",
      complete: true,
      tasks: [taskListEntry({ tid: 2, title: "Catalog row" })],
    });
    expect(reconnected.tasks.get(2)?.uuid).toBe(uuid);
    expect(reconnected.tasks.get(2)?.resume?.phase).toBe("awaiting");
    expect(reconnected.tasks.get(2)?.title).toBe("Catalog row");
    expect(reconnected.tasks.get(2)?.historyRequests).toEqual(["resume"]);
  });

  it("drops the stash when task_deleted precedes the task's list row", () => {
    const { uuid, stashed } = stashTask(2);
    const reconnected = new TaskModel(stashed);
    reconnected.applyControl({
      type: "tasks_list",
      complete: false,
      tasks: [taskListEntry({ tid: 1, title: "Root" })],
    });

    reconnected.applyControl({ type: "task_deleted", tid: 2 });
    reconnected.applyControl({
      type: "tasks_list",
      complete: true,
      tasks: [taskListEntry({ tid: 2, title: "Fresh row" })],
    });
    expect(reconnected.tasks.get(2)?.uuid).not.toBe(uuid);
    expect(reconnected.tasks.get(2)?.resume).toBeUndefined();
  });

  it("drops the stash when task_reload precedes the task's list row", () => {
    const { uuid, stashed } = stashTask(2);
    const reconnected = new TaskModel(stashed);
    reconnected.applyControl({
      type: "tasks_list",
      complete: false,
      tasks: [taskListEntry({ tid: 1, title: "Root" })],
    });

    reconnected.applyControl({ type: "task_reload", tid: 2, reason: "exit" });
    reconnected.applyControl({
      type: "tasks_list",
      complete: true,
      tasks: [taskListEntry({ tid: 2, title: "Reloaded row" })],
    });
    expect(reconnected.tasks.get(2)?.uuid).not.toBe(uuid);
    expect(reconnected.tasks.get(2)?.resume).toBeUndefined();
  });

  it("gives a fresh uuid after task_updated adoption is followed by task_reload and reconnect", () => {
    const { uuid, stashed } = stashTask(2);
    const reconnected = new TaskModel(stashed);
    reconnected.applyControl({
      type: "tasks_list",
      complete: false,
      tasks: [taskListEntry({ tid: 1, title: "Root" })],
    });

    reconnected.applyControl({
      type: "task_updated",
      task: taskListEntry({ tid: 2, title: "Live update" }),
    });
    expect(reconnected.tasks.get(2)?.uuid).toBe(uuid);
    reconnected.applyControl({ type: "task_reload", tid: 2, reason: "exit" });
    expect(reconnected.stashHistory().has(2)).toBe(false);

    const nextConnection = new TaskModel(reconnected.stashHistory());
    nextConnection.applyControl({
      type: "tasks_list",
      complete: true,
      tasks: [taskListEntry({ tid: 2, title: "Fresh row" })],
    });
    expect(nextConnection.tasks.get(2)?.uuid).not.toBe(uuid);
    expect(nextConnection.tasks.get(2)?.resume).toBeUndefined();
  });
});
