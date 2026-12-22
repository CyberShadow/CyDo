import type { WebSocketRoute } from "@playwright/test";
import type { ControlMessage, WsRequest } from "../../web/src/protocol";
import {
  assistantText,
  currentTaskTid,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

test("the composer saves a draft before an alive task receives details", async ({
  page,
  agentType,
}) => {
  const reply = "composer before details";
  await enterSession(page);
  await sendMessage(page, `reply with "${reply}"`);
  await expect(assistantText(page, reply).last()).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  const tid = currentTaskTid(page);
  const targetURL = page.url();

  type SocketMessage = Parameters<WebSocketRoute["send"]>[0];
  const held: SocketMessage[] = [];
  let release: (() => void) | undefined;
  let aliveCatalogRow = false;
  let savedDraft: string | undefined;
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (browserSocket) => {
      const serverSocket = browserSocket.connectToServer();
      let holding = false;
      serverSocket.onMessage((message) => {
        const frame = JSON.parse(message.toString()) as ControlMessage;
        if (frame.type === "tasks_list" || frame.type === "tasks_resume")
          aliveCatalogRow ||= frame.tasks.some(
            (row) => row.tid === tid && row.alive,
          );
        if (frame.type === "task_details" && frame.tid === tid && !release) {
          holding = true;
          release = () => {
            holding = false;
            for (const queued of held) browserSocket.send(queued);
            held.length = 0;
          };
        }
        if (holding) held.push(message);
        else browserSocket.send(message);
      });
      browserSocket.onMessage((message) => {
        const frame = JSON.parse(message.toString()) as WsRequest;
        if (
          frame.type === "set_draft" &&
          frame.tid === tid &&
          typeof frame.content === "string"
        )
          savedDraft = frame.content;
        serverSocket.send(message);
      });
    },
  );

  await page.goto(targetURL);
  await expect.poll(() => held.length).toBeGreaterThan(0);
  expect(aliveCatalogRow).toBe(true);

  const draft = "Typed while task details were held";
  const input = page.locator(".input-textarea:visible");
  await expect(input).toBeEnabled();
  await input.fill(draft);
  await expect.poll(() => savedDraft).toBe(draft);

  release!();
  await expect(assistantText(page, reply).last()).toBeVisible();
  await expect(input).toHaveValue(draft);
});
