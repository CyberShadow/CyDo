import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import { historyBoundaryOf } from "../../web/src/historyBoundary";
import { serverEndpoints } from "../../web/src/serverEndpoints";
import type { TaskState } from "../../web/src/types";
import type { TestBackend } from "../lib/backend";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";
import { taskFrames } from "./history-actions";

async function rawIsEphemeral(baseURL: string, tid: number, seq: number) {
  const url = new URL(serverEndpoints.rawSource, baseURL);
  url.search = new URLSearchParams({
    tid: String(tid),
    seq: String(seq),
  }).toString();
  const response = await fetch(url);
  assert.ok(
    response.ok,
    `raw source for event ${seq}: HTTP ${response.status}`,
  );
  const raw: unknown = await response.json();
  assert.ok(
    raw &&
      typeof raw === "object" &&
      "id" in raw &&
      typeof raw.id === "string" &&
      "type" in raw &&
      typeof raw.type === "string",
    `event ${seq} must have a Copilot SDK envelope`,
  );
  if (!("ephemeral" in raw)) return false;
  assert.equal(typeof raw.ephemeral, "boolean");
  return raw.ephemeral === true;
}

async function captureRows(
  client: HarnessClient,
  backend: TestBackend,
  tid: number,
  cursor: number,
) {
  await client.waitForHistory();
  const task = client.tasks.get(tid)!;
  // Deltas contribute to blocks without being recorded in the row's seq list.
  // Use wire sequences for their raw sources and the start sequence to
  // distinguish separate blocks that reuse the same SDK item ID.
  const itemOrigins = new Map<string, number>();
  const itemSources = new Map<number, Set<number>>();
  const stops = new Set<number>();
  for (const frame of taskFrames(client, tid, cursor)) {
    if ("type" in frame) continue;
    if (frame.event.type === "turn/stop" && frame.seq !== undefined)
      stops.add(frame.seq);
    if (!("item_id" in frame.event) || typeof frame.event.item_id !== "string")
      continue;
    const { item_id: id } = frame.event;
    assert.ok(frame.seq !== undefined, `missing source sequence for ${id}`);
    if (frame.event.type === "item/started") {
      itemOrigins.set(id, frame.seq);
      itemSources.set(frame.seq, new Set());
    }
    const origin = itemOrigins.get(id);
    assert.ok(origin !== undefined, `missing item start for ${id}`);
    itemSources.get(origin)!.add(frame.seq);
  }

  const rows = task.messages.filter(
    (row) =>
      row.type === "user" ||
      row.type === "assistant" ||
      row.type === "diagnostic" ||
      row.type === "result",
  );
  return Promise.all(
    rows.map(async (row) => {
      const blocks = await Promise.all(
        (row.blockIds ?? []).map(async (key) => {
          const block = task.blocks.get(key);
          assert.ok(block);
          if (block.type === "diagnostic") {
            const { type, text, severity, subject, hookOutput } = block;
            return {
              type,
              text,
              severity,
              subject,
              hookOutput,
              transient: false,
            };
          }
          assert.ok(block.originSeq !== undefined);
          const seqs = itemSources.get(block.originSeq);
          assert.ok(
            seqs?.size,
            `missing raw contributions for ${block.itemId}`,
          );
          const provenance = await Promise.all(
            [...seqs].map((seq) => rawIsEphemeral(backend.baseURL, tid, seq)),
          );
          return {
            id: block.itemId,
            type: block.type,
            text: block.text,
            transient: provenance.every(Boolean),
          };
        }),
      );
      const rowSeqs = Array.isArray(row.seq) ? row.seq : [row.seq];
      return {
        type: row.type,
        uuid: row.uuid,
        boundary: historyBoundaryOf(row, task.replacementEvents),
        stopped: rowSeqs.some((seq) => seq !== undefined && stops.has(seq)),
        blocks,
      };
    }),
  );
}

type Row = Awaited<ReturnType<typeof captureRows>>[number];

function runAnchors(rows: Row[]) {
  const anchors: { user?: string; agentTurn?: string }[] = [];
  let run: (typeof anchors)[number] | undefined;
  for (const row of rows) {
    if (row.type === "user") {
      // The session-start prompt opens a run even when framing hides its anchor.
      if (row.boundary) assert.equal(row.boundary.kind, "user");
      run = { user: row.boundary?.anchor };
      anchors.push(run);
    } else if (row.type === "result") {
      run = undefined;
    } else if (row.boundary?.kind === "agent_turn") {
      assert.equal(row.type, "assistant");
      assert.ok(run, "agent-turn anchor must belong to an open run");
      assert.equal(run.agentTurn, undefined, "one agent-turn anchor per run");
      run.agentTurn = row.boundary.anchor;
    }
  }
  return anchors;
}

