import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import { historyBoundaryOf } from "../../web/src/historyBoundary";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { readBackendLog } from "../lib/backend";
import {
  originalGeminiPrompt,
  readGeminiRequests,
} from "../lib/gemini-capture";
import { harnessTest } from "../lib/harness";
import { endTask, sendFromComposer } from "../lib/session-lifecycle";

const nativeHistory = {
  only: ["agy"] as ["agy"],
  because: "Exercises Antigravity's native session/fork cuts.",
};
const first = 'reply with "Antigravity first reply"';
const second = 'reply with "Antigravity second reply"';

function conversation(client: HarnessClient, tid: number) {
  const task = client.tasks.get(tid)!;
  return task.messages.flatMap<[string, string]>((message) => {
    if (message.type === "user" && !message.isMeta && !message.isSynthetic) {
      return [["user", canonicalUserTextFromDisplayMessage(message)]];
    }
    if (message.type === "assistant") {
      const text = (message.blockIds ?? [])
        .flatMap((id) => {
          const block = task.blocks.get(id);
          return block?.type === "text" ? [block.text] : [];
        })
        .join("");
      if (text) return [["assistant", text.trim()]];
    }
    return [];
  });
}

function userMessage(client: HarnessClient, tid: number, prompt: string) {
  return client.tasks
    .get(tid)!
    .messages.find(
      (message) =>
        message.type === "user" &&
        !message.isSynthetic &&
        canonicalUserTextFromDisplayMessage(message).includes(prompt),
    );
}

function waitForReply(client: HarnessClient, tid: number, reply: string) {
  return client.waitForTurnIdle(tid, () =>
    conversation(client, tid).some(
      ([role, text]) => role === "assistant" && text === reply,
    ),
  );
}

function boundaries(
  client: HarnessClient,
  tid: number,
  kind: "user" | "agent_turn",
) {
  const task = client.tasks.get(tid)!;
  return [...task.replacementEvents.values()].flatMap((event) =>
    (event.type === "item/started" || event.type === "turn/stop") &&
    event.history_boundary?.kind === kind
      ? [event.history_boundary.anchor]
      : [],
  );
}

async function fork(
  client: HarnessClient,
  tid: number,
  kind: "user" | "agent_turn",
) {
  const anchor = await client.waitFor(
    `native fork at ${kind} on task ${tid}`,
    () =>
      client.tasks.get(tid)?.historyOperations?.fork[kind] === "agy_native"
        ? boundaries(client, tid, kind)[0]
        : undefined,
  );
  client.forkTask(tid, anchor);
  const child = await client.waitForOne("fork task", () =>
    client.childTids(tid, "fork"),
  );
  await client.reloadHistory(child);
  return child;
}

async function twoTurns(client: HarnessClient) {
  const tid = await client.createTask("agy", first, "blank");
  await waitForReply(client, tid, "Antigravity first reply");
  const prefix = conversation(client, tid);
  assert.ok(
    prefix.some(([role, text]) => role === "user" && text.includes(first)),
  );
  client.sendMessage(tid, second);
  await waitForReply(client, tid, "Antigravity second reply");
  return { tid, prefix, full: conversation(client, tid) };
}

const liveForkLog = "/tmp/agy-live-fork.log";

