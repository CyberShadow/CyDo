import type { ControlMessage, TasksResumeMessage } from "./protocol";

export type CatalogCheckpoint = Readonly<{ epoch: string; rev: number }>;

export class CatalogSync {
  private confirmed = new Set<number>();
  private listed = new Set<number>();
  phase: "awaiting" | "receiving" | "complete" = "awaiting";
  checkpoint: CatalogCheckpoint | undefined;
  private frameFailed = false;
  private baseInvalidated = false;
  draftImageFloor: number | undefined;

  get offer() {
    return this.baseInvalidated ? undefined : this.checkpoint;
  }

  invalidate() {
    this.frameFailed = true;
    this.baseInvalidated = true;
  }

  resetConnection() {
    this.frameFailed = false;
    this.draftImageFloor = undefined;
    this.confirmed.clear();
    this.listed.clear();
    this.phase = "awaiting";
  }

  clear() {
    this.resetConnection();
    this.checkpoint = undefined;
    this.baseInvalidated = false;
  }

  isConfirmed(tid: number) {
    return this.phase === "complete" || this.confirmed.has(tid);
  }

  confirm(tid: number) {
    if (this.isConfirmed(tid)) return false;
    this.confirmed.add(tid);
    return true;
  }

  list(tids: Iterable<number>) {
    if (this.phase === "complete")
      throw new Error("Tasks list arrived after completion");
    for (const tid of tids) {
      if (this.listed.has(tid))
        throw new Error("Tasks list contains a duplicate tid");
      this.listed.add(tid);
    }
    this.phase = "receiving";
  }

  staleListTids(retained: Iterable<number>): number[] {
    return this.checkpoint
      ? Array.from(retained).filter((tid) => !this.listed.has(tid))
      : [];
  }

  completeList(epoch: string, rev: number) {
    this.complete(epoch, rev);
  }

  completeResume(message: TasksResumeMessage) {
    this.draftImageFloor = message.draft_images_seq;
    this.complete(message.catalog_epoch, message.catalog_rev);
  }

  private complete(epoch: string, rev: number) {
    if (!this.frameFailed) {
      this.checkpoint = { epoch, rev };
      this.baseInvalidated = false;
    }
    this.phase = "complete";
    this.confirmed.clear();
    this.listed.clear();
  }

  applied(message: ControlMessage) {
    const checkpoint = this.offer;
    if (this.phase !== "complete" || !checkpoint) return;
    switch (message.type) {
      case "task_updated":
      case "task_catalog_updated":
      case "task_deleted":
        this.checkpoint = {
          epoch: checkpoint.epoch,
          rev: message.catalog_rev,
        };
        break;
    }
  }
}
