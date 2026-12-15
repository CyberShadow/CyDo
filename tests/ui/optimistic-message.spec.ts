import { serverEndpoints } from "../../web/src/serverEndpoints";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
  killSession,
} from "./fixtures";

test("user bubble appears immediately after Send (ack-4 optimistic render)", async ({
  page,
  agentType,
}) => {

  await enterSession(page);

  // Send a stalling message so the backend never completes the turn.
  // The user bubble must appear before the LLM replies.
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill("stall session");
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();

  // Click send — do NOT await the assistant reply, check immediately.
  await sendBtn.click();

  // The optimistic bubble must be visible within one render cycle.
  await expect(
    page.locator(".user-message", { hasText: "stall session" }),
  ).toBeVisible();
  await killSession(page, agentType);
});

test("outbox replays unsent message after offline reload", async ({
  page,
  agentType,
}) => {

  await enterSession(page);

  // Establish a real session by exchanging one message so we have a task tid.
  await sendMessage(page, 'Please reply with "outbox-test-established"');
  await expect(assistantText(page, "outbox-test-established")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // Go offline so the next send cannot reach the backend.
  await page.context().setOffline(true);

  // Fill and click Send while offline — the outbox captures the message,
  // an ack-4 placeholder appears, but no bytes reach the backend.
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill('Please reply with "outbox-recovery"');
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  // Placeholder should be visible with ack-4 (offline, no backend ack).
  await expect(
    page.locator(".user-message", { hasText: "outbox-recovery" }),
  ).toBeVisible();

  // Verify outbox has an entry.
  const outboxBefore = await page.evaluate(() =>
    JSON.parse(localStorage.getItem("cydo.outbox.v1") ?? "[]"),
  );
  expect(outboxBefore.length).toBeGreaterThan(0);

  // Come back online and reload — the outbox will replay on reconnect.
  await page.context().setOffline(false);
  await page.reload();

  // Navigate back to the task via sidebar.
  await page
    .locator(".sidebar-item .sidebar-label", {
      hasText: "outbox-test-established",
    })
    .click();

  // The replayed message should eventually get a response.
  await expect(assistantText(page, "outbox-recovery")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
});

test("outbox entry evicted after backend ack", async ({ page, agentType }) => {

  await enterSession(page);

  // Send a message and wait for the assistant to reply (full round-trip).
  await sendMessage(page, 'Please reply with "eviction-test"');
  await expect(assistantText(page, "eviction-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // After the assistant replies, the outbox should be empty (ack-3 removed the entry).
  const outboxAfter = await page.evaluate(() =>
    JSON.parse(localStorage.getItem("cydo.outbox.v1") ?? "[]"),
  );
  expect(outboxAfter).toHaveLength(0);
});

test("late-joining tab sees pending bubble from history", async ({
  page,
  browser,
  agentType,
}) => {

  await enterSession(page);

  // Send a stalling message so the session is busy and the pending bubble
  // is in td.history for replay.
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill("stall session");
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  // Wait for the unconfirmed-user-event echo so the pending bubble is in history.
  await expect(
    page.locator(".user-message", { hasText: "stall session" }),
  ).toBeVisible();

  // Open the same task in a second context.
  const url = page.url();
  const ctx2 = await browser.newContext();
  const page2 = await ctx2.newPage();
  await page2.goto(url);

  // Tab B should see the pending bubble replayed from history.
  await expect(
    page2.locator(".user-message", { hasText: "stall session" }),
  ).toBeVisible();

  await ctx2.close();
  await killSession(page, agentType);
});

test("outbox ack-4 placeholder visible offline; persists across reload", async ({
  page,
  agentType,
}) => {

  await enterSession(page);

  // Establish session with one completing exchange so we have a valid tid.
  await sendMessage(page, 'Please reply with "reload-outbox-established"');
  await expect(assistantText(page, "reload-outbox-established")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // Go offline so the next send lands in the outbox only.
  await page.context().setOffline(true);

  const inputEl = page.locator(".input-textarea:visible").first();
  await inputEl.click();
  await inputEl.fill('Please reply with "outbox-reload-pending"');
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  // Render-layer outbox composition: ack-4 placeholder is visible immediately
  // from localStorage — no WS round-trip needed (we're offline).
  await expect(
    page.locator(".user-message.ack-4", { hasText: "outbox-reload-pending" }),
  ).toBeVisible();
  const outboxBefore = await page.evaluate(() =>
    JSON.parse(localStorage.getItem("cydo.outbox.v1") ?? "[]"),
  );
  expect(outboxBefore.length).toBeGreaterThan(0);

  // Come back online so page.reload() can reach the backend.
  // The outbox entry persists in localStorage across the reload.
  await page.context().setOffline(false);
  await page.reload();

  // Navigate to the task — the message bubble should be visible (either from
  // the outbox composition if the reload was fast, or from WS replay).
  await page
    .locator(".sidebar-item .sidebar-label", {
      hasText: "reload-outbox-established",
    })
    .click();

  // Full delivery: outbox replays the message and the backend replies.
  await expect(assistantText(page, "outbox-reload-pending")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
});

test("identical-text messages use separate nonces (no placeholder collision)", async ({
  page,
  agentType,
}) => {

  await enterSession(page);

  // Establish the session with one completing exchange.
  await sendMessage(page, 'Please reply with "nonce-dedup-established"');
  await expect(assistantText(page, "nonce-dedup-established")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // Extract the task id from the current URL (e.g. "/…/123" → 123).
  const url = page.url();
  const tidMatch = url.match(/\/(\d+)(?:[?#].*)?$/);
  expect(tidMatch).not.toBeNull();
  const tid = parseInt(tidMatch![1], 10);
  expect(tid).toBeGreaterThan(0);

  // Wait for the outbox to be empty (cleared by ack-3 from the last send).
  await expect
    .poll(
      async () => {
        const raw = await page.evaluate(() =>
          localStorage.getItem("cydo.outbox.v1"),
        );
        return JSON.parse(raw ?? "[]");
      },
      { timeout: responseTimeout(agentType) },
    )
    .toHaveLength(0);

  // Inject two outbox entries with identical text but different nonces.
  // Content must be ContentBlock[] so the backend can parse them on replay.
  const sharedText = "stall session";
  await page.evaluate(
    ({ tid, text }: { tid: number; text: string }) => {
      const content = [{ type: "text", text }];
      const entries = [
        {
          tid,
          nonce: "00000000-0000-4000-8000-000000000001",
          content,
          createdAt: Date.now() - 2000,
        },
        {
          tid,
          nonce: "00000000-0000-4000-8000-000000000002",
          content,
          createdAt: Date.now() - 1000,
        },
      ];
      localStorage.setItem("cydo.outbox.v1", JSON.stringify(entries));
    },
    { tid, text: sharedText },
  );

  // Reload so the outbox replayer fires on reconnect. Each entry has a unique
  // nonce so the backend processes both as separate messages.
  await page.reload();
  await page
    .locator(".sidebar-item .sidebar-label", {
      hasText: "nonce-dedup-established",
    })
    .click();

  // After both outbox entries are replayed and ack-3 arrives for each, the
  // reducer places them as two separate user message bubbles (one per nonce).
  // If text-equality fallback were used, the second entry would overwrite the
  // first placeholder and only one bubble would appear.
  await expect(
    page.locator(".user-message", { hasText: sharedText }),
  ).toHaveCount(2, { timeout: responseTimeout(agentType) });
  await killSession(page, agentType);
});

test("backend deduplicates message sent twice with same nonce", async ({
  page,
  agentType,
}) => {

  await enterSession(page);

  // Capture the first non-empty outbox write before the send path runs so a
  // fast backend ack cannot race the test's snapshot read.
  await page.evaluate(() => {
    const storage = Storage.prototype as Storage & {
      __cydoTestSetItemWrapped?: boolean;
      __cydoTestOriginalSetItem?: Storage["setItem"];
    };
    const testWindow = window as Window & {
      __cydoTestOutboxSnapshot?: unknown[];
    };

    testWindow.__cydoTestOutboxSnapshot = undefined;
    if (storage.__cydoTestSetItemWrapped) return;

    storage.__cydoTestOriginalSetItem = storage.setItem;
    storage.setItem = function (key: string, value: string) {
      if (key === "cydo.outbox.v1" && testWindow.__cydoTestOutboxSnapshot === undefined) {
        const parsed = JSON.parse(value);
        if (Array.isArray(parsed) && parsed.length > 0) {
          testWindow.__cydoTestOutboxSnapshot = parsed;
        }
      }
      storage.__cydoTestOriginalSetItem!.call(this, key, value);
    };
    storage.__cydoTestSetItemWrapped = true;
  });

  // Start sending the message and recover the nonce from the captured write.
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill('Please reply with "dedupe-test"');
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  const outboxSnapshot = await page.evaluate(() => {
    const testWindow = window as Window & {
      __cydoTestOutboxSnapshot?: unknown[];
    };
    return testWindow.__cydoTestOutboxSnapshot ?? [];
  });
  expect(outboxSnapshot.length).toBeGreaterThan(0);
  const { nonce, tid, content } = outboxSnapshot[0] as {
    nonce: string;
    tid: number;
    content: unknown;
  };

  // Wait for the full round-trip: assistant replies and outbox is cleared.
  await expect(assistantText(page, "dedupe-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // The outbox should now be empty (ack-3 removed the entry).
  const outboxAfterAck = await page.evaluate(() =>
    JSON.parse(localStorage.getItem("cydo.outbox.v1") ?? "[]"),
  );
  expect(outboxAfterAck).toHaveLength(0);

  // Re-inject the SAME nonce into the outbox to simulate a stale replay.
  await page.evaluate(
    ({
      tid,
      nonce,
      content,
    }: {
      tid: number;
      nonce: string;
      content: unknown;
    }) => {
      const entry = { tid, nonce, content, createdAt: Date.now() - 1000 };
      localStorage.setItem("cydo.outbox.v1", JSON.stringify([entry]));
    },
    { tid, nonce, content },
  );

  // Record server→browser frames before reload so we catch the backend's
  // duplicate receipt for the replayed nonce.
  const duplicateNonces: string[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", ({ payload }) => {
      try {
        const frame = JSON.parse(payload.toString());
        if (
          frame?.type === "cydo/submission_duplicate" &&
          typeof frame.browser_nonce === "string"
        ) {
          duplicateNonces.push(frame.browser_nonce);
        }
      } catch {
        // ignore non-JSON frames
      }
    });
  });

  // Reload so the outbox replayer fires with the same nonce.
  await page.reload();
  await page
    .locator(".sidebar-item .sidebar-label", { hasText: "dedupe-test" })
    .click();

  // Wait for the task to be visible and for the backend's terminal duplicate
  // receipt, then assert no second reply was produced.
  await expect(assistantText(page, "dedupe-test").first()).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  await expect.poll(() => duplicateNonces).toContain(nonce);
  await expect(assistantText(page, "dedupe-test")).toHaveCount(1);
});

test("recovers a replayed outbox prompt when initial history fails", async ({
  page,
  agentType,
}) => {
  const seed = "history-failure-established";
  const pending = "history-failure-pending";
  const prompt = `Please reply with "${pending}"`;
  let phase: "normal" | "withhold" | "fail-history" = "normal";
  let withheldNonce: string | undefined;
  let rejectedNonce: string | undefined;
  let releaseCatalog: (() => void) | undefined;
  let releaseRejection: (() => void) | undefined;
  const replayWrites: string[] = [];

  await page.routeWebSocket(
    (url) => url.pathname === serverEndpoints.ws,
    (socket) => {
      const server = socket.connectToServer();
      server.onMessage((data) => {
        const frame = JSON.parse(data.toString());
        if (phase === "fail-history") {
          if (frame.type === "tasks_list" && frame.complete === true) {
            releaseCatalog = () => socket.send(data);
            return;
          }
          if (
            frame.type === "cydo/submission_rejected" &&
            frame.kind === "validation" &&
            frame.correlation_id === withheldNonce
          ) {
            rejectedNonce = frame.correlation_id;
            releaseRejection = () => socket.send(data);
            return;
          }
        }
        socket.send(data);
      });
      socket.onMessage((data) => {
        const frame = JSON.parse(data.toString());
        if (phase === "withhold" && frame.type === "message") {
          withheldNonce = frame.correlation_id;
          return;
        }
        if (phase === "fail-history" && frame.type === "request_history") {
          replayWrites.push("request_history");
          server.send(JSON.stringify({ ...frame, start_before: 1_000_000 }));
          return;
        }
        if (phase === "fail-history" && frame.type === "message") {
          replayWrites.push(frame.correlation_id);
        }
        server.send(data);
      });
    },
  );

  await enterSession(page);
  await sendMessage(page, `Please reply with "${seed}"`);
  await expect(assistantText(page, seed)).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  phase = "withhold";
  await sendMessage(page, prompt);
  const pendingBubble = page.locator(".user-message.ack-4", {
    hasText: pending,
  });
  await expect(pendingBubble).toBeVisible();
  await expect.poll(() => withheldNonce).toBeTruthy();

  phase = "fail-history";
  const historyError = page.waitForEvent("console", {
    predicate: (message) =>
      message.type() === "error" &&
      message.text().includes("History start_before exceeds history length"),
  });
  await page.reload();
  await historyError;
  await expect.poll(() => rejectedNonce).toBe(withheldNonce);
  await expect.poll(() => releaseCatalog !== undefined).toBe(true);
  expect((await pendingOutbox(page)).map(({ nonce }) => nonce)).toContain(
    withheldNonce,
  );

  // The earlier catalog packets make the active task available. Deliver the
  // final packet only after its history request has failed and while its
  // submission rejection is still held.
  const loadingCatalog = page.getByLabel("Loading task list");
  await expect(loadingCatalog).toBeVisible();
  releaseCatalog!();
  await expect(loadingCatalog).toHaveCount(0);
  // Let the catalog render's passive replay effect run before settling the
  // outbox entry.
  await page.evaluate(
    () =>
      new Promise<void>((resolve) =>
        requestAnimationFrame(() => setTimeout(resolve, 0)),
      ),
  );
  releaseRejection!();
  await page.getByRole("button", { name: "Dismiss" }).click();
  await expect(page.locator(".input-textarea:visible").first()).toHaveValue(
    prompt,
  );
  await expect(pendingBubble).toHaveCount(0);
  expect(replayWrites).toEqual(["request_history", withheldNonce]);
});

import {
  currentTaskTid,
  expectNoUnknownAgentData,
  type Page,
} from "./fixtures";

async function pendingOutbox(
  page: Page,
): Promise<{ tid: number; nonce: string }[]> {
  return page.evaluate(() =>
    JSON.parse(localStorage.getItem("cydo.outbox.v1") ?? "[]"),
  );
}

test("an already connected tab sends the shared outbox once when opening the task", async ({
  page,
  agentType,
}) => {
  const seed = "cross-tab-outbox-established";
  const pending = "cross-tab-outbox-pending";
  await enterSession(page);
  await sendMessage(page, `Please reply with "${seed}"`);
  await expect(assistantText(page, seed)).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  const tid = currentTaskTid(page);
  const origin = await page.context().newPage();
  const peer = await page.context().newPage();
  let withheld: string | undefined;
  await origin.routeWebSocket(
    (url) => url.pathname === serverEndpoints.ws,
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((data) => {
        const frame = JSON.parse(data.toString());
        if (frame.tid === tid && frame.type === "message") {
          withheld = frame.correlation_id;
          return;
        }
        server.send(data);
      });
    },
  );
  const writes: string[] = [];
  const receipts: string[] = [];
  await peer.routeWebSocket(
    (url) => url.pathname === serverEndpoints.ws,
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((data) => {
        const frame = JSON.parse(data.toString());
        if (frame.tid === tid && frame.type === "request_history")
          writes.push("request_history");
        if (frame.tid === tid && frame.type === "message")
          writes.push(frame.correlation_id);
        server.send(data);
      });
      server.onMessage((data) => {
        const frame = JSON.parse(data.toString());
        if (
          frame.tid === tid &&
          frame.unconfirmedUserEvent &&
          frame.browser_nonce
        )
          receipts.push(frame.browser_nonce);
        socket.send(data);
      });
    },
  );
  try {
    await peer.goto(new URL("/", page.url()).href);
    const task = peer.locator(".welcome-page .sidebar-item .sidebar-label", {
      hasText: seed,
    });
    await expect(task).toBeVisible();

    await origin.goto(page.url());
    await expect(assistantText(origin, seed)).toBeVisible();
    await sendMessage(origin, `Please reply with "${pending}"`);
    await expect.poll(() => withheld).toBeTruthy();
    await expect
      .poll(() => pendingOutbox(peer))
      .toEqual([expect.objectContaining({ tid, nonce: withheld })]);
    await origin.close();
    expect(writes).toEqual([]);

    await task.click();
    await expect.poll(() => receipts).toContain(withheld);
    await expect.poll(() => pendingOutbox(peer)).toEqual([]);
    await expect(assistantText(peer, pending)).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    await expect(
      peer.locator(".user-message", { hasText: pending }),
    ).toHaveCount(1);
    expect(writes).toEqual(["request_history", withheld]);
    await expectNoUnknownAgentData(peer);
  } finally {
    await origin.close();
    await peer.close();
  }
});

test("keeps a pending bubble visible on reload while the initial timeline is empty", async ({
  page,
  agentType,
}) => {
  const seed = "outbox-visibility-established";
  const pending = "outbox-visible-with-empty-timeline";
  let phase: "seed" | "withhold" | "reload" = "seed";
  let releaseSend: (() => void) | undefined;
  let nonce: string | undefined;
  let replayedNonce: string | undefined;

  await page.routeWebSocket(
    (url) => url.pathname === serverEndpoints.ws,
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((data) => {
        const frame = JSON.parse(data.toString());
        // An invalid history window produces a real server error and leaves
        // the initial timeline empty. Delay the send so it cannot settle yet.
        if (phase === "reload" && frame.type === "request_history") {
          server.send(JSON.stringify({ ...frame, start_before: 1_000_000 }));
          return;
        }
        if (frame.type === "message" && phase === "withhold") {
          nonce = frame.correlation_id;
          return;
        }
        if (frame.type === "message" && phase === "reload") {
          replayedNonce = frame.correlation_id;
          releaseSend = () => server.send(data);
          return;
        }
        server.send(data);
      });
    },
  );

  await enterSession(page);
  await sendMessage(page, `Please reply with "${seed}"`);
  await expect(assistantText(page, seed)).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  const tid = currentTaskTid(page);

  phase = "withhold";
  const prompt = `Please reply with "${pending}"`;
  await sendMessage(page, prompt);
  await expect.poll(() => nonce).toBeTruthy();
  await expect
    .poll(() => pendingOutbox(page))
    .toEqual([expect.objectContaining({ tid, nonce })]);

  phase = "reload";
  await page.reload();
  await expect.poll(() => replayedNonce).toBe(nonce);
  await expect(
    page.getByText("History start_before exceeds history length", {
      exact: true,
    }),
  ).toBeVisible();
  await page.getByRole("button", { name: "Dismiss" }).click();
  await expect(
    page.locator(".user-message.ack-4", { hasText: pending }),
  ).toBeVisible();
  await expect(page.locator(".welcome-prompt:visible")).toHaveCount(0);
  await expect(assistantText(page, seed)).toHaveCount(0);

  releaseSend!();
  await expect(page.getByRole("button", { name: "Dismiss" })).toBeVisible();
  await page.getByRole("button", { name: "Dismiss" }).click();
  await expect(page.locator(".input-textarea:visible").first()).toHaveValue(
    prompt,
  );
  await expect(page.locator(".user-message", { hasText: pending })).toHaveCount(
    0,
  );
});
