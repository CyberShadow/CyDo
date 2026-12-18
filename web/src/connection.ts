import type { SuggestionOutcome } from "./ordinaryDraftStore";
import { parseTaskId, readBrowserRoute } from "./routing";
import { serverEndpoints } from "./serverEndpoints";
import type {
  AgentDialogResponseRequest,
  RemoveDraftImagesRequest,
  RequestHistory,
  SetAskUserDraftRequest,
  SetDraftRequest,
  SetPermissionDraftRequest,
} from "./generated/protocol";
import type {
  AgnosticEvent,
  AskUserQuestionDraft,
  ControlMessage,
  DeniedCall,
  DraftSaveTrigger,
  WsRequest,
  WsMessage,
  ContentBlock,
  PermissionPromptDraft,
  TaskOverrides,
} from "./protocol";
import {
  dispatchServerFrame,
  ServerFrameGate,
  type HistoryReferences,
} from "./frameDispatch";

// This module holds stateful class instances that can't be hot-replaced.
// Force a full page reload when it changes.
if (import.meta.hot) import.meta.hot.invalidate();

export type ConnectionStatus = "connecting" | "connected" | "disconnected";

export type { DraftSaveTrigger } from "./protocol";

export class Connection {
  constructor(private readonly frontendBuildId = "") {}

  private status: ConnectionStatus = "connecting";
  private ws: WebSocket | null = null;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private disposed = false;
  private socketGeneration = 0;
  private readonly pendingDraftWrites = new Map<
    string,
    {
      tid: number;
      consumeResult: boolean;
      echoReceived: boolean;
      resultReceived: boolean;
    }
  >();
  private teardownRawFrameGate: (() => void) | null = null;

  onTaskMessage:
    | ((
        tid: number,
        event: AgnosticEvent,
        seq?: number,
        ts?: number,
        refs?: HistoryReferences,
        cursor?: number,
      ) => void)
    | null = null;
  onUnconfirmedUserMessage:
    | ((
        tid: number,
        msg: AgnosticEvent,
        browserNonce?: string,
        nativeUuid?: string,
        agentAcked?: boolean,
        seq?: number,
        correlationId?: string,
        base?: number | null,
      ) => void)
    | null = null;
  onControlMessage:
    | ((msg: ControlMessage, ownDraftEcho?: true) => void)
    | null = null;
  onProtocolMismatch: ((serverBuildId: string | null) => void) | null = null;
  onSessionEnded: (() => void) | null = null;
  onStatusChange: ((status: ConnectionStatus) => void) | null = null;
  onClientError: ((message: string) => void) | null = null;

  private reportClientError(message: string, detail?: unknown) {
    this.onClientError?.(message);
    if (detail !== undefined) {
      console.warn(message, detail);
      return;
    }
    console.warn(message);
  }

  private summarizePayload(payload: string): string {
    const oneLine = payload.replace(/\s+/g, " ").trim();
    if (!oneLine) return "(empty payload)";
    if (oneLine.length <= 240) return oneLine;
    return `${oneLine.slice(0, 240)}...`;
  }

