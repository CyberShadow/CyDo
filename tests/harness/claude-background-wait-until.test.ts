import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { extractResultText } from "../../web/src/toolResultFields";
import { readBackendLog } from "../lib/backend";
import { harnessTest } from "../lib/harness";
import {
  hasAgentReply,
  taskSnapshots,
  waitPrompt,
  waitUntilOptions,
} from "../lib/wait-until";

const backendLog = "/tmp/claude-background-wait-until.log";

// Claude's native Agent can keep running after its owner's turn settles.
harnessTest(
  "reject WaitUntil from a background subagent",
  {
    cydoConfig: (agent) => `${waitUntilOptions.cydoConfig(agent)}
agents:
  claude:
    permissions:
      auto_mode: true
`,
    backendLogPath: backendLog,
    only: ["claude"],
    because: "Uses Claude's native background Agent tool.",
  },
  async ({ client, agentType, backend }) => {
    const owner = await client.createTask(
      agentType,
      "Claude background WaitUntil fixture",
      "blank",
    );
    const child = await client.waitFor("native background subagent starts", () =>
      [...client.tasks.values()].find(
        (task) =>
          task.tid !== null &&
          task.parentTid === owner &&
          task.resourceKind === "claude_subagent",
      ),
    );
    // CyDo keeps the task active while native background work is outstanding.
    // Wait for Claude to finish both the initial turn and CyDo's reminder.
    await client.waitFor("owner finishes the background-work reminder turn", () =>
      client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === owner &&
          frame.event.type === "turn/result" &&
          frame.event.result === "Waiting for the background child.",
      ),
    );
    const after = client.frames.length;
    const logOffset = readBackendLog(backendLog).length;
    writeFileSync(join(backend.wsDir, "claude-child-wait-until.release"), "");

    const assertNoInterrupt = () => {
      const interrupt = readBackendLog(backendLog)
        .slice(logOffset)
        .split("\n")
        .find(
          (line) =>
            line.includes("[claude] > ") && line.includes('"subtype":"interrupt"'),
        );
      assert.equal(interrupt, undefined, "subagent WaitUntil interrupted the Claude session");
    };
    const childTid = child.tid!;
    const result = await client.waitFor("subagent WaitUntil receives an error", () => {
      assertNoInterrupt();
      return client.toolBlocks(childTid, "cydo:WaitUntil").find((block) => block.result)
        ?.result;
    });
    assert.equal(result.isError, true);
    assert.match(extractResultText(result.content) ?? "", /only the main agent can call this tool/i);

    await client.waitForTurnIdle(childTid);
    await client.waitForTurnIdle(owner, () =>
      hasAgentReply(client, owner, "Received the background WaitUntil child result."),
    );

    client.sendMessage(owner, waitPrompt("echo owner-waituntil-succeeded"));
    const ownerResult = await client.waitFor("owner WaitUntil returns its preflight result", () =>
      client.toolBlocks(owner, "cydo:WaitUntil").find((block) =>
        extractResultText(block.result?.content)?.includes("owner-waituntil-succeeded"),
      )?.result,
    );
    assert.ok(!ownerResult.isError);
    assert.match(extractResultText(ownerResult.content) ?? "", /Condition already met.*owner-waituntil-succeeded/s);
    await client.waitForTurnIdle(owner);
    assertNoInterrupt();
    assert.ok(
      taskSnapshots(client, owner, after).every((task) => !task.condition_wait),
      "subagent WaitUntil put the owner into a condition wait",
    );
  },
);
