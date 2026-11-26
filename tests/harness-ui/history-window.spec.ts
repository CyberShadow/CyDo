import { readFileSync } from "fs";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  assistantText,
  responseTimeout,
} from "./fixtures";
import { withTestAgentEnvironment } from "../lib/config";

test.use({
  cydoConfig: async ({}, use) => {
    const original = readFileSync(
      "/tmp/playwright-home/.config/cydo/config.yaml",
      "utf8",
    );
    const sharedPrefix = withTestAgentEnvironment("").trimEnd() + "\n";
    expect(original.startsWith(sharedPrefix)).toBe(true);
    await use(`${original.slice(sharedPrefix.length).trimEnd()}
ui:
  history:
    initial_events: 8
`);
  },
});

// Claude and Codex produce enough visible history to exceed this window.
test(
  "reopens a task with only its newest history",
  { tag: ["@claude-only", "@codex-only"] },
  async ({ page, agentType }) => {
    await enterSession(page);

    const markers = [
      "window-turn-one",
      "window-turn-two",
      "window-turn-three",
      "window-turn-four",
    ];
    const timeout = responseTimeout(agentType);
    for (const marker of markers) {
      await sendMessage(page, `Please reply with "${marker}"`);
      await expect(assistantText(page, marker)).toBeVisible({ timeout });
      await expect(page.locator(".banner-processing:visible")).toHaveCount(0, {
        timeout,
      });
    }

    await expect(assistantText(page, markers[0])).toBeVisible();
    await page.reload();
    await expect(assistantText(page, markers[3])).toBeVisible({ timeout });
    await expect(assistantText(page, markers[0])).toHaveCount(0);
  },
);
