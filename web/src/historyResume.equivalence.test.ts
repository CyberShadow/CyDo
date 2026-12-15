import { fieldsOfClass } from "./taskStateFields";
import { isDeepStrictEqual } from "node:util";
import { describe, expect, it } from "vitest";
import type { HistoryReferences } from "./frameDispatch";
import {
  placeOptimisticAfterHistory,
  isOutboxOwnedUserInput,
  seedRetainedTask,
  stashOf,
} from "./historyReplayReset";
import type { HistoryOperation } from "./historyWindowTestHelpers";
import type { AgnosticEvent, SystemInitMessage } from "./protocol";
import { taskListEntry } from "./testFixtures/controlMessages";
import {
  applyTaskControl,
  assertHistorySync,
  enqueueHistoryRequest,
  reduceTaskEventIn,
  reduceUnconfirmedUserMessageIn,
  taskStateFromEntry,
} from "./taskFrames";
import { replayInitialState, replayStream } from "./testing/replayStreams";
import users from "./testing/user-reference-streams.json";
import windows from "./testing/window-reference-streams.json";
import type { TaskState } from "./types";
import { WriteBatch } from "./writeBatch";

type EventRow = Extract<HistoryOperation, { kind: "event" }> & {
  cursor?: number;
};

type Row = EventRow | Extract<HistoryOperation, { kind: "unconfirmed" }>;

function eventRow(
  seq: number,
  event: AgnosticEvent,
  refs?: HistoryReferences,
): EventRow {
  return { kind: "event", seq, ts: seq, event, refs };
}

interface FixtureRow {
  seq: number;
  event?: object;
  base?: number | null;
  anchor_base?: number | null;
  launcher_base?: number | null;
  row_base?: number | null;
  echo_pending?: boolean;
  confirmed_bases?: readonly number[];
  unconfirmedUserEvent?: object;
  browser_nonce?: string;
  native_uuid?: string;
  correlation_id?: string;
  agent_acked?: boolean;
}

function recordedRows(frames: FixtureRow[]): Row[] {
  return frames.map((frame) => {
    if (frame.unconfirmedUserEvent) {
      return {
        kind: "unconfirmed",
        seq: frame.seq,
        event: frame.unconfirmedUserEvent as AgnosticEvent,
        browserNonce: frame.browser_nonce,
        nativeUuid: frame.native_uuid,
        correlationId: frame.correlation_id,
        agentAcked: frame.agent_acked,
        base: frame.base,
      };
    }
    return eventRow(frame.seq, frame.event as AgnosticEvent, {
      base: frame.base,
      anchorBase: frame.anchor_base,
      launcherBase: frame.launcher_base,
      rowBase: frame.row_base,
      echoPending: frame.echo_pending ? true : undefined,
      confirmedBases: frame.confirmed_bases,
    });
  });
}

function generatedRows(driver: "claude" | "codex", seed: number): Row[] {
  const rows: Row[] = [];
  for (const op of replayStream(driver, seed, { firstSeq: 0 })) {
    // The rejection is an unsequenced control. The ordinary boundary
    // sidecars duplicate the boundary already included in the event.
    if (op.kind !== "event") continue;
    rows.push(op);
    if (op.event.type === "turn/result" && op.event.is_error) break;
  }
  return rows;
}

function checked(task: TaskState): TaskState {
  assertHistorySync(task);
  return task;
}

function applyRows(task: TaskState, rows: Row[]): TaskState {
  const batch = new WriteBatch();
  for (const row of rows) {
    task = checked(
      row.kind === "event"
        ? reduceTaskEventIn(
            batch,
            task,
            row.event,
            row.seq,
            row.ts,
            row.refs,
            row.cursor,
          )
        : reduceUnconfirmedUserMessageIn(
            batch,
            task,
            row.event,
            row.browserNonce,
            row.nativeUuid,
            row.agentAcked,
            row.seq,
            row.correlationId,
            row.base,
          ),
    );
  }
  batch.close();
  return task;
}

