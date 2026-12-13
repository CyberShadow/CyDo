import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import type { TaskState } from "../../web/src/types";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";
import { taskFrames } from "./history-actions";

function historyTexts(task: TaskState) {
  return [...task.blocks.values()]
    .sort((a, b) => a.creationOrder - b.creationOrder)
    .map(({ type, text }) => ({ type, text }));
}

harnessTest(
  "keeps the settled history generation on reconnect",
  {},
  async ({ client, agentType }) => {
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
    const settledHeader = taskFrames(client, tid)
      .filter((frame) => "type" in frame && frame.type === "task_history_start")
      .at(-1);
    assert.ok(settledHeader);

    client.disconnect();
    await client.reconnect();
    assert.equal(client.tasks.get(tid)?.blocks.size, 0);
    const cursor = client.frames.length;
    assert.deepEqual(historyTexts(await client.reloadHistory(tid)), expected);
    const [replayHeader, ...extraHeaders] = taskFrames(
      client,
      tid,
      cursor,
    ).filter((frame) => "type" in frame && frame.type === "task_history_start");
    assert.ok(replayHeader);
    assert.equal(extraHeaders.length, 0);
    assert.equal(replayHeader.generation, settledHeader.generation);
    await expect(assistantText(view, "release-ready")).toBeVisible();
  },
);
