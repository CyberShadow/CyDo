import { existsSync, readFileSync } from "node:fs";
import { blockedCommand } from "../lib/blocked-command";
import { requestPromptReader } from "../lib/outbox-requests";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  assistantText,
  responseTimeout,
} from "./fixtures";

// Only non-steering agents keep an item queued while a turn runs, which holds it for the reload.
test(
  "reload with an item queued behind a running turn shows the pending row, and the item reaches the agent once after the turn",
  { tag: ["@copilot-only", "@agy-only"] },
  async ({ page, backend, agentType }) => {
    const gate = blockedCommand(backend.wsDir, "outbox-reload");
    const prompt = 'reply with "outbox-after-reload"';
    const capture =
      agentType === "copilot"
        ? "/tmp/copilot-proxy.log"
        : process.env.MOCK_GEMINI_CAPTURE;
    if (!capture) throw new Error("Missing provider request capture");
    const delivered = () => {
      const readPrompts = requestPromptReader([prompt]);
      return readFileSync(capture, "utf8")
        .split("\n")
        .slice(0, -1)
        .flatMap((line) => {
          if (agentType === "copilot") {
            const messages = /chat completions requestMessages=(.+)$/.exec(
              line,
            )?.[1];
            return messages
              ? readPrompts({ messages: JSON.parse(messages) })
              : [];
          }
          return readPrompts(JSON.parse(line));
        });
    };

    await enterSession(page);
    await sendMessage(page, gate.prompt);
    await expect.poll(() => existsSync(gate.started)).toBe(true);
    const row = page.locator(".user-message:visible", { hasText: prompt });
    const queued = row.filter({ hasText: "Queued" });
    try {
      await sendMessage(page, prompt);
      await expect(queued).toBeVisible();

      // A fresh tab can only render this item after the server has sealed it.
      const peer = await page.context().newPage();
      await peer.goto(page.url());
      await expect(
        peer
          .locator(".user-message:visible", { hasText: prompt })
          .filter({ hasText: "Queued" }),
      ).toBeVisible();
      await peer.close();

      await page.reload();
      await expect(queued).toBeVisible();
      expect(delivered()).toEqual([]);
    } finally {
      gate.release();
    }

    await expect(assistantText(page, "outbox-after-reload")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    await expect(queued).toHaveCount(0);
    await expect(row).toHaveCount(1);
    expect(delivered()).toEqual([prompt]);
  },
);
