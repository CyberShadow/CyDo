import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { assistantText, currentMessageList } from "../lib/rendered-fixtures";

harnessTest(
  "provider HTTP 400 ends the turn with a visible error",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "provider-http-400");
    const view = await taskView(client, tid);

    const waitForResult = (since: number) =>
      client.waitFor("turn result", () =>
        client.frames.slice(since).find(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "turn/result",
        ),
      );

    await waitForResult(0);
    await client.waitForTurnIdle(tid);
    await expect(currentMessageList(view)).toContainText(
      "mock provider failure",
    );

    const followUp = client.frames.length;
    client.sendMessage(tid, 'Please reply with "provider-recovered"');
    const result = await waitForResult(followUp);
    assert.ok("event" in result && result.event.type === "turn/result");
    assert.ok(!result.event.is_error, JSON.stringify(result.event));
    await expect(assistantText(view, "provider-recovered")).toBeVisible();
  },
);
