import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { Page } from "@playwright/test";
import {
  assistantText,
  chooseUndo,
  currentTaskTid,
  enterSession,
  expect,
  killSession,
  openUndoMenu,
  sendMessage,
  test,
} from "./fixtures";

test.use({
  backendEnv: {
    CYDO_CLAUDE_BIN: join(__dirname, "..", "claude-hold-resume-output.sh"),
    CYDO_REAL_CLAUDE_BIN: process.env.CYDO_CLAUDE_BIN ?? "claude",
  },
});

function observeUndo(page: Page) {
  const events = { socketClosed: false, undoResults: 0, backups: [] as number[] };
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname !== "/_/ws") return;
    socket.on("close", () => {
      events.socketClosed = true;
    });
    socket.on("framereceived", ({ payload }) => {
      const frame = JSON.parse(payload.toString());
      if (frame.type === "undo_result") events.undoResults++;
      const backup =
        frame.type === "task_created"
          ? frame
          : frame.type === "task_updated" &&
              frame.task.resource_kind === "claude_pre_undo"
            ? frame.task
            : undefined;
      if (
        backup?.relation_type === "undo-backup" &&
        !events.backups.includes(backup.tid)
      )
        events.backups.push(backup.tid);
    });
  });
  return events;
}

// Claude only: an idle resume has no native session binding until the next prompt.
test(
  "undo an assistant response during an idle Claude resume",
  { tag: "@claude-only" },
  async ({ page, agentType, backend }) => {
    const events = observeUndo(page);

    await enterSession(page);
    await sendMessage(
      page,
      `create file ${backend.wsDir}/cut.txt with content probe`,
    );
    const retainedReply = assistantText(page, /^Done[.]$/);
    await expect(retainedReply).toBeVisible();
    await sendMessage(page, 'Please reply with "recover-from-backup"');
    const laterReply = assistantText(page, "recover-from-backup");
    await expect(laterReply).toBeVisible();
    await sendMessage(page, 'Please reply with "after-backup-marker"');
    const lastReply = assistantText(page, "after-backup-marker");
    await expect(lastReply).toBeVisible();
    await killSession(page, agentType);

    await openUndoMenu(
      page.locator(".message-wrapper", {
        has: page.locator(".user-message", { hasText: "recover-from-backup" }),
      }).last(),
    );
    await chooseUndo(page, "Undo conversation");
    await expect(laterReply).toHaveCount(0);
    await expect(lastReply).toHaveCount(0);
    await expect.poll(() => events.undoResults).toBe(1);
    await expect(page.locator(".btn-banner-stop")).toBeVisible();

    await openUndoMenu(
      page.locator(".message-wrapper", { has: retainedReply }).last(),
    );
    await chooseUndo(page, "Undo conversation");
    await expect.poll(() => events.socketClosed || events.undoResults === 2).toBe(true);
    expect(
      events.socketClosed,
      "WebSocket should stay open after the second Undo",
    ).toBe(false);
    await expect(retainedReply).toHaveCount(0);
    await expect(laterReply).toHaveCount(0);
    await expect(lastReply).toHaveCount(0);
    await expect(page.locator(".btn-banner-stop")).toBeVisible();

    // The completed backups fold under the owner. Open the oldest to reveal both.
    await expect.poll(() => events.backups.length).toBe(2);
    const ownerTid = currentTaskTid(page);
    await page
      .locator(`.sidebar-subtasks-summary[data-tid="subtasks:${ownerTid}"]`)
      .click();
    await expect(
      page.locator(`.sidebar-item[data-tid="${events.backups[0]}"].active`),
    ).toBeVisible();

    // The second backup must reflect the transcript after the first cut.
    await page.locator(`.sidebar-item[data-tid="${events.backups[1]}"]`).click();
    await expect(retainedReply).toBeVisible();
    await expect(laterReply).toHaveCount(0);
    await expect(lastReply).toHaveCount(0);
  },
);

// Claude only: an idle resume has no native session binding until the next prompt.
test(
  "undo backup includes the last completed turn after manually resuming Claude",
  { tag: "@claude-only" },
  async ({ page, agentType, backend }) => {
    const events = observeUndo(page);

    await enterSession(page);
    await sendMessage(
      page,
      `create file ${backend.wsDir}/cut.txt with content probe`,
    );
    const retainedReply = assistantText(page, /^Done[.]$/);
    await expect(retainedReply).toBeVisible();
    await sendMessage(page, 'Please reply with "recover-from-backup"');
    const laterReply = assistantText(page, "recover-from-backup");
    await expect(laterReply).toBeVisible();
    await sendMessage(page, 'Please reply with "after-backup-marker"');
    const lastReply = assistantText(page, "after-backup-marker");
    await expect(lastReply).toBeVisible();
    await killSession(page, agentType);

    const gate = join(backend.env.CLAUDE_CONFIG_DIR!, "cydo-test-hold-resume");
    writeFileSync(gate, "");
    await page.locator(".btn-banner-resume").click();
    await expect.poll(() => existsSync(`${gate}.ready`)).toBe(true);
    await expect(page.locator(".btn-banner-stop")).toBeVisible();

    await openUndoMenu(
      page.locator(".message-wrapper", {
        has: page.locator(".user-message", { hasText: "recover-from-backup" }),
      }).last(),
    );
    await chooseUndo(page, "Undo conversation");
    await expect(laterReply).toHaveCount(0);
    await expect(lastReply).toHaveCount(0);
    await expect.poll(() => events.undoResults).toBe(1);
    await expect(page.locator(".command-error-dialog")).toHaveCount(0);
    await expect(page.locator(".btn-banner-stop")).toBeVisible();

    await expect.poll(() => events.backups.length).toBe(1);
    await page.locator(`.sidebar-item[data-tid="${events.backups[0]}"]`).click();
    await expect(retainedReply).toBeVisible();
    await expect(laterReply).toBeVisible();
    await expect(lastReply).toBeVisible();
  },
);
