import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView, welcomeView } from "../../web/src/headless/render";
import { taskPath } from "../../web/src/routing";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";

function firstListTids(client: HarnessClient, cursor = 0) {
  const frame = client.frames
    .slice(cursor)
    .find((frame) => "type" in frame && frame.type === "tasks_list");
  assert.ok(frame && "type" in frame && frame.type === "tasks_list");
  assert.equal(frame.complete, false);
  return frame.tasks.map(({ tid }) => tid);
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

    await client.reloadHistory(focus);
    await expect(assistantText(await taskView(client, focus), marker)).toBeVisible();

    const cursor = client.frames.length;
    client.disconnect();
    await client.reconnect();
    const ordinary = firstListTids(client, cursor);
    assert.ok(ordinary.includes(root));
    assert.ok(!ordinary.includes(parent) && !ordinary.includes(focus));

    const focused = new HarnessClient({ focus });
    try {
      await focused.waitForTaskList();
      const early = firstListTids(focused);
      for (const tid of [root, parent, focus]) {
        assert.ok(
          early.includes(tid),
          `Task ${tid} missing from the first packet`,
        );
      }

      await focused.reloadHistory(focus);
      await expect(
        assistantText(await taskView(focused, focus), marker),
      ).toBeVisible();
      const rootSuffix = taskPath(null, null, root);
      await expect(
        welcomeView(focused).locator(`.sidebar-item[href$="${rootSuffix}"]`),
      ).toHaveCount(1);

      const next = focused.frames.length;
      focused.disconnect();
      await focused.reconnect({ focus: root });
      const refocused = firstListTids(focused, next);
      assert.ok(refocused.includes(root) && refocused.includes(parent));
      assert.ok(!refocused.includes(focus));
    } finally {
      focused.close();
    }
  },
);
