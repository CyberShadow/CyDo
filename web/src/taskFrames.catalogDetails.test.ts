import {
  graftHistory,
  seedRetainedTask,
  stashHistory,
} from "./historyReplayReset";
import { expect, it } from "vitest";
import type { TaskCatalogRow, TaskDetails } from "./generated/protocol";
import {
  applyTaskDetails,
  catalogOnlyState,
  taskStateFromCatalogRow,
} from "./taskFrames";
import { composer } from "./taskProjections";
import { testTaskCapabilities } from "./testFixtures/taskCapabilities";
import type { TaskState } from "./types";

const catalogRow = {
  tid: 1,
  status: "pending",
  child_count: 0,
  title: "Original title",
  canKill: true,
  usage_agent: "work",
  project_path: "/projects/example",
  image_input_unavailable: "Images unavailable",
  driver: "codex",
  agent_name: "codex",
  entry_point: "review",
  agent_bound: true,
  overrides: { read_only: true },
  error: "Agent exited",
} satisfies TaskCatalogRow;

const details = {
  input_state: "ready",
  condition_wait: null,
  runtime_driver: "claude",
  pause_unavailable: "Disabled by configuration",
  killScope: "task",
  creator_tid: 2,
  created_at: 123,
  import_workspaces: ["/workspaces/example"],
  import_unavailable_reason: "uncovered",
} satisfies Required<TaskDetails>;

const loadedDetails = {
  detailsLoaded: true,
  inputState: "ready",
  driver: "claude",
  pauseUnavailable: "Disabled by configuration",
  killScope: "task",
  creatorTid: 2,
  createdAt: 123,
  importWorkspaces: ["/workspaces/example"],
  importUnavailableReason: "uncovered",
} satisfies Partial<TaskState>;

it.each([
  { alive: true, resumable: false },
  { alive: false, resumable: true },
])(
  "offers the composer before details load (alive: $alive, resumable: $resumable)",
  (lifecycle) => {
    const task = taskStateFromCatalogRow(
      { ...catalogRow, ...lifecycle, capabilities: testTaskCapabilities },
      undefined,
      undefined,
      0,
    );

    expect(composer(task).canCompose).toBe(true);
  },
);

it("waits for details before deciding whether a dead non-resumable task can compose", () => {
  const task = taskStateFromCatalogRow(
    {
      ...catalogRow,
      error: undefined,
      status: "completed",
      capabilities: testTaskCapabilities,
    },
    undefined,
    undefined,
    0,
  );

  expect(composer(task).canCompose).toBe(false);
  expect(composer(applyTaskDetails(task, {})).canCompose).toBe(true);
  const failed = composer(
    taskStateFromCatalogRow(catalogRow, task, task.uuid, 0),
  );
  expect(failed.canCompose).toBe(false);
  expect(failed.error).toBe(catalogRow.error);
});

it("offers the pending composer and its saved settings from the row", () => {
  const task = taskStateFromCatalogRow(
    { ...catalogRow, error: undefined, capabilities: testTaskCapabilities },
    undefined,
    undefined,
    0,
  );

  expect(task).toMatchObject({
    detailsLoaded: false,
    entryPoint: catalogRow.entry_point,
    agentName: catalogRow.agent_name,
    configuredDriver: catalogRow.driver,
    agentBound: true,
    overrides: catalogRow.overrides,
  });
  expect(composer(task)).toMatchObject({
    canCompose: true,
    imageInputUnavailable: catalogRow.image_input_unavailable,
  });
});

it("preserves every loaded detail when a catalog row changes", () => {
  const task = {
    ...taskStateFromCatalogRow(catalogRow, undefined, undefined, 0),
    ...loadedDetails,
  };
  const updated = taskStateFromCatalogRow(
    { ...catalogRow, title: "Updated title" },
    task,
    task.uuid,
    0,
  );

  expect(updated).toMatchObject({
    title: "Updated title",
    canKill: true,
    usageAgent: "work",
    ...loadedDetails,
  });
});

