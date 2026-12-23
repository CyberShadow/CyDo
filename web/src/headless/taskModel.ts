import { CatalogSync } from "../catalogSync";
import {
  detachTaskHistory,
  seedRetainedTask,
  stashInvalidatedBy,
  stashOf,
  type StashedHistory,
} from "../historyReplayReset";
import type { HistoryReferences } from "../frameDispatch";
import { eventFindings } from "./diagnostics";
import { settlePromptDraft } from "../promptControls";
import { createOrdinaryDraftStore } from "../ordinaryDraftStore";
import type {
  AgentUsageMessage,
  AgnosticEvent,
  ControlMessage,
  TaskCatalogRow,
  TaskDetails,
} from "../protocol";
import {
  applyAgentUsage,
  applyTaskDetails,
  applyTaskControl,
  assertHistorySync,
  assertNever,
  reduceTaskEvent,
  reduceUnconfirmedUserMessage,
  enqueueHistoryRequest,
  settleHistoryRequestError,
  taskStateFromCreated,
  taskStateFromCatalogRow,
  catalogOnlyState,
} from "../taskFrames";
import {
  makeTaskState,
  type HistoryRequestKind,
  type TaskState,
} from "../types";

export class TaskModel {
  readonly tasks = new Map<number, TaskState>();
  private readonly tidByUuid = new Map<string, number>();
  readonly draftStore = createOrdinaryDraftStore((uuid) => {
    const tid = this.tidByUuid.get(uuid);
    return tid === undefined ? undefined : this.tasks.get(tid)?.serverDraft;
  });
  agentUsage: Record<string, AgentUsageMessage> = {};
  devMode: boolean | undefined;
  private readonly findings = new Set<string>();

  readonly catalogSync = new CatalogSync();
  private readonly stashedHistory = new Map<number, StashedHistory>();

  disconnect() {
    for (const [tid, task] of this.tasks) {
      const stash = stashOf(task);
      if (stash) this.stashedHistory.set(tid, stash);
      if (this.catalogSync.checkpoint) this.set(tid, catalogOnlyState(task));
    }
    if (!this.catalogSync.checkpoint) {
      this.tasks.clear();
      this.tidByUuid.clear();
    }
    this.catalogSync.resetConnection();
    this.draftStore.clear();
    this.diskCleanupWrites.clear();
    this.initialHistoryBudget = undefined;
    this.agentUsage = {};
    this.devMode = undefined;
    this.findings.clear();
  }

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

  private set(tid: number, task: TaskState) {
    assertHistorySync(task);
    const previous = this.tasks.get(tid);
    if (previous?.uuid !== task.uuid) {
      if (previous) this.tidByUuid.delete(previous.uuid);
      this.tidByUuid.set(task.uuid, tid);
    }
    this.tasks.set(tid, task);
  }

  update(tid: number, update: (state: TaskState) => TaskState) {
    this.set(
      tid,
      update(
        this.tasks.get(tid) ?? { ...makeTaskState(tid), detailsLoaded: false },
      ),
    );
  }

  applyEvent(
    tid: number,
    event: AgnosticEvent,
    seq?: number,
    ts?: number,
    refs?: HistoryReferences,
    cursor?: number,
  ) {
    this.classify(tid, event);
    this.update(tid, (state) =>
      reduceTaskEvent(state, event, seq, ts, refs, cursor),
    );
  }

  applyUnconfirmed(
    tid: number,
    event: AgnosticEvent,
    browserNonce?: string,
    nativeUuid?: string,
    agentAcked?: boolean,
    seq?: number,
    correlationId?: string,
    base?: number | null,
  ) {
    const task = this.tasks.get(tid);
    if (task)
      this.set(
        tid,
        reduceUnconfirmedUserMessage(
          task,
          event,
          browserNonce,
          nativeUuid,
          agentAcked,
          seq,
          correlationId,
          base,
        ),
      );
  }

  private readonly diskCleanupWrites = new Map<number, string>();

  requestDiskCleanup(tid: number, requestId: string) {
    if (this.diskCleanupWrites.has(tid))
      throw new Error(`Disk cleanup already requested for task ${tid}`);
    this.diskCleanupWrites.set(tid, requestId);
    this.update(tid, (task) => ({ ...task, diskCleanup: { pending: true } }));
  }

  requestDiskUsage(tid: number, requestId: string) {
    this.update(tid, (task) => ({
      ...task,
      diskUsage: {
        requestId,
        pending: true,
        queued: false,
        view: task.diskUsage?.view,
      },
    }));
  }

  stashedHistoryTids() {
    return [...this.stashedHistory.keys()];
  }

  hasStashedHistory(tid: number) {
    return this.stashedHistory.has(tid);
  }

  registerRequest(tid: number, kind: HistoryRequestKind, budget?: number) {
    const task = this.tasks.get(tid);
    if (!task)
      throw new Error(`Cannot request history for unknown task ${tid}`);
    this.set(
      tid,
      enqueueHistoryRequest(
        budget === undefined ? task : { ...task, historyWindowRequest: budget },
        kind,
      ),
    );
  }

