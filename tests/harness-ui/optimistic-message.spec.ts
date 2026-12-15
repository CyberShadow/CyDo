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
  // Record browser→server sends and server→browser receipts before page.goto so
  // even if receipt + user_message/consumed arrive in one browser batch (before
  // the DOM observer sees ack-2), we still assert the receipt frame itself.
  let followUpNonce: string | undefined;
  const receipts: Array<{ browser_nonce: string; agent_acked?: boolean }> = [];
  page.on("websocket", (ws) => {
    ws.on("framesent", ({ payload }) => {
      try {
        const frame = JSON.parse(payload.toString());
        if (
          frame?.type === "message" &&
          typeof frame.correlation_id === "string" &&
          JSON.stringify(frame.content ?? "").includes("stall session")
        ) {
          followUpNonce = frame.correlation_id;
        }
      } catch {
        // ignore non-JSON frames
      }
    });
    ws.on("framereceived", ({ payload }) => {
      try {
        const frame = JSON.parse(payload.toString());
        if (
          frame?.unconfirmedUserEvent &&
          typeof frame.browser_nonce === "string"
        ) {
          receipts.push({
            browser_nonce: frame.browser_nonce,
            agent_acked: frame.agent_acked,
          });
        }
      } catch {
        // ignore non-JSON frames
      }
    });
  });

  await enterSession(page);

  // Establish a real session first so the stalling follow-up uses the normal
  // nonce-based send path rather than the initial create_task handshake.
  await sendMessage(page, 'Please reply with "claude-ack3-ready"');
  await expect(assistantText(page, "claude-ack3-ready")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // Observe the entire lifetime of the follow-up message from send through
  // killSession so even a transient ack-2 class (cleared when Claude consumes
  // the message or replays history on kill) is caught.
  await page.evaluate(() => {
    const w = window as Window & {
      __cydoSawAck2?: boolean;
      __cydoAck2Observer?: MutationObserver;
    };
    const check = () => {
      if (document.querySelector(".user-message.ack-2")) {
        w.__cydoSawAck2 = true;
      }
    };
    w.__cydoSawAck2 = false;
    check();
    w.__cydoAck2Observer?.disconnect();
    const observer = new MutationObserver(check);
    observer.observe(document.body, {
      subtree: true,
      childList: true,
      attributes: true,
      attributeFilter: ["class"],
    });
    w.__cydoAck2Observer = observer;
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

  // Never assert a transient ack-3/ack-4 or confirmed class: a stalled message
  // legitimately stays at ack-3 (echoPending until assistant output arrives;
  // see sessionReducer.ts) and its post-kill replay class depends on JSONL
  // timing. Positive controls are that the bubble renders and the
  // nonce-matched receipt frame arrives without agent_acked: true, while the
  // DOM observer verifies ack-2 is never rendered through killSession.
  await expect(bubble).toBeVisible();
  await expect
    .poll(
      () =>
        followUpNonce !== undefined &&
        receipts.some((r) => r.browser_nonce === followUpNonce),
    )
    .toBe(true);
  await killSession(page, agentType);
  const sawAck2 = await page.evaluate(() => {
    const w = window as Window & {
      __cydoSawAck2?: boolean;
      __cydoAck2Observer?: MutationObserver;
    };
    w.__cydoAck2Observer?.disconnect();
    return w.__cydoSawAck2 === true;
  });
  expect(followUpNonce, "follow-up message nonce must be recorded").toBeDefined();
  const followUpReceipts = receipts.filter(
    (r) => r.browser_nonce === followUpNonce,
  );
  expect(
    followUpReceipts.length,
    "receipt frame for the follow-up nonce must be observed",
  ).toBeGreaterThan(0);
  for (const receipt of followUpReceipts) {
    expect(
      receipt.agent_acked,
      "Claude receipt frame must not carry agent_acked: true",
    ).not.toBe(true);
  }
  expect(sawAck2, "Claude message must never render ack-2").toBe(false);
});
