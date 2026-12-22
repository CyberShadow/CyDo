import { admits } from "../../web/src/taskProjections";
import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { taskDirPath, tasksRootForWorkDir } from "../lib/backend";
import { commandResults, harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";

async function measure(client: HarnessClient, tid: number) {
  const reading = await client.requestDiskUsage(tid);
  assert.equal(reading.error, undefined);
  assert.ok(reading.view);
  return reading.view;
}

harnessTest(
  "measures live disk usage and requests cleanup",
  {},
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(
      agentType,
      'reply with "Disk check ready"',
    );
    await client.waitForTurnIdle(tid);
    assert(admits(client.tasks.get(tid), "disk_cleanup"));
    const taskDir = taskDirPath(tid, tasksRootForWorkDir(backend.workDir));
    const initial = await measure(client, tid);
    assert.equal(initial.task_dir, taskDir);
    const taskFile = Buffer.alloc(4096);
    mkdirSync(taskDir, { recursive: true });
    writeFileSync(join(taskDir, "disk-usage-test.bin"), taskFile);
    const { temporary_dir } = initial;
    // The Nix cell's bwrap shim leaves the task temp mount at its host path.
    const hostTemp = "'" + temporary_dir.replaceAll("'", "'\\''") + "'";
    const command = `export TMPDIR=${hostTemp}; head -c 300000 /dev/zero > "$TMPDIR/big.bin" && wc -c < "$TMPDIR/big.bin"`;
    const beforeWork = client.frames.length;
    client.sendMessage(tid, `run command ${command}`);
    await client.waitForTurnIdle(
      tid,
      () => commandResults(client, tid, command).length === 1,
    );
    const idle = client.tasks.get(tid);
    assert.ok(idle);
    assert.ok(
      client.frames
        .slice(beforeWork)
        .some(
          (frame) =>
            "type" in frame &&
            (frame.type === "task_catalog_updated" ||
              frame.type === "task_updated") &&
            frame.task.tid === tid &&
            frame.task.isProcessing &&
            frame.task.action_refusals?.disk_cleanup === "Task is busy",
        ),
      "the catalog must publish cleanup as unavailable during a work turn",
    );
    assert(admits(idle, "disk_cleanup"));
    assert.deepEqual(commandResults(client, tid, command), ["300000"]);
    const live = await measure(client, tid);
    assert.equal(live.task_dir, taskDir);
    assert.ok(live.task_bytes >= initial.task_bytes + taskFile.length);
    assert.ok(live.temporary_bytes >= 300000, JSON.stringify(live));
    assert.ok(live.total_bytes >= 300000);
    assert.notEqual(live.shared_temporary_bytes, null);

    const pending = client.requestDiskCleanup(tid);
    assert.equal(client.tasks.get(tid)?.diskCleanup?.pending, true);
    const receipt = await pending;
    assert.equal(receipt.error ?? null, null);
    assert.equal(client.tasks.get(tid)?.diskCleanup, null);
    const row = (await taskView(client, tid))
      .locator(".system-user-message")
      .filter({ hasText: "Disk cleanup request" });
    await expect(row).toHaveCount(1);
    const cleanup = await client.waitFor("native disk cleanup echo", () =>
      client
        .systemMessages(tid, "Disk cleanup request")
        .find((message) => message.storedUser && message.seq !== undefined),
    );
    const cleanupText = canonicalUserTextFromDisplayMessage(cleanup);
    assert.match(cleanupText, /big\.bin/);
    assert.match(cleanupText, /The user asked you/);
    assert.ok(cleanupText.includes(`Task directory ${taskDir}:`));
    assert.ok(cleanup.rawSource);

    await client.waitForTurnIdle(tid, (task) => {
      const cleanupIndex = task.messages.findIndex(
        (message) => message.id === cleanup.id,
      );
      if (cleanupIndex < 0) return false;
      return task.messages
        .slice(cleanupIndex + 1)
        .some(
          (message) =>
            message.type === "assistant" &&
            message.blockIds?.some(
              (id) => task.blocks.get(id)?.text === "Done.",
            ),
        );
    });
    const settled = client.tasks.get(tid);
    assert.ok(settled);
    assert.equal(settled.status, idle.status);
    assert.equal(settled.error, undefined);
    await measure(client, tid);

    await endTask(client, tid);
    assert.equal((await measure(client, tid)).shared_temporary_bytes, null);
  },
);
