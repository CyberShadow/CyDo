import { expect, it } from "vitest";
import type { TaskInputState, TaskListEntry } from "./protocol";
import { taskStateFromEntry } from "./taskFrames";
import { taskIndexKeys } from "./taskProjections";
import { testTaskCapabilities } from "./testFixtures/taskCapabilities";
import { makeTaskState, type TaskState } from "./types";

const catalogDefaults = {
  parent_tid: 0,
  relation_type: "",
  workspace: "",
  project_path: "",
  effective_cwd: "",
  usage_model: "",
  import_workspaces: null,
  title: "",
  task_type: "",
  archived: false,
  archiving: false,
  alive: false,
  resumable: false,
  isProcessing: false,
  ending: false,
  end_requested: false,
  needsAttention: false,
  hasPendingQuestion: false,
  browse_only: false,
  last_active: 0,
  draft: "",
  input_state: "stopped",
  first_submission_accepted: false,
  draft_rev: 0,
  outbox: [],
  condition_wait: null,
} satisfies Omit<Partial<TaskListEntry>, "input_state"> & {
  input_state: TaskInputState;
};

const entry = {
  agent_session_id: "",
  image_input_unavailable: null,
  tid: 1,
  status: "pending",
  child_count: 0,
  agent_bound: false,
  canKill: false,
  creator_tid: 0,
  killScope: null,
  paused: false,
  pause_unavailable: null,
  notificationBody: "",
  entry_point: "",
  agent_name: "",
  driver: null,
  runtime_driver: null,
  usage_agent: null,
  error: "",
  created_at: 0,
  overrides: {},
  capabilities: testTaskCapabilities,
  resource_id: null,
  resource_missing: false,
  tool_use_id: null,
  draft_images: { images: [], seq: 42 },
} satisfies Omit<TaskListEntry, keyof typeof catalogDefaults>;

function indexKeys(task: TaskState) {
  return {
    sidebar: taskIndexKeys.sidebar(task),
    catalog: taskIndexKeys.catalog(task),
    attention: taskIndexKeys.attention(task),
    lineage: taskIndexKeys.lineage(task),
    panes: taskIndexKeys.panes(task),
  };
}

const uuid = makeTaskState(entry.tid).uuid;
const existing = taskStateFromEntry(
  {
    ...entry,
    ...catalogDefaults,
    status: "active",
    title: "Previous title",
    workspace: "work",
    project_path: "/work/project",
    parent_tid: 2,
    relation_type: "spawned",
    task_type: "review",
    last_active: 1000,
    alive: true,
    input_state: "ready",
    first_submission_accepted: true,
    draft_rev: 7,
    outbox: [{ id: "sealed-1", text: "Queued", images: [], state: "queued" }],
    driver: "claude",
    runtime_driver: "codex",
    creator_tid: 9,
    resumable: true,
    browse_only: true,
    draft: "Previous draft",
  },
  undefined,
  uuid,
);

it.each([
  { operation: "initial load", previous: undefined },
  { operation: "update", previous: existing },
])(
  "folds sparse and explicit defaults identically on $operation",
  ({ previous }) => {
    const sparse = taskStateFromEntry(entry, previous, uuid);
    // The current wire type excludes the explicit default input state.
    const explicit = {
      ...entry,
      ...catalogDefaults,
    } as unknown as TaskListEntry;
    const full = taskStateFromEntry(explicit, previous, uuid);
    expect(sparse).toStrictEqual(full);
    expect(indexKeys(sparse)).toStrictEqual(indexKeys(full));
  },
);

it("clears catalog values that returned to their defaults", () => {
  expect(taskStateFromEntry(entry, existing, uuid)).toMatchObject({
    title: "",
    workspace: "",
    projectPath: "",
    parentTid: undefined,
    relationType: undefined,
    taskType: undefined,
    lastActive: undefined,
  });
});

it("clears the previous server draft when the row omits draft", () => {
  expect(taskStateFromEntry(entry, existing, uuid).serverDraft).toBeUndefined();
});

it.each([
  ["driver", "configuredDriver", "driver"],
  ["runtime_driver", "driver", "configuredDriver"],
] as const)(
  "clears the previous %s when omitted",
  (field, cleared, retained) => {
    const { [field]: _omitted, ...row } = {
      ...entry,
      driver: "claude",
      runtime_driver: "codex",
    };
    // Exercise an omitted field even though the server always emits it.
    const state = taskStateFromEntry(
      row as unknown as TaskListEntry,
      existing,
      uuid,
    );
    expect(state[cleared]).toBeUndefined();
    expect(state[retained]).toBe(existing[retained]);
  },
);

it("keeps the previous creator when the row omits creator_tid", () => {
  const { creator_tid: _omitted, ...row } = entry;
  expect(
    taskStateFromEntry(row as unknown as TaskListEntry, existing, uuid)
      .creatorTid,
  ).toBe(9);
});