  connect() {
    this.pendingDraftWrites.clear();
    this.teardownRawFrameGate?.();
    this.teardownRawFrameGate = null;
    const generation = ++this.socketGeneration;

    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    const url = new URL(`${proto}//${location.host}${serverEndpoints.ws}`);
    if (this.frontendBuildId)
      url.searchParams.set("build_id", this.frontendBuildId);
    const focus = parseTaskId(readBrowserRoute().tid);
    if (focus !== null && focus > 0 && focus <= 2_147_483_647)
      url.searchParams.set("focus", String(focus));
    const ws = new WebSocket(url.href);
    this.ws = ws;
    this.status = "connecting";
    ws.binaryType = "arraybuffer";

    type RawFrame = string | ArrayBuffer;
    let firstTaskListSeen = false;
    let gatePaused = false;
    let queuedFrames: RawFrame[] = [];
    let firstAnimationFrame: number | null = null;
    let secondAnimationFrame: number | null = null;
    let acceptingRawFrames = true;
    const isCurrent = () =>
      !this.disposed && this.socketGeneration === generation && this.ws === ws;
    const canDispatchRawFrames = () => acceptingRawFrames && isCurrent();
    const cancelGateFrames = () => {
      if (firstAnimationFrame !== null) {
        cancelAnimationFrame(firstAnimationFrame);
        firstAnimationFrame = null;
      }
      if (secondAnimationFrame !== null) {
        cancelAnimationFrame(secondAnimationFrame);
        secondAnimationFrame = null;
      }
    };
    const clearPausedGate = () => {
      cancelGateFrames();
      queuedFrames = [];
      gatePaused = false;
    };
    const drainQueuedFrames = () => {
      if (!canDispatchRawFrames() || !gatePaused) return;
      cancelGateFrames();
      gatePaused = false;
      const frames = queuedFrames;
      queuedFrames = [];
      for (const frame of frames) {
        if (!canDispatchRawFrames()) return;
        dispatchFrame(frame);
      }
    };
    const onVisibilityChange = () => {
      if (document.hidden && gatePaused) drainQueuedFrames();
    };
    const teardownRawFrameGate = () => {
      acceptingRawFrames = false;
      clearPausedGate();
      document.removeEventListener("visibilitychange", onVisibilityChange);
      if (this.teardownRawFrameGate === teardownRawFrameGate)
        this.teardownRawFrameGate = null;
    };
    this.teardownRawFrameGate = teardownRawFrameGate;
    document.addEventListener("visibilitychange", onVisibilityChange);

    const scheduleGateRelease = () => {
      firstAnimationFrame = requestAnimationFrame(() => {
        firstAnimationFrame = null;
        if (!canDispatchRawFrames() || !gatePaused) return;
        secondAnimationFrame = requestAnimationFrame(() => {
          secondAnimationFrame = null;
          if (!canDispatchRawFrames() || !gatePaused) return;
          drainQueuedFrames();
        });
      });
    };

    const protocolGate = new ServerFrameGate(
      (serverBuildId) => {
        teardownRawFrameGate();
        this.onProtocolMismatch?.(serverBuildId);
      },
      () => {
        this.status = "connected";
        this.onStatusChange?.(this.status);
      },
    );

    const dispatchFrame = (data: RawFrame) => {
      let text = "";
      const frameState = { armedGate: false };
      try {
        const decodeStart = performance.now();
        text = typeof data === "string" ? data : new TextDecoder().decode(data);
        const parseStart = performance.now();
        const raw = JSON.parse(text) as Record<string, unknown>;
        const parseEnd = performance.now();
        dispatchServerFrame(
          raw,
          {
            onControlMessage: (message) => {
              if (message.type === "tasks_list") {
                performance.measure("cydo:tasks-list:decode", {
                  start: decodeStart,
                  end: parseStart,
                });
                performance.measure("cydo:tasks-list:parse", {
                  start: parseStart,
                  end: parseEnd,
                });
                if (!firstTaskListSeen) {
                  firstTaskListSeen = true;
                  if (!document.hidden) {
                    gatePaused = true;
                    frameState.armedGate = true;
                    scheduleGateRelease();
                  }
                }
              }
              this.dispatchControlMessage(message);
            },
            onTaskMessage: this.onTaskMessage,
            onUnconfirmedUserMessage: this.onUnconfirmedUserMessage,
            reportClientError: (message, detail) => {
              this.reportClientError(message, detail);
            },
          },
          protocolGate,
        );
      } catch (e) {
        protocolGate.accept(null);
        if (frameState.armedGate) clearPausedGate();
        if (!text)
          text =
            typeof data === "string" ? data : new TextDecoder().decode(data);
        this.reportClientError(
          `Failed to parse WebSocket message: ${this.summarizePayload(text)}`,
          e,
        );
      }
    };

    ws.onclose = async () => {
      teardownRawFrameGate();
      if (!isCurrent()) return;
      if (this.status === "connected") {
        this.status = "disconnected";
        this.onStatusChange?.(this.status);
      }
      const status = await fetch(serverEndpoints.authStatus, {
        cache: "no-store",
      })
        .then((response) => response.status)
        .catch(() => null);
      if (!isCurrent()) return;
      if (status === 401) this.onSessionEnded?.();
      else this.scheduleReconnect();
    };

    ws.onerror = () => {
      teardownRawFrameGate();
      if (!isCurrent()) return;
      ws.close();
    };

    ws.onmessage = (ev) => {
      if (!canDispatchRawFrames()) return;
      const data = ev.data as RawFrame;
      if (gatePaused) {
        queuedFrames.push(data);
        return;
      }
      dispatchFrame(data);
    };
  }

  private dispatchControlMessage(message: ControlMessage) {
    if (
      message.type === "draft_updated" &&
      message.correlation_id !== undefined
    ) {
      const write = this.pendingDraftWrites.get(message.correlation_id);
      if (write?.tid === message.tid) {
        write.echoReceived = true;
        if (write.resultReceived)
          this.pendingDraftWrites.delete(message.correlation_id);
        this.onControlMessage?.(message, true);
        return;
      }
    }
    if (message.type === "task_write_result") {
      const write = this.pendingDraftWrites.get(message.correlation_id);
      if (write?.tid === message.tid) {
        write.resultReceived = true;
        if (write.echoReceived || message.error !== undefined)
          this.pendingDraftWrites.delete(message.correlation_id);
        if (write.consumeResult) {
          if (message.error !== undefined)
            this.onControlMessage?.({
              type: "error",
              tid: message.tid,
              message: message.error,
            });
          return;
        }
      }
    }
    this.onControlMessage?.(message);
  }

