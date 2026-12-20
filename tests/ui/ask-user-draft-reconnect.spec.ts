import { test, expect, enterSession, sendMessage, responseTimeout } from "./fixtures";

test("persists an edited question answer after WebSocket reconnect", async ({
  page,
  context,
  agentType,
}) => {
  let disconnect: (() => Promise<void>) | undefined;
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      socket.connectToServer();
      disconnect = () => socket.close({ code: 1012, reason: "test disconnect" });
    },
  );

  const timeout = responseTimeout(agentType);
  await enterSession(page);
  await sendMessage(page, "call askuserquestion What should the answer be?");
  await page
    .locator(".ask-user-form")
    .getByRole("button", { name: "Other", exact: true })
    .click({ timeout });

  const answer = page.getByPlaceholder("Type your answer...");
  // Load the saved prompt through history before editing it.
  await page.reload();
  await expect(answer).toHaveValue("", { timeout });

  const clockStart = new Date();
  await page.clock.install({ time: clockStart });
  await page.clock.pauseAt(new Date(clockStart.getTime() + 60_000));

  const draft = "An answer typed just before the connection dropped";
  await answer.fill(draft);
  await expect(answer).toHaveValue(draft);
  expect(disconnect).toBeDefined();
  await disconnect!();
  const taskBar = page.locator(".task-bar:visible");
  await expect(taskBar).toHaveAttribute("data-connection", "disconnected", {
    timeout: 10_000,
  });
  // Run the 500 ms draft save while the socket is down.
  await page.clock.runFor(500);
  await expect(taskBar).toHaveAttribute("data-connection", "disconnected", {
    timeout: 10_000,
  });
  await page.clock.resume();

  await expect(taskBar).toHaveAttribute("data-connection", "connected", {
    timeout: 10_000,
  });
  await expect.soft(answer, "draft in the reconnected tab").toHaveValue(draft, {
    timeout: 10_000,
  });

  const peer = await context.newPage();
  await peer.goto(page.url());
  const peerAnswer = peer.getByPlaceholder("Type your answer...");
  await expect(peerAnswer).toBeVisible({ timeout });
  await expect(peerAnswer, "draft in a fresh tab").toHaveValue(draft, {
    timeout: 10_000,
  });
});
