import assert from "node:assert/strict";
import { rmSync, writeFileSync } from "node:fs";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";

const workspace = "/tmp/cydo-test-workspace";
const launcher = `${workspace}/failure-outcome-agent`;
const die = `${launcher}.die`;
const failure = "simulated agent crash";

harnessTest(
  "task failure reason survives history reload and backend restart",
  {
    cydoConfig(agentType) {
      const bin = `CYDO_${agentType.toUpperCase()}_BIN`;
      const executable = process.env[bin] ?? agentType;
      writeFileSync(
        launcher,
        `#!/bin/sh
# Preserve stdin across the shell's background-job redirection.
exec 3<&0
'${executable.replaceAll("'", "'\\''")}' "$@" <&3 3<&- &
pid=$!
exec 3<&-
while kill -0 "$pid" 2>/dev/null; do
  if [ -f "${die}" ]; then
    kill -9 "$pid"
    wait "$pid" 2>/dev/null
    printf '%s\\n' '${failure}' >&2
    exit 3
  fi
  sleep 0.05
done
wait "$pid"
`,
        { mode: 0o755 },
      );
      return `default_agent: ${agentType}
workspaces:
  local:
    root: ${workspace}
agents:
  ${agentType}:
    driver: ${agentType}
    sandbox:
      env:
        ${bin}: ${launcher}
`;
    },
  },
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "before-crash"',
    );
    const view = await taskView(client, tid);
    const label = `Session failed: ${failure}`;
    await expect(assistantText(view, "before-crash")).toBeVisible();
    await client.waitForTurnIdle(tid);
    client.subscribeHistory(tid);
    await client.waitForHistory();

    const cursor = client.sentFrames.length;
    writeFileSync(die, "");
    try {
      await client.waitFor("failed task with its crash reason", () => {
        const task = client.tasks.get(tid);
        return task?.status === "failed" && task.error === failure;
      });
      await client.waitFor("replacement history request after exit", () =>
        client.sentFrames
          .slice(cursor)
          .some(
            (frame) => frame.type === "request_history" && frame.tid === tid,
          ),
      );
      await client.waitForHistory();
      await expect(view.locator(".resume-bar")).toContainText(label);
    } finally {
      rmSync(die);
    }

    client.disconnect();
    await backend.restart();
    await client.reconnect();

    const restored = await client.waitFor("restored task catalog entry", () =>
      client.tasks.get(tid),
    );
    assert.equal(restored.status, "failed");
    assert.equal(restored.error, failure);
    client.subscribeHistory(tid);
    await client.waitForHistory();
    await expect(view.locator(".resume-bar")).toContainText(label);
  },
);
