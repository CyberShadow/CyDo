/** @vitest-environment jsdom */

import { h } from "preact";
import { describe, expect, it } from "vitest";
import type { AgnosticEvent, AgentContextEvent } from "./protocol";
import { reduceMessage } from "./sessionReducer";
import { ownedRoots } from "./test-support/preactAct";
import {
  measureBatchCopies,
  receiptAndCancellation,
} from "./test-support/receiptCopyWorkload";
import { applyTaskControl } from "./taskFrames";
import { makeTaskState } from "./types";
import {
  parseExportDataText,
  useExportedTaskManager,
} from "./useExportedTaskManager";

describe("parseExportDataText", () => {
  it("returns a visible error when export payload is missing", () => {
    const parsed = parseExportDataText(null);
    expect(parsed.data).toBeNull();
    expect(parsed.error).toBe("Missing embedded export data.");
  });

  it("returns a visible error when export payload is invalid JSON", () => {
    const parsed = parseExportDataText("{bad json");
    expect(parsed.data).toBeNull();
    expect(parsed.error).toBe("Failed to parse embedded export data.");
  });

  it("accepts export payloads with tasks array", () => {
    const parsed = parseExportDataText('{"tasks":[{"tid":1}]}');
    expect(parsed.error).toBeNull();
    expect(parsed.data?.tasks).toHaveLength(1);
  });
});

describe("useExportedTaskManager", () => {
  const roots = ownedRoots();

  it("reconstructs the same task state as reducing each exported event in order", () => {
    const tid = 42;
    const record = {
      type: "agent/context",
      uuid: "setup",
      category: "hook_additional_context",
      kind: "model_context",
      model_text: ["Hook output"],
      owner: { kind: "message", id: "user" },
      setup_anchor: "boundary",
    } satisfies AgentContextEvent;
    const events: AgnosticEvent[] = [
      {
        type: "item/started",
        item_type: "user_message",
        item_id: "user",
        uuid: "user",
        content: [{ type: "text", text: "Hello" }],
      },
      {
        type: "item/started",
        item_type: "text",
        item_id: "reply",
        text: "Hi",
      },
      {
        type: "item/delta",
        item_id: "reply",
        delta_type: "text_delta",
        content: " there",
      },
      { type: "turn/stop" },
      { type: "session/compacted", uuid: "boundary" },
      record,
    ];
    const frames = events.map((event, index) => ({
      tid,
      seq: index + 100,
      ts: 1_700_000_000_000 + index,
      event,
      base:
        index === 0 ? null : index === 2 ? 101 : index === 5 ? 100 : undefined,
      anchor_base: index === 5 ? 104 : undefined,
      row_base: index === 1 || index === 3 ? 101 : undefined,
    }));
    const expected = frames.reduce(
      (state, { event, seq, base, anchor_base, row_base }) =>
        reduceMessage(state, event, seq, undefined, {
          base,
          anchorBase: anchor_base,
          rowBase: row_base,
        }),
      makeTaskState(
        tid,
        false,
        false,
        undefined,
        true,
        undefined,
        undefined,
        undefined,
        undefined,
        "completed",
      ),
    );

    const data = document.createElement("script");
    data.id = "cydo-export-data";
    data.type = "application/json";
    data.textContent = JSON.stringify({
      tasks: [{ tid }],
      events: {
        [tid]: frames,
      },
    });
    document.body.appendChild(data);
    let manager: ReturnType<typeof useExportedTaskManager> | undefined;
    function Probe() {
      manager = useExportedTaskManager();
      return null;
    }
    try {
      roots.render(h(Probe, {}), roots.create());
      const actual = manager?.getByTid(tid);
      expect(actual?.messages[0]).toMatchObject({
        rawSource: [events[0], record],
        seq: [100, 105],
      });
      expect(actual?.messages.at(-1)).toMatchObject({
        type: "compact_boundary",
        setupContext: [record],
      });
      // Each reconstruction generates a fresh task UUID.
      expect(actual).toEqual({
        ...expected,
        uuid: actual?.uuid,
      });
    } finally {
      data.remove();
    }
  });
  it("replays cancelled browser receipts in one bounded-copy export batch", () => {
    const tid = 42;
    const count = 1_000;
    const frames = Array.from({ length: count }, (_, index) =>
      receiptAndCancellation(tid, index),
    ).flat();
    const data = document.createElement("script");
    data.id = "cydo-export-data";
    data.type = "application/json";
    data.textContent = JSON.stringify({
      tasks: [{ tid }],
      events: { [tid]: frames },
    });
    document.body.appendChild(data);
    let manager: ReturnType<typeof useExportedTaskManager> | undefined;
    function Probe() {
      manager = useExportedTaskManager();
      return null;
    }
    try {
      const copies = measureBatchCopies(() => {
        roots.render(h(Probe, {}), roots.create());
      });
      expect(copies).toBeGreaterThan(0);
      expect(copies).toBeLessThan(100);
      const task = manager!.getByTid(tid)!;
      expect(task.messages).toEqual([]);
      expect(() =>
        applyTaskControl(task, {
          type: "cydo/submission_rejected",
          tid,
          correlation_id: receiptAndCancellation(tid, 0)[0].browser_nonce,
          kind: "session_ended",
          reason: "Rejected",
        }),
      ).toThrow(/rejection matches stored user row/);
    } finally {
      data.remove();
    }
  });
});