const tid = 1;
const lineage = { epoch: "0123456789abcdef0123456789abcdef", generation: 1 };
const snapshot = {
  type: "task_state",
  tid,
  session_status: null,
  session_status_ts: null,
  suggestion_trace_id: null,
  permission_mode: null,
  turn_working_ts: null,
  ask_user_question: null,
  permission_prompt: null,
  agent_dialog: null,
  history_operations: null,
} as const;
const end = { type: "task_history_end", tid } as const;

function bundle(
  task: TaskState,
  rows: Row[],
  length: number,
  windowStart = 0,
): TaskState {
  const started = checked(
    applyTaskControl(enqueueHistoryRequest(task, "replace"), {
      type: "task_history_start",
      outline: [],
      tid,
      ...lineage,
      total: rows.length,
      history_length: length,
      window_start: windowStart,
      user_before_window: windowStart > 0,
    }),
  );
  return checked(
    applyTaskControl(
      checked(applyTaskControl(applyRows(started, rows), snapshot)),
      end,
    ),
  );
}

const encoder = new TextEncoder();

function splitRows(row: Row): Row[] {
  if (row.kind !== "event" || row.event.type !== "item/delta") return [row];
  const points = Array.from(row.event.content);
  const event = row.event;
  const step = Math.max(1, Math.ceil(points.length / 3));
  const chunks: EventRow[] = [];
  for (let offset = 0; offset < points.length; offset += step) {
    const limit = offset + step;
    chunks.push({
      ...row,
      event: { ...event, content: points.slice(offset, limit).join("") },
      cursor: encoder.encode(points.slice(0, limit).join("")).length,
    });
  }
  return chunks.length ? chunks : [{ ...row, cursor: 0 }];
}

function mergeChunks(chunks: Row[]): Row {
  if (chunks.length === 1) return chunks[0]!;
  const last = chunks.at(-1)! as EventRow;
  const event = last.event as Extract<AgnosticEvent, { type: "item/delta" }>;
  return {
    ...last,
    event: {
      ...event,
      content: chunks
        .map((chunk) => {
          const { event } = chunk;
          if (event.type !== "item/delta") throw new Error(event.type);
          return event.content;
        })
        .join(""),
    },
  };
}

function* cuts(chunks: Row[][], merged: Row[]) {
  const length = merged.at(-1)!.seq + 1;
  for (let index = 0; index <= merged.length; index++) {
    const row = merged[index];
    yield {
      label: String(row?.seq ?? length),
      length: row?.seq ?? length,
      prefix: merged.slice(0, index),
      live: chunks.slice(index).flat(),
      resume: merged.slice(index),
      partial: false,
    };
    if (!row) continue;
    const group = chunks[index]!;
    for (let split = 1; split < group.length; split++) {
      const prefix = mergeChunks(group.slice(0, split)) as EventRow;
      yield {
        label: `${row.seq}+${prefix.cursor} bytes`,
        length: row.seq + 1,
        prefix: [...merged.slice(0, index), prefix],
        live: [...group.slice(split), ...chunks.slice(index + 1).flat()],
        resume: [mergeChunks(group.slice(split)), ...merged.slice(index + 1)],
        partial: true,
      };
    }
  }
}

const projectionFields = fieldsOfClass("history", "snapshot");
const historyFields = fieldsOfClass("history", "window");
const snapshotFields = fieldsOfClass("snapshot");

function select(task: TaskState, fields: readonly (keyof TaskState)[]) {
  return Object.fromEntries(fields.map((field) => [field, task[field]]));
}

