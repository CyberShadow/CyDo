import type { CatalogCheckpoint } from "./catalogSync";
import type { ControlMessage } from "./protocol";

export class CatalogRevision {
  private last = 0;
  private serverEpoch: string | undefined;
  private sawList = false;
  private finished = false;

  constructor(private readonly offered?: CatalogCheckpoint) {}

  get rev() {
    return this.last;
  }

  get epoch() {
    return this.serverEpoch;
  }

  observe(message: ControlMessage) {
    switch (message.type) {
      case "tasks_list": {
        if (this.finished) throw new Error("Catalog has already completed");
        this.sawList = true;
        if (!message.complete) return;
        const { catalog_rev: revision, catalog_epoch: epoch } = message;
        if (
          typeof revision !== "number" ||
          !Number.isSafeInteger(revision) ||
          revision < this.last ||
          typeof epoch !== "string" ||
          !epoch
        )
          throw new Error("Invalid complete catalog revision or epoch");
        this.last = revision;
        this.serverEpoch = epoch;
        this.finished = true;
        break;
      }
      case "tasks_resume":
        if (
          !this.offered ||
          this.sawList ||
          this.finished ||
          message.catalog_epoch !== this.offered.epoch ||
          message.base_rev !== this.offered.rev ||
          !Number.isSafeInteger(message.catalog_rev) ||
          message.catalog_rev < Math.max(this.last, message.base_rev)
        )
          throw new Error("Invalid catalog resume");
        this.last = message.catalog_rev;
        this.serverEpoch = message.catalog_epoch;
        this.finished = true;
        break;
      case "task_updated":
      case "task_catalog_updated":
      case "task_deleted":
        if (
          !Number.isSafeInteger(message.catalog_rev) ||
          message.catalog_rev <= this.last
        )
          throw new Error("Catalog delta revision did not increase");
        this.last = message.catalog_rev;
        break;
    }
  }
}
