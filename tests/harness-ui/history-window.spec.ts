import { readFileSync, rmSync, writeFileSync } from "fs";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  assistantText,
  responseTimeout,
  currentTaskTid,
  waitForTaskAlive,
  chooseUndo,
  openUndoMenu,
  type Page,
} from "./fixtures";
import { withTestAgentEnvironment } from "../lib/config";
import type { TasksResumeMessage } from "../../web/src/protocol";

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
    const anchorText = (await replies.first().textContent())!.trim();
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
  "keeps the expanded history window after a WebSocket reconnect",
  { tag: ["@claude-only", "@codex-only"] },
  async ({ page, context, agentType }) => {
    let closeSocket: (() => Promise<void>) | undefined;
    let openReconnect: (() => void) | undefined;
    const historyStarts: number[] = [];
    const historyResumes: number[] = [];
    const catalogResumes: TasksResumeMessage[] = [];
    let holdFrames = false;
    const heldFrames: (() => void)[] = [];
    let reconnectSocket = false;
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        if (!reconnectSocket) {
          socket.connectToServer();
          closeSocket = () => socket.close();
          return;
        }
        openReconnect = () => {
          const server = socket.connectToServer();
          server.onMessage((message) => {
            const frame = JSON.parse(message.toString());
            if (frame.type === "task_history_start")
              historyStarts.push(frame.tid);
            if (frame.type === "task_history_resume")
              historyResumes.push(frame.tid);
            if (holdFrames) {
              heldFrames.push(() => socket.send(message));
              return;
            }
            socket.send(message);
            if (frame.type === "tasks_resume") {
              holdFrames = true;
              catalogResumes.push(frame);
            }
          });
        };
      },
    );
    const timeout = responseTimeout(agentType);
    await openWindow(page, timeout);
    const tid = currentTaskTid(page);
    await waitForTaskAlive(page, true, tid);
    const loadAll = page.getByTestId("history-load-all");
    await loadAll.click();
    await expect(assistantText(page, markers[0])).toBeVisible({ timeout });
    await expect(loadAll).toHaveCount(0);

    if (!closeSocket) throw new Error("CyDo WebSocket route was not captured");
    reconnectSocket = true;
    await closeSocket();
    await expect.poll(() => openReconnect, { timeout }).toBeDefined();
    const peer = await context.newPage();
    await enterSession(peer);
    await replyWith(peer, "created-while-disconnected", timeout);
    const changedTid = currentTaskTid(peer);
    await waitForTaskAlive(peer, true, changedTid);
    openReconnect!();
    await expect
      .poll(
        () =>
          catalogResumes.flatMap((frame) => frame.tasks.map(({ tid }) => tid)),
        { timeout },
      )
      .toContain(changedTid);
    await waitForTaskAlive(page, true, changedTid);
    for (const send of heldFrames) send();
    holdFrames = false;
    await peer.close();
    await expect.poll(() => historyResumes.length, { timeout }).toBe(1);
    await expect(loadAll).toHaveCount(0);
    await expect(assistantText(page, markers[0])).toBeVisible({ timeout });
    await expect(assistantText(page, markers[4])).toBeVisible({ timeout });
    await replyWith(page, "window-reconnected-reply", timeout);
    expect(historyStarts).not.toContain(historyResumes[0]);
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

