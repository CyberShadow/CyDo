import { mkdirSync, writeFileSync, existsSync, rmSync } from "node:fs";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { type AgentType, waitsForCydoCalls } from "./agent";
import { waitForOutcome } from "./cydo-outcome";

export const MEMORY_DIR = "/tmp/cydo-test-workspace/.cydo/memory";
const MEMORY_FILE = `${MEMORY_DIR}/MEMORY.md`;

export function setupMemory(contents: string) {
  mkdirSync(MEMORY_DIR, { recursive: true });
  writeFileSync(MEMORY_FILE, contents);
}

export function cleanupMemory() {
  if (existsSync(MEMORY_DIR)) {
    rmSync(MEMORY_DIR, { recursive: true, force: true });
  }
}

export async function expectSubtaskResult(
  client: HarnessClient,
  agentType: AgentType,
  tid: number,
  text: string,
) {
  if (!waitsForCydoCalls(agentType)) {
    await waitForOutcome(client, agentType, tid, "cydo:Task", {
      status: "success",
      summary: text,
    });
    return;
  }
  // master project-memory.spec.ts:27
  return expect(
    (await taskView(client, tid))
      .locator(".tool-result-container .text-content:visible", {
        hasText: text,
      })
      .first(),
  ).toBeVisible();
}
