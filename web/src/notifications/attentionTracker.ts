import {
  PROTOCOL_FINGERPRINT,
  type AttentionEntry,
  type AttentionSnapshotMessage,
  type TaskAttentionMessage,
} from "../generated/protocol";
import {
  parseProject,
  parseString,
  parseTid,
  record,
  type NotificationTask,
  type RelayRequest,
} from "./relay";

const snapshotType: AttentionSnapshotMessage["type"] = "attention_snapshot";
const updateType: TaskAttentionMessage["type"] = "task_attention";

function parseEntry(value: unknown): AttentionEntry {
  const entry = record(value);
  return {
    tid: parseTid(entry.tid),
    title: parseString(entry.title),
    notificationBody: parseString(entry.notificationBody),
    project: parseProject(entry.project),
  };
}

function notificationTask(entry: AttentionEntry): NotificationTask {
  return {
    tid: entry.tid,
    title: entry.title || `Task ${entry.tid}`,
    body: entry.notificationBody || "Awaiting input",
    project: entry.project,
  };
}

export class AttentionTracker {
  private known = new Map<number, AttentionEntry>();
  private baselined = false;

  accept(value: unknown): RelayRequest[] | "stop" {
    const frame = record(value);
    switch (frame.type) {
      case snapshotType: {
        if (frame.protocol_fingerprint !== PROTOCOL_FINGERPRINT) return "stop";
        if (!Array.isArray(frame.tasks))
          throw new Error("Expected attention snapshot entries");
        const entries = frame.tasks.map(parseEntry);
        this.known = new Map(entries.map((entry) => [entry.tid, entry]));
        this.baselined = true;
        return [{ type: "reconcile", tids: [...this.known.keys()] }];
      }
      case updateType: {
        if (!this.baselined) return [];
        const entry = parseEntry(frame);
        const previous = this.known.get(entry.tid);
        if (frame.needsAttention === true) {
          this.known.set(entry.tid, entry);
          return previous
            ? []
            : [{ type: "show", task: notificationTask(entry) }];
        }
        if (frame.needsAttention !== false)
          throw new Error("Expected an attention flag");
        return this.known.delete(entry.tid)
          ? [{ type: "dismiss", tid: entry.tid }]
          : [];
      }
      default:
        throw new Error("Unknown attention frame type");
    }
  }
}