// Claude exercises generation fallback after native conversation rewind.
test(
  "keeps an undone turn out of the reconnect pane before fallback",
  { tag: "@claude-only" },
  async ({ page, context }) => {
    let close: (() => Promise<void>) | undefined;
    let retry: (() => void) | undefined;
    let reconnecting = false;
    let sawFallback = false;
    let resumeRequested = false;
    let tid: number;
    const withheld: Array<() => void> = [];
    await page.routeWebSocket(
      (u) => u.pathname === "/_/ws",
      (socket) => {
        if (!reconnecting) {
          socket.connectToServer();
          close = () => socket.close();
          return;
        }
        retry = () => {
          const server = socket.connectToServer();
          socket.onMessage((payload) => {
            const f = JSON.parse(payload.toString());
            if (f.type === "request_history" && f.tid === tid && f.resume)
              resumeRequested = true;
            server.send(payload);
          });
          server.onMessage((payload) => {
            const f = JSON.parse(payload.toString());
            if (f.type === "task_history_start" && f.tid === tid)
              sawFallback = true;
            if (sawFallback) withheld.push(() => socket.send(payload));
            else socket.send(payload);
          });
        };
      },
    );

    await enterSession(page);
    await sendMessage(page, 'Please reply with "retained-control-marker"');
    await expect(assistantText(page, "retained-control-marker")).toBeVisible();
    await sendMessage(page, 'Please reply with "undone-reconnect-marker"');
    const removed = assistantText(page, "undone-reconnect-marker");
    await expect(removed).toBeVisible();
    await expect(page.locator(".banner-processing:visible")).toHaveCount(0);
    tid = currentTaskTid(page);
    reconnecting = true;
    await close!();
    await expect.poll(() => retry).toBeDefined();

    const peer = await context.newPage();
    try {
      await peer.goto(page.url());
      await expect(
        assistantText(peer, "undone-reconnect-marker"),
      ).toBeVisible();
      await openUndoMenu(
        peer
          .locator(".message-wrapper", {
            has: peer.locator(".user-message", {
              hasText: "undone-reconnect-marker",
            }),
          })
          .last(),
      );
      await chooseUndo(peer, "Undo conversation");
      await expect(assistantText(peer, "undone-reconnect-marker")).toHaveCount(
        0,
      );
      await expect(
        assistantText(peer, "retained-control-marker"),
      ).toBeVisible();
      retry!();
      await expect.poll(() => sawFallback).toBe(true);
      expect(resumeRequested).toBe(true);
      await expect(page.locator(".session-loading:visible")).toBeVisible();
      await expect(removed).toHaveCount(0);
      for (const forward of withheld.splice(0)) forward();
      await expect(
        assistantText(page, "retained-control-marker"),
      ).toBeVisible();
      await expect(removed).toHaveCount(0);
    } finally {
      await peer.close();
    }
  },
);

// Claude exercises peer acceptance followed by native rewind during the disconnect gap.
test(
  "keeps an open Codex undo preview through an unchanged full replay",
  { tag: "@codex-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    let tid: number;
    let delayExpansion = false;
    let releaseExpansion: (() => void) | undefined;
    let expanding = false;
    let beforeUndoState: string | undefined;
    let afterUndoState: string | undefined;
    let countBoundaryRows = 0;
    let previews = 0;
    await page.routeWebSocket(
      (u) => u.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        socket.onMessage((payload) => {
          const f = JSON.parse(payload.toString());
          if (f.type === "undo_task" && f.dry_run && f.tid === tid) {
            ++previews;
          }
          if (
            delayExpansion &&
            f.tid === tid &&
            f.type === "request_history" &&
            f.max_events === undefined
          ) {
            delayExpansion = false;
            releaseExpansion = () => {
              expanding = true;
              server.send(payload);
            };
            return;
          }
          server.send(payload);
        });
        server.onMessage((payload) => {
          const f = JSON.parse(payload.toString());
          if (f.type === "task_state") {
            if (expanding)
              afterUndoState = f.history_operations?.codex_undo_state;
            else beforeUndoState = f.history_operations?.codex_undo_state;
          }
          if (
            expanding &&
            (f.event?.history_boundary ||
              f.event?.type === "cydo/event_patch")
          )
            countBoundaryRows++;
          socket.send(payload);
        });
      },
    );
    await openWindow(page, timeout);
    tid = currentTaskTid(page);
    await expect.poll(() => beforeUndoState, { timeout: 5000 }).toBeTruthy();
    delayExpansion = true;
    await page.getByTestId("history-load-all").click();
    await expect.poll(() => releaseExpansion, { timeout: 5000 }).toBeDefined();
    const menu = await openUndoMenu(
      page
        .locator(".message-wrapper", {
          has: page.locator(".user-message", { hasText: markers[4] }),
        })
        .last(),
    );
    const confirm = menu.getByRole("menuitem", {
      name: "Undo conversation",
      exact: true,
    });
    await expect(confirm).toBeEnabled({ timeout: 5000 });
    expect(previews).toBe(1);
    releaseExpansion!();
    await expect(assistantText(page, markers[0])).toBeVisible({
      timeout: 10000,
    });
    await expect
      .poll(() => afterUndoState, { timeout: 5000 })
      .toBe(beforeUndoState);
    expect(countBoundaryRows).toBeGreaterThan(0);
    for (let i = 0; i < 3; i++)
      await page.evaluate(() => new Promise(requestAnimationFrame));
    expect(previews).toBe(1);
    await expect(confirm).toBeEnabled({ timeout: 3000 });
  },
);