function transcriptState(task: TaskState) {
  const ids = new Map(
    task.messages.map(({ id }, index) => [id, `row-${index}`]),
  );
  const keys = new Map(
    task.messages.flatMap((row) =>
      (row.blockIds ?? []).map(
        (key) =>
          [key, `${ids.get(row.id)}${key.slice(row.id.length)}`] as const,
      ),
    ),
  );
  return {
    ...select(task, projectionFields),
    messages: task.messages.map((row) => ({
      ...row,
      id: ids.get(row.id),
      blockIds: row.blockIds?.map((key) => keys.get(key) ?? key),
    })),
    blocks: new Map(
      [...task.blocks].map(([key, value]) => [keys.get(key) ?? key, value]),
    ),
    trackedFiles: new Map(
      [...task.trackedFiles].map(([path, file]) => [
        path,
        {
          ...file,
          edits: file.edits.map((edit) => ({
            ...edit,
            messageId: ids.get(edit.messageId) ?? edit.messageId,
          })),
        },
      ]),
    ),
    itemIdMap: new Map(
      [...task.itemIdMap].map(([id, key]) => [id, keys.get(key) ?? key]),
    ),
    itemEnrichments: new Map(
      [...task.itemEnrichments].map(([key, value]) => [
        keys.get(key) ?? key,
        value,
      ]),
    ),
    lastStderrRowId:
      task.lastStderrRowId &&
      (ids.get(task.lastStderrRowId) ?? task.lastStderrRowId),
  };
}

function* diff(a: unknown, b: unknown, path = ""): Generator<string> {
  if (Object.is(a, b)) return;
  if (a instanceof Map && b instanceof Map) {
    for (const key of new Set([...a.keys(), ...b.keys()])) {
      const member = `${path}{${key}}`;
      if (a.has(key) !== b.has(key)) yield member;
      else yield* diff(a.get(key), b.get(key), member);
    }
    return;
  }
  if (
    a &&
    b &&
    typeof a === "object" &&
    typeof b === "object" &&
    !(a instanceof Set) &&
    !(b instanceof Set) &&
    ((Array.isArray(a) && Array.isArray(b)) ||
      (Object.getPrototypeOf(a) === Object.prototype &&
        Object.getPrototypeOf(b) === Object.prototype))
  ) {
    const left = a as Record<string, unknown>;
    const right = b as Record<string, unknown>;
    for (const key of new Set([...Object.keys(left), ...Object.keys(right)])) {
      const member = path ? `${path}.${key}` : key;
      yield* diff(left[key], right[key], member);
    }
    return;
  }
  if (!isDeepStrictEqual(a, b)) yield path;
}

// The rejected merge has no successful replay to compare.
const fixtures = [...windows, ...users].filter(
  ({ name }) => name !== "Merge with no confirmed echo",
);

interface Stream {
  name: string;
  driver: string;
  rows: Row[];
  local?: TaskState;
}

const generated = (["claude", "codex"] as const).flatMap((driver) =>
  Array.from({ length: 8 }, (_, index) => index + 1).flatMap(
    (seed): Stream[] => {
      const rows = generatedRows(driver, seed);
      return [
        { name: `${driver} seed ${seed}`, driver, rows },
        {
          name: `${driver} seed ${seed} with locals`,
          driver,
          rows,
          local: replayInitialState(driver),
        },
      ];
    },
  ),
);

const targeted: Stream = {
  name: "pending receipt, echo, then assistant",
  driver: "claude",
  rows: [
    ...recordedRows(users[0]!.frames.slice(0, 2)),
    eventRow(
      3,
      {
        type: "item/started",
        item_type: "text",
        item_id: "answer",
        text: "Bonjour",
      },
      { rowBase: 3, confirmedBases: [2] },
    ),
    eventRow(
      4,
      {
        type: "item/delta",
        item_id: "answer",
        delta_type: "text_delta",
        content: " é😀!",
      },
      { base: 3 },
    ),
  ],
};

