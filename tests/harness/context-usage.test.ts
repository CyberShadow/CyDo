import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import type { TestBackend } from "../lib/backend";
import { startIdleTask, waitForCompactReady } from "../lib/compact";
import { harnessTest } from "../lib/harness";
import { rawSource } from "../lib/raw-source";
import { endTask } from "../lib/session-lifecycle";
import { replayPayload, taskFrames } from "./history-actions";

const claudeOnly = {
  only: ["claude"] as ["claude"],
  because: "Units 2–4 add the other agents",
};

const firstPrompt = 'Please reply with "first-context-turn"';
const followUpPrompt = 'Please reply with "next-context-turn"';

function turnResults(client: HarnessClient, tid: number, cursor = 0) {
  return taskFrames(client, tid, cursor).flatMap((frame) =>
    "event" in frame &&
    frame.event.type === "turn/result" &&
    frame.seq !== undefined
      ? [{ event: frame.event, seq: frame.seq }]
      : [],
  );
}

function waitForUsage(client: HarnessClient, tid: number, after: number) {
  return client.waitFor(`context usage after sequence ${after}`, () => {
    const usage = client.tasks.get(tid)?.contextUsage;
    return usage?.seq !== undefined && usage.seq > after
      ? { ...usage, seq: usage.seq }
      : undefined;
  });
}

async function assertNativeUsage(
  backend: TestBackend,
  tid: number,
  seq: number,
  usedTokens: number,
) {
  const native = (await rawSource(backend, tid, seq)) as {
    type?: string;
    response?: { response?: { totalTokens?: number } };
  } | null;
  assert.equal(native?.type, "control_response");
  assert.equal(native?.response?.response?.totalTokens, usedTokens);
}

// Units 2–4 add the other agents.
harnessTest(
  "reports native context usage after the first turn",
  claudeOnly,
  async ({ client, agentType, backend }) => {
    const tid = await startIdleTask(client, agentType);
    const result = await client.waitForOne("first turn result", () =>
      turnResults(client, tid),
    );
    const { usedTokens, contextWindow, autoCompactTokens, seq } =
      await waitForUsage(client, tid, result.seq);
    assert.ok(usedTokens > 0);
    assert.ok(contextWindow > 0);
    assert.ok(
      autoCompactTokens !== undefined &&
        autoCompactTokens > 0 &&
        autoCompactTokens < contextWindow,
    );

    await assertNativeUsage(backend, tid, seq, usedTokens);
  },
);

// Units 2–4 add the other agents.
harnessTest(
  "refreshes context usage after an immediate follow-up",
  claudeOnly,
  async ({ client, agentType }) => {
    let cursor: number | undefined;
    client.onTaskEvent = (tid, event) => {
      if (event.type !== "turn/result") return;
      client.onTaskEvent = undefined;
      cursor = client.frames.length;
      client.sendMessage(tid, followUpPrompt);
    };
    const tid = await client.createTask(agentType, firstPrompt);
    const followUpCursor = await client.waitFor(
      "follow-up sent at the first result",
      () => cursor,
    );
    const result = await client.waitForOne("follow-up turn result", () =>
      turnResults(client, tid, followUpCursor),
    );
    assert.equal(result.event.is_error, false);
    await client.waitForTurnIdle(tid);
    await waitForUsage(client, tid, result.seq);
  },
);

// Units 2–4 add the other agents.
harnessTest(
  "refreshes native context usage after manual compaction",
  claudeOnly,
  async ({ client, agentType, backend }) => {
    const tid = await startIdleTask(client, agentType);
    const result = await client.waitForOne("turn before compaction", () =>
      turnResults(client, tid),
    );
    await waitForUsage(client, tid, result.seq);
    await waitForCompactReady(client, tid, true);

    const cursor = client.frames.length;
    client.compactTask(tid);
    const compactResult = await client.waitForOne("compaction result", () =>
      turnResults(client, tid, cursor),
    );
    assert.equal(compactResult.event.is_error, false);
    await client.waitForTurnIdle(tid);
    assert.ok(
      client.tasks
        .get(tid)
        ?.messages.some(({ type }) => type === "compact_boundary"),
    );
    const { seq, usedTokens } = await waitForUsage(
      client,
      tid,
      compactResult.seq,
    );
    await assertNativeUsage(backend, tid, seq, usedTokens);
  },
);

// Units 2–4 add the other agents.
harnessTest(
  "repopulates context usage on resume after a session file replay",
  claudeOnly,
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    const result = await client.waitForOne("turn before ending", () =>
      turnResults(client, tid),
    );
    await waitForUsage(client, tid, result.seq);
    await endTask(client, tid);

    const cursor = client.frames.length;
    const stopped = await client.reloadHistory(tid);
    const replay = replayPayload(taskFrames(client, tid, cursor), -1);
    assert.ok(replay);
    assert.equal(stopped.contextUsage, undefined);
    assert.ok(
      replay.events.every(
        ({ event }) => event.type !== "session/context_usage",
      ),
      "session-file history should omit context usage",
    );

    client.resumeTask(tid);
    await client.waitForTurnIdle(
      tid,
      (task) => task.alive && task.contextUsage !== undefined,
    );
    const resumed = client.tasks.get(tid)?.contextUsage;
    assert.ok(resumed);
    assert.ok(resumed.usedTokens > 0);
    assert.ok(resumed.contextWindow > 0);
  },
);

// Units 2–4 add the other agents.
harnessTest(
  "replays live context usage to a second client",
  claudeOnly,
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    const result = await client.waitForOne("turn before reconnecting", () =>
      turnResults(client, tid),
    );
    const usage = await waitForUsage(client, tid, result.seq);

    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      const replay = await peer.reloadHistory(tid);
      assert.deepEqual(replay.contextUsage, usage);
      peer.assertHealthy();
    } finally {
      peer.close();
    }
  },
);
