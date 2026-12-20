import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import type { TestBackend } from "../lib/backend";
import { startIdleTask, waitForCompactReady } from "../lib/compact";
import { harnessTest } from "../lib/harness";
import { rawSource } from "../lib/raw-source";
import { endTask } from "../lib/session-lifecycle";
import { replayPayload, taskFrames } from "./history-actions";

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

function latestUsageFrame(client: HarnessClient, tid: number, cursor: number) {
  return taskFrames(client, tid, cursor)
    .flatMap((frame) =>
      "event" in frame &&
      frame.event.type === "session/context_usage" &&
      frame.seq !== undefined
        ? [{ event: frame.event, seq: frame.seq }]
        : [],
    )
    .at(-1);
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

async function assertCopilotContextReply(
  backend: TestBackend,
  tid: number,
  usage: {
    seq: number;
    usedTokens: number;
    contextWindow: number;
    autoCompactTokens?: number;
  },
) {
  const native = (await rawSource(backend, tid, usage.seq)) as {
    jsonrpc: string;
    id: number | string;
    result: {
      contextInfo: {
        totalTokens: number;
        limit: number;
        compactionThreshold: number;
      };
    };
  };
  assert.equal(native.jsonrpc, "2.0");
  assert.ok(typeof native.id === "number" || typeof native.id === "string");
  const info = native.result.contextInfo;
  assert.equal(info.totalTokens, usage.usedTokens);
  assert.equal(info.limit, usage.contextWindow);
  assert.equal(info.compactionThreshold, usage.autoCompactTokens);
}

async function piContextReply(backend: TestBackend, tid: number, seq: number) {
  const native = (await rawSource(backend, tid, seq)) as {
    type: string;
    command: string;
    success: boolean;
    data: { contextUsage: { tokens: number | null; contextWindow: number } };
  };
  assert.equal(native.type, "response");
  assert.equal(native.command, "get_session_stats");
  assert.equal(native.success, true);
  return native.data.contextUsage;
}

async function assertNativePush(
  backend: TestBackend,
  agentType: "codex" | "agy",
  tid: number,
  seq: number,
  usedTokens: number,
  contextWindow: number,
) {
  if (agentType === "codex") {
    const native = (await rawSource(backend, tid, seq)) as {
      method: string;
      params: {
        tokenUsage: {
          last: { totalTokens: number };
          modelContextWindow: number;
        };
      };
    };
    assert.equal(native.method, "thread/tokenUsage/updated");
    assert.equal(native.params.tokenUsage.last.totalTokens, usedTokens);
    assert.equal(native.params.tokenUsage.modelContextWindow, contextWindow);
  } else {
    const native = (await rawSource(backend, tid, seq)) as {
      method: string;
      params: { update: { sessionUpdate: string; used: number; size: number } };
    };
    assert.equal(native.method, "session/update");
    assert.equal(native.params.update.sessionUpdate, "usage_update");
    assert.equal(native.params.update.used, usedTokens);
    assert.equal(native.params.update.size, contextWindow);
  }
}

harnessTest(
  "reports native context usage after the first turn",
  {},
  async ({ client, agentType, backend }) => {
    const tid = await startIdleTask(client, agentType);
    const result = await client.waitForOne("first turn result", () =>
      turnResults(client, tid),
    );
    const usage = await waitForUsage(
      client,
      tid,
      agentType === "codex" || agentType === "agy" ? 0 : result.seq,
    );
    const { usedTokens, contextWindow, autoCompactTokens, seq } = usage;
    assert.ok(usedTokens > 0);
    assert.ok(contextWindow > 0);
    if (
      agentType === "claude" ||
      agentType === "copilot" ||
      agentType === "opencode"
    ) {
      assert.ok(
        autoCompactTokens !== undefined &&
          autoCompactTokens > 0 &&
          autoCompactTokens < contextWindow,
      );
      if (agentType === "copilot") {
        await assertCopilotContextReply(backend, tid, usage);
      } else if (agentType === "claude") {
        await assertNativeUsage(backend, tid, seq, usedTokens);
      } else {
        const native = (await rawSource(backend, tid, seq)) as {
          data: {
            window: {
              measured: number;
              limit: number;
              compactionTrigger: number;
            };
          };
        };
        const window = native.data.window;
        assert.equal(window.measured, usedTokens);
        assert.equal(window.limit, contextWindow);
        assert.equal(window.compactionTrigger, autoCompactTokens);
      }
    } else {
      assert.equal(autoCompactTokens, undefined);
      if (agentType === "pi") {
        const info = await piContextReply(backend, tid, seq);
        assert.equal(info.tokens, usedTokens);
        assert.equal(info.contextWindow, contextWindow);
      } else {
        await assertNativePush(
          backend,
          agentType,
          tid,
          seq,
          usedTokens,
          contextWindow,
        );
      }
    }
  },
);

harnessTest(
  "refreshes context usage after an immediate follow-up",
  {},
  async ({ client, agentType, backend }) => {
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
    if (agentType === "codex" || agentType === "agy") {
      const latest = latestUsageFrame(client, tid, followUpCursor);
      assert.ok(latest);
      const usage = client.tasks.get(tid)?.contextUsage;
      assert.ok(usage);
      assert.equal(usage.seq, latest.seq);
      assert.deepEqual(usage.event, latest.event);
    } else {
      const usage = await waitForUsage(client, tid, result.seq);
      if (agentType === "copilot")
        await assertCopilotContextReply(backend, tid, usage);
    }
  },
);

// Claude, Codex and Pi support manual compaction and refresh context usage.
harnessTest(
  "refreshes native context usage after manual compaction",
  {
    only: ["claude", "codex", "pi"],
    because:
      "Claude, Codex and Pi support manual compaction and report its context usage",
  },
  async ({ client, agentType, backend }) => {
    const tid = await startIdleTask(client, agentType, true);
    const result = await client.waitFor("latest turn before compaction", () =>
      turnResults(client, tid).at(-1),
    );
    const before = await waitForUsage(
      client,
      tid,
      agentType === "codex" ? 0 : result.seq,
    );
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
    if (agentType === "claude") {
      const { seq, usedTokens } = await waitForUsage(
        client,
        tid,
        compactResult.seq,
      );
      await assertNativeUsage(backend, tid, seq, usedTokens);
    } else if (agentType === "pi") {
      const { event, seq } = await client.waitFor(
        "Pi context usage after compaction",
        () => latestUsageFrame(client, tid, cursor),
      );
      assert.equal(event.used_tokens, undefined);
      assert.equal(client.tasks.get(tid)?.contextUsage, undefined);
      assert.equal((await piContextReply(backend, tid, seq)).tokens, null);
    } else {
      const usage = client.tasks.get(tid)?.contextUsage;
      assert.ok(usage);
      assert.notEqual(usage.usedTokens, before.usedTokens);
    }
  },
);

// Codex and Antigravity wait for a push. Copilot returns null context info
// until a turn. OpenCode reports no limit after a server restart.
harnessTest(
  "repopulates context usage on resume after a session file replay",
  {
    except: ["codex", "agy", "copilot", "opencode"],
    because:
      "Codex and Antigravity wait for their next push, and Copilot returns null context info after resume until the next turn, while OpenCode reports no limit after a server restart",
  },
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

// Claude supplies the live measurement for this shared history replay path.
harnessTest(
  "replays live context usage to a second client",
  {
    only: ["claude"],
    because: "Claude is representative of the shared live history replay path",
  },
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
