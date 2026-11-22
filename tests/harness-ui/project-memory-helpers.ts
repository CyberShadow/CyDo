import { expect } from "./fixtures";
import type { Page } from "./fixtures";
import { mkdirSync, writeFileSync, existsSync, rmSync } from "fs";

export const MEMORY_DIR = "/tmp/cydo-test-workspace/.cydo/memory";
export const MEMORY_FILE = `${MEMORY_DIR}/MEMORY.md`;

export function setupMemory(contents: string) {
  mkdirSync(MEMORY_DIR, { recursive: true });
  writeFileSync(MEMORY_FILE, contents);
}

export function cleanupMemory() {
  if (existsSync(MEMORY_DIR)) {
    rmSync(MEMORY_DIR, { recursive: true, force: true });
  }
}

// Helper: expect a sub-task result containing the given text to be visible.
export async function expectSubtaskResult(page: Page, text: string, timeout: number) {
  await expect(
    page
      .locator(".tool-result-container .text-content:visible", { hasText: text })
      .first(),
  ).toBeVisible({ timeout });
}
