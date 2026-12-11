import type { AgnosticEvent, ItemStartedEvent, WsMessage } from "../../web/src/protocol";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  killSession,
  responseTimeout,
} from "./fixtures";

// Codex-only: verifies reconstruction of a native user item by thread/read.
test(
  "Codex replays a visible native user item after kill and reload",
  { tag: "@codex-only" },
  async ({ page, agentType }) => {
    const prompt = "run command sleep 15";
    const timeout = responseTimeout(agentType);
    const frames: Array<Partial<Pick<WsMessage, "type">> & {
      event?: Pick<AgnosticEvent, "type"> & Partial<Pick<ItemStartedEvent, "item_type" | "content" | "pending">>;
    }> = [];
    page.on("websocket", (socket) => {
      socket.on("framereceived", ({ payload }) => {
        frames.push(JSON.parse(payload.toString()));
      });
    });

    await enterSession(page);
    await sendMessage(page, prompt);
    await expect(
      page.locator(".user-message:not(.pending)", { hasText: prompt }),
    ).toBeVisible({ timeout });
    await expect(
      page.locator(".tool-call", { hasText: "sleep 15" }),
    ).toBeVisible({ timeout });
    await killSession(page, agentType);
    await expect
      .poll(
        () => {
          const reload = frames.findLastIndex(
            (frame) => frame.type === "task_reload",
          );
          const end = frames.findIndex(
            (frame, i) => i > reload && frame.type === "task_history_end",
          );
          return (
            reload >= 0 &&
            end > reload &&
            frames
              .slice(reload, end)
              .some(
                ({ event }) =>
                  event?.type === "item/started" &&
                  event.item_type === "user_message" &&
                  event.content?.some((part) => part.text?.includes(prompt)) &&
                  !event.pending,
              )
          );
        },
        { timeout },
      )
      .toBe(true);
    await expect(
      page.locator(".user-message:not(.pending)", { hasText: prompt }),
    ).toBeVisible({ timeout });
  },
);
