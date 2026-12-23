import { CatalogRevision } from "../catalogRevision";
import { serverEndpoints } from "../serverEndpoints";
import { dispatchServerFrame, ServerFrameGate } from "../frameDispatch";
import type {
  TaskEventEnvelope,
  TaskEventSeqEnvelope,
  AskUserQuestionDraft,
  AskUserQuestionSubmittedAnswer,
  PermissionPromptDraft,
  ControlMessage,
  ContentBlock,
  ErrorMessage,
  TaskOverrides,
  DraftImageUploadResponse,
  DraftUpdatedMessage,
  RemoveDraftImagesRequest,
  SealDraftRequest,
  RecallOutboxItemRequest,
  AskUserQuestionSubmission,
  WsRequest,
} from "../protocol";
import type {
  AgentDialogResponseRequest,
  LocateQuestionEventRequest,
  QuestionEventLocationMessage,
  QuestionEventRef,
  SendNowRequest,
} from "../generated/protocol";
import {
  canonicalUserTextFromDisplayMessage,
  systemMessageLabel,
} from "../userText";
import type { AgentDialogDraft, TaskState } from "../types";
import { normalizeParentTid } from "../taskFrames";
import { toolIs } from "../toolIdentity";
import { hangTimeout } from "../test-support/hangTimeout";
import { HistoryRequests, type HistoryWindowOptions } from "./historyRequests";
import { TaskModel } from "./taskModel";
import { openNodeWebSocket } from "./webSocket";

type TaskControlFrame = Exclude<ControlMessage, QuestionEventLocationMessage>;

type ReceivedFrame =
  | (Pick<TaskEventEnvelope, "tid" | "event"> &
      Partial<Pick<TaskEventSeqEnvelope, "seq">>)
  | TaskControlFrame;

export class WaitTimeoutError extends Error {
  constructor(label: string) {
    super(`Timed out waiting for ${label}`);
    this.name = "WaitTimeoutError";
  }
}

interface ConnectOptions {
  focus?: number;
  focusHistory?: boolean;
  catalogResume?: boolean;
}
export class HarnessClient {
  private readonly model = new TaskModel();
  private catalogRevision = new CatalogRevision();
  private readonly priorDiagnostics = new Set<string>();

  get connected() {
    return (
      this.protocolGate?.isOpen === true &&
      this.socket?.readyState === WebSocket.OPEN
    );
  }

  get catalogCheckpoint() {
    return this.model.catalogSync.checkpoint;
  }

  get catalogImageFloor() {
    return this.model.catalogSync.draftImageFloor;
  }

  get agentUsage() {
    return this.model.agentUsage;
  }

  get devMode() {
    return this.model.devMode;
  }

  get draftStore() {
    return this.model.draftStore;
  }

  get tasks() {
    return this.model.tasks;
  }
  private readonly received: ReceivedFrame[] = [];
  readonly frames: readonly ReceivedFrame[] = this.received;
  private readonly questionEventLocations: (QuestionEventLocationMessage & {
    appliedLength: number | undefined;
  })[] = [];
  private readonly rawReceived: unknown[] = [];
  readonly rawFrames: readonly unknown[] = this.rawReceived;
  private readonly sent: Readonly<Record<string, unknown>>[] = [];
  readonly sentFrames: readonly Readonly<Record<string, unknown>>[] = this.sent;
  private historyRequests = this.createHistoryRequests();
  private readonly heldHistoryReloads = new Map<number, boolean>();
  private readonly createdTasks = new Map<string, number>();
  // An owned item has no task ID until its seal appears in an outbox receipt.
  private readonly ownOutboxItems = new Map<string, number | undefined>();
  private readonly pendingSeals = new Map<number, Promise<void>>();
  private failure?: Error;
  onTaskEvent?: (tid: number, event: TaskEventEnvelope["event"]) => void;
  private expectedServerError?: {
    matches: (frame: ErrorMessage) => boolean;
    receive: (frame: ErrorMessage) => void;
  };
  private ready = false;
  private socket: WebSocket | undefined;
  private protocolGate?: ServerFrameGate;

  constructor(options: ConnectOptions = {}) {
    this.connect(options);
  }

