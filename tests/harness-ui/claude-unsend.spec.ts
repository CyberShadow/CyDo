import { existsSync } from "node:fs";
import { blockedCommand } from "../lib/blocked-command";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  steerMessage,
  killSession,
  responseTimeout,
  currentTaskTid,
  historyPathForTask,
  readHistoryFile,
} from "./fixtures";

// Claude only: withdraws a native Claude queued steering message
// (5380616a).
test(
  "un-sending a queued steering message withdraws it and restores the composer",
  { tag: "@claude-only" },
  async ({ page, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "unsend", "sleep 15");
    const steer = "UNSEND_ME_steering_text";
    const kept = 'Please reply with "KEPT_AS_STEERING"';
    const edited = "EDITED_STEERING";

    const cancellationPositions: unknown[] = [];
    page.on("websocket", (socket) => {
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (
          frame.event?.type === "user_message/consumed" &&
          frame.event.consumed_as === "cancelled"
        )
          cancellationPositions.push(frame.seq);
      });
    });

    await enterSession(page);
    type QueueRecord = {
      type: string;
      operation?: string;
      content?: string;
      commandUuid?: string;
      message?: { content: string };
      attachment?: { type: string; source_uuid?: string; prompt?: string };
    };
    const records = (): QueueRecord[] =>
      readHistoryFile(historyPathForTask(currentTaskTid(page)))
        .split("\n")
        .filter(Boolean)
        .map((line) => JSON.parse(line));
    try {
      // Keep the turn busy so the next message queues behind it.
      await sendMessage(page, gate.prompt);
      await expect(
        page.locator(".tool-call", { hasText: "sleep 15" }),
      ).toBeVisible({ timeout: responseTimeout(agentType) });
      await expect.poll(() => existsSync(gate.started)).toBe(true);

      await steerMessage(page, steer);
      await steerMessage(page, kept);
      await expect
        .poll(() =>
          records().some(
            (row) => row.operation === "enqueue" && row.content === kept,
          ),
        )
        .toBe(true);
      const queued = page
        .locator(".message-wrapper:visible", {
          has: page.locator(".message.user-message", { hasText: steer }),
        })
        .last();
      await queued.hover();
      await queued.locator(".unsend-btn").click();

      await expect(
        page.locator(".message.user-message", { hasText: steer }),
      ).toHaveCount(0);
      await expect(page.locator(".input-textarea:visible").first()).toHaveValue(
        steer,
      );
      await expect
        .poll(() => cancellationPositions)
        .toEqual([expect.any(Number)]);
    } finally {
      gate.release();
    }

    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
      timeout: responseTimeout(agentType),
    });
    const steeringMessage = page.locator(
      ".message.user-message.steering-message",
      {
        hasText: kept,
      },
    );
    await expect(steeringMessage).toHaveCount(1);
    expect(
      records().some(
        (row) => row.operation === "enqueue" && row.content === steer,
      ),
    ).toBe(true);
    expect(
      records().some(
        (row) =>
          row.attachment?.prompt === steer || row.message?.content === steer,
      ),
    ).toBe(false);

    // Reloaded from the session file, the withdrawn message stays gone.
    await killSession(page, agentType);
    await page.reload();
    await expect(steeringMessage).toHaveCount(1, {
      timeout: responseTimeout(agentType),
    });
    await expect(
      page.locator(".message.user-message", { hasText: steer }),
    ).toHaveCount(0);

    const wrapper = page.locator(".message-wrapper", { has: steeringMessage });
    await wrapper.hover();
    await wrapper.locator('[title="Edit message"]').click();
    await page.locator(".edit-textarea").fill(edited);
    await page
      .locator(".edit-actions")
      .getByRole("button", { name: "Save", exact: true })
      .click();

    await expect(
      page.locator(".message.user-message.steering-message", {
        hasText: edited,
      }),
    ).toHaveCount(1);
    await expect(steeringMessage).toHaveCount(0);
    const persisted = records();
    const remove = persisted.find(
      (row) => row.operation === "remove" && row.content === edited,
    );
    expect(remove?.commandUuid).toBeTruthy();
    expect(
      persisted.some(
        (row) => row.operation === "enqueue" && row.content === edited,
      ),
    ).toBe(true);
    expect(
      persisted.find(
        (row) =>
          row.attachment?.type === "queued_command" &&
          row.attachment.source_uuid === remove?.commandUuid,
      )?.attachment?.prompt,
    ).toBe(edited);
  },
);
