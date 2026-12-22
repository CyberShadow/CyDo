import { admits } from "../../web/src/taskProjections";
import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { extractResultText } from "../../web/src/toolResultFields";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";
import { endTask } from "../lib/session-lifecycle";

const agyOnly = {
  only: ["agy"] as ["agy"],
  because: "Antigravity native subagents are an agy capability",
};

async function subagentTid(client: HarnessClient, parentTid: number) {
  const child = await client.waitForOne(
    `Antigravity subagent of task ${parentTid}`,
    () =>
      [...client.tasks.values()].filter(
        (task) =>
          task.parentTid === parentTid && task.resourceKind === "agy_subagent"
      )
  );
  assert.ok(child.tid !== null);
  return child.tid;
}

async function expectHistory(
  client: HarnessClient,
  tid: number,
  prompt: string,
  reply: string
) {
  const view = await taskView(client, tid);
  const promptRow = view.locator(".user-message", { hasText: prompt });
  await expect(promptRow).toHaveCount(1);
  await expect(promptRow).toBeVisible();
  await expect(assistantText(view, reply)).toBeVisible();
}

async function expectSubagentLink(
  client: HarnessClient,
  parentTid: number,
  childTid: number
) {
  return expect(
    (await taskView(client, parentTid)).locator('[data-testid="agy-subagent-open"]')
  ).toHaveAttribute("href", `/task/${childTid}`);
}

async function expectCommandResult(
  client: HarnessClient,
  tid: number,
  output: string
) {
  await client.waitFor(`successful command result in task ${tid}`, () =>
    client
      .toolBlocks(tid, "agy/run_command")
      .some(
        ({ result }) =>
          result &&
          !result.isError &&
          extractResultText(result.content)?.trim() === output
      )
  );
  assert.equal(client.toolBlocks(tid, "agy/run_command").length, 1);
  const result = (await taskView(client, tid)).locator('[data-testid="tool-result"]');
  await expect(result).toHaveCount(1);
  await expect(result).toContainText(output);
}

async function expectOwnerIdle(client: HarnessClient, tid: number) {
  await expect(
    assistantText(await taskView(client, tid), "spawn child done")
  ).toBeVisible();
  await client.waitForTurnIdle(tid, (task) => task.alive);
}

function waitForTurnResult(client: HarnessClient, tid: number) {
  return client.waitFor(
    `turn result in task ${tid}`,
    () =>
      client.tasks
        .get(tid)
        ?.messages.filter((message) => message.type === "result")
        .at(-1)?.resultData
  );
}

// Antigravity's native invoke_subagent creates nested tasks with their own history.
harnessTest(
  "spawns nested subagents with their prompts and keeps them after the owner ends",
  agyOnly,
  async ({ client, agentType }) => {
    const reply = "agy-grandchild-done";
    const grandchildPrompt = `reply with "${reply}"`;
    const childPrompt = `spawn child ${grandchildPrompt}`;
    const ownerTid = await client.createTask(
      agentType,
      `spawn child ${childPrompt}`,
      "blank"
    );
    const childTid = await subagentTid(client, ownerTid);
    assert.equal(client.tasks.get(childTid)?.title, "agy child");
    const grandchildTid = await subagentTid(client, childTid);

    await expectHistory(client, childTid, childPrompt, "spawn child done");
    await expectHistory(client, grandchildTid, grandchildPrompt, reply);
    await expectSubagentLink(client, childTid, grandchildTid);
    await expectSubagentLink(client, ownerTid, childTid);
    await expectOwnerIdle(client, ownerTid);

    for (const tid of [childTid, grandchildTid]) {
      await client.waitForTurnIdle(tid, (task) => task.status === "completed");
      const task = client.tasks.get(tid)!;
      assert.ok(task.actionRefusals);
      for (const action of ["send", "draft", "stop", "resume"] as const) {
        assert.equal(
          typeof task.actionRefusals[action],
          "string",
          `task ${tid}: ${action}`
        );
      }
    }

    const beforeEnd = client.frames.length;
    await endTask(client, ownerTid);
    await client.waitFor("owner exit reload", () =>
      client.frames
        .slice(beforeEnd)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "task_reload" &&
            frame.tid === ownerTid
        )
    );
    assert.equal(client.tasks.get(ownerTid)?.alive, false);

    const child = await client.reloadHistory(childTid);
    const grandchild = await client.reloadHistory(grandchildTid);
    assert.ok(!child.resourceMissing);
    assert.ok(!grandchild.resourceMissing);
    await expectHistory(client, childTid, childPrompt, "spawn child done");
    await expectHistory(client, grandchildTid, grandchildPrompt, reply);
  }
);