  private createHistoryRequests() {
    return new HistoryRequests((tid, allowResume, options) => {
      const task = this.tasks.get(tid);
      const state = task?.resume;
      const resume =
        allowResume && state?.phase === "awaiting"
          ? state.candidate.history.historyCheckpoint
          : allowResume && this.historyRequests.detached(tid)
            ? task?.historyCheckpoint
            : undefined;
      this.send({
        type: "request_history",
        tid,
        max_events: options?.maxEvents,
        start_before: options?.startBefore,
        ...(resume && { resume }),
      });
      this.model.registerRequest(tid, resume ? "resume" : "replace");
    });
  }

  private connect({
    focus,
    focusHistory,
    catalogResume = true,
  }: ConnectOptions) {
    const base = catalogResume ? this.catalogCheckpoint : undefined;
    this.catalogRevision = new CatalogRevision(base);
    const url = new URL(`ws://127.0.0.1:3940${serverEndpoints.ws}`);
    if (focus !== undefined) {
      url.searchParams.set("focus", String(focus));
      if (focusHistory && !this.model.hasStashedHistory(focus))
        url.searchParams.set("focus_history", "1");
    }
    if (base) {
      url.searchParams.set("catalog_epoch", base.epoch);
      url.searchParams.set("catalog_rev", String(base.rev));
    }
    const socket = openNodeWebSocket(url.href);
    this.socket = socket;
    const protocolGate = new ServerFrameGate(() => {
      this.failure = new Error("Server protocol fingerprint mismatch");
    });
    this.protocolGate = protocolGate;
    socket.binaryType = "arraybuffer";
    socket.onclose = () => {
      this.failure ??= new Error("WebSocket closed");
    };
    socket.onerror = () => {
      this.failure ??= new Error("WebSocket error");
    };
    socket.onmessage = ({ data }: MessageEvent<string | ArrayBuffer>) => {
      if (this.failure) return;
      try {
        const raw = JSON.parse(
          typeof data === "string" ? data : new TextDecoder().decode(data),
        ) as Record<string, unknown>;
        // The browser cache key; this client keeps no cache.
        if (raw.type === "catalog_key") return;
        this.rawReceived.push(raw);
        dispatchServerFrame(
          raw,
          {
            onControlMessage: (msg) => {
              if (msg.type === "question_event_location") {
                this.questionEventLocations.push({
                  ...msg,
                  appliedLength: this.tasks.get(msg.tid)?.historyCheckpoint
                    ?.length,
                });
                return;
              }
              this.received.push(msg);
              this.control(msg);
            },
            onTaskMessage: (tid, event, seq, ts, refs, cursor) => {
              this.received.push(
                seq === undefined ? { tid, event } : { tid, event, seq },
              );
              if (this.historyRequests.detached(tid)) return;
              if (!this.historyRequests.isDeleted(tid))
                this.model.applyEvent(tid, event, seq, ts, refs, cursor);
              this.onTaskEvent?.(tid, event);
            },
            onUnconfirmedUserMessage: (
              tid,
              event,
              browserNonce,
              nativeUuid,
              agentAcked,
              seq,
              correlationId,
              base,
            ) => {
              if (
                this.historyRequests.isDeleted(tid) ||
                this.historyRequests.detached(tid)
              )
                return;
              this.model.applyUnconfirmed(
                tid,
                event,
                browserNonce,
                nativeUuid,
                agentAcked,
                seq,
                correlationId,
                base,
              );
            },
            reportClientError: (message) => {
              throw new Error(message);
            },
          },
          protocolGate,
        );
      } catch (error) {
        this.failure ??=
          error instanceof Error ? error : new Error(String(error));
      }
    };
  }

  private outboxReturnError(frame: DraftUpdatedMessage) {
    const task = this.tasks.get(frame.tid);
    return new Error(
      frame.reason ??
        task?.imageInputUnavailable ??
        task?.error ??
        "Message returned to the composer",
    );
  }

