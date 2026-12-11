import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import type { TaskState } from "../../web/src/types";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";

const backendLog = "/tmp/cydo-history-release-backend.log";

function historyTexts(task: TaskState) {
  return [...task.blocks.values()]
    .sort((a, b) => a.creationOrder - b.creationOrder)
    .map(({ type, text }) => ({ type, text }));
}

harnessTest(
  "releases idle history after disconnect",
  { backendLogPath: backendLog },
  async ({ client, agentType }) => {
    writeFileSync(backendLog, "");
    const tid = await client.createTask(
      agentType,
      'Please reply with "release-ready"',
    );
    const view = taskView(client, tid);
    await expect(assistantText(view, "release-ready")).toBeVisible();
    const live = await client.waitFor("idle live session", () => {
      const task = client.tasks.get(tid);
      return task?.alive && !task.isProcessing && task;
    });
    client.closeStdin(tid);

    // The alive flag can clear before the process exits. The exit reload
    // replaces the initial empty replay with a settled, subscribed replay.
    const stopped = await client.waitFor("settled exit replay", () => {
      const task = client.tasks.get(tid);
      return (
        task &&
        !task.alive &&
        !task.isProcessing &&
        task.historyLoaded &&
        task.historyLength > live.historyLength &&
        task
      );
    });
    const expected = historyTexts(stopped);
    await expect(assistantText(view, "release-ready")).toBeVisible();
    writeFileSync(backendLog, "");
    client.disconnect();
    const released = new RegExp(`Released history for task ${tid}\\b`);
    await client.waitFor("idle history release", () =>
      released.test(readFileSync(backendLog, "utf8")),
    );

    await client.reconnect();
    assert.equal(client.tasks.get(tid)?.blocks.size, 0);
    assert.deepEqual(historyTexts(await client.reloadHistory(tid)), expected);
    await expect(assistantText(view, "release-ready")).toBeVisible();
  },
);
