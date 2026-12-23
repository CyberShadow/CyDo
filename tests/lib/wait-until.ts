import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import type { TaskCatalogRow, TaskDetails } from "../../web/src/protocol";
import type { AgentType } from "./agent";

export const waitUntilOptions = {
  cydoConfig: (agent: AgentType) => `
default_agent: ${agent}
log_level: trace
workspaces:
  local:
    root: /tmp/cydo-test-workspace
wait_until:
  min_interval: {seconds: 1}
  check_timeout: {seconds: 5}
`,
};

export function waitPrompt(command: string, interval = 1, blocking = false) {
  return `call waituntil ${JSON.stringify({
    description: "Test marker is ready",
    command,
    interval,
    ...(blocking ? { blocking } : {}),
  })}`;
}

export function markerCommand(marker: string) {
  return `test -e '${marker}' && echo wait-marker-ready`;
}

export function taskSnapshots(client: HarnessClient, tid: number, after = 0) {
  return client.frames.slice(after).flatMap((frame): (TaskCatalogRow & Pick<TaskDetails, "condition_wait">)[] => {
    if (!("type" in frame)) return [];
    if (frame.type === "tasks_list" || frame.type === "tasks_resume")
      return frame.tasks.filter((task) => task.tid === tid);
    if (frame.type === "task_updated" && frame.task.tid === tid)
      return [{ ...frame.task, condition_wait: frame.details.condition_wait }];
    return [];
  });
}

export function waitForSleep(client: HarnessClient, tid: number) {
  return client.waitFor("task is sleeping", () => {
    const task = taskSnapshots(client, tid).at(-1);
    if (task?.status !== "sleeping" || !task.condition_wait) return;
    assert.equal(task.alive ?? false, false);
    assert.equal(task.resumable ?? false, false);
    return task.condition_wait;
  });
}

export function waitForCheck(
  client: HarnessClient,
  tid: number,
  count: number,
) {
  return client.waitFor(`condition check ${count} finishes`, () => {
    const task = taskSnapshots(client, tid).at(-1);
    const wait = task?.condition_wait;
    if (task?.status === "sleeping" && wait && wait.check_count >= count)
      return wait;
  });
}

export function hasAgentReply(
  client: HarnessClient,
  tid: number,
  text: string,
) {
  return [...(client.tasks.get(tid)?.blocks.values() ?? [])].some(
    (block) =>
      block.type === "text" && block.completed && block.text.startsWith(text),
  );
}

export async function assertWake(
  client: HarnessClient,
  tid: number,
  reason: string,
) {
  await client.waitFor("agent replies to Wait ended", () =>
    hasAgentReply(client, tid, `woke: ${reason}`),
  );
  await client.waitFor(
    "Wait ended is recorded in the transcript",
    () => client.systemMessages(tid, "Wait ended")[0],
  );
  assert.equal(taskSnapshots(client, tid).at(-1)?.condition_wait ?? null, null);
}