  private control(msg: TaskControlFrame) {
    if (
      (msg.type === "tasks_list" || msg.type === "tasks_resume") &&
      msg.history_tid !== undefined
    )
      this.historyRequests.expect(msg.history_tid);
    this.historyRequests.receive(msg);
    if (this.historyRequests.drops(msg)) return;
    const historyTid =
      msg.type === "task_history_end" ||
      (msg.type === "error" && msg.operation === "request_history")
        ? msg.tid
        : undefined;
    if (historyTid !== undefined) {
      if (!this.historyRequests.isDeleted(historyTid))
        this.model.applyControl(msg);
      this.historyRequests.settled(
        historyTid,
        msg.type === "error" ? msg.message : undefined,
      );
    }
    const expected = this.expectedServerError;
    if (msg.type === "error" && expected?.matches(msg)) {
      this.expectedServerError = undefined;
      expected.receive(msg);
      return;
    }
    if (historyTid !== undefined) return;
    if (
      msg.type === "task_history_start" ||
      msg.type === "task_history_resume"
    ) {
      if (this.historyRequests.isDeleted(msg.tid)) return;
    }
    if (msg.type === "draft_updated" && msg.outbox) {
      const remaining = new Set(msg.outbox.map(({ id }) => id));
      for (const [id, tid] of this.ownOutboxItems) {
        if (remaining.has(id)) {
          this.ownOutboxItems.set(id, msg.tid);
        } else if (tid === msg.tid) {
          this.ownOutboxItems.delete(id);
          if (msg.op === "return") this.failure ??= this.outboxReturnError(msg);
        }
      }
    }
    this.catalogRevision.observe(msg);
    const stashed =
      msg.type === "tasks_resume" ? this.model.stashedHistoryTids() : undefined;
    this.model.applyControl(msg);
    switch (msg.type) {
      case "tasks_resume": {
        for (const entry of msg.tasks) this.observeTaskSnapshot(entry.tid);
        for (const tid of stashed!) this.observeTaskSnapshot(tid);
        this.ready = true;
        break;
      }
      case "tasks_list":
        for (const entry of msg.tasks) this.observeTaskSnapshot(entry.tid);
        this.ready ||= msg.complete;
        break;
      case "task_created": {
        if (msg.correlation_id)
          this.createdTasks.set(msg.correlation_id, msg.tid);
        this.historyRequests.subscribe(msg.tid);
        break;
      }
      case "task_catalog_updated":
      case "task_updated":
        this.observeTaskSnapshot(msg.task.tid);
        if (normalizeParentTid(msg.task.parent_tid) !== undefined)
          this.historyRequests.subscribe(msg.task.tid);
        break;
      case "task_deleted":
        this.historyRequests.removeTask(msg.tid);
        break;
      case "task_reload":
        if (!this.tasks.has(msg.tid)) break;
        if (this.heldHistoryReloads.has(msg.tid))
          this.heldHistoryReloads.set(msg.tid, true);
        else this.historyRequests.reloadSubscribed(msg.tid);
        break;
    }
  }

  private observeTaskSnapshot(tid: number) {
    if (this.tasks.get(tid)?.resume?.phase === "awaiting")
      this.historyRequests.subscribe(tid);
  }

  holdHistoryReloads(tid: number): () => void {
    if (this.heldHistoryReloads.has(tid))
      throw new Error(`History reloads are already held for task ${tid}`);
    this.heldHistoryReloads.set(tid, false);
    return () => {
      const queued = this.heldHistoryReloads.get(tid);
      this.heldHistoryReloads.delete(tid);
      if (queued) this.historyRequests.reloadSubscribed(tid);
    };
  }

