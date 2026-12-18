import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { lastAssistantText } from "./rendered-fixtures";

export const initialReply = "before-manual-compact";
export const piRetainedReply = "retained-pi-context";

export function waitForCompactReady(
  client: HarnessClient,
  tid: number,
  ready: boolean,
) {
  return client.waitFor(
    `task ${tid} publishes compact readiness ${ready}`,
    () => {
      const compact = client.tasks.get(tid)?.historyOperations?.compact;
      return compact && Boolean(compact.ready) === ready ? compact : undefined;
    },
  );
}

export function shortenPiCompactionWindow() {
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  assert.ok(agentDir, "PI_CODING_AGENT_DIR is required");
  const path = join(agentDir, "settings.json");
  const settings = JSON.parse(readFileSync(path, "utf8"));
  writeFileSync(
    path,
    JSON.stringify({ ...settings, compaction: { keepRecentTokens: 12 } }),
  );
}

export async function addPiCompactionHistory(client: HarnessClient, tid: number) {
  // A second turn leaves Pi an earlier complete turn to summarize.
  client.sendMessage(tid, `Please reply with "${piRetainedReply}"`);
  await expect(
    lastAssistantText(await taskView(client, tid), piRetainedReply),
  ).toBeVisible();
  await client.waitForTurnIdle(tid);
}

export async function startIdleTask(
  client: HarnessClient,
  agentType: string,
  withCompactionHistory = false,
) {
  if (withCompactionHistory && agentType === "pi") shortenPiCompactionWindow();
  const tid = await client.createTask(
    agentType,
    `Please reply with "${initialReply}"`,
  );
  await expect(
    lastAssistantText(await taskView(client, tid), initialReply),
  ).toBeVisible();
  await client.waitForTurnIdle(tid);
  if (withCompactionHistory && agentType === "pi")
    await addPiCompactionHistory(client, tid);
  return tid;
}
