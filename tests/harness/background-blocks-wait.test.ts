import assert from "node:assert/strict";
import { extractResultText } from "../../web/src/toolResultFields";
import { blockedCommand } from "../lib/blocked-command";
import { harnessTest } from "../lib/harness";

// Claude and OpenCode expose their native background jobs to CyDo.
harnessTest(
  "refuses an inherited writer until the native background job stops",
  {
    only: ["claude", "opencode"],
    because: "only these drivers declare backgroundWorkObservable",
  },
  async ({ client, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "background-blocks-wait");
    const command = `touch '${gate.started}' && until test -f '${gate.releasePath}'; do sleep 0.1; done`;
    const start =
      agentType === "claude"
        ? "run detached command"
        : "run background command";
    const prompt =
      "call task test_commit_child_inherit run command" +
      " echo inherited > writer-child.txt && git add writer-child.txt && git commit -m 'inherited writer'";
    try {
      const parent = await client.createTask(
        agentType,
        `${start} ${command}`,
        "isolated",
      );
      await gate.waitForStart(client);
      await client.waitForTurnIdle(parent, (task) => task.status === "waiting");

      client.sendMessage(parent, `expect-tool-error\n${prompt}`);
      const refused = await client.waitFor(
        "Task refuses while the native job is running",
        () => client.toolBlocks(parent, "cydo:Task")[0]?.result,
      );
      assert.match(
        extractResultText(refused.content) ?? "",
        /Task refused: background work/,
      );
      assert.deepEqual(client.childTids(parent, "subtask"), []);

      gate.release();
      await client.waitForTurnIdle(parent, (task) => task.status === "alive");

      client.sendMessage(parent, prompt);
      const accepted = await client.waitFor(
        "retry returns the child result",
        () => client.toolBlocks(parent, "cydo:Task")[1]?.result,
      );
      assert.match(
        extractResultText(accepted.content) ?? "",
        /"status"\s*:\s*"success"/,
      );
      assert.equal(client.childTids(parent, "subtask").length, 1);
    } finally {
      gate.release();
    }
  },
);
