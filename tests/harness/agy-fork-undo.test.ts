import assert from "node:assert/strict";
import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { historyBoundaryOf } from "../../web/src/historyBoundary";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { readBackendLog } from "../lib/backend";
import { blockedCommand } from "../lib/blocked-command";
import {
  originalGeminiPrompt,
  readGeminiRequests,
} from "../lib/gemini-capture";
import { harnessTest } from "../lib/harness";
import { endTask, sendFromComposer } from "../lib/session-lifecycle";
import {
  assertStaleUndoRefused,
  confirmConversationUndo,
  previewUndo,
  waitForUserHistoryAnchor,
} from "./history-actions";

const nativeHistory = {
  only: ["agy"] as ["agy"],
  because: "Exercises Antigravity's native history cuts and session rebinding.",
};
const first = 'reply with "Antigravity first reply"';
const second = 'reply with "Antigravity second reply"';
const stalledTail = "stall session during Antigravity undo";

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

async function undoPrompt(client: HarnessClient, tid: number, prompt: string) {
  const priorBackups = new Set(client.childTids(tid, "undo-backup"));
  const anchor = await waitForUserHistoryAnchor(client, tid, prompt);
  assert.equal(
    client.tasks.get(tid)!.historyOperations?.undo.user,
    "agy_native",
  );
  const preview = await previewUndo(client, tid, anchor);
  assert.equal(preview.kind, "history_entries");
  assert.equal(preview.canRevertFiles, false);
  await confirmConversationUndo(client, tid, preview);
  const backup = await client.waitForOne("new pre-undo backup", () =>
    client.childTids(tid, "undo-backup").filter((id) => !priorBackups.has(id)),
  );
  await client.reloadHistory(backup);
  return { backup, preview };
}

function waitForReady(client: HarnessClient, tid: number) {
  return client.waitFor(
    "Antigravity can accept a prompt",
    () => client.tasks.get(tid)?.inputState === "ready",
  );
}

for (const state of ["stopped", "live-idle", "live-busy"] as const) {
  // Antigravity only: the source takes the cut session and the backup keeps the original.
  harnessTest(
    `undoes an Antigravity prompt from ${state}`,
    nativeHistory,
    async ({ client, backend }) => {
      const { tid, prefix } = await twoTurns(client);
      const oldId = client.tasks.get(tid)!.sessionInfo?.sessionId;
      assert.ok(oldId);
      const title = "Antigravity undo source";
      assert.equal((await client.setTaskTitle(tid, title)).error, undefined);
      if (state === "stopped") {
        await endTask(client, tid);
        await client.reloadHistory(tid);
      }
      if (state === "live-busy") {
        const offset = readGeminiRequests().length;
        client.sendMessage(tid, stalledTail);
        await client.waitFor("Gemini holds the tail prompt", () =>
          readGeminiRequests()
            .slice(offset)
            .some(({ userText }) => userText === stalledTail),
        );
        await waitForUserHistoryAnchor(client, tid, stalledTail);
        assert.equal(client.tasks.get(tid)!.isProcessing, true);
      }
      const full = conversation(client, tid);
      const { backup, preview } = await undoPrompt(client, tid, second);
      assert.equal(preview.messagesRemoved, state === "live-busy" ? 3 : 2);
      assert.deepEqual(conversation(client, tid), prefix);
      assert.deepEqual(conversation(client, backup), full);
      const backupTitle = title + " (pre-undo)";
      assert.equal(client.tasks.get(backup)!.title, backupTitle);
      assert.deepEqual(
        client.tasks.get(tid)!.recoveredDrafts.map(({ text }) => text),
        [state === "live-busy" ? [second, stalledTail].join("\n\n") : second],
      );

      if (state === "stopped") {
        assert.equal(client.tasks.get(tid)!.inputState, "stopped");
        assert.equal(client.tasks.get(tid)!.alive, false);
        client.resumeTask(tid);
      }
      await waitForReady(client, tid);
      const newId = await client.waitFor(
        "rebound session starts",
        () => client.tasks.get(tid)!.sessionInfo?.sessionId,
      );
      assert.notEqual(newId, oldId);
      const next = 'reply with "Antigravity cut continuation"';
      client.sendMessage(tid, next);
      await waitForReply(client, tid, "Antigravity cut continuation");
      const continued = [
        ...prefix,
        ["user", next],
        ["assistant", "Antigravity cut continuation"],
      ];
      assert.deepEqual(conversation(client, tid), continued);

      if (state === "live-idle") {
        client.disconnect();
        await backend.restart();
        await client.reconnect();
        await client.waitForTaskList();
        await client.reloadHistory(tid);
        await client.reloadHistory(backup);
        assert.deepEqual(conversation(client, tid), continued);
        assert.deepEqual(conversation(client, backup), full);
      }
      const backupPrompt = 'reply with "Antigravity backup continuation"';
      await sendFromComposer(client, backup, backupPrompt);
      await waitForReply(client, backup, "Antigravity backup continuation");
      assert.equal(client.tasks.get(backup)!.sessionInfo?.sessionId, oldId);
      assert.deepEqual(conversation(client, backup), [
        ...full,
        ["user", backupPrompt],
        ["assistant", "Antigravity backup continuation"],
      ]);
      assert.equal(client.tasks.get(backup)!.title, backupTitle);
    },
  );
}

