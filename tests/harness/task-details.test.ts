import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";
import { taskFrames } from "./history-actions";

harnessTest(
  "reconnect delivers task details before the history resume header",
  {},
  async ({ client, agentType }) => {
    const reply = "details-before-resume";
    const tid = await client.createTask(agentType, `reply with "${reply}"`);
    await client.waitForTurnIdle(tid, (task) =>
      [...task.blocks.values()].some(
        (block) => block.type === "text" && block.text.trim() === reply
      )
    );
    await client.waitForHistory();
    assert.ok(client.tasks.get(tid)?.historyCheckpoint);

    const cursor = client.frames.length;
    client.disconnect();
    await client.reconnect();
    await client.waitForHistory();

    const frames = taskFrames(client, tid, cursor);
    const details = frames.findIndex(
      (frame) => "type" in frame && frame.type === "task_details"
    );
    const resume = frames.findIndex(
      (frame) => "type" in frame && frame.type === "task_history_resume"
    );
    assert.ok(details >= 0, "the new socket receives task details");
    assert.ok(resume > details, "the resume header follows task details");
  }
);

// Antigravity's persisted ACP replay has tool events without a session/init.
harnessTest(
  "replay allocates tool blocks using the supplied task details driver",
  {
    only: ["agy"],
    because: "Antigravity's persisted ACP replay has no session/init",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "run command echo replay-driver"
    );
    await client.waitForTurnIdle(tid, (task) =>
      [...task.blocks.values()].some(
        (block) => block.type === "text" && block.text.trim() === "Done."
      )
    );
    const cursor = client.frames.length;
    await endTask(client, tid);
    await client.waitFor("Antigravity exit reload", () =>
      taskFrames(client, tid, cursor).some(
        (frame) => "type" in frame && frame.type === "task_reload"
      )
    );
    await client.waitForHistory();

    const fresh = new HarnessClient();
    try {
      await fresh.waitForTaskList();
      assert.equal(fresh.tasks.get(tid)?.detailsLoaded, false);
      const replay = await fresh.reloadHistory(tid);
      const frames = taskFrames(fresh, tid);
      const start = frames.findIndex(
        (frame) => "type" in frame && frame.type === "task_history_start"
      );
      const end = frames.findIndex(
        (frame) => "type" in frame && frame.type === "task_history_end"
      );
      assert.ok(start >= 0 && end > start, "received a completed full replay");
      const payload = frames.slice(start + 1, end);
      assert.ok(
        payload.every(
          (frame) => !("event" in frame) || frame.event.type !== "session/init"
        ),
        "the replay has no session/init driver identity"
      );
      const tool = [...replay.blocks.values()].find(
        (block) => block.type === "tool_use" && block.name === "run_command"
      );
      assert.ok(tool, "the replay contains the command tool block");
      assert.equal(tool.driver, agentType);
    } finally {
      fresh.close();
    }
  }
);
