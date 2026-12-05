type Job = () => Promise<void>;

export class LatestOnlyRunner {
  private busy = false;
  private disposed = false;
  private next: Job | undefined;

  submit(job: Job): void {
    if (this.disposed) return;
    if (this.busy) {
      this.next = job;
      return;
    }
    void this.run(job);
  }

  clear(): void {
    this.next = undefined;
  }

  dispose(): void {
    this.disposed = true;
    this.clear();
  }

  private async run(job: Job): Promise<void> {
    this.busy = true;
    try {
      await job();
    } finally {
      setTimeout(() => {
        const next = this.next;
        this.clear();
        this.busy = false;
        if (next !== undefined) this.submit(next);
      }, 0);
    }
  }
}