// Antigravity only: the first cut creates a new native session used for the second cut.
harnessTest(
  "undoes twice in the rebound Antigravity session",
  nativeHistory,
  async ({ client }) => {
    const { tid, prefix, full } = await twoTurns(client);
    const third = 'reply with "Antigravity third reply"';
    client.sendMessage(tid, third);
    await waitForReply(client, tid, "Antigravity third reply");
    const threeTurns = conversation(client, tid);
    const { backup: firstBackup } = await undoPrompt(client, tid, third);
    assert.deepEqual(conversation(client, tid), full);
    await waitForReady(client, tid);
    const { backup: secondBackup } = await undoPrompt(client, tid, second);
    assert.deepEqual(conversation(client, tid), prefix);
    assert.deepEqual(conversation(client, firstBackup), threeTurns);
    assert.deepEqual(conversation(client, secondBackup), full);
  },
);

// Antigravity only: a cancelled background command retains the cut before a correction.
harnessTest(
  "undoes a correction after cancelling an Antigravity tool",
  nativeHistory,
  async ({ client, backend }) => {
    const started = join(backend.wsDir, "agy-undo-command.started");
    const release = started + ".release";
    const prompt =
      `run command with timeout 500 touch '${started}' && ` +
      `until test -f '${release}'; do sleep 0.1; done`;
    try {
      const tid = await client.createTask("agy", prompt, "blank");
      await client.waitFor(
        "command backgrounds and Antigravity replies",
        () =>
          existsSync(started) &&
          conversation(client, tid).some(([, text]) => text === "Done."),
      );
      assert.equal(client.tasks.get(tid)!.isProcessing, true);
      client.interrupt(tid);
      await client.waitForTurnIdle(tid, (task) => task.inputState === "ready");
      client.sendMessage(tid, second);
      await waitForReply(client, tid, "Antigravity second reply");
      await endTask(client, tid);
      await client.reloadHistory(tid);
      const full = conversation(client, tid);
      const { backup } = await undoPrompt(client, tid, second);
      assert.deepEqual(conversation(client, tid), full.slice(0, -2));
      assert.deepEqual(conversation(client, backup), full);
      assert.ok(conversation(client, tid).some(([, text]) => text === "Done."));
      assert.equal(client.toolBlocks(tid, "agy/run_command").length, 1);
    } finally {
      writeFileSync(release, "");
    }
  },
);

// Antigravity only: a cut before the first native child launch leaves the child with the backup.
harnessTest(
  "undoes the first Antigravity subagent launch",
  nativeHistory,
  async ({ client }) => {
    const tid = await client.createTask("agy", first, "blank");
    await waitForReply(client, tid, "Antigravity first reply");
    const prefix = conversation(client, tid);
    const launch = 'spawn child reply with "Antigravity undo child reply"';
    client.sendMessage(tid, launch);
    const child = await client.waitForOne("native subagent", () =>
      client.childTids(tid, "native-subagent"),
    );
    await waitForReply(client, child, "Antigravity undo child reply");
    await waitForReply(client, tid, "spawn child done");

    client.sendMessage(tid, second);
    await waitForReply(client, tid, "Antigravity second reply");
    assert.equal(boundaries(client, tid, "agent_turn").length, 1);
    assert.equal(boundaries(client, tid, "user").length, 1);
    const later = userMessage(client, tid, second);
    assert.ok(later);
    assert.equal(
      historyBoundaryOf(later, client.tasks.get(tid)!.replacementEvents),
      undefined,
    );

    const full = conversation(client, tid);
    const { backup } = await undoPrompt(client, tid, launch);
    assert.deepEqual(conversation(client, tid), prefix);
    assert.deepEqual(conversation(client, backup), full);
    assert.equal((await client.reloadHistory(child)).resourceMissing, true);
    const backupChild = await client.waitForOne("backup native subagent", () =>
      client.childTids(backup, "native-subagent"),
    );
    assert.equal(
      (await client.reloadHistory(backupChild)).resourceMissing,
      false,
    );
    await waitForReply(client, backupChild, "Antigravity undo child reply");
  },
);

// Antigravity only: replies after a native child launch have no cut but still count.
harnessTest(
  "refuses an Antigravity undo preview after a later reply without a cut",
  nativeHistory,
  async ({ client, backend }) => {
    const tid = await client.createTask("agy", first, "blank");
    await waitForReply(client, tid, "Antigravity first reply");
    const launch = 'spawn child reply with "Antigravity scope child reply"';
    client.sendMessage(tid, launch);
    const child = await client.waitForOne("native subagent", () =>
      client.childTids(tid, "native-subagent"),
    );
    await waitForReply(client, child, "Antigravity scope child reply");
    await waitForReply(client, tid, "spawn child done");

    const gate = blockedCommand(backend.wsDir, "agy-undo-scope");
    try {
      client.sendMessage(tid, gate.prompt);
      await gate.waitForStart(client);
      const anchor = await waitForUserHistoryAnchor(client, tid, launch);
      const preview = await previewUndo(client, tid, anchor);
      assert.equal(preview.messagesRemoved, 3);
      gate.release();
      await waitForReply(client, tid, "Done.");
      const reply = client.tasks
        .get(tid)!
        .messages.filter((message) => message.type === "assistant")
        .pop();
      assert.ok(reply);
      assert.equal(
        historyBoundaryOf(reply, client.tasks.get(tid)!.replacementEvents),
        undefined,
      );
      assert.equal(client.tasks.get(tid)!.undoPending?.kind, "stale");
      await assertStaleUndoRefused(client, tid, preview);
      const refreshed = await previewUndo(client, tid, anchor);
      assert.equal(refreshed.messagesRemoved, 4);
      assert.notEqual(refreshed.scope, preview.scope);
    } finally {
      gate.release();
    }
  },
);
