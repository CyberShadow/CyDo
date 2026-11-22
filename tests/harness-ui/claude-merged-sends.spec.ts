import {
  test,
  expect,
  enterSession,
  sendMessage,
  killSession,
  responseTimeout,
  currentTaskTid,
  historyPathForTask,
  readHistoryFile,
} from "./fixtures";

// Claude-only: uses native Claude queued-message merging.
test(
  "merged queued Claude sends show one bubble and restore no draft",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    await enterSession(page);
    await sendMessage(page, "run command sleep 15");
    await expect(page.locator(".tool-call", { hasText: "sleep 15" })).toBeVisible(
      { timeout },
    );

    const first = "reply with text 1";
    const second = "reply with text 2";
    const third = "reply with text 3";
    await sendMessage(page, first);
    await sendMessage(page, second);
    await sendMessage(page, third);
    const stop = page.locator(".btn-stop:visible");
    await stop.click();

    const queuedSends = page.locator(".message.user-message", {
      hasText: /reply with text [123]/,
    });
    const mergedBubbleText =
      /reply with text 1\s*reply with text 2\s*reply with text 3/;
    await expect(queuedSends).toHaveText([mergedBubbleText], {
      timeout,
    });
    await expect(stop).toHaveCount(0, { timeout });
    const liveSteering = await queuedSends.evaluate((node) =>
      node.classList.contains("steering-message"),
    );

    const tid = currentTaskTid(page);
    const liveBubble = await queuedSends.elementHandle();
    await killSession(page, agentType);

    // The live bubble reuses the pending send's render key. Replay builds
    // a new bubble. The composer then applies any recovered draft.
    await expect
      .poll(() => liveBubble.evaluate((element) => element.isConnected), {
        timeout,
      })
      .toBe(false);
    await expect(queuedSends).toHaveText([mergedBubbleText]);
    const replaySteering = await queuedSends.evaluate((node) =>
      node.classList.contains("steering-message"),
    );
    expect({ liveSteering, replaySteering }).toEqual({
      liveSteering: false,
      replaySteering: false,
    });
    const composer = page.locator(".input-textarea:visible").first();
    await expect(composer).toHaveAttribute("aria-busy", "false");
    await expect(composer).toHaveValue("");

    const mergedText = `${first}\n${second}\n${third}`;
    const userRows = readHistoryFile(historyPathForTask(tid))
      .split("\n")
      .filter(Boolean)
      .map((line) => JSON.parse(line))
      .filter(
        (row) =>
          row.type === "user" &&
          [first, second, third, mergedText].includes(row.message?.content),
      );
    expect(userRows).toHaveLength(1);
    expect(userRows[0].message.content).toBe(mergedText);
    expect(userRows[0].mergedSendUuids).toHaveLength(2);
  },
);
