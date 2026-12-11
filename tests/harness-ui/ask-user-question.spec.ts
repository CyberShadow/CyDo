import { test, expect, enterSession, sendMessage, responseTimeout } from "./fixtures";

// Regression guard: AskUserQuestion works from plan_mode.
// plan_mode has user_visible: false but is in the interactive cluster —
// it is reachable from conversation (user_visible: true) via keep_context.
// Bug: the gate in handleAskUserQuestion() checks typeDef.user_visible, so
// it incorrectly rejects AskUserQuestion calls from plan_mode with:
//   "AskUserQuestion is only available for interactive tasks.
//    This task type (plan_mode) is not user-visible."
// Codex excluded: the Codex mock could not script AskUserQuestion after
// keep-context mode switch (5dcbe1b5).
test("AskUserQuestion works from plan_mode after keep_context mode switch", { tag: "@no-codex" }, async ({
  page,
  agentType,
}) => {
  // The codex mock's hasToolOutput() scans the entire input history for any
  // prior function_call_output and returns "Done." — after SwitchMode, it finds
  // that output and cannot distinguish the subsequent AskUserQuestion call.

  await enterSession(page); // creates a conversation task (user_visible: true)

  // Switch to plan_mode via a keep_context continuation.
  await sendMessage(page, "call switchmode plan");

  // Wait for the mode switch to complete: visible as a divider labelled "Mode switch: plan".
  await expect(
    page.locator(".result-divider.system-user-message", { hasText: "Mode switch: plan" }),
  ).toBeVisible({ timeout: responseTimeout(agentType) });

  // Wait for the agent to finish processing so the input is active.
  const input = page.locator(".input-textarea:visible").first();
  await expect(input).toBeEnabled({ timeout: responseTimeout(agentType) });

  // From plan_mode, call AskUserQuestion.
  // This should succeed — plan_mode is interactive (reachable from conversation
  // via keep_context), even though its user_visible flag is false.
  await sendMessage(page, "call askuserquestion Do you agree?");

  // The AskUserForm must appear. Currently fails because handleAskUserQuestion()
  // gates on typeDef.user_visible which is false for plan_mode.
  const form = page.locator(".ask-user-form");
  await expect(form).toBeVisible({ timeout: responseTimeout(agentType) });
});

// Codex only: drives the Responses API rendering of structured
// AskUserQuestion arguments (fb96bddc).
test("codex AskUserQuestion with delimiter text shows selected answer", { tag: "@codex-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);
  await sendMessage(page, 'call askuserquestion What does "=" mean?');

  const form = page.locator(".ask-user-form");
  await expect(form).toBeVisible({ timeout: responseTimeout(agentType) });

  await page.locator(".ask-option-btn", { hasText: "Yes" }).click();
  await page.locator(".ask-submit-btn").click();
  await expect(form).not.toBeVisible();

  await expect(
    page.locator(".tool-call .ask-answer", { hasText: "Yes" }),
  ).toBeVisible({ timeout: responseTimeout(agentType) });
});

test("keeps an answered prompt hidden while reconnect history is pending", async ({
  page,
  context,
  agentType,
}) => {
  let closeSocket: (() => Promise<void>) | undefined;
  let reconnect = false;
  let connectRetry: (() => void) | undefined;
  let resumeTid: number | undefined;
  let endHeld = false;
  const held: Array<() => void> = [];
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      if (!reconnect) {
        socket.connectToServer();
        closeSocket = () => socket.close();
        return;
      }
      connectRetry = () => {
        const server = socket.connectToServer();
        server.onMessage((payload) => {
          const frame = JSON.parse(payload.toString());
          if (frame.type === "task_history_resume") resumeTid = frame.tid;
          if (
            resumeTid !== undefined &&
            frame.tid === resumeTid &&
            frame.type === "task_state"
          )
            held.push(() => socket.send(payload));
          else if (held.length > 0) {
            held.push(() => socket.send(payload));
            if (frame.tid === resumeTid && frame.type === "task_history_end")
              endHeld = true;
          } else socket.send(payload);
        });
      };
    },
  );

  const timeout = responseTimeout(agentType);
  const form = page.locator(".ask-user-form");
  const answer = ".tool-call .ask-answer";
  await enterSession(page);
  await sendMessage(
    page,
    "call askuserquestion Is the original decision settled?",
  );
  await expect(form).toBeVisible({ timeout });

  if (!closeSocket) throw new Error("Missing original WebSocket");
  reconnect = true;
  await closeSocket();
  await expect.poll(() => connectRetry, { timeout }).toBeDefined();

  const peer = await context.newPage();
  try {
    await peer.goto(page.url());
    await expect(peer.locator(".ask-user-form")).toBeVisible({ timeout });
    await peer.locator(".ask-option-btn", { hasText: "Yes" }).click();
    await peer.locator(".ask-submit-btn").click();
    await expect(peer.locator(answer, { hasText: "Yes" })).toBeVisible({
      timeout,
    });
    await expect(peer.locator(".banner-processing:visible")).toHaveCount(0, {
      timeout,
    });

    connectRetry!();
    await expect.poll(() => endHeld, { timeout }).toBe(true);
    await expect(page.locator(answer, { hasText: "Yes" })).toBeVisible({
      timeout,
    });
    await expect(form).toHaveCount(0);
    for (const forward of held.splice(0)) forward();
    await page.evaluate(async () => {
      await new Promise(requestAnimationFrame);
      await new Promise(requestAnimationFrame);
    });
    await expect(page.locator(answer, { hasText: "Yes" })).toBeVisible({
      timeout,
    });
    await expect(form).toHaveCount(0);
  } finally {
    await peer.close();
  }
});
