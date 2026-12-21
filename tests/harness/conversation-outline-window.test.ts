import assert from "node:assert/strict";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  conversationOutline,
  wholeTaskOutline,
} from "../../web/src/conversationOutline";
import type { HarnessClient } from "../../web/src/headless/client";
import type { TaskState } from "../../web/src/types";
import type { AgentType } from "../lib/agent";
import { waitForSettledTurnHistory } from "../lib/settled-history";
import { harnessTest } from "../lib/harness";
import { claudeHasEnqueued } from "../lib/history";
import { waitForUserHistoryAnchor } from "./history-actions";

function semanticOutline(task: TaskState) {
  return wholeTaskOutline(task.outlinePrefix, conversationOutline(task)).map(
    ({
      kind,
      origin,
      originKind,
      preview,
      cydoLabel,
      badge,
      questionCount,
      final,
    }) => ({
      kind,
      origin,
      originKind,
      preview,
      label: cydoLabel,
      badge,
      questionCount,
      final,
    }),
  );
}

async function expectWindowParity(
  client: HarnessClient,
  tid: number,
  agentType: AgentType,
) {
  await waitForSettledTurnHistory(client, tid, agentType);
  const full = await client.reloadHistory(tid);
  assert.equal(full.historyWindowStart, 0);
  assert.deepEqual(full.outlinePrefix, []);
  const expected = semanticOutline(full);
  assert.ok(expected.length > 0, "full replay has an outline");

  const starts = new Set<number>([0]);
  let sawPrefix = false;
  for (let maxEvents = 1; maxEvents <= full.historyLength; maxEvents++) {
    const window = await client.reloadHistory(tid, { maxEvents });
    assert.equal(window.historyLength, full.historyLength);
    if (starts.has(window.historyWindowStart)) continue;
    starts.add(window.historyWindowStart);
    sawPrefix ||= window.outlinePrefix.length > 0;
    assert.deepEqual(
      semanticOutline(window),
      expected,
      `maxEvents=${maxEvents}, window starts at ${window.historyWindowStart}`,
    );
  }
  assert.ok(
    sawPrefix,
    "at least one replay must have unloaded outline entries",
  );
  return expected;
}

function waitForText(client: HarnessClient, tid: number, reply: string) {
  return client.waitForTurnIdle(tid, (task) =>
    [...task.blocks.values()].some(
      (block) => block.type === "text" && block.text.trim() === reply,
    ),
  );
}

async function addTail(client: HarnessClient, tid: number) {
  client.sendMessage(tid, 'reply with "outline-tail"');
  await waitForText(client, tid, "outline-tail");
}

harnessTest(
  "windowed overview matches full replay across turns and tool calls",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'reply with "outline-opening" **word** [x](y)  a\nb',
    );
    await waitForText(client, tid, "outline-opening");
    client.sendMessage(tid, "text before tool");
    await waitForText(client, tid, "Done.");
    await addTail(client, tid);

    const full = await expectWindowParity(client, tid, agentType);
    assert.equal(
      full.find(({ kind }) => kind === "user")?.preview,
      'reply with "outline-opening" **word** [x](y) a b',
    );
    assert.deepEqual(
      full.filter(({ kind }) => kind === "agent").map(({ preview }) => preview),
      ["outline-opening", "pre-tool-visible-text", "Done.", "outline-tail"],
    );
  },
);

harnessTest(
  "windowed overview matches full replay with answered MCP questions",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call askuserquestion-multi Which regions?",
    );
    await client.waitFor(
      "pending AskUserQuestion",
      () => client.tasks.get(tid)?.pendingAskUser ?? undefined,
    );
    client.answerAskUserQuestion(
      tid,
      [{ selectedOptions: ["East, Central"] }],
      "Include remote offices",
    );
    await client.waitFor("AskUserQuestion result", () =>
      client
        .toolBlocks(tid, "cydo:AskUserQuestion")
        .find((block) => block.result),
    );
    await client.waitForTurnIdle(tid);
    await addTail(client, tid);

    const full = await expectWindowParity(client, tid, agentType);
    assert.ok(
      full.some(
        ({ originKind, preview, questionCount }) =>
          originKind === "question" &&
          preview === "Which regions?" &&
          questionCount === 1,
      ),
    );
    assert.ok(
      full.some(
        ({ originKind, preview }) =>
          originKind === "answer" &&
          preview === "East, Central · Include remote offices",
      ),
    );
  },
);

