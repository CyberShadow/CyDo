import { assertHistoryReplyPhase } from "../historyReplyPhase";

interface HistoryRequest {
  outstanding: number;
  started: boolean;
  capture?: (error?: string) => void;
}

export class HistoryRequests {
  private readonly requests = new Map<number, HistoryRequest>();

  constructor(
    private readonly send: (tid: number, serverReload: boolean) => void,
  ) {}

  subscribe(tid: number) {
    if (!this.requests.has(tid)) this.sendRequest(tid, false);
  }

  reloadSubscribed(tid: number) {
    const request = this.requests.get(tid);
    if (!request) return;
    if (request.capture)
      throw new Error(
        `Ambiguous history reply for tid ${tid}: task_reload arrived during explicit reloadHistory`,
      );
    this.sendRequest(tid, true);
  }

  tryExplicitReload(tid: number, capture: (error?: string) => void): boolean {
    if (this.requests.get(tid)?.outstanding) return false;
    this.sendRequest(tid, false).capture = capture;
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
    finishReplay();
    --request.outstanding;
    request.started = false;
    request.capture?.();
    request.capture = undefined;
  }

  reject(tid: number, message: string) {
    const request = this.requests.get(tid);
    assertHistoryReplyPhase("error", request, tid);
    --request.outstanding;
    request.capture?.(message);
    request.capture = undefined;
  }

  removeTask(tid: number) {
    this.requests.delete(tid);
  }

  pendingTids() {
    return [...this.requests]
      .filter(([, request]) => request.outstanding > 0)
      .map(([tid]) => tid);
  }

  private sendRequest(tid: number, serverReload: boolean) {
    const request: HistoryRequest = this.requests.get(tid) ?? {
      outstanding: 0,
      started: false,
    };
    this.send(tid, serverReload);
    ++request.outstanding;
    this.requests.set(tid, request);
    return request;
  }
}
