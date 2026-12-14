import { describe, expect, it } from "vitest";
import { killSubtreePreview } from "./killPreview";
import { TaskStore } from "./taskStore";
import { makeTaskState, type TaskState } from "./types";

function task(tid: number, overrides: Partial<TaskState> = {}): TaskState {
  return { ...makeTaskState(tid), ...overrides };
}

function snapshot(...tasks: TaskState[]) {
  const store = new TaskStore();
  store.publish(
    tasks.map((task) => [task.uuid, task]),
    "always",
  );
  return store.index("kill");
}

describe("killSubtreePreview", () => {
  it.each(["subtask", "continuation", "fork", "undo-backup"])(
    "counts %s descendants through a finished intermediate",
    (relationType) => {
      const tasks = snapshot(
        task(1, { alive: true, canKill: true }),
        task(2, { parentTid: 1, status: "completed", canKill: false }),
        task(3, { parentTid: 2, relationType, alive: true, canKill: true }),
        task(4, { alive: true, canKill: true }),
      );

      expect(killSubtreePreview(1, tasks)).toEqual({
        running: 1,
        paused: 0,
        notStarted: 0,
        total: 1,
      });
    },
  );

  it("counts paused descendants before classifying live and not-started descendants", () => {
    const tasks = snapshot(
      task(1),
      task(2, { parentTid: 1, alive: true, paused: true, canKill: true }),
      task(3, { parentTid: 1, paused: true, canKill: true }),
      task(4, { parentTid: 1, alive: true, canKill: true }),
      task(5, { parentTid: 1, canKill: true }),
      task(6, { parentTid: 1, alive: true, canKill: false }),
    );

    expect(killSubtreePreview(1, tasks)).toEqual({
      running: 1,
      paused: 2,
      notStarted: 1,
      total: 4,
    });
  });

  it("returns zero for a killable leaf", () => {
    const tasks = snapshot(task(1, { alive: true, canKill: true }));

    expect(killSubtreePreview(1, tasks)).toEqual({
      running: 0,
      paused: 0,
      notStarted: 0,
      total: 0,
    });
  });
});