// Antigravity streams and cancels native children through the owner's ACP session.
harnessTest(
  "streams a running subagent live and interrupts it",
  agyOnly,
  async ({ client, agentType }) => {
    const output = "agy-child-live stall-on-followup";
    const ownerTid = await client.createTask(
      agentType,
      `spawn child run command echo ${output}`,
      "blank"
    );
    const childTid = await subagentTid(client, ownerTid);
    await client.waitFor("child running and interruptible", () => {
      const task = client.tasks.get(childTid);
      return task?.isProcessing && admits(task, "interrupt");
    });
    await expectCommandResult(client, childTid, output);
    assert.equal(client.tasks.get(childTid)?.isProcessing, true);

    await client.reloadHistory(childTid);
    await expectCommandResult(client, childTid, output);
    assert.equal(client.tasks.get(childTid)?.isProcessing, true);
    assert(admits(client.tasks.get(childTid), "interrupt"));

    client.interrupt(childTid);
    await client.waitForTurnIdle(
      childTid,
      (task) => task.status === "completed"
    );
    const childResult = await waitForTurnResult(client, childTid);
    assert.equal(childResult.endReason, "interrupted");

    await expectOwnerIdle(client, ownerTid);
    const ownerResult = await waitForTurnResult(client, ownerTid);
    assert.equal(
      ownerResult.stopReason,
      "end_turn",
      "owner ACP turn must complete normally"
    );
    assert.equal(ownerResult.endReason, "completed");

    await client.reloadHistory(childTid);
    await expectCommandResult(client, childTid, output);
  }
);

// Antigravity's native child uses ACP to request command permission.
harnessTest(
  "asks once for a subagent's command permission in the subagent task",
  {
    ...agyOnly,
    cydoConfig: `default_agent: agy
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions: {policy: ask}
agents:
  agy: {driver: agy}
`,
  },
  async ({ client, agentType }) => {
    const output = "agy-child-permission";
    const ownerTid = await client.createTask(
      agentType,
      `spawn child run command echo ${output}`,
      "blank"
    );
    const childTid = await subagentTid(client, ownerTid);
    const prompts = () =>
      client.frames.flatMap((frame) =>
        "type" in frame && frame.type === "permission_prompt" ? [frame] : []
      );
    const prompt = await client.waitForOne(
      "command permission prompt",
      prompts
    );
    assert.equal(prompt.tid, childTid);
    const command = await client.waitForOne("child command", () =>
      client.toolBlocks(childTid, "agy/run_command")
    );
    assert.equal(prompt.tool_use_id, command.itemId);
    await client.waitFor("child needs a permission decision", () => {
      const child = client.tasks.get(childTid);
      return (
        child?.needsAttention &&
        child.pendingPermission?.toolUseId === command.itemId
      );
    });
    assert.ok(!client.tasks.get(ownerTid)?.pendingPermission);

    client["send"]({
      type: "permission_prompt_response",
      correlation_id: crypto.randomUUID(),
      tid: childTid,
      tool_use_id: command.itemId,
      content: JSON.stringify({ behavior: "allow" }),
    });
    await expectCommandResult(client, childTid, output);
    await expectOwnerIdle(client, ownerTid);
    await client.waitFor("permission attention clears", () => {
      const child = client.tasks.get(childTid);
      return child && !child.needsAttention && !child.pendingPermission;
    });
    assert.deepEqual(
      prompts().map(({ tid, tool_use_id }) => ({ tid, tool_use_id })),
      [
        { tid: childTid, tool_use_id: command.itemId },
        { tid: childTid, tool_use_id: null },
      ]
    );
  }
);
