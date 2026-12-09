import { readFileSync, rmSync, writeFileSync } from "fs";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  assistantText,
  responseTimeout,
  type Page,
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
    # Boundary patch rows consume two slots per completed Claude turn.
    initial_events: 10
`);
  },
});

const markers = [
  "window-turn-one",
  "window-turn-two",
  "window-turn-three",
  "window-turn-four",
  "window-turn-five",
];

async function replyWith(page: Page, marker: string, timeout: number) {
  await sendMessage(page, `Please reply with "${marker}"`);
  await expect(assistantText(page, marker)).toBeVisible({ timeout });
  await expect(page.locator(".banner-processing:visible")).toHaveCount(0, {
    timeout,
  });
}

async function openWindow(page: Page, timeout: number) {
  await enterSession(page);
  for (const marker of markers) {
    await replyWith(page, marker, timeout);
  }
  await page.reload();
  await expect(page.getByTestId("history-load-more")).toBeEnabled({ timeout });
  await expect(assistantText(page, markers[4])).toBeVisible({ timeout });
  await expect(assistantText(page, markers[0])).toHaveCount(0);
}

// Claude and Codex produce enough visible history across these five turns to exercise expansion.
test(
  "expands earlier history without losing the visible reply or live subscription",
  { tag: ["@claude-only", "@codex-only"] },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    await openWindow(page, timeout);

    const more = page.getByTestId("history-load-more");
    await more.scrollIntoViewIfNeeded();
    const replies = page.locator('[data-testid="assistant-text"]').filter({
      hasText: /window-turn-/,
    });
    const anchorText = await replies.first().innerText();
    const anchor = assistantText(page, anchorText);
    await expect(anchor).toBeInViewport();
    const before = await replies.count();
    await more.click();
    await expect
      .poll(() => replies.count(), { timeout })
      .toBeGreaterThan(before);
    await expect(more).toBeEnabled({ timeout });
    await expect(anchor).toBeInViewport();

    await page.getByTestId("history-load-all").click();
    await expect(assistantText(page, markers[0])).toBeVisible({ timeout });
    await expect(more).toHaveCount(0);
    await replyWith(page, "window-live-reply", timeout);
  },
);

// Claude and Codex produce enough visible history across these five turns to exercise reconnect.
test(
  "restores the initial history window after a WebSocket reconnect",
  { tag: ["@claude-only", "@codex-only"] },
  async ({ page, agentType }) => {
    let closeSocket: (() => Promise<void>) | undefined;
    let connections = 0;
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        socket.connectToServer();
        connections++;
        closeSocket = () => socket.close();
      },
    );
    const timeout = responseTimeout(agentType);
    await openWindow(page, timeout);
    const loadAll = page.getByTestId("history-load-all");
    await loadAll.click();
    await expect(assistantText(page, markers[0])).toBeVisible({ timeout });
    await expect(loadAll).toHaveCount(0);

    const before = connections;
    if (!closeSocket) throw new Error("CyDo WebSocket route was not captured");
    await closeSocket();
    await expect.poll(() => connections, { timeout }).toBeGreaterThan(before);
    await expect(loadAll).toBeEnabled({ timeout });
    await expect(assistantText(page, markers[4])).toBeVisible({ timeout });
    await expect(assistantText(page, markers[0])).toHaveCount(0);
    await replyWith(page, "window-reconnected-reply", timeout);
  },
);

// Codex only: uses a command that keeps streaming after its turn has finished.
test(
  "recovers late Codex command output from before the visible history",
  { tag: "@codex-only" },
  async ({ page, agentType }) => {
    const release = "/tmp/cydo-test-workspace/history-window-codex.release";
    const marker = "window-late-codex-output";
    const errors: Error[] = [];
    page.on("pageerror", (error) => errors.push(error));
    rmSync(release, { force: true });
    try {
      const timeout = responseTimeout(agentType);
      await enterSession(page);
      await sendMessage(
        page,
        `run quick-yield command while [ ! -f ${release} ]; do sleep 0.1; done; echo ${marker}`,
      );
      await expect(assistantText(page, "Done.")).toBeVisible({ timeout });
      await expect(page.locator(".tool-icon-spinner")).toBeVisible({ timeout });
      await replyWith(page, markers[0], timeout);
      await replyWith(page, markers[1], timeout);
      let lateOutputReceived = false;
      page.on("websocket", (socket) => {
        socket.on("framereceived", ({ payload }) => {
          const { event } = JSON.parse(payload.toString());
          if (
            event?.type === "item/delta" &&
            event.delta_type === "output_delta" &&
            event.content.includes(marker)
          ) {
            lateOutputReceived = true;
          }
        });
      });
      await page.reload();
      const loadAll = page.getByTestId("history-load-all");
      await expect(loadAll).toBeEnabled({ timeout });
      await expect(assistantText(page, markers[1])).toBeVisible({ timeout });
      await expect(
        page.locator(".message-list").getByText("run quick-yield command", {
          exact: false,
        }),
      ).toHaveCount(0);
      await expect(page.locator(".tool-call")).toHaveCount(0);

      writeFileSync(release, "");
      await expect.poll(() => lateOutputReceived, { timeout }).toBe(true);
      await replyWith(page, "window-live-after-command", timeout);
      await loadAll.click();
      await expect(
        page.locator(".tool-result", { hasText: marker }),
      ).toBeVisible({ timeout });
      expect(errors).toEqual([]);
    } finally {
      rmSync(release, { force: true });
    }
  },
);

// Claude only: uses the native background-task completion notification.
test(
  "restores completion on a Claude background task started before the visible history",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const release = "/tmp/cydo-test-workspace/history-window-claude.release";
    const label = "window-detached-command";
    let historyRequests = 0;
    let completionSeen = false;
    page.on("websocket", (socket) => {
      socket.on("framesent", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "request_history") historyRequests++;
      });
      socket.on("framereceived", ({ payload }) => {
        const { event } = JSON.parse(payload.toString());
        if (event?.type === "task/notification" && event.status === "completed")
          completionSeen = true;
      });
    });
    rmSync(release, { force: true });
    try {
      const timeout = responseTimeout(agentType);
      await enterSession(page);
      await sendMessage(
        page,
        `run detached command while [ ! -f ${release} ]; do sleep 0.1; done with description ${label}`,
      );
      const launcher = page.locator(".tool-header", { hasText: label });
      await expect(launcher.getByTitle("Running in background")).toBeVisible({
        timeout,
      });
      for (const marker of markers.slice(0, 3)) {
        await replyWith(page, marker, timeout);
      }
      await page.reload();
      const loadAll = page.getByTestId("history-load-all");
      await expect(loadAll).toBeEnabled({ timeout });
      await expect(launcher).toHaveCount(0);

      writeFileSync(release, "");
      await expect.poll(() => completionSeen, { timeout }).toBe(true);
      // Wait for the last live turn before clicking a row that moves as
      // the transcript grows.
      await replyWith(page, "window-live-after-background", timeout);
      const beforeClick = historyRequests;
      await loadAll.click();
      await expect
        .poll(() => historyRequests, { timeout })
        .toBe(beforeClick + 1);
      await expect(
        launcher.getByTitle(/completed \(exit code 0\)/),
      ).toBeVisible({ timeout });
      await expect(page.locator(".task-lifecycle-message")).toHaveCount(0);
      expect(historyRequests).toBe(beforeClick + 1);
    } finally {
      rmSync(release, { force: true });
    }
  },
);
