import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { computeStatusClass } from "../../web/src/taskStatus";
import { hangTimeout } from "../../web/src/test-support/hangTimeout";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { harnessTest } from "../lib/harness";
import { queryLiveBackendDb } from "../lib/history";

// Copilot emits unrecognized abort and session.info events when interrupting
// an in-flight external Task, which fails the harness's agent-data check.
harnessTest(
  "interrupted Task preparation preserves the replacement turn",
  {
    except: ["copilot"],
    because:
      "Copilot emits unrecognized abort and session.info events on interrupt.",
  },
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, ".worktree-gate-entered");
    const release = join(backend.wsDir, ".worktree-gate-release");
    const replacementRelease = join(backend.wsDir, ".replacement-release");
    const gitDir = execFileSync(
      "git",
      ["-C", backend.wsDir, "rev-parse", "--absolute-git-dir"],
      { encoding: "utf8" },
    ).trim();
    const hooks = join(gitDir, "hooks");
    execFileSync("git", [
      "-C",
      backend.wsDir,
      "config",
      "core.hooksPath",
      hooks,
    ]);
    // Bound the wait inside the Git subprocess even if the runner dies.
    writeFileSync(
      join(hooks, "post-checkout"),
      `#!/bin/sh
touch "${marker}"
i=0
while [ ! -f "${release}" ] && [ "$i" -lt ${hangTimeout / 100} ]; do
  i=$((i+1))
  sleep 0.1
done
test -f "${release}"
`,
      { mode: 0o755 },
    );

    try {
      const tid = await client.createTask(
        agentType,
        'call task spike reply with "gated-child-done"',
      );
      const dbPath = join(backend.workDir, "data/cydo/cydo.db");
      const status = () =>
        queryLiveBackendDb<{ status: string }>(
          dbPath,
          `SELECT status FROM tasks WHERE tid = ${tid}`,
        )[0]?.status;
      const dependencies = () =>
        queryLiveBackendDb<{ child_tid: number }>(
          dbPath,
          `SELECT child_tid FROM task_deps WHERE parent_tid = ${tid}`,
        );
      const children = () => client.childTids(tid, "subtask");
      const results = () => client.systemMessages(tid, "Sub-task results");

      await client.waitFor(
        "Git checkout hook enters the gate",
        () => existsSync(marker),
      );
      assert.deepEqual(children(), []);
      assert.equal(status(), "active");

      client.interrupt(tid);
      await client.waitForTurnIdle(
        tid,
        (task) => computeStatusClass(task) === "alive",
      );

      // Let the CLI finish acknowledging the interrupt before starting Bash.
      const primer = "replacement-primer";
      client.sendMessage(tid, primer);
      await client.waitForTurnIdle(tid, (task) => {
        const primerIndex = task.messages.findIndex(
          (message) =>
            message.type === "user" &&
            canonicalUserTextFromDisplayMessage(message) === primer,
        );
        return (
          computeStatusClass(task) === "alive" &&
          primerIndex >= 0 &&
          task.messages
            .slice(primerIndex + 1)
            .some((message) => message.type === "result")
        );
      });

      // Keep the replacement turn open until the registration assertions finish.
      const command = `while [ ! -f '${replacementRelease}' ]; do sleep 0.1; done`;
      client.sendMessage(tid, `run command with timeout 600000 ${command}`);
      const [replacementTool] = await client.waitFor(
        "replacement shell command is running",
        () =>
          [...(client.tasks.get(tid)?.blocks ?? [])].find(
            ([, block]) =>
              block.type === "tool_use" &&
              !block.result &&
              JSON.stringify(block.input)?.includes(replacementRelease),
          ),
      );
      assert.equal(status(), "active");
      assert.deepEqual(children(), []);

      writeFileSync(release, "");
      const child = await client.waitForOne(
        "forked child appears",
        children,
      );
      assert.equal(status(), "active", "parent status when the child appears");
      const registered = await client.waitFor(
        "batch dependency is registered",
        () => {
          const rows = dependencies();
          return rows.length > 0 && rows;
        },
      );
      assert.deepEqual(registered, [{ child_tid: child }]);
      // The dependency can be read from SQLite before registration finishes
      // in the backend event loop. Wait for a request handled by that loop.
      const response = await fetch(backend.baseURL, {
        signal: AbortSignal.timeout(hangTimeout),
      });
      assert.equal(response.status, 200);
      await response.body?.cancel();
      assert.equal(
        status(),
        "active",
        "parent status after batch registration",
      );
      assert.deepEqual(results(), []);

      writeFileSync(replacementRelease, "");
      const result = await client.waitForOne(
        "Sub-task results",
        results,
      );
      const messages = client.tasks.get(tid)!.messages;
      const replacement = messages.findIndex((message) =>
        message.blockIds?.includes(replacementTool),
      );
      const delivery = messages.findIndex(
        (message) => message.id === result.id,
      );
      assert.ok(replacement >= 0 && delivery > replacement);
      assert.ok(
        messages
          .slice(replacement + 1, delivery)
          .some((message) => message.type === "result"),
        "replacement turn ended before mailbox delivery",
      );
      assert.match(
        canonicalUserTextFromDisplayMessage(result),
        /gated-child-done/,
      );
      await client.waitFor(
        "delivered batch dependency is removed",
        () => dependencies().length === 0,
      );
    } finally {
      writeFileSync(replacementRelease, "");
      writeFileSync(release, "");
    }
  },
);
