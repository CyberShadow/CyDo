import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView, welcomeView } from "../../web/src/headless/render";
import { taskPath } from "../../web/src/routing";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";

function firstList(client: HarnessClient, cursor = 0) {
  const frame = client.frames
    .slice(cursor)
    .find((frame) => "type" in frame && frame.type === "tasks_list");
  assert.ok(frame && "type" in frame && frame.type === "tasks_list");
  assert.equal(frame.complete, false);
  return frame;
}

harnessTest(
  "Focused task catalog starts with the deep task and its ancestors",
  {},
  async ({ client, agentType }) => {
    const marker = "catalog-focus-grandchild";
    const root = await client.createTask(
      agentType,
      `call task research call task research reply with "${marker}"`,
    );
    const parent = await client.waitFor(
      "child task",
      () => client.childTids(root, "subtask")[0],
    );
    const focus = await client.waitFor(
      "grandchild task",
      () => client.childTids(parent, "subtask")[0],
    );

    // An exit reload makes a subscribed client request a replacement replay.
    // Let it pass first so the focused socket receives only the announced one.
    await client.waitFor("grandchild exit reload", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "task_reload" &&
          frame.tid === focus &&
          frame.reason === "exit",
      ),
    );
    await client.reloadHistory(focus);
    await expect(
      assistantText(await taskView(client, focus), marker),
    ).toBeVisible();

    const cursor = client.frames.length;
    client.disconnect();
    await client.reconnect({ catalogResume: false });
    const ordinary = firstList(client, cursor).tasks.map(({ tid }) => tid);
    assert.ok(ordinary.includes(root));
    assert.ok(!ordinary.includes(parent) && !ordinary.includes(focus));

    const focused = new HarnessClient({ focus, focusHistory: true });
    try {
      await focused.waitForTaskList();
      const packet = firstList(focused);
      assert.equal(packet.history_tid, focus);
      const early = packet.tasks.map(({ tid }) => tid);
      for (const tid of [root, parent, focus]) {
        assert.ok(
          early.includes(tid),
          `Task ${tid} missing from the first packet`,
        );
      }

      await expect(
        assistantText(await taskView(focused, focus), marker),
      ).toBeVisible();
      await focused.waitForHistory();
      const historyStart = focused.frames.findIndex(
        (frame) =>
          "type" in frame &&
          frame.type === "task_history_start" &&
          frame.tid === focus,
      );
      const historyEnds = focused.frames.flatMap((frame, index) =>
        "type" in frame &&
        frame.type === "task_history_end" &&
        frame.tid === focus
          ? [index]
          : [],
      );
      assert.equal(historyEnds.length, 1);
      assert.ok(historyStart > focused.frames.indexOf(packet));
      assert.ok(historyEnds[0]! > historyStart);
      const rootSuffix = taskPath(null, null, root);
      await expect(
        welcomeView(focused).locator(`.sidebar-item[href$="${rootSuffix}"]`),
      ).toHaveCount(1);

      assert.ok(
        !focused.sentFrames.some(
          ({ type, tid }) => type === "request_history" && tid === focus,
        ),
      );

      const next = focused.frames.length;
      const nextRequest = focused.sentFrames.length;
      focused.disconnect();
      await focused.reconnect({
        focus: root,
        focusHistory: true,
        catalogResume: false,
      });
      const refocusPacket = firstList(focused, next);
      assert.equal(refocusPacket.history_tid, root);
      const refocused = refocusPacket.tasks.map(({ tid }) => tid);
      assert.ok(refocused.includes(root) && refocused.includes(parent));
      assert.ok(!refocused.includes(focus));
      await focused.waitForHistory();
      const requestedTids = focused.sentFrames
        .slice(nextRequest)
        .flatMap(({ type, tid }) => {
          if (type !== "request_history") return [];
          assert.ok(typeof tid === "number");
          return [tid];
        });
      // Retained child histories can resume on the same connection. The root
      // is the only replay that has no matching outbound request.
      assert.ok(!requestedTids.includes(root));
      assert.deepEqual(
        focused.frames
          .slice(next)
          .flatMap((frame) =>
            "type" in frame && frame.type === "task_history_end"
              ? [frame.tid]
              : [],
          )
          .sort((a, b) => a - b),
        [root, ...requestedTids].sort((a, b) => a - b),
      );
    } finally {
      focused.close();
    }
  },
);