  async waitFor<T>(
    label: string | (() => string),
    find: () => T | undefined | false | Promise<T | undefined | false>,
  ): Promise<T> {
    const deadline = Date.now() + hangTimeout;
    while (Date.now() < deadline) {
      if (this.failure) throw this.failure;
      const sample = find();
      const result = sample instanceof Promise ? await sample : sample;
      if (result !== undefined && result !== false) return result;
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    throw new WaitTimeoutError(typeof label === "string" ? label : label());
  }

  /** Wait for one state or protocol observation and reject duplicates. */
  waitForOne<T>(label: string, find: () => T[]) {
    return this.waitFor(label, () => {
      const matches = find();
      if (matches.length > 1)
        throw new Error(
          `Expected one match for ${label}, found ${matches.length}`,
        );
      return matches[0];
    });
  }

  expectServerError(
    tid: number,
    message: string | readonly string[],
    operation?: ErrorMessage["operation"],
  ) {
    if (this.expectedServerError)
      throw new Error("A server error expectation is already pending");
    const messages = typeof message === "string" ? [message] : message;
    let received: ErrorMessage | undefined;
    this.expectedServerError = {
      matches: (frame) =>
        frame.tid === tid &&
        messages.includes(frame.message) &&
        frame.operation === operation,
      receive: (frame) => {
        received = frame;
      },
    };
    return this.waitFor(
      `server error for task ${tid}: ${messages.join(" or ")}`,
      () => received,
    );
  }

  /** Find reduced system messages by label or canonical user text. */
  systemMessages(target: number | TaskState, text: string) {
    const task = typeof target === "number" ? this.tasks.get(target) : target;
    return (
      task?.messages.filter(
        (message) =>
          message.type === "user" &&
          message.cydoMetas &&
          (message.cydoMetas.some((part) =>
            systemMessageLabel(part).includes(text),
          ) ||
            canonicalUserTextFromDisplayMessage(message).includes(text)),
      ) ?? []
    );
  }

  waitForTurnIdle(
    tid: number,
    match: (task: TaskState) => boolean = () => true,
  ) {
    return this.waitFor(`task ${tid} finishes its turn`, () => {
      const task = this.tasks.get(tid);
      return task !== undefined && !task.isProcessing && match(task);
    });
  }

  send(frame: WsRequest) {
    if (!this.socket || !this.connected)
      throw new Error("WebSocket handshake is incomplete");
    const wire = JSON.stringify(frame);
    this.socket.send(wire);
    this.sent.push(JSON.parse(wire) as Readonly<Record<string, unknown>>);
  }

  async waitForTaskList() {
    await this.waitFor("initial tasks list", () => this.ready);
  }

  unknownAgentData(): string[] {
    return [
      ...new Set([...this.priorDiagnostics, ...this.model.unknownAgentData()]),
    ];
  }

  async requestTaskTypes(workspace: string, projectPath: string) {
    const firstFrame = this.frames.length;
    this.send({
      type: "request_task_types",
      workspace,
      project_path: projectPath,
    });
    return this.waitFor("project task types", () =>
      this.frames
        .slice(firstFrame)
        .find(
          (frame) =>
            "type" in frame &&
            frame.type === "project_task_types_list" &&
            frame.workspace === workspace &&
            frame.project_path === projectPath,
        ),
    );
  }

  async createTask(agentName: string, text?: string, entryPoint = "agentic") {
    const tid = await this.submitTask({
      workspace: "local",
      project_path: "/tmp/cydo-test-workspace",
      agent_name: agentName,
      entry_point: entryPoint,
      draft: text,
    });
    if (text) {
      const cursor = this.frames.length;
      const itemId = crypto.randomUUID();
      await this.sealMessage(tid, itemId, text, [], true);
      await this.waitFor("first outbox item delivery", () => {
        let inOutbox = false;
        for (const frame of this.frames.slice(cursor)) {
          if (
            "type" in frame &&
            frame.type === "draft_updated" &&
            frame.tid === tid &&
            frame.outbox
          ) {
            const present = frame.outbox.some((item) => item.id === itemId);
            if (inOutbox && !present) {
              if (frame.op === "sent") return true;
              if (frame.op === "return") throw this.outboxReturnError(frame);
            }
            inOutbox = present;
          }
        }
      });
    }
    return tid;
  }

  createDraftTask(
    agentName: string,
    title: string,
    workspace: string,
    projectPath: string,
  ) {
    return this.submitTask({
      workspace,
      project_path: projectPath,
      agent_name: agentName,
      title,
    });
  }

  refreshWorkspaces() {
    this.send({ type: "refresh_workspaces" });
  }

  private async submitTask(fields: {
    workspace: string;
    project_path: string;
    agent_name: string;
    title?: string;
    entry_point?: string;
    draft?: string;
  }) {
    const correlation_id = crypto.randomUUID();
    const cursor = this.frames.length;
    try {
      this.send({
        entry_point: "agentic",
        ...fields,
        type: "create_task",
        correlation_id,
      });
      return await this.waitFor("task_created", () => {
        for (const frame of this.frames.slice(cursor)) {
          if (
            "type" in frame &&
            frame.type === "task_write_result" &&
            frame.tid === -1 &&
            frame.error !== undefined &&
            frame.correlation_id === correlation_id
          )
            throw new Error(frame.error);
        }
        return this.createdTasks.get(correlation_id);
      });
    } finally {
      this.createdTasks.delete(correlation_id);
    }
  }

  setTaskTitle(tid: number, title: string) {
    return this.writeTaskSettings(tid, {
      type: "set_task_title",
      title,
    });
  }

  setTaskType(tid: number, taskType: string) {
    return this.writeTaskSettings(tid, {
      type: "set_task_type",
      task_type: taskType,
    });
  }

  setTaskOverrides(tid: number, overrides: TaskOverrides) {
    return this.writeTaskSettings(tid, {
      type: "set_task_overrides",
      overrides,
    });
  }

  private async writeTaskSettings(
    tid: number,
    write:
      | (Pick<Required<WsRequest>, "title"> & { type: "set_task_title" })
      | (Pick<Required<WsRequest>, "task_type"> & { type: "set_task_type" })
      | (Pick<Required<WsRequest>, "overrides"> & {
          type: "set_task_overrides";
        }),
  ): Promise<{ error?: string }> {
    const correlation_id = crypto.randomUUID();
    const firstFrame = this.frames.length;
    this.send({ ...write, tid, correlation_id });
    const result = await this.waitFor(`${write.type} result`, () =>
      this.frames
        .slice(firstFrame)
        .find(
          (
            frame,
          ): frame is Extract<ControlMessage, { type: "task_write_result" }> =>
            "type" in frame &&
            frame.type === "task_write_result" &&
            frame.tid === tid &&
            frame.correlation_id === correlation_id,
        ),
    );
    return { error: result.error };
  }

  async locateQuestionEvent(tid: number, event: QuestionEventRef) {
    const firstLocation = this.questionEventLocations.length;
    const correlation_id = crypto.randomUUID();
    const request: LocateQuestionEventRequest = {
      type: "locate_question_event",
      tid,
      event,
      correlation_id,
    };
    this.send(request);
    return this.waitFor("question event location", () =>
      this.questionEventLocations
        .slice(firstLocation)
        .find((frame) => frame.correlation_id === correlation_id),
    );
  }

  sendMessage(tid: number, text: string, attachments: ContentBlock[] = []) {
    const itemId = crypto.randomUUID();
    const images = attachments.map((attachment) => {
      if (attachment.type !== "draft_image" || !attachment.id)
        throw new Error("Expected an uploaded draft image");
      return attachment.id;
    });
    this.ownOutboxItems.set(itemId, undefined);
    void this.sealMessage(tid, itemId, text, images).catch((error: unknown) => {
      this.ownOutboxItems.delete(itemId);
      this.failure ??=
        error instanceof Error ? error : new Error(String(error));
    });
    return itemId;
  }

  private sealMessage(
    tid: number,
    itemId: string,
    text: string,
    imageIds: string[],
    clearComposer = false,
  ) {
    const previous = this.pendingSeals.get(tid);
    const submit = () =>
      this.commitSeal(tid, itemId, text, imageIds, clearComposer);
    const pending = (
      previous ? previous.then(submit, submit) : submit()
    ).finally(() => {
      if (this.pendingSeals.get(tid) === pending) this.pendingSeals.delete(tid);
    });
    this.pendingSeals.set(tid, pending);
    return pending;
  }

  private async commitSeal(
    tid: number,
    itemId: string,
    text: string,
    imageIds: string[],
    clearComposer: boolean,
  ) {
    for (;;) {
      if (this.failure) throw this.failure;
      const task = this.tasks.get(tid)!;
      const baseRev = task.draftRev;
      const correlation_id = crypto.randomUUID();
      const cursor = this.frames.length;
      this.send({
        type: "seal_draft",
        tid,
        base_rev: baseRev,
        item_id: itemId,
        text,
        image_ids: imageIds,
        composer: clearComposer ? "" : (task.serverDraft ?? ""),
        correlation_id,
      } satisfies SealDraftRequest);
      const result = await this.waitFor("seal result", () =>
        this.frames
          .slice(cursor)
          .find(
            (
              frame,
            ): frame is Extract<
              ControlMessage,
              { type: "task_write_result" }
            > =>
              "type" in frame &&
              frame.type === "task_write_result" &&
              frame.tid === tid &&
              frame.correlation_id === correlation_id,
          ),
      );
      if (result.error === "draft_conflict") {
        const current = this.tasks.get(tid)!;
        if (
          imageIds.some(
            (id) =>
              !current.serverDraftImages.images.some(
                (image) => image.id === id,
              ),
          )
        ) {
          throw new Error(
            "An attachment was removed from the composer before the message could be sealed",
          );
        }
        if (current.draftRev !== baseRev) continue;
      }
      if (result.error) throw new Error(result.error);
      return;
    }
  }

  setAgentName(tid: number, agentName: string) {
    const correlation_id = crypto.randomUUID();
    this.send({
      type: "set_agent_name",
      tid,
      agent_name: agentName,
      correlation_id,
    });
    return correlation_id;
  }

  backgroundToolCall(tid: number, toolUseId: string) {
    this.send({ type: "background_tool_call", tid, tool_use_id: toolUseId });
  }

  compactTask(tid: number, instructions?: string) {
    this.send({ type: "compact_task", tid, instructions });
  }

  setAskUserDraft(tid: number, draft: AskUserQuestionDraft) {
    const task = this.tasks.get(tid)!;
    const pending = task.pendingAskUser!;
    const correlation_id = crypto.randomUUID();
    this.model.update(tid, (state) => ({
      ...state,
      pendingAskUser: { ...pending, draft, pendingDraftEdit: correlation_id },
    }));
    this.send({
      type: "set_ask_user_draft",
      tid,
      tool_use_id: pending.toolUseId,
      draft,
      correlation_id,
    });
  }

  answerAskUserQuestion(
    tid: number,
    answers: AskUserQuestionSubmittedAnswer[],
    comment?: string,
  ) {
    const correlation_id = crypto.randomUUID();
    this.send({
      type: "ask_user_response",
      tid,
      correlation_id,
      tool_use_id: this.tasks.get(tid)!.pendingAskUser!.toolUseId,
      content: JSON.stringify({
        answers,
        ...(comment ? { comment } : {}),
      } satisfies AskUserQuestionSubmission),
    });
    return correlation_id;
  }

  answerPermission(tid: number, content: string) {
    const correlation_id = crypto.randomUUID();
    this.send({
      type: "permission_prompt_response",
      tid,
      correlation_id,
      tool_use_id: this.tasks.get(tid)!.pendingPermission!.toolUseId,
      content,
    });
    return correlation_id;
  }

  respondAgentDialog(
    tid: number,
    outcome: AgentDialogResponseRequest["outcome"],
    answer?: Pick<AgentDialogResponseRequest, "value" | "content">,
  ) {
    const dialog = this.tasks.get(tid)!.pendingAgentDialog!;
    this.send({
      type: "agent_dialog_response",
      tid,
      dialog_id: dialog.dialog_id,
      outcome,
      ...answer,
    });
  }

  setAgentDialogDraft(tid: number, draft: AgentDialogDraft) {
    const dialog = this.tasks.get(tid)!.pendingAgentDialog!;
    const correlation_id = crypto.randomUUID();
    this.model.update(tid, (state) => ({
      ...state,
      pendingAgentDialog: {
        ...dialog,
        draft,
        pendingDraftEdit: correlation_id,
      },
    }));
    this.send({
      type: "set_agent_dialog_draft",
      tid,
      dialog_id: dialog.dialog_id,
      draft,
      correlation_id,
    });
  }

  cancelAgentDialogTimeout(tid: number) {
    this.send({
      type: "agent_dialog_cancel_timeout",
      tid,
      dialog_id: this.tasks.get(tid)!.pendingAgentDialog!.dialog_id,
    });
  }

  setPermissionDraft(tid: number, draft: PermissionPromptDraft) {
    const task = this.tasks.get(tid)!;
    const pending = task.pendingPermission!;
    const correlation_id = crypto.randomUUID();
    this.model.update(tid, (state) => ({
      ...state,
      pendingPermission: {
        ...pending,
        draft,
        pendingDraftEdit: correlation_id,
      },
    }));
    this.send({
      type: "set_permission_draft",
      tid,
      tool_use_id: pending.toolUseId,
      draft,
      correlation_id,
    });
  }

  async uploadDraftImage(
    tid: number,
    id: string,
    name: string,
    mediaType: string,
    bytes: Uint8Array<ArrayBuffer>,
  ): Promise<DraftImageUploadResponse> {
    const url = new URL(serverEndpoints.draftImage, "http://127.0.0.1:3940");
    url.search = new URLSearchParams({ tid: String(tid), id, name }).toString();
    const response = await fetch(url, {
      method: "POST",
      body: bytes,
      headers: { "Content-Type": mediaType, Origin: url.origin },
    });
    if (!response.ok)
      throw new Error(
        `Draft image upload failed (${response.status}): ${await response.text()}`,
      );
    return (await response.json()) as DraftImageUploadResponse;
  }

  removeDraftImages(tid: number, ids: string[]) {
    this.send({
      type: "remove_draft_images",
      tid,
      ids,
    } satisfies RemoveDraftImagesRequest);
  }

  saveDraft(tid: number, draft: string) {
    const task = this.tasks.get(tid);
    if (!task) throw new Error(`Unknown task ${tid}`);
    this.send({
      type: "set_draft",
      tid,
      base_rev: task.draftRev,
      content: draft,
    });
  }

  seal(
    tid: number,
    base_rev: number,
    text: string,
    image_ids: string[] = [],
    composer = "",
  ) {
    const item_id = crypto.randomUUID();
    this.send({
      type: "seal_draft",
      tid,
      base_rev,
      item_id,
      text,
      image_ids,
      composer,
      correlation_id: crypto.randomUUID(),
    } satisfies SealDraftRequest);
    return item_id;
  }

  recall(tid: number, item_id: string) {
    const correlation_id = crypto.randomUUID();
    this.send({
      type: "recall_outbox_item",
      tid,
      item_id,
      correlation_id,
    } satisfies RecallOutboxItemRequest);
    return correlation_id;
  }

  sendNow(tid: number, item_id: string) {
    const correlation_id = crypto.randomUUID();
    this.send({
      type: "send_now",
      tid,
      item_id,
      correlation_id,
    } satisfies SendNowRequest);
    return this.waitFor("Send now reply", () =>
      this.frames.find(
        (
          frame,
        ): frame is Extract<ControlMessage, { type: "task_write_result" }> =>
          "type" in frame &&
          frame.type === "task_write_result" &&
          frame.tid === tid &&
          frame.correlation_id === correlation_id,
      ),
    );
  }

  requestDiskUsage(tid: number) {
    const correlation_id = crypto.randomUUID();
    this.model.requestDiskUsage(tid, correlation_id);
    this.send({ type: "request_disk_usage", tid, correlation_id });
    return this.waitFor("Disk usage reply", () => {
      const usage = this.tasks.get(tid)?.diskUsage;
      return usage?.requestId === correlation_id && !usage.pending
        ? usage
        : undefined;
    });
  }

  requestDiskCleanup(tid: number) {
    const correlation_id = crypto.randomUUID();
    this.model.requestDiskCleanup(tid, correlation_id);
    this.send({ type: "request_disk_cleanup", tid, correlation_id });
    return this.waitFor("Disk cleanup reply", () =>
      this.frames.find(
        (
          frame,
        ): frame is Extract<ControlMessage, { type: "task_write_result" }> =>
          "type" in frame &&
          frame.type === "task_write_result" &&
          frame.tid === tid &&
          frame.correlation_id === correlation_id,
      ),
    );
  }

  interrupt(tid: number) {
    this.send({ type: "interrupt", tid });
  }

  killTask(tid: number, scope: "task" | "subtree") {
    this.send({ type: "kill", tid, scope });
  }

  closeStdin(tid: number) {
    this.send({ type: "close_stdin", tid });
  }

  async archiveTask(tid: number, expectedError?: string) {
    const refusal =
      expectedError === undefined
        ? undefined
        : this.expectServerError(tid, expectedError);
    this.send({ type: "set_archived", tid, content: "true" });
    if (refusal) {
      await refusal;
      if (this.tasks.get(tid)?.archived)
        throw new Error(`Archive unexpectedly succeeded for task ${tid}`);
      return;
    }
    await this.waitFor(`task ${tid} is archived`, () => {
      const task = this.tasks.get(tid);
      return task?.archived === true && !task.archiving;
    });
  }

  resumeTask(tid: number) {
    this.send({ type: "resume", tid });
  }

  editMessage(tid: number, anchor: string, content: string) {
    this.send({ type: "edit_message", tid, anchor, content });
  }

  forkTask(tid: number, anchor: string) {
    this.send({ type: "fork_task", tid, anchor });
  }

  undoTask(
    tid: number,
    anchor: string,
    dryRun: boolean,
    revertConversation = true,
    revertFiles = true,
    expectedScope?: string,
    correlationId?: string,
  ) {
    this.send({
      type: "undo_task",
      tid,
      anchor,
      dry_run: dryRun,
      correlation_id: correlationId,
      revert_conversation: revertConversation,
      revert_files: revertFiles,
      expected_scope: expectedScope,
    });
  }

  childTids(parentTid: number, relationType: string) {
    return this.model.childTids(parentTid, relationType);
  }

  toolBlocks(tid: number, ...tools: string[]) {
    return [...(this.tasks.get(tid)?.blocks.values() ?? [])].filter(
      (block) =>
        block.type === "tool_use" &&
        block.name !== undefined &&
        toolIs(block.name, block.driver, block.toolServer, ...tools),
    );
  }

  waitForTaskDetails(tid: number) {
    return this.waitFor(`task ${tid} details`, () => {
      const task = this.tasks.get(tid);
      return task?.detailsLoaded ? task : undefined;
    });
  }

  subscribeHistory(tid: number) {
    if (!this.tasks.has(tid))
      throw new Error(`Cannot request history for unknown task ${tid}`);
    this.historyRequests.subscribeExplicitly(tid);
  }

  unsubscribeHistory(tid: number) {
    this.historyRequests.detach(tid);
    this.model.detachHistory(tid);
    this.send({ type: "unsubscribe_history", tid });
  }

  async reloadHistory(tid: number, options?: HistoryWindowOptions) {
    const task = this.tasks.get(tid);
    if (!task)
      throw new Error(`Cannot request history for unknown task ${tid}`);
    let snapshot: TaskState | undefined;
    let failure: string | undefined;
    let sent = false;
    return this.waitFor(`history reload for tid ${tid}`, () => {
      if (failure !== undefined) throw new Error(failure);
      if (this.tasks.get(tid)?.uuid !== task.uuid)
        throw new Error(`Cannot reload history: task ${tid} was deleted`);
      if (!sent) {
        sent = this.historyRequests.tryExplicitReload(
          tid,
          (message) => {
            if (message === undefined)
              snapshot = structuredClone(this.tasks.get(tid)!);
            else failure = message;
          },
          options,
        );
      }
      return snapshot;
    });
  }

  async waitForHistory() {
    await this.waitFor(
      () =>
        `history requests for tids ${this.historyRequests.pendingTids().join(", ")}`,
      () => this.historyRequests.pendingTids().length === 0,
    );
  }

  assertHealthy() {
    if (this.failure) throw this.failure;
    if (this.expectedServerError)
      throw new Error("Expected server error was not received");
  }

  disconnect() {
    this.assertHealthy();
    for (const diagnostic of this.model.unknownAgentData())
      this.priorDiagnostics.add(diagnostic);
    this.model.disconnect();
    this.historyRequests = this.createHistoryRequests();
    this.ready = false;
    this.close();
  }

  async reconnect(options: ConnectOptions = {}) {
    if (this.socket) throw new Error("WebSocket is already connected");
    this.connect(options);
    await this.waitForTaskList();
  }

  close() {
    const socket = this.socket;
    if (!socket) return;
    socket.onclose = null;
    socket.onerror = null;
    socket.onmessage = null;
    socket.close();
    this.socket = undefined;
  }
}
