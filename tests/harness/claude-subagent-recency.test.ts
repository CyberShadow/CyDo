import assert from "node:assert/strict";
import { harnessTest } from "../lib/harness";

// Creates a virtual task through Claude's native subagent tool.
harnessTest(
  "viewing a finished Claude subagent keeps its activity time",
  {
    only: ["claude"],
    because: "Creates a virtual task through Claude's native subagent tool.",
  },
  async ({ client, agentType, backend }) => {
    const owner = await client.createTask(
      agentType,
      'spawn task reply with "child complete"',
      "blank",
    );
    const child = await client.waitFor("finished Claude subagent", () =>
      [...client.tasks.values()].find(
        (task) =>
          task.tid !== null &&
          task.parentTid === owner &&
          task.resourceKind === "claude_subagent" &&
          !task.isProcessing,
      ),
    );
    const childTid = child.tid!;
    await client.waitForTurnIdle(owner);

    // Restart so the child's settled history is unloaded (HarnessClient
    // auto-subscribes to child tasks on live task_updated frames).
    client.disconnect();
    await backend.stop();
    await backend.start();
    await client.reconnect();

    const childLastActive = client.tasks.get(childTid)?.lastActive;
    const ownerLastActive = client.tasks.get(owner)?.lastActive;
    assert.ok(
      childLastActive !== undefined && childLastActive > 0,
      "subagent should have a recorded activity time",
    );
    assert.ok(
      ownerLastActive !== undefined && ownerLastActive > 0,
      "owner should have a recorded activity time",
    );

    await client.reloadHistory(childTid);
    await client.waitFor("child transcript rendered", () =>
      [...(client.tasks.get(childTid)?.blocks.values() ?? [])].some(
        (block) => block.type === "text" && block.text.includes("child complete"),
      ),
    );

    await client.reloadHistory(owner);
    assert.equal(
      client.tasks.get(childTid)?.lastActive,
      childLastActive,
      "viewing a finished subagent must not bump its activity time",
    );
    assert.equal(
      client.tasks.get(owner)?.lastActive,
      ownerLastActive,
      "viewing a finished subagent must not bump its owner's activity time",
    );
  },
);
