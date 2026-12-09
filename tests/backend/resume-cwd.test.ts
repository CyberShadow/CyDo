import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { commandResults, harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";

async function checkResumeCwd(
  client: HarnessClient,
  tid: number,
  expectedCwd: string,
  beforeEnd?: () => Promise<void>,
) {
  const pwdResults = () => commandResults(client, tid, "pwd");
  const initialCwd = await client.waitFor(
    "initial pwd result",
    () => pwdResults()[0],
  );
  assert.equal(initialCwd, expectedCwd);
  await client.waitForTurnIdle(tid);

  await beforeEnd?.();
  await endTask(client, tid);
  const view = taskView(client, tid);
  await expect(view.locator(".btn-banner-resume")).toBeEnabled();
  client.resumeTask(tid);
  await expect(view.locator(".btn-banner-stop")).toBeVisible();

  const nextResult = pwdResults().length;
  client.sendMessage(tid, "run command pwd");
  const resumedCwd = await client.waitFor(
    "resumed pwd result",
    () => pwdResults()[nextResult],
  );
  assert.equal(
    resumedCwd,
    expectedCwd,
    "resumed agent must use its original cwd",
  );
}

harnessTest(
  "resume keeps the project cwd after CreateWorktree",
  {},
  async ({ client, backend, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "run command pwd",
      undefined,
      "test_create_worktree",
    );
    await checkResumeCwd(client, tid, backend.wsDir, async () => {
      client.sendMessage(tid, "call create worktree");
      const gitFile = join(
        backend.wsDir,
        ".cydo",
        "tasks",
        String(tid),
        "worktree",
        ".git",
      );
      await client.waitFor("the top-level task worktree is created", () =>
        existsSync(gitFile),
      );
      await client.waitForTurnIdle(tid);
    });
  },
);

harnessTest(
  "resume keeps the checkout cwd of a worktree entry point",
  {},
  async ({ client, backend, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "run command pwd",
      undefined,
      "isolated",
    );
    const checkout = join(
      backend.wsDir,
      ".cydo",
      "tasks",
      String(tid),
      "worktree",
    );
    await checkResumeCwd(client, tid, checkout);
  },
);
