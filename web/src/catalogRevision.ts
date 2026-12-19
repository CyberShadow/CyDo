import type { ControlMessage } from "./protocol";

export class CatalogRevision {
  private last = 0;
  private serverEpoch: string | undefined;

  get rev() {
    return this.last;
  }

  get epoch() {
    return this.serverEpoch;
  }

  observe(message: ControlMessage) {
    switch (message.type) {
      case "tasks_list": {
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
        break;
      }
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
