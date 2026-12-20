import { HistoryChannel } from "../historyChannel";
import type { ControlMessage } from "../protocol";

export interface HistoryWindowOptions {
  maxEvents?: number;
  startBefore?: number;
}

export class HistoryRequests {
  private readonly channel = new HistoryChannel();
  private readonly wanted = new Set<number>();
  private readonly deleted = new Set<number>();
  private readonly captures = new Map<number, (error?: string) => void>();

  constructor(
    private readonly send: (
      tid: number,
      allowResume: boolean,
      options?: HistoryWindowOptions,
    ) => void,
  ) {}

  receive(msg: ControlMessage) {
    this.channel.receive(msg);
  }

  drops(msg: ControlMessage): boolean {
    return this.channel.drops(msg);
  }

  subscribe(tid: number) {
    this.wanted.add(tid);
    if (!this.channel.failedVisit(tid)) this.ensureHistory(tid, true);
  }

  subscribeExplicitly(tid: number) {
    this.channel.releaseVisit(tid);
    this.subscribe(tid);
  }

  detach(tid: number) {
    this.channel.detach(tid);
    this.wanted.delete(tid);
  }

  detached(tid: number) {
    return this.channel.detached(tid);
  }

  reloadSubscribed(tid: number) {
    // H1 permits a fresh full request on reload even with a reply outstanding.
    if (this.wanted.has(tid) && !this.channel.failedVisit(tid))
      this.sendRequest(tid, false);
  }

  tryExplicitReload(
    tid: number,
    capture: (error?: string) => void,
    options?: HistoryWindowOptions,
  ): boolean {
    if (this.channel.inFlight(tid)) return false;
    this.wanted.add(tid);
    this.sendRequest(tid, false, options);
    this.captures.set(tid, capture);
    return true;
  }

  settled(tid: number, error?: string) {
    if (this.channel.inFlight(tid)) return;
    const capture = this.captures.get(tid);
    this.captures.delete(tid);
    this.deleted.delete(tid);
    capture?.(error);
  }

  removeTask(tid: number) {
    this.wanted.delete(tid);
    if (this.channel.inFlight(tid)) this.deleted.add(tid);
  }

  isDeleted(tid: number) {
    return this.deleted.has(tid);
  }

  pendingTids() {
    return [...this.wanted, ...this.deleted].filter((tid) =>
      this.channel.inFlight(tid),
    );
  }

  expect(tid: number) {
    this.wanted.add(tid);
    this.channel.expect(tid, "", true);
  }

  private ensureHistory(tid: number, allowResume: boolean) {
    if (!this.channel.covers(tid, "")) this.sendRequest(tid, allowResume);
  }

  registerRequest(tid: number) {
    this.channel.sent(tid, "");
  }

  private sendRequest(
    tid: number,
    allowResume: boolean,
    options?: HistoryWindowOptions,
  ) {
    this.send(tid, allowResume, options);
    this.registerRequest(tid);
  }
}