it("fills details and marks them loaded for a catalog-only task", () => {
  const task = taskStateFromCatalogRow(catalogRow, undefined, undefined, 0);

  expect(task.detailsLoaded).toBe(false);
  expect(applyTaskDetails(task, details)).toMatchObject({
    ...loadedDetails,
  });
});

it("keeps an unchanged catalog-only task by identity", () => {
  const task = taskStateFromCatalogRow(catalogRow, undefined, "task", 0);

  expect(catalogOnlyState(task)).toBe(task);
});

it("clears omitted details except the creator", () => {
  const task = taskStateFromCatalogRow(catalogRow, undefined, undefined, 0);
  const loaded = applyTaskDetails(task, details);
  const cleared = applyTaskDetails(loaded, {});

  expect(cleared).toEqual(applyTaskDetails(task, { creator_tid: 2 }));
});

it("clears row values that return to their defaults", () => {
  const full = taskStateFromCatalogRow(
    {
      ...catalogRow,
      workspace: "work",
      parent_tid: 3,
      relation_type: "spawned",
      task_type: "review",
      last_active: 1000,
      draft_rev: 4,
      outbox: [{ id: "sealed-1", text: "Queued", images: [], state: "queued" }],
      paused: true,
      capabilities: testTaskCapabilities,
      usage_model: "gpt-5.6",
      resource_kind: "codex_thread",
      resource_id: "native-thread",
      resource_missing: true,
      tool_use_id: "launch-call",
      draft_images: [
        { id: "image", name: "draft.png", media_type: "image/png" },
      ],
    },
    undefined,
    undefined,
    1,
  );
  const sparse = {
    tid: catalogRow.tid,
    status: "pending",
    child_count: 0,
  } satisfies TaskCatalogRow;

  expect(taskStateFromCatalogRow(sparse, full, full.uuid, 2)).toEqual(
    taskStateFromCatalogRow(sparse, undefined, full.uuid, 2),
  );
});

it.each([
  {
    label: "omitted",
    cwd: {},
    expected: catalogRow.project_path,
  },
  {
    label: "explicitly empty",
    cwd: { effective_cwd: "" },
    expected: undefined,
  },
  {
    label: "distinct",
    cwd: { effective_cwd: "/worktrees/example" },
    expected: "/worktrees/example",
  },
] satisfies {
  label: string;
  cwd: Pick<TaskCatalogRow, "effective_cwd">;
  expected: string | undefined;
}[])("decodes an effective cwd that is $label", ({ cwd, expected }) => {
  const task = taskStateFromCatalogRow(
    { ...catalogRow, ...cwd },
    undefined,
    undefined,
    0,
  );

  expect(task.effectiveCwd).toBe(expected);
});

it("stashes replay identity but leaves task details on the old socket", () => {
  const unloaded = taskStateFromCatalogRow(catalogRow, undefined, "task", 0);
  const loaded = {
    ...applyTaskDetails(unloaded, details),
    historyCheckpoint: {
      epoch: "epoch",
      generation: 1,
      length: 0,
      window_start: 0,
    },
    historyIdentity: { driver: "pi", agentName: "recorded" },
  };
  const stash = stashHistory(loaded);
  for (const field of Object.keys(loadedDetails)) {
    expect(stash.history).not.toHaveProperty(field);
    expect(stash.carried).not.toHaveProperty(field);
  }
  const seeded = seedRetainedTask(unloaded, stash);
  expect(seeded.detailsLoaded).toBe(false);
  expect(seeded.configuredDriver).toBe(catalogRow.driver);

  const refreshed = applyTaskDetails(seeded, details);
  const grafted = graftHistory(refreshed, stash);
  expect(grafted).toMatchObject({
    detailsLoaded: true,
    configuredDriver: "codex",
    driver: "pi",
    agentName: catalogRow.agent_name,
  });
});
