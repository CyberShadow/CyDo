import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import type { HarnessClient } from "../../web/src/headless/client";
import { writeTestConfig } from "../lib/config";
import { harnessTest } from "../lib/harness";

const workspace = "/tmp/cydo-test-workspace";
const configPath = "/tmp/playwright-home/.config/cydo/config.yaml";
const marker = "permission-reload-marker.txt";

function config(alias: string) {
  return `default_agent: claude
workspaces:
  local:
    root: ${workspace}
    permissions: {policy: ask, prompt_timeout: 3600}
agents:
  claude: {driver: claude}
${alias}`;
}

const claudeAlias = "  reload-alias: {driver: claude}\n";
const options = {
  only: ["claude"] as ["claude"],
  because: "Claude supplies a live can_use_tool request",
  cydoConfig: config(claudeAlias),
};

async function warmClaude(client: HarnessClient) {
  const tid = await client.createTask("reload-alias", 'reply with "warmup"');
  await client.waitForTurnIdle(tid, (task) =>
    [...task.blocks.values()].some(
      (block) => block.type === "text" && block.text.trim() === "warmup",
    ),
  );
  return tid;
}

async function pendingCommand(client: HarnessClient) {
  const tid = await warmClaude(client);
  client.sendMessage(tid, `run command echo allowed > ${marker}`);
  const prompt = await client.waitFor(
    "Claude's pending Bash permission",
    () => client.tasks.get(tid)?.pendingPermission ?? undefined,
  );
  assert.equal(existsSync(`${workspace}/${marker}`), false);
  return { tid, tool_use_id: prompt.toolUseId };
}

async function reload(client: HarnessClient, tid: number, alias: string) {
  const cursor = client.frames.length;
  writeTestConfig(configPath, config(alias));
  await client.waitFor("reloaded configuration", () =>
    client.frames
      .slice(cursor)
      .find((frame) => "type" in frame && frame.type === "server_status"),
  );
  const update = client.frames
    .slice(cursor)
    .reverse()
    .find(
      (frame) =>
        "type" in frame &&
        (frame.type === "task_updated" ||
          frame.type === "task_catalog_updated") &&
        frame.task.tid === tid,
    );
  assert.ok(
    update &&
      "type" in update &&
      (update.type === "task_updated" ||
        update.type === "task_catalog_updated"),
  );
  assert.ok(update.task.action_refusals);
  return update.task.action_refusals;
}

for (const [change, alias] of [
  ["removal", ""],
  [
    "pool conversion",
    "  reload-alias: {pool: {strategy: round_robin, members: [claude]}}\n",
  ],
] as const) {
  // Claude-only: keep a real Bash permission prompt pending across reload.
  harnessTest(
    `refuses pending permission actions after alias ${change}`,
    options,
    async ({ client }) => {
      const prompt = await pendingCommand(client);
      const { tid } = prompt;
      const refusals = await reload(client, tid, alias);
      const message =
        change === "removal"
          ? "Unknown configured agent: reload-alias"
          : `Task ${tid} has native history but names pool reload-alias. Restore the original agent under this name in the config to resume its history.`;
      assert.equal(refusals.respond, message);

      const cursor = client.frames.length;
      for (const type of [
        "permission_prompt_cancel_timeout",
        "permission_prompt_response",
      ] as const) {
        const message =
          change === "removal"
            ? "Unknown configured agent: reload-alias"
            : `Task ${tid} has native history but names pool reload-alias. Restore the original agent under this name in the config to resume its history.`;
        let refused;
        if (type === "permission_prompt_response") {
          const correlationId = client.answerPermission(
            tid,
            JSON.stringify({ behavior: "allow" }),
          );
          refused = client
            .waitForOne("permission answer refusal", () =>
              client.frames
                .slice(cursor)
                .filter(
                  (frame) =>
                    "type" in frame &&
                    frame.type === "task_write_result" &&
                    frame.correlation_id === correlationId,
                ),
            )
            .then((frame) => {
              assert.deepEqual(frame, {
                type: "task_write_result",
                tid,
                correlation_id: correlationId,
                error: message,
              });
            });
        } else {
          refused = client.expectServerError(tid, message);
          client.send({ type, ...prompt });
        }
        await Promise.all([
          refused,
          // A reply on the same socket bounds the admission check.
          client
            .requestTaskTypes("local", workspace)
            .then(() => client.assertHealthy()),
        ]);
      }
      await client.waitFor("typed permission diagnostic", () =>
        client.frames
          .slice(cursor)
          .some(
            (frame) =>
              "event" in frame &&
              frame.tid === tid &&
              frame.event.type === "cydo/task_diagnostic" &&
              frame.event.subject === "Permission denied" &&
              frame.event.body.includes(
                change === "removal"
                  ? "Unknown configured agent: reload-alias"
                  : "Restore the original agent under this name",
              ),
          ),
      );
      assert.equal(
        client.frames
          .slice(cursor)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "permission_prompt_timeout_cancelled" &&
              frame.tid === tid,
          ),
        false,
      );
      assert.equal(
        client.tasks.get(tid)?.pendingPermission?.toolUseId,
        prompt.tool_use_id,
      );
      client.killTask(tid, "task");
      await client.waitFor(
        "stopped Claude task",
        () => client.tasks.get(tid)?.alive === false,
      );
      assert.equal(existsSync(`${workspace}/${marker}`), false);
    },
  );
}

// Claude-only: verify the mapped Claude process after its alias selects Codex.
harnessTest(
  "keeps mapped Claude commands after concrete driver reclassification",
  options,
  async ({ client }) => {
    const tid = await warmClaude(client);
    const caps = await reload(client, tid, "  reload-alias: {driver: codex}\n");
    assert.equal(caps.send ?? null, null);
    assert.equal(caps.respond ?? null, null);
    assert.equal(caps.unsend ?? null, null);

    const reply = "the mapped Claude process answered";
    client.sendMessage(tid, `reply with "${reply}"`);
    await client.waitForTurnIdle(tid, (task) =>
      [...task.blocks.values()].some(
        (block) => block.type === "text" && block.text.trim() === reply,
      ),
    );
  },
);
