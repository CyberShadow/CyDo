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
