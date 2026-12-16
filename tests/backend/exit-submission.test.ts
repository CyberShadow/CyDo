import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";

harnessTest(
  "submission before exit reload resumes the task",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "before-exit"',
    );
    const view = taskView(client, tid);
    await expect(assistantText(view, "before-exit")).toBeVisible();
    await client.waitForTurnIdle(tid);
    await client.waitForHistory();

    const cursor = client.sentFrames.length;
    let nonce: string | undefined;
    client.onTaskEvent = (eventTid, event) => {
      if (eventTid !== tid || event.type !== "process/exit") return;
      client.onTaskEvent = undefined;
      nonce = client.sendMessage(tid, 'Please reply with "after-exit"');
    };
    client.killTask(tid, "task");

    await client.waitFor("message before replacement history request", () => {
      const sent = client.sentFrames
        .slice(cursor)
        .filter((frame) => frame.tid === tid);
      const request = sent.findIndex(
        (frame) => frame.type === "request_history",
      );
      if (request < 0) return false;
      assert.ok(nonce);
      const message = sent.findIndex(
        (frame) => frame.type === "message" && frame.correlation_id === nonce,
      );
      assert.ok(message >= 0 && message < request, JSON.stringify(sent));
      return true;
    });

    await client.waitFor("reply to the in-flight submission", () => {
      const rejection = client.frames.find(
        (frame) =>
          "type" in frame &&
          frame.type === "cydo/submission_rejected" &&
          frame.correlation_id === nonce,
      );
      assert.equal(rejection, undefined, JSON.stringify(rejection));
      return assistantText(view, "after-exit")
        .count()
        .then((count) => count > 0);
    });
  },
);
