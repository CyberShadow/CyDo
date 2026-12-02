import type { RunnerTask } from "vitest";
import TimeoutIsolationRunner from "./timeoutIsolationRunner";

function runsConcurrently(task: RunnerTask) {
  for (
    let ancestor: RunnerTask | undefined = task;
    ancestor;
    ancestor = ancestor.suite
  ) {
    if (ancestor.concurrent) return true;
  }
  return false;
}

export default class PreactEffectRunner extends TimeoutIsolationRunner {
  private guard?: typeof import("./preactEffectGuard");

  override async onBeforeRunTask(task: RunnerTask) {
    await super.onBeforeRunTask(task);
    // Import from the current file's module cache after Vitest runs setup.
    this.guard = await import("./preactEffectGuard");
    if (
      (task.mode === "run" || task.mode === "queued") &&
      runsConcurrently(task)
    ) {
      const { name, message, stack } = new Error(
        "Preact effect guard requires sequential tests. Remove concurrent from this row or its enclosing suite.",
      );
      task.result = { state: "fail", errors: [{ name, message, stack }] };
    }
  }

  override onBeforeTryTask(task: RunnerTask) {
    super.onBeforeTryTask(task);
    if (task.type === "test") this.guard?.registerEffectCleanup(task);
  }

  override onAfterRunTask(task: RunnerTask) {
    if (task.type === "test") this.guard?.applyEffectVerdict(task);
    super.onAfterRunTask(task);
  }
}
