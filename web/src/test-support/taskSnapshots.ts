import type {
  DraftImageList,
  TaskCatalogRow,
  TaskDetails,
  TaskDetailsMessage,
  TasksListMessage,
  TaskUpdatedMessage,
} from "../protocol";
import { applyTaskDetails, taskStateFromCatalogRow } from "../taskFrames";
import type { TaskState } from "../types";

export type TaskSnapshotFixture = Omit<
  TaskCatalogRow,
  "status" | "draft_images" | "driver"
> &
  Omit<
    TaskDetails,
    | "runtime_driver"
    | "killScope"
    | "pause_unavailable"
    | "import_unavailable_reason"
    | "input_state"
  > & {
    status?: TaskCatalogRow["status"];
    draft_images?: DraftImageList;
    runtime_driver?: string | null;
    driver?: string | null;
    killScope?: string | null;
    pause_unavailable?: string | null;
    notificationBody?: string | null;
    input_state?: TaskDetails["input_state"] | "stopped";
    import_unavailable_reason?:
      | TaskDetails["import_unavailable_reason"]
      | "none";
  };

export function taskUpdateFixture(
  snapshot: TaskSnapshotFixture,
): TaskUpdatedMessage {
  const {
    status = "pending",
    draft_images,
    input_state,
    condition_wait,
    notificationBody: _notificationBody,
    canKill,
    killScope,
    driver,
    runtime_driver,
    pause_unavailable,
    creator_tid,
    created_at,
    import_workspaces,
    import_unavailable_reason,
    ...row
  } = snapshot;
  return {
    type: "task_updated",
    catalog_rev: 1,
    draft_images_seq: draft_images?.seq ?? 0,
    task: {
      ...row,
      canKill: canKill ?? row.alive,
      status,
      driver: driver ?? undefined,
      browse_only:
        status === "importable" ? !import_workspaces?.length : row.browse_only,
      draft_images: draft_images?.images,
    },
    details: {
      input_state: input_state === "stopped" ? undefined : input_state,
      condition_wait,
      runtime_driver: runtime_driver ?? undefined,
      pause_unavailable: pause_unavailable ?? undefined,
      killScope: killScope ?? undefined,
      creator_tid,
      created_at,
      import_workspaces,
      import_unavailable_reason:
        import_unavailable_reason === "none"
          ? undefined
          : import_unavailable_reason,
    },
  };
}

export function tasksListFixture(
  tasks: TaskSnapshotFixture[],
  complete: boolean,
): TasksListMessage {
  const updates = tasks.map(taskUpdateFixture);
  return {
    type: "tasks_list",
    complete,
    ...(complete ? { catalog_rev: 0, catalog_epoch: "test" } : {}),
    draft_images_seq: Math.max(
      0,
      ...updates.map((update) => update.draft_images_seq),
    ),
    tasks: updates.map((update) => update.task),
  };
}

export function taskDetailsFixture(
  snapshot: TaskSnapshotFixture,
): TaskDetailsMessage {
  return {
    type: "task_details",
    tid: snapshot.tid,
    details: taskUpdateFixture(snapshot).details,
  };
}

export function taskStateFromFixture(
  snapshot: TaskSnapshotFixture,
  previous: TaskState | undefined,
  uuid: string | undefined,
) {
  const { task, details, draft_images_seq } = taskUpdateFixture(snapshot);
  return applyTaskDetails(
    taskStateFromCatalogRow(task, previous, uuid, draft_images_seq),
    details,
  );
}

export function deliverTaskList(
  handle:
    | ((msg: TasksListMessage | TaskDetailsMessage) => void)
    | null
    | undefined,
  tasks: TaskSnapshotFixture[],
  complete = true,
) {
  handle?.(tasksListFixture(tasks, complete));
  for (const task of tasks) handle?.(taskDetailsFixture(task));
}
