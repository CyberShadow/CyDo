import { mkdirSync, writeFileSync, existsSync, rmSync } from "node:fs";
import type { HarnessClient } from "../../web/src/headless/client";
import { all, renderTaskPane } from "../../web/src/headless/render";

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

export function expectSubtaskResult(
  client: HarnessClient,
  tid: number,
  text: string,
  occurrence = 1,
) {
  return client.waitFor(
    `rendered Task result ${occurrence} in .tool-result-container .text-content: ${text}`,
    () =>
      all(
        renderTaskPane(client, tid),
        ".tool-result-container .text-content",
        text,
      )[occurrence - 1],
  );
}
