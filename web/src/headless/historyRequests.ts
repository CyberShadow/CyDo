import { assertHistoryReplyPhase } from "../historyReplyPhase";

export interface HistoryWindowOptions {
  maxEvents?: number;
  startBefore?: number;
}

interface HistoryRequest {
  outstanding: number;
  started: boolean;
  deleted?: true;
  // Replies are atomic replays on a FIFO socket. The server resets its
  // store before broadcasting task_reload, which adds a replacement request.
  // The last outstanding reply therefore reflects the latest lineage known
  // to the client and is sent after the explicit request reaches the server.
  capture?: (error?: string) => void;
}

export class HistoryRequests {
  private readonly requests = new Map<number, HistoryRequest>();

  constructor(
    private readonly send: (
      tid: number,
      options?: HistoryWindowOptions,
    ) => void,
  ) {}

  subscribe(tid: number) {
    if (!this.requests.has(tid)) this.sendRequest(tid);
  }

  reloadSubscribed(tid: number) {
    if (!this.requests.has(tid)) return;
    this.sendRequest(tid);
  }

  tryExplicitReload(
    tid: number,
    capture: (error?: string) => void,
    options?: HistoryWindowOptions,
  ): boolean {
    if (this.requests.get(tid)?.outstanding) return false;
    this.sendRequest(tid, options).capture = capture;
    return true;
  }

  start(tid: number) {
    const request = this.requests.get(tid);
    assertHistoryReplyPhase("start", request, tid);
    request.started = true;
  }

  complete(tid: number, finishReplay: () => void) {
    const request = this.requests.get(tid);
    assertHistoryReplyPhase("end", request, tid);
    if (!request.deleted) finishReplay();
    request.started = false;
    this.settle(tid, request);
  }

  reject(tid: number, message: string) {
    const request = this.requests.get(tid);
    assertHistoryReplyPhase("error", request, tid);
    this.settle(tid, request, message);
  }

  private settle(tid: number, request: HistoryRequest, error?: string) {
    --request.outstanding;
    if (request.outstanding > 0) return;
    const capture = request.capture;
    request.capture = undefined;
    capture?.(error);
    if (request.deleted) this.requests.delete(tid);
  }

  removeTask(tid: number) {
    const request = this.requests.get(tid);
    if (request?.outstanding) request.deleted = true;
    else this.requests.delete(tid);
  }

  isDeleted(tid: number) {
    return this.requests.get(tid)?.deleted === true;
  }

  pendingTids() {
    return [...this.requests]
      .filter(([, request]) => request.outstanding > 0)
      .map(([tid]) => tid);
  }

  expectReply(tid: number) {
    const request: HistoryRequest = this.requests.get(tid) ?? {
      outstanding: 0,
      started: false,
    };
    ++request.outstanding;
    this.requests.set(tid, request);
    return request;
  }

  private sendRequest(tid: number, options?: HistoryWindowOptions) {
    if (options === undefined) this.send(tid);
    else this.send(tid, options);
    return this.expectReply(tid);
  }
}
