interface HistoryRequest {
  requested: number;
  sent: number;
  completed: number;
  started: boolean;
  callbacks: { revision: number; complete: () => void }[];
}

export class HistoryRequests {
  private readonly requests = new Map<number, HistoryRequest>();

  constructor(private readonly send: (tid: number) => void) {}

  subscribe(tid: number) {
    if (!this.requests.has(tid)) this.reload(tid);
  }

  reload(tid: number, complete?: () => void) {
    let request = this.requests.get(tid);
    if (!request) {
      request = {
        requested: 0,
        sent: 0,
        completed: 0,
        started: false,
        callbacks: [],
      };
      this.requests.set(tid, request);
    }
    const revision = ++request.requested;
    if (complete) request.callbacks.push({ revision, complete });
    this.sendNext(tid, request);
    return () => request.completed >= revision;
  }

  start(tid: number) {
    const request = this.requests.get(tid);
    if (!request || request.completed === request.sent || request.started)
      throw new Error(`Unexpected history start for tid ${tid}`);
    request.started = true;
  }

  complete(tid: number, finishReplay: () => void) {
    const request = this.requests.get(tid);
    if (!request?.started)
      throw new Error(`Unexpected history end for tid ${tid}`);
    finishReplay();
    request.completed = request.sent;
    request.started = false;
    request.callbacks = request.callbacks.filter(({ revision, complete }) => {
      if (revision > request.completed) return true;
      complete();
      return false;
    });
    this.sendNext(tid, request);
  }

  pendingTids() {
    return [...this.requests]
      .filter(([, request]) => request.completed < request.requested)
      .map(([tid]) => tid);
  }

  private sendNext(tid: number, request: HistoryRequest) {
    if (
      request.completed === request.sent &&
      request.sent < request.requested
    ) {
      this.send(tid);
      request.sent = request.requested;
    }
  }
}