  private send(data: WsRequest | AgentDialogResponseRequest): boolean {
    if (this.status === "connected" && this.ws?.readyState === WebSocket.OPEN) {
      this.ws.send(JSON.stringify(data));
      return true;
    }
    return false;
  }

  sendMessage(tid: number, content: ContentBlock[], nonce: string) {
    return this.send({
      type: "message",
      tid,
      content,
      correlation_id: nonce,
    });
  }

  setTaskTitle(tid: number, title: string, correlation_id: string) {
    this.send({ type: "set_task_title", tid, title, correlation_id });
  }

  setTaskOverrides(
    tid: number,
    overrides: TaskOverrides,
    correlation_id: string,
  ) {
    this.send({
      type: "set_task_overrides",
      tid,
      overrides,
      correlation_id,
    });
  }

  requestTaskPrompts(tid: number, content: string) {
    this.send({ type: "request_task_prompts", tid, content });
  }

  requestTaskSettings(tid: number) {
    this.send({ type: "request_task_settings", tid });
  }

  setTaskType(tid: number, taskType: string, correlation_id: string) {
    this.send({
      type: "set_task_type",
      tid,
      task_type: taskType,
      correlation_id,
    });
  }

  setDraftSelection(
    tid: number,
    {
      entryPoint,
      agent,
      overrides,
    }: { entryPoint?: string; agent?: string; overrides?: TaskOverrides },
    correlation_id: string,
  ) {
    this.send({
      type: "set_draft_selection",
      tid,
      entry_point: entryPoint,
      agent_name: agent,
      selection_overrides: overrides,
      correlation_id,
    });
  }

  setEntryPoint(tid: number, entryPoint: string, correlation_id: string) {
    this.send({
      type: "set_entry_point",
      tid,
      entry_point: entryPoint,
      correlation_id,
    });
  }

  setAgentName(tid: number, agentName: string, correlation_id: string) {
    this.send({
      type: "set_agent_name",
      tid,
      agent_name: agentName,
      correlation_id,
    });
  }

  approveRetry(tid: number, toolName: string, input: unknown) {
    this.send({
      type: "approve_retry",
      tid,
      content: {
        tool_name: toolName,
        input: input as DeniedCall["input"],
      } satisfies DeniedCall,
    });
  }

  unsendMessage(tid: number, nonce: string) {
    this.send({ type: "unsend_message", tid, correlation_id: nonce });
  }

  backgroundToolCall(tid: number, toolUseId: string) {
    this.send({
      type: "background_tool_call",
      tid,
      tool_use_id: toolUseId,
    });
  }

  compactTask(tid: number, instructions?: WsMessage["instructions"]) {
    this.send({ type: "compact_task", tid, instructions });
  }

  sendInterrupt(tid: number) {
    this.send({ type: "interrupt", tid });
  }

  sendKill(tid: number, scope: NonNullable<WsMessage["scope"]>) {
    this.send({ type: "kill", tid, scope });
  }

  setPaused(tid: number, paused: boolean) {
    this.send({ type: paused ? "pause" : "unpause", tid });
  }

  checkConditionWait(tid: number) {
    this.send({ type: "check_condition_wait", tid });
  }

  sendCloseStdin(tid: number) {
    this.send({ type: "close_stdin", tid });
  }

  resumeTask(tid: number, correlation_id: string) {
    return this.send({ type: "resume", tid, correlation_id });
  }

  promoteTask(tid: number, workspace: string) {
    this.send({ type: "promote_task", tid, workspace });
  }

  createTask(
    workspace?: string,
    projectPath?: string,
    entryPoint?: string,
    content?: ContentBlock[],
    agentName?: string,
    correlationId?: string,
  ) {
    this.send({
      type: "create_task",
      workspace: workspace ?? "",
      project_path: projectPath ?? "",
      entry_point: entryPoint ?? "",
      content: content ?? [],
      agent_name: agentName,
      correlation_id: correlationId ?? "",
    });
  }