describe("resume equivalence", () => {
  it("compares all cuts and reports divergent paths", () => {
    const differences = new Map<string, { count: number; sample: string }>();
    let cases = 0;
    let partial = 0;
    let freshCases = 0;
    const streams: Stream[] = [
      ...generated,
      ...fixtures.map(({ name, driver, frames }) => ({
        name,
        driver,
        rows: recordedRows(frames),
      })),
      targeted,
    ];

    for (const { name, driver, rows, local } of streams) {
      const entry = taskListEntry({
        tid,
        driver,
        runtime_driver: driver,
        status: "alive",
        canKill: true,
        alive: true,
        isProcessing: false,
        resumable: false,
        browse_only: false,
        agent_bound: true,
        child_count: 0,
      });
      const catalog = taskStateFromEntry(entry, undefined, "catalog-task");
      const initial = local
        ? {
            ...catalog,
            messages: local.messages,
            optimisticNonces: local.optimisticNonces,
            msgIdCounter: local.msgIdCounter,
          }
        : catalog;
      const chunks = rows.map(splitRows);
      const merged = chunks.map(mergeChunks);
      const length = merged.at(-1)!.seq + 1;
      const fresh = local
        ? undefined
        : transcriptState(
            bundle(
              taskStateFromEntry(entry, undefined, "fresh-task"),
              merged,
              length,
            ),
          );

      for (const cut of cuts(chunks, merged)) {
        cases++;
        if (cut.partial) partial++;
        const prefix = bundle(initial, cut.prefix, cut.length);
        const live = checked(
          taskStateFromEntry(
            entry,
            checked(applyTaskControl(applyRows(prefix, cut.live), snapshot)),
            prefix.uuid,
          ),
        );
        const stash = stashOf(prefix)!;
        const seeded = taskStateFromEntry(entry, undefined, stash.carried.uuid);
        const waiting = checked(seedRetainedTask(seeded, stash));
        const empty = { ...seeded, messages: [] };
        const resumed = checked(
          applyTaskControl(checked(enqueueHistoryRequest(waiting, "resume")), {
            type: "task_history_resume",
            outline: [],
            tid,
            ...lineage,
            from_length: stash.history.historyCheckpoint.length,
            history_length: length,
          }),
        );
        const actual = checked(
          applyTaskControl(
            checked(applyTaskControl(applyRows(resumed, cut.resume), snapshot)),
            end,
          ),
        );
        // Live frames update the checkpoint while historyLength describes
        // the latest bundle. Check each value before comparing the states.
        if (
          actual.historyLength !== length ||
          live.historyLength !== cut.length
        )
          throw new Error(
            `Wrong bundle history length at ${name} cut ${cut.label}`,
          );
        // The continuous socket still owns its unanswered local rows.
        const comparableLive = {
          ...live,
          messages: live.messages.filter((row) => !isOutboxOwnedUserInput(row)),
          optimisticNonces: undefined,
          historyLength: length,
        };
        const comparisons: [string, unknown, unknown][] = [
          ["A/C", actual, comparableLive],
          [
            "awaiting history",
            select(waiting, historyFields),
            select(empty, historyFields),
          ],
          [
            "grafted snapshot",
            select(resumed, snapshotFields),
            select(seeded, snapshotFields),
          ],
        ];

        if (fresh) {
          freshCases++;
          comparisons.push(["A/B", transcriptState(actual), fresh]);
        }
        for (const [comparison, left, right] of comparisons) {
          for (const path of diff(left, right)) {
            const key = `${comparison} ${path}`;
            const previous = differences.get(key);
            if (previous) previous.count++;
            else
              differences.set(key, {
                count: 1,
                sample: `${name} cut ${cut.label}`,
              });
          }
        }
      }
    }

    expect(streams).toHaveLength(47);
    expect(cases).toBe(4110);
    expect(partial).toBe(449);
    expect(freshCases).toBe(2094);
    expect([...differences]).toEqual([]);
  });
});

