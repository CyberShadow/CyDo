import assert from "node:assert/strict";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { harnessTest } from "../lib/harness";

// Claude Code chooses its global state file using CLAUDE_CONFIG_DIR.
harnessTest(
  "Claude writes global state in the relocated profile",
  {
    only: ["claude"],
    because: "Exercises Claude Code's CLAUDE_CONFIG_DIR state file selection",
  },
  async ({ client, agentType, backend }) => {
    const homeState = join(backend.env.HOME!, ".claude.json");
    const profileState = join(backend.env.CLAUDE_CONFIG_DIR!, ".claude.json");
    const sentinel =
      '{"theme":"light","numStartups":100,"hasCompletedOnboarding":true}\n';
    assert.ok(!existsSync(profileState), "Expected a fresh Claude profile");
    writeFileSync(homeState, sentinel, { flag: "wx" });

    const tid = await client.createTask(agentType, 'Please reply with "OK"');
    const result = await client.waitFor("Claude turn result", () =>
      client.tasks
        .get(tid)
        ?.messages.find((message) => message.type === "result")
        ?.resultData,
    );
    assert.equal(result.isError, false, JSON.stringify(result));
    assert.equal(result.result, "OK");
    assert.equal(readFileSync(homeState, "utf8"), sentinel);
    assert.ok(
      existsSync(profileState),
      "Claude did not create its profile state",
    );
  },
);