  requestHistory(
    tid: number,
    workspace: string,
    maxEvents: number,
    startBefore: number,
    resume?: RequestHistory["resume"],
  ): boolean {
    const request: RequestHistory = {
      type: "request_history",
      tid,
      workspace,
      ...(maxEvents !== 0 && { max_events: maxEvents }),
      ...(startBefore !== 0 && { start_before: startBefore }),
      ...(resume !== undefined && { resume }),
    };
    return this.send(request);
  }

  forkTask(tid: number, anchor: string) {
    this.send({ type: "fork_task", tid, anchor });
  }

  undoTask(
    tid: number,
    anchor: string,
    dryRun: boolean,
    revertConversation?: boolean,
    revertFiles?: boolean,
    expectedScope?: string,
    correlationId?: string,
  ) {
    this.send({
      type: "undo_task",
      tid,
      anchor,
      dry_run: dryRun,
      correlation_id: correlationId,
      revert_conversation: revertConversation ?? true,
      revert_files: revertFiles ?? true,
      expected_scope: expectedScope,
    });
  }

  dismissAttention(tid: number) {
    this.send({ type: "dismiss_attention", tid });
  }

  setArchived(tid: number, archived: boolean) {
    this.send({ type: "set_archived", tid, content: String(archived) });
  }

  saveDraft(
    tid: number,
    draft: string,
    trigger: DraftSaveTrigger,
    correlation_id?: string,
  ) {
    const id = correlation_id ?? crypto.randomUUID();
    const request: SetDraftRequest = {
      type: "set_draft",
      tid,
      content: draft,
      correlation_id: id,
      trigger,
    };
    if (!this.send(request)) return false;
    this.pendingDraftWrites.set(id, {
      tid,
      consumeResult: correlation_id === undefined,
      echoReceived: false,
      resultReceived: false,
    });
    return true;
  }

  removeDraftImages(tid: number, ids: string[]) {
    const request: RemoveDraftImagesRequest = {
      type: "remove_draft_images",
      tid,
      ids,
    };
    return this.send(request);
  }

  deleteTask(tid: number) {
    this.send({ type: "delete_task", tid });
  }

  setAskUserDraft(
    tid: number,
    toolUseId: string,
    draft: AskUserQuestionDraft,
    correlationId: string,
  ) {
    const request: SetAskUserDraftRequest = {
      type: "set_ask_user_draft",
      tid,
      tool_use_id: toolUseId,
      draft,
      correlation_id: correlationId,
    };
    return this.send(request);
  }

  sendAgentDialogResponse(response: AgentDialogResponseRequest) {
    return this.send(response);
  }

  sendAskUserResponse(tid: number, toolUseId: string, content: string) {
    this.send({
      type: "ask_user_response",
      tid,
      tool_use_id: toolUseId,
      content,
    });
  }

  setPermissionDraft(
    tid: number,
    toolUseId: string,
    draft: PermissionPromptDraft,
    correlationId: string,
  ) {
    const request: SetPermissionDraftRequest = {
      type: "set_permission_draft",
      tid,
      tool_use_id: toolUseId,
      draft,
      correlation_id: correlationId,
    };
    return this.send(request);
  }

  sendPermissionPromptCancelTimeout(tid: number, toolUseId: string) {
    this.send({
      type: "permission_prompt_cancel_timeout",
      tid,
      tool_use_id: toolUseId,
    });
  }

  sendPermissionPromptResponse(
    tid: number,
    toolUseId: string,
    content: string,
  ) {
    this.send({
      type: "permission_prompt_response",
      tid,
      tool_use_id: toolUseId,
      content,
    });
  }

  editMessage(tid: number, anchor: string, content: string) {
    this.send({ type: "edit_message", tid, anchor, content });
  }

  sendSuggestionOutcome(
    tid: number,
    outcome: SuggestionOutcome,
    sentText: string,
  ) {
    this.send({
      type: "suggestion_outcome",
      tid,
      trace_id: outcome.traceId,
      ...(outcome.action === "typed" ? {} : { chip_text: outcome.chipText }),
      action: outcome.action,
      note: sentText,
    });
  }

  editRawEvent(tid: number, seq: number, content: string) {
    this.send({ type: "edit_raw_event", tid, seq, content });
  }

  requestTaskTypes(workspace: string, projectPath: string) {
    this.send({
      type: "request_task_types",
      workspace,
      project_path: projectPath,
    });
  }

  refreshWorkspaces() {
    this.send({ type: "refresh_workspaces" });
  }

  private scheduleReconnect() {
    if (this.reconnectTimer || this.disposed) return;
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      this.connect();
    }, 2000);
  }

  disconnect() {
    this.pendingDraftWrites.clear();
    this.disposed = true;
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    this.teardownRawFrameGate?.();
    this.ws?.close();
  }
}
