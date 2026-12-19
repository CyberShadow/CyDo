import assert from "node:assert/strict";
import { setTimeout } from "node:timers/promises";
import { harnessTest } from "../lib/harness";

harnessTest(
  "subtree Kill ends a waiting parent and its running child",
  {},
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task research stall session",
    );
    const child = await client.waitFor("Task child is running", () =>
      [...client.tasks.values()].find(
        (task) => task.parentTid === parent && task.alive && task.turnWorking,
      ),
    );
    const childTid = child.tid;
    assert.ok(childTid !== null, "the running child has no tid");
    await client.waitFor(
      "parent is waiting for its Task result",
      () => client.tasks.get(parent)?.status === "waiting",
    );

    const parentSession = client.frames
      .flatMap((frame) =>
        "tid" in frame &&
        frame.tid === parent &&
        "event" in frame &&
        frame.event.type === "session/init"
          ? [frame.event.session_id]
          : [],
      )
      .at(-1);
    assert.ok(parentSession, "the parent had no initial session");
    const killFrame = client.frames.length;
    client.killTask(parent, "subtree");
    await client.waitFor("parent and child exit as failed", () =>
      [parent, childTid].every((tid) => {
        const task = client.tasks.get(tid);
        return task?.status === "failed" && !task.alive;
      }),
    );

    // A terminal child can trigger an asynchronous mailbox wake after exit.
    await setTimeout(1_000);
    let parentStopped = false;
    let replayingParent = false;
    for (const frame of client.frames.slice(killFrame)) {
      if ("type" in frame && "tid" in frame && frame.tid === parent) {
        if (frame.type === "task_history_start") replayingParent = true;
        if (frame.type === "task_history_end") replayingParent = false;
      }
      if (
        "type" in frame &&
        (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
        frame.task.tid === parent
      ) {
        assert.notEqual(
          frame.task.status,
          "active",
          "the killed parent resumed",
        );
        parentStopped ||= frame.task.status === "failed";
        if (parentStopped)
          assert.equal(
            frame.task.alive ?? false,
            false,
            "the killed parent became live",
          );
      }
      if ("tid" in frame && frame.tid === parent && "event" in frame) {
        assert.notEqual(
          frame.event.type,
          "turn/working",
          "the killed parent started a turn",
        );
        // The post-exit history reload includes the original session init.
        if (frame.event.type === "session/init") {
          assert.ok(replayingParent, "the killed parent opened a live session");
          assert.equal(frame.event.session_id, parentSession);
        }
        assert.ok(
          !JSON.stringify(frame.event).includes("Sub-task results"),
          "the killed parent received child results",
        );
      }
    }
  },
);