describe("windowed resume equivalence", () => {
  it.each(windows)(
    "compares every retained cut of $name",
    ({ frames, cuts: windowsAt }) => {
      const initial = () =>
        taskStateFromEntry(
          taskListEntry({
            tid,
            alive: true,
            resumable: false,
            isProcessing: false,
            browse_only: false,
            agent_bound: true,
            child_count: 0,
          }),
          undefined,
          "windowed-task",
        );
      const rows = recordedRows(frames);
      for (const windowStart of windowsAt.filter((start) => start > 0)) {
        const visibleRows = rows.filter(({ seq }) => seq >= windowStart);
        const omittedRows = rows.filter(({ seq }) => seq < windowStart);
        expect(omittedRows.length).toBeGreaterThan(0);
        const chunks = visibleRows.map(splitRows);
        const merged = chunks.map(mergeChunks);
        const length = merged.at(-1)!.seq + 1;
        const fresh = bundle(initial(), merged, length, windowStart);
        for (const cut of cuts(chunks, merged)) {
          const prefix = bundle(initial(), cut.prefix, cut.length, windowStart);
          const observed = applyRows(prefix, omittedRows);
          expect(observed).toEqual(prefix);
          const continuous = checked(
            applyTaskControl(applyRows(observed, cut.live), snapshot),
          );
          const candidate = stashOf(observed)!;
          const seeded = checked(seedRetainedTask(initial(), candidate));
          const header = checked(
            applyTaskControl(enqueueHistoryRequest(seeded, "resume"), {
              type: "task_history_resume",
              outline: [],
              tid,
              ...lineage,
              from_length: candidate.history.historyCheckpoint.length,
              history_length: length,
            }),
          );
          const resumed = checked(
            applyTaskControl(
              checked(
                applyTaskControl(applyRows(header, cut.resume), snapshot),
              ),
              end,
            ),
          );
          expect(applyRows(resumed, omittedRows)).toEqual(resumed);
          expect([
            ...diff(resumed, {
              ...placeOptimisticAfterHistory(continuous),
              historyLength: length,
            }),
          ]).toEqual([]);
          expect(transcriptState(resumed)).toEqual(transcriptState(fresh));
        }
      }
    },
  );
});

it.each([
  {
    name: "orphaned catalog",
    catalog: {},
    stored: { agent: "claude", agent_name: "former-agent" },
  },
  {
    name: "catalog name fallback",
    catalog: { agent_name: "current-agent" },
    stored: { agent: "claude" },
  },
  {
    name: "catalog driver fallback",
    catalog: { runtime_driver: "claude" },
    stored: { agent_name: "former-agent" },
  },
])("matches the fresh replay identity with $name", ({ catalog, stored }) => {
  const identitylessInit: SystemInitMessage = {
    type: "session/init",
    model: "claude-sonnet",
    agent_version: "1.0.0",
    session_id: "orphaned-task",
    cwd: "/tmp/project",
    tools: [],
    permission_mode: "default",
  };
  const entry = taskListEntry({
    tid,
    alive: false,
    isProcessing: false,
    resumable: true,
    browse_only: false,
    agent_bound: false,
    child_count: 0,
    ...catalog,
  });
  const seeded = taskStateFromEntry(entry, undefined, "orphan-task");
  const rows = [
    eventRow(0, { ...identitylessInit, ...stored }),
    eventRow(1, identitylessInit),
  ];
  const identity = ({ driver, agentName }: TaskState) => ({
    driver,
    agentName,
  });
  const expected = {
    driver: stored.agent ?? catalog.runtime_driver,
    agentName: stored.agent_name ?? catalog.agent_name,
  };
  const fresh = bundle(seeded, rows, rows.length);
  expect(identity(fresh)).toEqual(expected);
  for (let cut = 0; cut <= rows.length; cut++) {
    const prefix = bundle(seeded, rows.slice(0, cut), cut);
    const continuous = applyRows(prefix, rows.slice(cut));
    const awaiting = seedRetainedTask(seeded, stashOf(prefix)!);
    expect(identity(awaiting)).toEqual(identity(seeded));
    const resumed = applyTaskControl(
      enqueueHistoryRequest(awaiting, "resume"),
      {
        type: "task_history_resume",
        outline: [],
        tid,
        ...lineage,
        from_length: cut,
        history_length: rows.length,
      },
    );
    const settled = applyTaskControl(applyRows(resumed, rows.slice(cut)), end);
    expect(identity(settled)).toEqual(identity(continuous));
    expect(identity(settled)).toEqual(identity(fresh));
    expect(settled.sessionInfo).toEqual(fresh.sessionInfo);
  }
});
