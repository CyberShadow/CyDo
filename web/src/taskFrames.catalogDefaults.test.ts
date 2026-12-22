import { expect, it } from "vitest";
import type { TaskCatalogRow } from "./protocol";
import { taskStateFromCatalogRow } from "./taskFrames";
import { taskIndexKeys } from "./taskProjections";
import { testTaskActionRefusals } from "./testFixtures/taskActionRefusals";
import { makeTaskState, type TaskState } from "./types";

const catalogDefaults = {
  parent_tid: 0,
  relation_type: "",
  workspace: "",
  project_path: "",
  effective_cwd: "",
  usage_model: "",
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
  draft_rev: 0,
  outbox: [],
} satisfies Partial<TaskCatalogRow>;

const entry = {
  agent_session_id: "",
  tid: 1,
  status: "pending",
  child_count: 0,
  canKill: false,
  paused: false,
  action_refusals: testTaskActionRefusals,
  resource_missing: false,
} satisfies Omit<TaskCatalogRow, keyof typeof catalogDefaults>;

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
const existing = taskStateFromCatalogRow(
  {
    ...entry,
    ...catalogDefaults,
    status: "active",
    alive: true,
    draft_rev: 7,
    outbox: [{ id: "sealed-1", text: "Queued", images: [], state: "queued" }],
    resumable: true,
    browse_only: true,
    draft: "Previous draft",
  },
  undefined,
  uuid,
  42,
);

it.each([
  { operation: "initial load", previous: undefined },
  { operation: "update", previous: existing },
])(
  "folds sparse and explicit defaults identically on $operation",
  ({ previous }) => {
    const sparse = taskStateFromCatalogRow(entry, previous, uuid, 42);
    const explicit = { ...entry, ...catalogDefaults };
    const full = taskStateFromCatalogRow(explicit, previous, uuid, 42);
    expect(sparse).toStrictEqual(full);
    expect(indexKeys(sparse)).toStrictEqual(indexKeys(full));
  },
);

it("clears the previous server draft when the row omits draft", () => {
  expect(
    taskStateFromCatalogRow(entry, existing, uuid, 42).serverDraft,
  ).toBeUndefined();
});
