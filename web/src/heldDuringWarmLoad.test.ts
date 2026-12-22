import { describe, expect, it } from "vitest";
import type { TaskReloadReason } from "./protocol";
import { isHeldDuringWarmLoad } from "./taskFrames";

describe("frames held during a warm load", () => {
  const reload = (reason: TaskReloadReason) =>
    isHeldDuringWarmLoad({ type: "task_reload", tid: 1, reason });

  it("holds reloads that the catalog order affects, not history replies", () => {
    const held = {
      continuation: true,
      edit: true,
      exit: true,
      history_lineage: false,
      history_unavailable: false,
      undo: true,
    } satisfies Partial<Record<TaskReloadReason, boolean>>;
    for (const [reason, expected] of Object.entries(held))
      expect(reload(reason as TaskReloadReason), reason).toBe(expected);
  });
});