  private snapshot(
    entry: TaskCatalogRow,
    draftImagesSeq: number,
    details?: TaskDetails,
  ) {
    const stash =
      entry.status === "importable"
        ? undefined
        : this.stashedHistory.get(entry.tid);
    const previous = this.tasks.get(entry.tid);
    const row = taskStateFromCatalogRow(
      entry,
      stash ? undefined : previous,
      stash?.carried.uuid ?? previous?.uuid,
      draftImagesSeq,
    );
    const seeded = details ? applyTaskDetails(row, details) : row;
    this.stashedHistory.delete(entry.tid);
    this.set(entry.tid, stash ? seedRetainedTask(seeded, stash) : seeded);
  }

  private removeTask(tid: number) {
    const task = this.tasks.get(tid);
    if (!task) return;
    this.draftStore.retire(task.uuid);
    this.tidByUuid.delete(task.uuid);
    this.tasks.delete(tid);
  }

  private initialHistoryBudget?: number;

  detachHistory(tid: number) {
    this.update(tid, detachTaskHistory);
  }

  applyControl(
    msg: Exclude<ControlMessage, { type: "question_event_location" }>,
  ) {
    const invalidatedTid = stashInvalidatedBy(msg);
    if (invalidatedTid !== undefined)
      this.stashedHistory.delete(invalidatedTid);
    switch (msg.type) {
      case "tasks_list":
      case "tasks_resume":
        if (msg.type === "tasks_list") {
          this.catalogSync.list(msg.tasks.map(({ tid }) => tid));
        } else {
          for (const tid of msg.deleted) this.removeTask(tid);
        }
        msg.tasks.forEach((entry) => {
          this.snapshot(entry, msg.draft_images_seq);
          this.catalogSync.confirm(entry.tid);
          if (entry.tid === msg.history_tid) {
            if (this.initialHistoryBudget === undefined)
              throw new Error("Focus history requires server status");
            this.registerRequest(
              entry.tid,
              "replace",
              this.initialHistoryBudget,
            );
          }
        });
        if (msg.type === "tasks_resume") {
          for (const [tid, stash] of this.stashedHistory) {
            const task = this.tasks.get(tid);
            if (task) this.set(tid, seedRetainedTask(task, stash));
          }
          this.stashedHistory.clear();
          this.catalogSync.completeResume(msg);
        } else if (msg.complete) {
          for (const tid of this.catalogSync.staleListTids(this.tasks.keys()))
            this.removeTask(tid);
          this.catalogSync.completeList(msg.catalog_epoch!, msg.catalog_rev!);
          this.stashedHistory.clear();
        }
        break;
      case "task_catalog_updated":
      case "task_updated":
        this.snapshot(
          msg.task,
          msg.draft_images_seq,
          msg.type === "task_updated" ? msg.details : undefined,
        );
        this.catalogSync.confirm(msg.task.tid);
        break;
      case "task_created":
        this.set(msg.tid, taskStateFromCreated(msg));
        this.catalogSync.confirm(msg.tid);
        break;
      case "task_deleted":
        if (
          this.catalogSync.checkpoint &&
          !this.catalogSync.isConfirmed(msg.tid)
        )
          break;
        this.diskCleanupWrites.delete(msg.tid);
        this.removeTask(msg.tid);
        break;
      case "task_reload": {
        const task = this.tasks.get(msg.tid);
        if (task) this.set(msg.tid, applyTaskControl(task, msg));
        break;
      }
      case "title_update":
      case "task_history_resume":
      case "task_history_start":
      case "task_history_end":
      case "task_disk_usage":
      case "task_mcp_status":
      case "task_state":
      case "task_status_file":
      case "task_details":
      case "history_operations":
      case "undo_preview":
      case "undo_result":
      case "draft_images_updated":
      case "agent_dialog":
      case "ask_user_question":
      case "ask_user_draft_updated":
      case "permission_draft_updated":
      case "agent_dialog_draft_updated":
      case "permission_prompt_timeout_cancelled":
      case "permission_prompt": {
        const task = this.tasks.get(msg.tid);
        if (task) this.set(msg.tid, applyTaskControl(task, msg));
        break;
      }
      case "draft_updated": {
        const task = this.tasks.get(msg.tid);
        if (task) {
          this.set(msg.tid, applyTaskControl(task, msg));
        }
        break;
      }
      case "agent_usage":
        this.agentUsage = applyAgentUsage(this.agentUsage, msg);
        break;
      case "task_write_result":
        if (this.diskCleanupWrites.get(msg.tid) === msg.correlation_id) {
          this.diskCleanupWrites.delete(msg.tid);
          this.update(msg.tid, (task) => ({
            ...task,
            diskCleanup:
              msg.error === undefined
                ? null
                : { pending: false, error: msg.error },
          }));
          break;
        }
        if (this.tasks.has(msg.tid))
          this.update(msg.tid, (task) =>
            settlePromptDraft(task, msg.correlation_id),
          );
        break;
      case "server_status":
        this.devMode = msg.dev_mode;
        this.initialHistoryBudget = msg.ui.history.initial_events;
        break;
      case "focus_hint":
      case "workspaces_list":
      case "scan_status":
      case "task_types_list":
      case "project_task_types_list":
      case "agents_list":
      case "notices_list":
      case "task_settings":
      case "task_prompts":
      case "catalog_key":
        break;
      case "error":
        if (msg.operation === "request_history") {
          this.update(msg.tid, settleHistoryRequestError);
          break;
        }
        throw new Error(JSON.stringify(msg));
      default:
        assertNever(msg);
    }
    this.catalogSync.applied(msg);
  }
}
