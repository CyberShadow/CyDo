import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
  lastAssistantText,
  killSession,
} from "./fixtures";

// ──── ack-2 state-transition specs ────────────────────────────────────────

// Codex only: verifies the persisted receipt for the turn/start response.
test("codex replays the turn/start acknowledgement", { tag: "@codex-only" }, async ({
  page,
  agentType,
}) => {

  // Capture acknowledged unconfirmed envelopes before page.goto so the WebSocket listener is in
  // place when the connection is established.
  const agentAcks: string[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (
          data.agent_acked === true &&
          typeof data.correlation_id === "string" &&
          data.correlation_id
        ) {
          agentAcks.push(data.correlation_id);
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

  await sendMessage(page, "stall session");

  await expect
    .poll(() => agentAcks.length, { timeout: responseTimeout(agentType) })
    .toBeGreaterThan(acksBeforeStall);

  const nonce = agentAcks[acksBeforeStall]!;
  const beforeReplay = agentAcks.filter((ack) => ack === nonce).length;
  await page.reload();
  await expect
    .poll(() => agentAcks.filter((ack) => ack === nonce).length, {
      timeout: responseTimeout(agentType),
    })
    .toBeGreaterThan(beforeReplay);
  await killSession(page, agentType);
});

// Copilot only: verifies the persisted receipt for the session.send response.
test("copilot replays the session.send acknowledgement", { tag: "@copilot-only" }, async ({
  page,
  agentType,
}) => {

  // Capture acknowledged unconfirmed envelopes before page.goto so the WebSocket listener is in
  // place when the connection is established.
  const agentAcks: string[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (
          data.agent_acked === true &&
          typeof data.correlation_id === "string" &&
          data.correlation_id
        ) {
          agentAcks.push(data.correlation_id);
        }
      } catch {
        // ignore non-JSON frames
      }
    });
  });

  await enterSession(page);

  await sendMessage(page, 'Please reply with "copilot-ack2-ready"');
  await expect(assistantText(page, "copilot-ack2-ready")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const acksBeforeStall = agentAcks.length;

  await sendMessage(page, 'Please reply with "copilot-ack2-test"');

  await expect
    .poll(() => agentAcks.length, { timeout: responseTimeout(agentType) })
    .toBeGreaterThan(acksBeforeStall);

  const nonce = agentAcks[acksBeforeStall]!;
  const beforeReplay = agentAcks.filter((ack) => ack === nonce).length;
  await page.reload();
  await expect
    .poll(() => agentAcks.filter((ack) => ack === nonce).length, {
      timeout: responseTimeout(agentType),
    })
    .toBeGreaterThan(beforeReplay);

  // Full round-trip confirmation.
  await expect(lastAssistantText(page, "copilot-ack2-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
});

// Claude-only: the Claude driver emits no agent-ack signal; the Codex and
// Copilot variants are the tests below.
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
  await killSession(page, agentType);
});
