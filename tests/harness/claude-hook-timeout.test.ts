import assert from "node:assert/strict";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { commandResults, harnessTest } from "../lib/harness";

const reason = "This command requires a review from the workspace owner.";
const marker = "claude-hook-timeout-marker.txt";
const command = `echo allowed > ${marker}`;

// Claude Code runs a PreToolUse hook from its settings and reports the
// hook's "ask" reason with the permission request.
harnessTest(
  "Claude includes the hook reason after permission timeout",
  {
    only: ["claude"],
    because: "Requires Claude Code's native PreToolUse ask decision.",
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions: {policy: ask, prompt_timeout: 1}
`,
  },
  async ({ client, agentType, backend }) => {
    const settingsPath = join(backend.env.CLAUDE_CONFIG_DIR!, "settings.json");
    const decision = JSON.stringify({
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "ask",
        permissionDecisionReason: reason,
      },
    });
    writeFileSync(
      settingsPath,
      JSON.stringify({
        ...JSON.parse(readFileSync(settingsPath, "utf8")),
        hooks: {
          PreToolUse: [
            {
              matcher: "Bash",
              hooks: [{ type: "command", command: `echo '${decision}'` }],
            },
          ],
        },
      }),
    );

    const tid = await client.createTask(agentType, `run command ${command}`);
    // Nobody answers the prompt, so the call ends with CyDo's denial.
    await client.waitForTurnIdle(
      tid,
      () => commandResults(client, tid, command).length > 0,
    );
    const [result] = commandResults(client, tid, command);
    assert.ok(result!.includes(reason), `Hook reason missing from: ${result}`);
    assert.equal(existsSync(join(backend.wsDir, marker)), false);
  },
);
