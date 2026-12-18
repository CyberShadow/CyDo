import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";

// Claude can emit live model metadata on a silent resume before starting a turn.
harnessTest(
  "can switch model after silent resume",
  {
    only: ["claude"],
    because: "Exercises Claude's live model control before its first resumed turn",
  },
  async ({ client, agentType }) => {
    const reply = "silent-resume-ready";
    const tid = await client.createTask(
      agentType,
      `Please reply with "${reply}"`,
    );
    await expect(assistantText(await taskView(client, tid), reply)).toBeVisible();
    await client.waitForTurnIdle(tid);
    const initialModel = client.tasks.get(tid)?.model;

    client.closeStdin(tid);
    await client.waitFor("session stopped and resumable", () => {
      const task = client.tasks.get(tid);
      return task?.inputState === "stopped" && !task.alive && task.resumable;
    });

    client.resumeTask(tid);
    await client.waitFor(
      "silent resume is ready",
      () => client.tasks.get(tid)?.inputState === "ready",
    );
    const resumed = await client.reloadHistory(tid);
    assert.equal(resumed.alive, true);
    assert.equal(resumed.sessionInfo, null);
    await expect(assistantText(await taskView(client, tid), reply)).toBeVisible();

    const result = await client.setTaskOverrides(tid, { model_class: "small" });
    assert.equal(result.error, undefined);
    const switched = client.tasks.get(tid);
    assert.ok(switched?.model);
    const switchedModel = switched.model;
    assert.match(switchedModel, /^(?:claude-)?haiku(?:-|$)/);
    assert.ok(initialModel);
    assert.notEqual(switchedModel, initialModel);
    assert.equal(switched.sessionInfo, null);

    const reloaded = await client.reloadHistory(tid);
    assert.equal(reloaded.alive, true);
    assert.equal(reloaded.model, switchedModel);
    assert.equal(reloaded.sessionInfo, null);

    const nextReply = "silent-resume-model-switched";
    client.sendMessage(tid, `Please reply with "${nextReply}"`);
    await expect(assistantText(await taskView(client, tid), nextReply)).toBeVisible();
    await client.waitForTurnIdle(tid);
    const afterTurn = client.tasks.get(tid);
    assert.ok(afterTurn?.sessionInfo);
    assert.equal(afterTurn.model, switchedModel);
  },
);
