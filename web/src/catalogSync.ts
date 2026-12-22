import type { CachedRoots } from "./catalogCache";
import { forwardRoots } from "./catalogCacheRules";
import type {
  ControlMessage,
  TaskCatalogRow,
  TasksResumeMessage,
} from "./protocol";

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
        // A delta held by a warm load can be older than the resume.
        this.checkpoint = {
          epoch: checkpoint.epoch,
          rev: Math.max(checkpoint.rev, message.catalog_rev),
        };
        break;
    }
  }
}

/** The focused task, its ancestors and its direct children. */
function focusClosure(
  rows: readonly TaskCatalogRow[],
  focusTid: number,
): TaskCatalogRow[] {
  const byTid = new Map(rows.map((row) => [row.tid, row]));
  if (!byTid.has(focusTid)) return [];
  const closure = new Set<number>();
  for (
    let row = byTid.get(focusTid);
    row && !closure.has(row.tid);
    row = byTid.get(row.parent_tid ?? 0)
  )
    closure.add(row.tid);
  for (const row of rows) if (row.parent_tid === focusTid) closure.add(row.tid);
  return rows.filter((row) => closure.has(row.tid));
}

/** What applying the cache and the resume, in that order, publishes at once. */
export type WarmResult = {
  /** The resume with every row of the fast-forwarded cache. */
  complete: TasksResumeMessage;
  /** The resume as received, which the cache does not reflect yet. */
  resume: TasksResumeMessage;
};

/**
 * A first load from the browser cache, in strict order: the cached rows, then
 * tasks_resume, then the live frames held meanwhile. Before the cache is
 * decoded, only part of a resume that arrived is shown: the focus closure, or
 * without a focused task the unarchived top-level tasks of the roots record,
 * brought up to the resume.
 */
export class WarmLoad<Held> {
  private resume: TasksResumeMessage | undefined;
  private roots: CachedRoots | undefined;
  private historyShown = false;
  /** Whether the top-level tasks have been released for showing. */
  rootsShown = false;
  private accept!: () => void;
  readonly held: Held[] = [];
  /** Settles when the server accepts the resume, and never if it refuses. */
  readonly accepted = new Promise<void>((resolve) => {
    this.accept = resolve;
  });

  /** The decode waits for the resume, so this completes the load. */
  cached(rows: Map<number, TaskCatalogRow>): WarmResult {
    const resume = this.resume!;
    for (const tid of resume.deleted) rows.delete(tid);
    for (const row of resume.tasks) rows.set(row.tid, row);
    return {
      complete: {
        ...resume,
        tasks: [...rows.values()],
        // The early rows already asked for the replay.
        history_tid: this.historyShown ? undefined : resume.history_tid,
      },
      resume,
    };
  }

  /** Only for a page without a focused task. */
  cachedRoots(roots: CachedRoots): TasksResumeMessage | undefined {
    this.roots = roots;
    return this.resume && this.shownRoots(this.resume);
  }

  /** Returns what to show at once. */
  resumed(resume: TasksResumeMessage, focusTid: number): TasksResumeMessage {
    this.accept();
    this.resume = resume;
    if (this.roots) return this.shownRoots(resume);
    const focus = focusClosure(resume.tasks, focusTid);
    this.historyShown = focus.some((row) => row.tid === resume.history_tid);
    return {
      ...resume,
      tasks: focus,
      history_tid: this.historyShown ? resume.history_tid : undefined,
    };
  }

  private shownRoots(resume: TasksResumeMessage): TasksResumeMessage {
    const { record, changes } = this.roots!;
    this.rootsShown = true;
    return {
      ...resume,
      tasks: forwardRoots(record, [
        ...changes,
        { rows: resume.tasks, deleted: resume.deleted },
      ]),
    };
  }
}