// Claude's blank entry point enables native sub-agent rows and sidechains.
harnessTest(
  "windowed overview matches full replay with a Claude sub-agent",
  {
    only: ["claude"],
    because: "Exercises Claude's native nested rows and sidechains.",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "spawn task run command echo outline-child",
      "blank",
    );
    await client.waitFor("nested sub-agent row", () =>
      client.tasks
        .get(tid)
        ?.messages.find((message) => message.parentToolUseId),
    );
    await client.waitForTurnIdle(tid);
    await addTail(client, tid);

    const full = await expectWindowParity(client, tid, agentType);
    assert.ok(full.some(({ preview }) => preview === "outline-tail"));
  },
);

// Claude can drain its native send queue as steering or as a new turn.
harnessTest(
  "windowed overview matches full replay with Claude queued and steering sends",
  {
    only: ["claude"],
    because: "Uses Claude's native queue and steering classifications.",
  },
  async ({ client, agentType, backend }) => {
    const release = join(backend.wsDir, "outline-queue.release");
    const textRelease = join(backend.wsDir, "joined-undo-reply.release");
    const hold = `run command while [ ! -f ${release} ]; do sleep 0.1; done`;
    const tid = await client.createTask(
      agentType,
      'reply with "outline-bootstrap"',
    );
    await waitForText(client, tid, "outline-bootstrap");

    try {
      const cursor = client.frames.length;
      client.sendMessage(tid, hold);
      await client.waitFor("held shell call", () =>
        client.frames
          .slice(cursor)
          .find(
            (frame) =>
              "event" in frame &&
              frame.tid === tid &&
              frame.event.type === "item/started" &&
              frame.event.item_type === "tool_use",
          ),
      );
      const steered = 'reply with "outline-steering"';
      client.sendMessage(tid, steered);
      await client.waitFor("native enqueue", () =>
        claudeHasEnqueued(tid, steered),
      );
      const window = await client.reloadHistory(tid, { maxEvents: 1 });
      assert.ok(
        window.historyWindowStart > 0,
        "steering starts with windowed history",
      );
      assert.ok(window.outlinePrefix.length > 0);
      assert.ok(
        semanticOutline(window).every(({ preview }) => preview !== steered),
      );

      const echoCursor = client.frames.length;
      writeFileSync(release, "");
      await client.waitFor("steering echo after the windowed replay", () =>
        client.frames
          .slice(echoCursor)
          .find(
            (frame) =>
              "event" in frame &&
              frame.tid === tid &&
              frame.event.type === "item/started" &&
              frame.event.item_type === "user_message" &&
              frame.event.content?.some(
                (block) => block.type === "text" && block.text === steered,
              ),
          ),
      );
      await waitForText(client, tid, "outline-steering");
      const live = client.tasks.get(tid)!;
      assert.equal(live.historyWindowStart, window.historyWindowStart);
      assert.equal(
        semanticOutline(live).filter(({ preview }) => preview === steered)
          .length,
        1,
      );
      const liveOutline = semanticOutline(live);
      assert.deepEqual(
        liveOutline,
        semanticOutline(await client.reloadHistory(tid)),
      );

      const gated = "Claude joined Undo fixture";
      const correlation = client.sendMessage(tid, gated);
      await waitForUserHistoryAnchor(client, tid, gated, {
        canonicalFor: correlation,
      });
      const queued = 'reply with "outline-queued"';
      client.sendMessage(tid, queued);
      await client.waitFor("native enqueue behind text reply", () =>
        claudeHasEnqueued(tid, queued),
      );
      writeFileSync(textRelease, "");
      await waitForText(client, tid, "outline-queued");
      await addTail(client, tid);

      const full = await expectWindowParity(client, tid, agentType);
      assert.equal(
        full.find(({ preview }) => preview === steered)?.badge?.label,
        "steering",
      );
      assert.ok(
        full.some(
          ({ preview, kind, badge }) =>
            preview === queued &&
            kind === "user" &&
            badge?.label !== "steering",
        ),
      );
    } finally {
      rmSync(release, { force: true });
      rmSync(textRelease, { force: true });
    }
  },
);
