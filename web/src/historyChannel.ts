import { assertHistoryReplyPhase } from "./historyReplyPhase";
import type { ControlMessage } from "./protocol";
import { subscriberOnlyControl } from "./taskFrames";

interface HistoryRequest {
  workspace: string;
  failed: boolean;
}

interface HistoryChannelEntry {
  requests: HistoryRequest[];
  retainedVisit?: HistoryRequest;
  preReloadRequests: number;
  readonly outstanding: number;
  started: boolean;
  subscriptionScope?: string;
  subscriptionCovers: boolean;
  deleted: boolean;
  detached: boolean;
}

/** Socket facts, updated in wire order independently of projection reduction. */
export class HistoryChannel {
  private readonly entries = new Map<number, HistoryChannelEntry>();

  sent(tid: number, workspace: string) {
    this.expect(tid, workspace);
  }

  /** Returns whether the reply to this request is still to come. */
  expect(tid: number, workspace: string, retainForVisit = false) {
    const entry: HistoryChannelEntry = this.entries.get(tid) ?? {
      requests: [],
      preReloadRequests: 0,
      get outstanding() {
        return this.requests.length;
      },
      started: false,
      subscriptionCovers: false,
      deleted: false,
      detached: false,
    };
    const request = { workspace, failed: false };
    entry.requests.push(request);
    if (retainForVisit) entry.retainedVisit = request;
    this.entries.set(tid, entry);
    return () => entry.requests.includes(request);
  }

  failedVisit(tid: number): boolean {
    return this.entries.get(tid)?.retainedVisit?.failed ?? false;
  }

  releaseVisit(tid: number) {
    const entry = this.entries.get(tid);
    if (entry) delete entry.retainedVisit;
  }

  receive(msg: ControlMessage) {
    switch (msg.type) {
      case "task_history_start":
      case "task_history_resume":
        this.reply("start", msg.tid);
        break;
      case "task_history_end":
        this.reply("end", msg.tid);
        break;
      case "error":
        if (msg.operation === "request_history") this.reply("error", msg.tid);
        break;
      case "task_reload":
        this.invalidate(msg.tid, false);
        break;
      case "task_deleted":
        this.invalidate(msg.tid, true);
        break;
    }
  }

  drops(msg: ControlMessage): boolean {
    return (
      "tid" in msg &&
      msg.type in subscriberOnlyControl &&
      subscriberOnlyControl[msg.type as keyof typeof subscriberOnlyControl] &&
      this.detached(msg.tid)
    );
  }

  invalidate(tid: number, deleted: boolean) {
    const entry = this.entries.get(tid);
    if (!entry) return;
    entry.subscriptionScope = undefined;
    entry.subscriptionCovers = false;
    entry.preReloadRequests = entry.outstanding;
    if (deleted) {
      entry.deleted = true;
      if (!entry.outstanding) this.entries.delete(tid);
    }
  }

  reply(reply: "start" | "end" | "error", tid: number) {
    const entry = this.entries.get(tid);
    assertHistoryReplyPhase(reply, entry, tid);
    if (reply === "start") {
      entry.started = true;
      entry.detached = false;
    } else {
      const request = entry.requests.shift()!;
      request.failed = reply === "error";
      const preReload = entry.preReloadRequests > 0;
      if (preReload) entry.preReloadRequests--;
      entry.started = false;
      if (entry.deleted) {
        if (!entry.outstanding) this.entries.delete(tid);
      } else if (reply === "end") {
        entry.subscriptionScope = request.workspace;
        entry.subscriptionCovers = !preReload;
      }
    }
  }

  detach(tid: number) {
    const entry = this.entries.get(tid);
    if (!entry || entry.subscriptionScope === undefined || entry.outstanding)
      throw new Error(`Cannot detach history for task ${tid}`);
    entry.detached = true;
    entry.subscriptionScope = undefined;
    entry.subscriptionCovers = false;
  }

  detached(tid: number): boolean {
    return this.entries.get(tid)?.detached ?? false;
  }

  covers(tid: number, workspace: string): boolean {
    const entry = this.entries.get(tid);
    if (!entry) return false;
    // The last pending reply can replace the projection even if its write
    // predates the reload. Only newer writes can provide coverage.
    if (entry.outstanding)
      return (
        entry.outstanding > entry.preReloadRequests &&
        entry.requests.at(-1)!.workspace === workspace
      );
    return entry.subscriptionCovers && entry.subscriptionScope === workspace;
  }

  tids(): IterableIterator<number> {
    return this.entries.keys();
  }

  subscribed(tid: number): boolean {
    return this.workspace(tid) !== undefined;
  }

  inFlight(tid: number): number {
    return this.entries.get(tid)?.outstanding ?? 0;
  }

  workspace(tid: number): string | undefined {
    return this.entries.get(tid)?.subscriptionScope;
  }
}
