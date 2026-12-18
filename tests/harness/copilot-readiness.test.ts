import assert from "node:assert/strict";
import { harnessTest } from "../lib/harness";

// Copilot abandons pending tool calls as part of the SDK idle transition.
harnessTest(
  "Copilot snapshots stay busy until the interrupted permission turn result",
  {
    only: ["copilot"],
    because:
      "exercises Copilot's SDK idle transition with pending MCP permission",
    cydoConfig: `default_agent: copilot
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions: {policy: ask, prompt_timeout: 3600}
agents:
  copilot: {driver: copilot}
`,
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, 'Please reply with "ready"');
    await client.waitForTurnIdle(tid);
    client.sendMessage(tid, "run unsandboxed command echo permission-check");
    await client.waitFor(
      "pending host command permission",
      () => client.tasks.get(tid)?.pendingPermission ?? undefined,
    );
    assert.equal(client.tasks.get(tid)?.inputState, "busy");

    const cursor = client.frames.length;
    client.interrupt(tid);
    await client.waitFor("interrupted turn result", () =>
      client.frames
        .slice(cursor)
        .find(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "turn/result",
        ),
    );
    await client.waitFor("ready after permission withdrawal", () => {
      const task = client.tasks.get(tid);
      return task?.inputState === "ready" && !task.pendingPermission;
    });

    const frames = client.frames.slice(cursor);
    const result = frames.findIndex(
      (frame) =>
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "turn/result",
    );
    const ready = frames.findIndex(
      (frame) =>
        "type" in frame &&
        frame.type === "task_updated" &&
        frame.task.tid === tid &&
        frame.details.input_state === "ready",
    );
    assert.ok(
      result >= 0 && ready > result,
      `result index ${result}, ready index ${ready}`,
    );
  },
);
