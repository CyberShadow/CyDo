import {
  test,
  expect,
  enterSession,
  openUndoMenu,
  chooseUndo,
  sendMessage,
  assistantText,
  responseTimeout,
} from "./fixtures";

// Codex only: checks rollback eligibility for a Codex compacted rollout
// (43baac53).
test(
  "codex undoes a turn across a compaction and continues",
  { tag: "@codex-only" },
  async ({ page, agentType }) => {
    const frames: any[] = [];
    page.on("websocket", (ws) => {
      ws.on("framereceived", (event) => {
        try {
          frames.push(JSON.parse(event.payload.toString()));
        } catch {
          // ignore non-JSON frames
        }
      });
    });

    await enterSession(page);
    const timeout = responseTimeout(agentType);

    await sendMessage(page, "trigger compaction");
    await expect(assistantText(page, "Ready for compaction.")).toBeVisible({
      timeout,
    });

    await sendMessage(page, 'reply with "After compaction."');
    await expect(assistantText(page, "After compaction.")).toBeVisible({
      timeout,
    });

    await expect(page.locator(".compact-boundary-message")).toBeVisible({
      timeout,
    });

    // The first user message of a session is folded into the session-start
    // SYSTEM prompt and has no undo affordance at all (finding F2). Pin the
    // session-start-folded message with .first(): if compaction context
    // re-injection ever renders a second "trigger compaction" match, .last()
    // would silently retarget it and this assertion would stop testing F2
    // while still passing.
    const foldedWrapper = page
      .locator(".message-wrapper:visible", {
        has: page.locator(".message.user-message:visible", {
          hasText: "trigger compaction",
        }),
      })
      .first();
    await foldedWrapper.hover();
    await expect(foldedWrapper.locator(".undo-btn")).toHaveCount(0);

    // Codex compacted the context while running the second turn. Undoing
    // that turn takes the thread back to before the compaction.
    const compacted = page
      .locator(".message-wrapper:visible", {
        has: page.locator(
          ".message.user-message:visible:not(.pending):not(.meta-message)",
          { hasText: 'reply with "After compaction."' },
        ),
      })
      .last();
    const frameStart = frames.length;
    await openUndoMenu(compacted);
    await expect(page.locator(".undo-menu-count:visible")).toContainText(
      "1 whole turn will be removed.",
    );
    await chooseUndo(page, "Undo conversation");

    await expect(assistantText(page, "After compaction.")).toHaveCount(0);
    await expect(assistantText(page, "Ready for compaction.")).toBeVisible();
    await expect(page.locator(".compact-boundary-message")).toHaveCount(0);
    expect(
      frames.slice(frameStart).filter((frame) => frame?.type === "error"),
    ).toEqual([]);

    // Recovery currently also returns the post-compaction task-mode reminder.
    await expect(page.locator(".input-textarea:visible").first()).toHaveValue(
      /^reply with "After compaction\."/,
    );
    await sendMessage(page, 'Please reply with "compact-final"');
    await expect(assistantText(page, "compact-final")).toBeVisible({
      timeout,
    });
  },
);
