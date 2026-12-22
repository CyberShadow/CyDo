import assert from "node:assert/strict";
import { writeTestConfig } from "../lib/config";
import { harnessTest } from "../lib/harness";
import {
  confirmConversationUndo,
  previewUndo,
  waitForUserHistoryAnchor,
} from "./history-actions";

const workspace = "/tmp/cydo-test-workspace";
function config(driver: "codex" | "claude") {
  return `default_agent: reload-alias
workspaces:
  local: {root: ${workspace}}
agents:
  reload-alias: {driver: ${driver}}
`;
}

// Codex-only: native idle rollback can mutate its live thread without a backup.
harnessTest(
  "keeps in-place undo on the mapped Codex thread after reclassification",
  {
    only: ["codex"],
    because: "requires the live Codex thread/revert operation",
    cydoConfig: config("codex"),
  },
  async ({ client }) => {
    const kept = "KEEP_BEFORE_ALIAS_RELOAD";
    const removed = "REMOVE_AFTER_ALIAS_RELOAD";
    const tid = await client.createTask("reload-alias", `reply with "${kept}"`);
    await client.waitForTurnIdle(tid, (task) =>
      [...task.blocks.values()].some(
        (block) => block.type === "text" && block.text.trim() === kept,
      ),
    );
    client.sendMessage(tid, `reply with "${removed}"`);
    await client.waitForTurnIdle(tid, (task) =>
      [...task.blocks.values()].some(
        (block) => block.type === "text" && block.text.trim() === removed,
      ),
    );
    const anchor = await waitForUserHistoryAnchor(client, tid, removed);
    const before = await previewUndo(client, tid, anchor);

    const cursor = client.frames.length;
    writeTestConfig(
      "/tmp/playwright-home/.config/cydo/config.yaml",
      config("claude"),
    );
    await client.waitFor("reconfigured Codex snapshot", () =>
      client.frames
        .slice(cursor)
        .find(
          (frame) =>
            "type" in frame &&
            (frame.type === "task_updated" ||
              frame.type === "task_catalog_updated") &&
            frame.task.tid === tid &&
            frame.task.driver === "claude" &&
            typeof frame.task.action_refusals?.fork === "string",
        ),
    );
    const refused = client.expectServerError(
      tid,
      "Fork failed: History children cannot convert between native history drivers",
    );
    client["send"]({ type: "fork_task", tid, anchor });
    await refused;

    const after = await previewUndo(client, tid, anchor);
    assert.equal(after.scope, before.scope);
    await confirmConversationUndo(client, tid, after);
    const task = client.tasks.get(tid)!;
    const text = [...task.blocks.values()].flatMap((block) =>
      block.type === "text" ? [block.text] : [],
    );
    assert.ok(text.includes(kept));
    assert.ok(!text.includes(removed));
  },
);
