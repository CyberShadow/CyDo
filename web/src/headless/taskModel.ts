import { eventFindings } from "./diagnostics";
import { beginTaskHistoryReplay } from "../historyReplayReset";
import type { AgnosticEvent, TaskListEntry } from "../protocol";
import { reduceMessage, replaceHistoryBoundary } from "../sessionReducer";
import { makeTaskState, type TaskState } from "../types";

export class TaskModel {
  readonly tasks = new Map<number, TaskState>();
  private readonly findings = new Set<string>();

  childTids(parentTid: number, relationType: string) {
    return [...this.tasks.entries()]
      .filter(
        ([, task]) =>
          task.parentTid === parentTid && task.relationType === relationType,
      )
      .map(([tid]) => tid);
  }

  unknownAgentData(): string[] {
    return [...this.findings];
  }

  private classify(tid: number, event: AgnosticEvent) {
    const state = this.tasks.get(tid) ?? makeTaskState(tid);
    for (const finding of eventFindings(state, event))
      this.findings.add(`Task ${tid}: ${finding}`);
  }

  private update(tid: number, update: (state: TaskState) => TaskState) {
    this.tasks.set(tid, update(this.tasks.get(tid) ?? makeTaskState(tid)));
  }

  applyEvent(tid: number, event: AgnosticEvent, seq?: number, ts?: number) {
    this.classify(tid, event);
    this.update(tid, (state) => {
      const next = reduceMessage(state, event, seq, ts);
      return seq !== undefined &&
        (event.type === "item/started" || event.type === "turn/stop") &&
        event.history_boundary !== undefined
        ? replaceHistoryBoundary(next, event, seq)
        : next;
    });
  }

  replaceBoundary(tid: number, event: AgnosticEvent, seq: number) {
    this.classify(tid, event);
    this.update(tid, (state) => replaceHistoryBoundary(state, event, seq));
  }

  snapshot(task: TaskListEntry) {
    this.update(task.tid, (state) => ({
      ...state,
      parentTid: task.parent_tid,
      archived: task.archived,
      relationType: task.relation_type,
      driver: task.driver,
      childCount: task.child_count,
      alive: task.alive,
      canStop: task.canStop ?? false,
      stdinClosed: task.stdinClosed ?? false,
      resumable: task.resumable,
      isProcessing: task.isProcessing,
      status: task.status ?? state.status,
      title: task.title,
    }));
  }

  create(
    tid: number,
    parentTid: TaskState["parentTid"],
    relationType?: TaskState["relationType"],
  ) {
    this.update(tid, (state) => ({ ...state, parentTid, relationType }));
  }

  setTitle(tid: number, title: string) {
    this.update(tid, (state) => ({ ...state, title }));
  }

  startHistory(tid: number, total: number) {
    this.update(tid, (state) => beginTaskHistoryReplay(state, total));
  }

  endHistory(tid: number) {
    this.update(tid, (state) => ({
      ...state,
      historyLoaded: true,
      everLoaded: true,
      historyTotal: undefined,
      historyReceived: undefined,
    }));
  }
}
