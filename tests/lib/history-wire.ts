import assert from "node:assert/strict";
import type { AgnosticEvent } from "../../web/src/protocol";

type WireFrame = {
  tid?: number;
  type?: string;
  seq?: number;
  base?: number | null;
  event?: AgnosticEvent;
};

type PatchFrame = {
  tid: number;
  seq: number;
  base: number;
  event: Extract<AgnosticEvent, { type: "cydo/boundary_patch" }>;
};

export function liveBoundaryPatches(frames: readonly unknown[]) {
  const replays = new Set<number>();
  const targets = new Map<number, Map<number, WireFrame>>();
  const patches: { patch: PatchFrame; target: WireFrame | undefined }[] = [];
  for (const raw of frames) {
    const frame = raw as WireFrame | null;
    if (frame?.tid === undefined) continue;
    const { tid, seq, event } = frame;
    if (frame.type === "task_history_start") {
      replays.add(tid);
      targets.set(tid, new Map());
    } else if (frame.type === "task_history_end") {
      replays.delete(tid);
    } else if (frame.type === undefined && seq !== undefined && event) {
      if (event.type === "cydo/boundary_patch") {
        if (!replays.has(tid)) {
          assert.ok(typeof frame.base === "number" && frame.base < seq);
          patches.push({
            patch: { tid, seq, base: frame.base, event },
            target: targets.get(tid)?.get(frame.base),
          });
        }
      } else {
        targets.get(tid)?.set(seq, frame);
      }
    }
  }
  return patches;
}