// Antigravity only: a separate worker forks before a prompt while the owner stays live.
harnessTest(
  "forks before a live prompt and continues both histories",
  {
    ...nativeHistory,
    backendLogPath: liveForkLog,
    cydoConfig: `default_agent: agy
log_level: trace
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`,
  },
  async ({ client }) => {
    const { tid, prefix, full } = await twoTurns(client);
    const { original } = originalGeminiPrompt(first);
    const sourceTitle = "Antigravity fork source";
    assert.equal(
      (await client.setTaskTitle(tid, sourceTitle)).error,
      undefined,
    );
    const sourceId = client.tasks.get(tid)!.sessionInfo?.sessionId;
    assert.ok(sourceId);
    const sourceSpawn = new RegExp(
      `agent process spawned: agy-${tid} pid \\d+`,
      "g",
    );
    const workers = readBackendLog(liveForkLog).match(sourceSpawn);
    assert.equal(workers?.length, 1);
    const child = await fork(client, tid, "user");
    assert.deepEqual(conversation(client, child), prefix);
    assert.equal(client.tasks.get(child)!.serverDraft, second);
    assert.deepEqual(conversation(client, tid), full);
    assert.equal(client.tasks.get(tid)!.inputState, "ready");

    const title = sourceTitle + " (fork)";
    assert.equal(client.tasks.get(child)!.title, title);
    const offset = readGeminiRequests().length;
    const childPrompt = 'reply with "Antigravity fork continuation"';
    const sourcePrompt = 'reply with "Antigravity source continuation"';
    await sendFromComposer(client, child, childPrompt);
    await waitForReply(client, child, "Antigravity fork continuation");
    client.sendMessage(tid, sourcePrompt);
    await waitForReply(client, tid, "Antigravity source continuation");

    const requests = readGeminiRequests().slice(offset);
    for (const [prompt, keepsSecond] of [
      [childPrompt, false],
      [sourcePrompt, true],
    ] as const) {
      const request = requests.find(
        ({ userText, declaredTools }) =>
          declaredTools.length > 0 && userText?.includes(prompt),
      );
      assert.ok(request, `missing continuation request for ${prompt}`);
      assert.ok(request.priorUserTextBlocks.includes(original));
      assert.equal(request.priorUserTextBlocks.includes(second), keepsSecond);
    }
    assert.equal(client.tasks.get(child)!.title, title);
    assert.equal(client.tasks.get(tid)!.sessionInfo?.sessionId, sourceId);
    const log = readBackendLog(liveForkLog);
    assert.deepEqual(log.match(sourceSpawn), workers);
    assert.ok(!log.includes(`agent process exited: agy-${tid} (`));
  },
);

// Antigravity only: native reply cuts work on persisted histories, including forks.
harnessTest(
  "forks a stopped reply and forks the resulting history",
  nativeHistory,
  async ({ client }) => {
    const { tid, prefix, full } = await twoTurns(client);
    await endTask(client, tid);
    await client.reloadHistory(tid);
    const child = await fork(client, tid, "agent_turn");
    assert.deepEqual(conversation(client, child), prefix);
    assert.equal(client.tasks.get(child)!.serverDraft ?? "", "");
    await sendFromComposer(client, child, second);
    await waitForReply(client, child, "Antigravity second reply");
    assert.deepEqual(conversation(client, child), full);
    await endTask(client, child);
    await client.reloadHistory(child);
    const grandchild = await fork(client, child, "agent_turn");
    assert.deepEqual(conversation(client, grandchild), prefix);
    assert.equal(client.tasks.get(tid)!.inputState, "stopped");
    assert.equal(client.tasks.get(child)!.inputState, "stopped");
    await client.reloadHistory(tid);
    assert.deepEqual(conversation(client, tid), full);
  },
);

// Antigravity only: a prompt needs assistant output from the immediately preceding turn.
harnessTest(
  "omits prompt cuts before any output and after a silent turn",
  nativeHistory,
  async ({ client }) => {
    const tid = await client.createTask("agy", first, "blank");
    await waitForReply(client, tid, "Antigravity first reply");
    assert.deepEqual(boundaries(client, tid, "user"), []);
    const firstUser = userMessage(client, tid, first);
    assert.ok(firstUser);
    assert.equal(
      historyBoundaryOf(firstUser, client.tasks.get(tid)!.replacementEvents),
      undefined,
    );

    const stall = "stall session for Antigravity silent turn";
    const offset = readGeminiRequests().length;
    client.sendMessage(tid, stall);
    await client.waitFor("Gemini holds the second turn before output", () =>
      readGeminiRequests()
        .slice(offset)
        .some(({ userText }) => userText === stall),
    );
    client.interrupt(tid);
    await client.waitForTurnIdle(tid, (task) => task.inputState === "ready");
    client.sendMessage(tid, second);
    await waitForReply(client, tid, "Antigravity second reply");

    const task = client.tasks.get(tid)!;
    const stalled = userMessage(client, tid, stall);
    const following = userMessage(client, tid, second);
    assert.ok(stalled && following);
    assert.equal(
      historyBoundaryOf(stalled, task.replacementEvents)?.kind,
      "user",
    );
    assert.equal(
      historyBoundaryOf(following, task.replacementEvents),
      undefined,
    );
    assert.equal(boundaries(client, tid, "agent_turn").length, 2);
  },
);
