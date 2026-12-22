import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";

harnessTest(
  "Focused history matches an explicit replay and delivers the next turn once",
  {},
  async ({ client, agentType }) => {
    const firstReply = "focus-history-first-reply";
    const firstPrompt = `Please reply with "${firstReply}"`;
    const tid = await client.createTask(agentType, firstPrompt);
    await client.waitForTurnIdle(tid, (task) =>
      task.messages.some((message) => message.type === "result"),
    );

    const focused = new HarnessClient({ focus: tid, focusHistory: true });
    const explicit = new HarnessClient();
    try {
      await focused.waitForTaskList();
      await focused.waitForHistory();
      await explicit.waitForTaskList();
      await explicit.reloadHistory(tid);

      const focusedView = await taskView(focused, tid);
      const explicitView = await taskView(explicit, tid);
      const replayedRows = [
        { selector: ".message.user-message", text: firstPrompt },
        { selector: '[data-testid="assistant-text"]', text: firstReply },
      ];
      for (const { selector, text } of replayedRows) {
        const pushed = focusedView.locator(selector, { hasText: text });
        const requested = explicitView.locator(selector, { hasText: text });
        await expect(pushed).toHaveCount(1);
        await expect(requested).toHaveCount(1);
        assert.equal(await pushed.textContent(), await requested.textContent());
      }

      const cursor = focused.frames.length;
      const liveReply = "focus-history-live-reply";
      const livePrompt = `Please reply with "${liveReply}"`;
      client.sendMessage(tid, livePrompt);
      await focused.waitForTurnIdle(tid, () =>
        focused.frames
          .slice(cursor)
          .some(
            (frame) =>
              "event" in frame &&
              frame.tid === tid &&
              frame.event.type === "turn/result",
          ),
      );
      await expect(
        focusedView.locator(".message.user-message", { hasText: livePrompt }),
      ).toHaveCount(1);
      await expect(
        focusedView.locator('[data-testid="assistant-text"]', {
          hasText: liveReply,
        }),
      ).toHaveCount(1);
      const liveSeqs = focused.frames
        .slice(cursor)
        .flatMap((frame) =>
          !("type" in frame) && frame.tid === tid && frame.seq !== undefined
            ? [frame.seq]
            : [],
        );
      assert.ok(liveSeqs.length > 0);
      assert.equal(new Set(liveSeqs).size, liveSeqs.length);
      assert.deepEqual(
        focused.sentFrames.filter(({ type }) => type === "request_history"),
        [],
      );
      assert.deepEqual(focused.unknownAgentData(), []);
      assert.deepEqual(explicit.unknownAgentData(), []);
    } finally {
      focused.close();
      explicit.close();
    }
  },
);

harnessTest(
  "Checkpointed focus reconnects with a resume reply",
  {},
  async ({ client, agentType }) => {
    const marker = "focus-history-resume-reply";
    const tid = await client.createTask(
      agentType,
      `Please reply with "${marker}"`,
    );
    await client.waitForTurnIdle(tid, (task) =>
      task.messages.some((message) => message.type === "result"),
    );
    const checkpoint = client.tasks.get(tid)?.historyCheckpoint;
    assert.ok(checkpoint);

    const sentAt = client.sentFrames.length;
    const receivedAt = client.frames.length;
    client.disconnect();
    await client.reconnect({ focus: tid, focusHistory: true });
    await client.waitForHistory();

    const requests = client.sentFrames
      .slice(sentAt)
      .filter((frame) => frame.type === "request_history" && frame.tid === tid);
    const { epoch, generation, length, cursor, window_start } = checkpoint;
    assert.deepEqual(
      requests.map((frame) => frame.resume),
      [
        {
          epoch,
          generation,
          length,
          window_start,
          ...(cursor !== undefined && { cursor }),
        },
      ],
    );
    const received = client.frames.slice(receivedAt);
    const packet = received.find(
      (frame) => "type" in frame && frame.type === "tasks_resume",
    );
    assert.ok(packet && "type" in packet && packet.type === "tasks_resume");
    assert.equal(packet.history_tid, undefined);
    const history = received.flatMap((frame) =>
      "type" in frame &&
      "tid" in frame &&
      frame.tid === tid &&
      (frame.type === "task_history_resume" ||
        frame.type === "task_history_start" ||
        frame.type === "task_history_end")
        ? [frame.type]
        : [],
    );
    assert.deepEqual(history, ["task_history_resume", "task_history_end"]);
    await expect(
      (await taskView(client, tid)).locator('[data-testid="assistant-text"]', {
        hasText: marker,
      }),
    ).toHaveCount(1);
  },
);
