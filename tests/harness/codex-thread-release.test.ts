import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { assistantText } from "../lib/rendered-fixtures";
import { harnessTest } from "../lib/harness";

// Codex holds a cross-process writer lock on each loaded thread
harnessTest(
  "releases the thread writer lock before reporting a stopped session",
  {
    only: ["codex"],
    because: "Codex holds a cross-process writer lock on each loaded thread",
  },
  async ({ client, agentType }) => {
    const codexHome = process.env.CODEX_HOME;
    assert.ok(codexHome, "the harness must share the backend's CODEX_HOME");

    const tid = await client.createTask(
      agentType,
      'Please reply with "release-ready"',
    );
    const view = await taskView(client, tid);
    await expect(assistantText(view, "release-ready")).toBeVisible();
    await client.waitForTurnIdle(tid, (task) => Boolean(task.sessionInfo));

    const threadId = client.tasks.get(tid)?.sessionInfo?.sessionId;
    assert.ok(threadId, "expected a Codex thread ID on the running task");
    const lockPath = join(codexHome, "thread-writer-locks", `${threadId}.lock`);
    assert.ok(
      existsSync(lockPath),
      `expected Codex writer lock file at ${lockPath}`,
    );

    client.closeStdin(tid);
    await client.waitFor(
      "task not alive",
      () => client.tasks.get(tid)?.alive === false,
    );

    const probe = spawnSync("flock", ["-n", "-E", "99", lockPath, "true"], {
      encoding: "utf8",
    });
    assert.equal(
      probe.status,
      0,
      `expected thread writer lock ${lockPath} to be free on exit (status=${probe.status}, stderr=${probe.stderr})`,
    );

    client.sendMessage(tid, 'Please reply with "resumed-after-release"');
    await expect(assistantText(view, "resumed-after-release")).toBeVisible();
    await client.waitForTurnIdle(tid);
    const taskError = client.tasks.get(tid)?.error ?? "";
    assert.doesNotMatch(taskError, /already has an active writer|is closing/);
    assert.equal(taskError, "");
  },
);