function hasText(task: TaskState, marker: string) {
  return [...task.blocks.values()].some(
    (block) => block.type === "text" && block.text.includes(marker),
  );
}

function assertAnchored(row: Row) {
  assert.ok(row.uuid);
  assert.equal(row.boundary?.kind, "agent_turn");
  assert.match(row.boundary.anchor, /^through:.+/);
}

async function reloadAndCompare(
  client: HarnessClient,
  backend: TestBackend,
  tid: number,
  live: Row[],
) {
  await endTask(client, tid);
  client.disconnect();
  await backend.restart();
  const cursor = client.frames.length;
  await client.reconnect();
  await client.reloadHistory(tid);
  const served = await captureRows(client, backend, tid, cursor);
  assert.ok(
    served.every((row) => row.blocks.every((block) => !block.transient)),
  );
  assert.deepEqual(runAnchors(served), runAnchors(live));
  return served;
}

// This fixture pins how Copilot groups text and tools into native sub-turns.
harnessTest(
  "mixed text and tool run anchors match cold history",
  {
    only: ["copilot"],
    because:
      "pins Copilot's shared live/persisted translation core against real CLI turn shapes",
  },
  async ({ client, backend, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "copilot text before tool 7dcc",
    );
    await client.waitForTurnIdle(tid, undefined, (task) =>
      hasText(task, "Done."),
    );

    await client.waitFor("agent-turn boundary replacement", () =>
      taskFrames(client, tid).some(
        (frame) =>
          "type" in frame &&
          frame.type === "task_history_boundary_replaced" &&
          (frame.event.type === "item/started" ||
            frame.event.type === "turn/stop") &&
          frame.event.history_boundary?.kind === "agent_turn",
      ),
    );
    const live = await captureRows(client, backend, tid, 0);
    assert.deepEqual(
      live.map((row) => row.type),
      ["user", "assistant", "assistant", "result"],
    );
    const first = live[1]!;
    const second = live[2]!;
    assert.deepEqual(
      first.blocks.map((block) => block.type),
      ["text", "tool_use"],
    );
    assert.equal(first.blocks[0]!.text, "pre-tool-visible-text");
    assert.deepEqual(
      second.blocks.map((block) => block.type),
      ["text"],
    );
    assert.equal(second.blocks[0]!.text, "Done.");
    assert.ok(first.uuid);
    assert.equal(first.boundary, undefined);
    assertAnchored(second);
    await reloadAndCompare(client, backend, tid, live);
  },
);

// This fixture holds a Copilot SSE stream after the CLI receives one text chunk.
harnessTest(
  "interrupted streamed text stays visible live without a history boundary",
  {
    only: ["copilot"],
    because:
      "pins Copilot's shared live/persisted translation core against real CLI turn shapes",
  },
  async ({ client, backend, agentType }) => {
    const before = "before-partial-831f";
    const partial = "partial-output-824a";
    const tid = await client.createTask(
      agentType,
      `Please reply with "${before}"`,
    );
    await client.waitForTurnIdle(tid, undefined, (task) =>
      hasText(task, before),
    );
    client.sendMessage(tid, "stall session verify-midstream-hold");
    await client.waitFor("streamed partial reply", () => {
      const task = client.tasks.get(tid)!;
      return task.isProcessing && hasText(task, partial);
    });
    client.interrupt(tid);
    await client.waitForTurnIdle(tid);

    const live = await captureRows(client, backend, tid, 0);
    assert.deepEqual(
      live.map((row) => row.type),
      ["user", "assistant", "result", "user", "assistant", "result"],
    );
    const first = live[1]!;
    assertAnchored(first);
    assert.equal(first.blocks[0]?.text, before);
    const interrupted = live[4]!;
    assert.equal(interrupted.stopped, true);
    assert.equal(interrupted.uuid, undefined);
    assert.equal(interrupted.boundary, undefined);
    assert.deepEqual(
      interrupted.blocks.map(({ type, text, transient }) => ({
        type,
        text,
        transient,
      })),
      [{ type: "text", text: partial, transient: true }],
    );

    const served = await reloadAndCompare(client, backend, tid, live);
    assert.deepEqual(
      served.map((row) => row.type),
      ["user", "assistant", "result", "user", "result"],
    );
    assert.equal(served[1]!.uuid, first.uuid);
    assert.deepEqual(served[1]!.boundary, first.boundary);
  },
);
