import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { extractResultText } from "../../web/src/toolResultFields";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { harnessTest } from "../lib/harness";
import {
  assertWake,
  hasAgentReply,
  markerCommand,
  taskSnapshots,
  waitForCheck,
  waitForSleep,
  waitPrompt,
  waitUntilOptions,
} from "../lib/wait-until";

harnessTest(
  "WaitUntil sleeps without a process and wakes when the condition holds",
  waitUntilOptions,
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "wait-until-ready");
    const tid = await client.createTask(
      agentType,
      waitPrompt(markerCommand(marker)),
    );
    const sleep = await waitForSleep(client, tid);
    const check = await waitForCheck(client, tid, sleep.check_count + 1);
    assert.equal(check.last_check?.outcome, "unmet");

    const after = client.frames.length;
    writeFileSync(marker, "");
    await assertWake(
      client,
      tid,
      "The condition you were waiting for is met: Test marker is ready",
    );
    await client.waitForTurnIdle(
      tid,
      (task) => task.status === "alive" && task.alive,
    );
    // Claude repairs the discarded acknowledgement in its saved transcript.
    if (agentType === "claude") {
      await client.reloadHistory(tid);
      const [block] = client.toolBlocks(tid, "cydo:WaitUntil");
      assert.ok(block?.result);
      const message = extractResultText(block.result.content);
      assert.match(message ?? "", /^Waiting until: Test marker is ready\./);
      assert.deepEqual(block.result.toolResult, { status: "armed", message });
      const row = (await taskView(client, tid)).locator(
        `[id=${JSON.stringify(`tool-${block.itemId}`)}]`,
      );
      await expect(row.locator(".tool-result-header")).toBeVisible();
      await expect(row.locator(".tool-result-container")).toHaveCount(0);
    }
    assert.ok(
      taskSnapshots(client, tid, after).some(
        (task) => task.status === "active",
      ),
    );
    const [wake] = client.systemMessages(tid, "Wait ended");
    assert.ok(wake);
    assert.match(
      canonicalUserTextFromDisplayMessage(wake),
      /^wait-marker-ready$/m,
    );
  },
);

harnessTest(
  "WaitUntil returns an already met condition without sleeping",
  waitUntilOptions,
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "wait-until-already-ready");
    writeFileSync(marker, "");
    const tid = await client.createTask(
      agentType,
      waitPrompt(markerCommand(marker)),
    );
    const result = await client.waitFor(
      "WaitUntil returns its preflight result",
      () =>
        client.toolBlocks(tid, "cydo:WaitUntil").find((block) => block.result)
          ?.result,
    );
    const output = extractResultText(result.content) ?? "";
    assert.match(output, /Condition already met/i);
    assert.match(output, /wait-marker-ready/);
    await client.waitForTurnIdle(
      tid,
      (task) => task.status === "alive" && task.alive,
    );
    assert.ok(
      taskSnapshots(client, tid).every((task) => task.status !== "sleeping"),
    );
  },
);

harnessTest(
  "A user message that ends a wait carries the notice in its own transcript row",
  waitUntilOptions,
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, waitPrompt("exit 1"));
    await waitForSleep(client, tid);
    const after = client.frames.length;
    const prompt = 'reply with "incoming-message-received"';
    client.sendMessage(tid, prompt);

    await client.waitFor("agent answers the message", () =>
      hasAgentReply(client, tid, "incoming-message-received"),
    );
    await client.waitForTurnIdle(
      tid,
      (task) => task.status === "alive" && task.alive,
    );
    const assertOneRow = () => {
      const rows = client.systemMessages(tid, "Wait ended");
      assert.equal(rows.length, 1);
      assert.equal(rows[0]!.pending ?? false, false);
      assert.equal(canonicalUserTextFromDisplayMessage(rows[0]!), prompt);
      assert.equal(
        client.tasks
          .get(tid)!
          .messages.filter(
            (message) =>
              message.type === "user" &&
              canonicalUserTextFromDisplayMessage(message) === prompt,
          ).length,
        1,
      );
    };
    assertOneRow();
    assert.equal(
      taskSnapshots(client, tid).at(-1)?.condition_wait ?? null,
      null,
    );
    assert.ok(
      !client.frames
        .slice(after)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "cydo/task_diagnostic",
        ),
    );
    await client.reloadHistory(tid);
    assertOneRow();
  },
);
