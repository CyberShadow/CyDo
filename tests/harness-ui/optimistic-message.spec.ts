import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
  lastAssistantText,
} from "./fixtures";

test("backend deduplicates message sent twice with same nonce", { tag: "@claude-only" }, async ({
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

  // Reload so the outbox replayer fires with the same nonce.
  await page.reload();
  await page
    .locator(".sidebar-item .sidebar-label", { hasText: "dedupe-test" })
    .click();

  // Wait for the task to be visible, then check no second reply arrives.
  await expect(assistantText(page, "dedupe-test").first()).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  await page.waitForTimeout(2_000);
  await expect(assistantText(page, "dedupe-test")).toHaveCount(1);
});

// ──── ack-2 state-transition specs ────────────────────────────────────────

test("codex emits agentAck on turn/start response (ack-2 signal)", { tag: "@codex-only" }, async ({
  page,
  agentType,
}) => {

  // Capture agentAck frames before page.goto so the WebSocket listener is in
  // place when the connection is established.
  const agentAcks: string[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (
          "agentAck" in data &&
          typeof data.agentAck === "string" &&
          data.agentAck
        ) {
          agentAcks.push(data.agentAck);
        }
      } catch {
        // ignore non-JSON frames
      }
    });
  });

  await enterSession(page);

  // Establish session with a completing first turn so the second message uses
  // the normal sendMessage path (with a nonce).
  await sendMessage(page, 'Please reply with "codex-ack2-ready"');
  await expect(assistantText(page, "codex-ack2-ready")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const acksBeforeStall = agentAcks.length;

  // Send a stalling second message — this starts a new turn via turn/start.
  // agentAck is emitted as soon as turn/start returns (before the LLM stalls).
  await sendMessage(page, "stall session");

  // The DOM transition ack-4 → ack-3 → ack-2 is too fast to observe directly
  // (item/started fires within ~3 ms and replaces the placeholder).  Verify
  // instead that the backend emitted an agentAck WebSocket frame — that is the
  // agentAck signal that drives the ack-2 state.
  await expect
    .poll(() => agentAcks.length, { timeout: responseTimeout(agentType) })
    .toBeGreaterThan(acksBeforeStall);
});

test("copilot emits agentAck on session.send (ack-2 signal)", { tag: "@copilot-only" }, async ({
  page,
  agentType,
}) => {

  // Capture agentAck frames before page.goto so the WebSocket listener is in
  // place when the connection is established.
  const agentAcks: string[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (
          "agentAck" in data &&
          typeof data.agentAck === "string" &&
          data.agentAck
        ) {
          agentAcks.push(data.agentAck);
        }
      } catch {
        // ignore non-JSON frames
      }
    });
  });

  await enterSession(page);

  // Establish a real session by exchanging one message so the second message
  // uses the normal handleUserMessage path (which attaches a nonce).
  await sendMessage(page, 'Please reply with "copilot-ack2-ready"');
  await expect(assistantText(page, "copilot-ack2-ready")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const acksBeforeStall = agentAcks.length;

  // Send a second message — this uses handleUserMessage which attaches a nonce,
  // so agentAck is emitted once session.send returns.
  await sendMessage(page, 'Please reply with "copilot-ack2-test"');

  // Verify the backend emitted an agentAck WebSocket frame — the agentAck signal.
  // DOM-based ack-4/ack-3/ack-2 checks are not reliable for follow-up copilot
  // turns because session.send returns in < 5 ms, so unconfirmedUserEvent +
  // agentAck + item_started all land in one rAF batch and only the confirmed
  // state is painted.
  await expect
    .poll(() => agentAcks.length, { timeout: responseTimeout(agentType) })
    .toBeGreaterThan(acksBeforeStall);

  // Full round-trip confirmation.
  await expect(lastAssistantText(page, "copilot-ack2-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
});

test("claude skips ack-2 (no agent-ack signal)", { tag: "@claude-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);

  // Establish a real session first so the stalling follow-up uses the normal
  // nonce-based send path rather than the initial create_task handshake.
  await sendMessage(page, 'Please reply with "claude-ack3-ready"');
  await expect(assistantText(page, "claude-ack3-ready")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill("stall session");
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  const bubble = page
    .locator(".user-message:not(.system-user-message)", {
      hasText: "stall session",
    })
    .first();

  // By the time the DOM paints, the optimistic placeholder may still be
  // ack-4 or may already have been upgraded to ack-3 by the backend echo.
  await expect(bubble).toHaveClass(/ack-(3|4)/);

  // Claude has no agent-ack signal — ack-2 must never appear. The bubble
  // settles at ack-3 (submitted to the harness) until the queue records
  // confirm consumption; the user_message/consumed confirmation (the agent
  // dequeued the message into the request) then upgrades it to a plain
  // confirmed message, even while the request itself is still in flight.
  await expect(async () => {
    const cls = (await bubble.getAttribute("class")) ?? "";
    expect(cls).not.toMatch(/ack-2/);
    expect(/ack-3/.test(cls) || !/ack-\d/.test(cls)).toBe(true);
  }).toPass();
  await page.waitForTimeout(3_000);
  await expect(bubble).not.toHaveClass(/ack-2/);
});
